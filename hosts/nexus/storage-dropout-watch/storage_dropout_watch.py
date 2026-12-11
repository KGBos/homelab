#!/usr/bin/env python3
"""Watch macOS external storage for transient disconnects.

The watcher polls selected `/Volumes/<name>` paths and can also discover all
external disks/volumes from `diskutil list -plist external`. It records mount
state changes, external disk disappearance/reappearance, nearby
DiskArbitration logs, and Time Machine status in `events.jsonl` under its
state directory. At a size cap that file is closed and gzipped into
`archive/`; nothing is deleted. `--render-markdown` turns either into Markdown.
"""

from __future__ import annotations

import argparse
import datetime as dt
import gzip
import hashlib
import hmac
import io
import json
import os
import plistlib
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from typing import Any


DEFAULT_STATE_DIR = Path.home() / ".state" / "storage-dropout-watch"
DEFAULT_ROTATE_BYTES = 50 * 1024 * 1024
DEFAULT_VOLUMES = ("EVO", "Nebula")
DEFAULT_POLL_INTERVAL = 2.0
DEFAULT_LOG_SCAN_INTERVAL = 10.0
DEFAULT_ACTIVITY_SCAN_INTERVAL = 15.0
MAX_LOG_LINES = 180
MAX_ACTIVITY_LINES = 120
TRACKED_KEY_PREFIX = "tracked:"


def now_local() -> dt.datetime:
    return dt.datetime.now().astimezone()


def iso_timestamp() -> str:
    return now_local().isoformat(timespec="seconds")


def display_timestamp() -> str:
    return now_local().strftime("%Y-%m-%d %H:%M:%S %Z")


def run_command(args: list[str], timeout: float = 20.0) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            args,
            check=False,
            capture_output=True,
            text=False,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as exc:
        stdout = exc.stdout.decode("utf-8", "replace") if exc.stdout else ""
        stderr = exc.stderr.decode("utf-8", "replace") if exc.stderr else ""
        return 124, stdout, stderr or f"Timed out after {timeout}s"

    stdout = proc.stdout.decode("utf-8", "replace")
    stderr = proc.stderr.decode("utf-8", "replace")
    return proc.returncode, stdout, stderr


def run_plist(args: list[str], timeout: float = 20.0) -> tuple[int, dict[str, Any] | None, str]:
    try:
        proc = subprocess.run(
            args,
            check=False,
            capture_output=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return 124, None, f"Timed out after {timeout}s"

    if proc.returncode != 0:
        stderr = proc.stderr.decode("utf-8", "replace")
        return proc.returncode, None, stderr

    try:
        return proc.returncode, plistlib.loads(proc.stdout), ""
    except Exception as exc:  # noqa: BLE001 - preserve watcher resilience.
        return 1, None, f"Could not parse plist: {exc}"


def physical_stores(info: dict[str, Any]) -> list[str]:
    stores = info.get("APFSPhysicalStores") or []
    result: list[str] = []
    for store in stores:
        if isinstance(store, dict):
            value = store.get("APFSPhysicalStore") or store.get("DeviceIdentifier")
            if value:
                result.append(str(value))
    return result


def is_disk_image(info: dict[str, Any]) -> bool:
    """Check a named mount and the media backing a partition or APFS volume."""
    seen: set[str] = set()
    pending = [info]
    while pending:
        current = pending.pop()
        if current.get("BusProtocol") == "Disk Image":
            return True
        backing = physical_stores(current)
        if not backing and current.get("ParentWholeDisk"):
            backing = [current["ParentWholeDisk"]]
        for ident in backing:
            if ident not in seen:
                seen.add(ident)
                code, parent, _error = run_plist(["/usr/sbin/diskutil", "info", "-plist", ident], timeout=10.0)
                if code == 0 and parent is not None:
                    pending.append(parent)
    return False


def check_mount_responsive(mount_point: str | None, timeout: float = 3.5) -> bool:
    """Return True if os.stat(mount_point) succeeds within timeout seconds."""
    if not mount_point:
        return True
    result: dict[str, bool] = {"ok": False}

    def _probe() -> None:
        try:
            os.stat(mount_point)
            result["ok"] = True
        except OSError:
            result["ok"] = False

    thread = threading.Thread(target=_probe, daemon=True)
    thread.start()
    thread.join(timeout)
    return result["ok"]


def base_missing_state(label: str, tracked_key: str, watch_kind: str, mount_point: str | None = None) -> dict[str, Any]:
    state = {
        "tracked_key": tracked_key,
        "volume": label,
        "label": label,
        "watch_kind": watch_kind,
        "mounted": False,
        "present": False,
    }
    if mount_point:
        state["mount_point"] = mount_point
    return state


def volume_state(volume: str) -> dict[str, Any] | None:
    mount_path = f"/Volumes/{volume}"
    code, info, error = run_plist(["/usr/sbin/diskutil", "info", "-plist", mount_path], timeout=10.0)
    tracked_key = f"volume-name:{volume}"
    if code != 0 or info is None:
        state = base_missing_state(volume, tracked_key, "named_volume", mount_path)
        state["error"] = error.strip()
        return state
    if is_disk_image(info):
        return None

    return {
        "tracked_key": tracked_key,
        "volume": volume,
        "label": volume,
        "watch_kind": "named_volume",
        "mounted": True,
        "present": True,
        "mount_point": info.get("MountPoint"),
        "device_identifier": info.get("DeviceIdentifier"),
        "parent_whole_disk": info.get("ParentWholeDisk"),
        "apfs_container": info.get("APFSContainerReference"),
        "physical_stores": physical_stores(info),
        "volume_uuid": info.get("VolumeUUID"),
        "disk_uuid": info.get("DiskUUID"),
        "bus_protocol": info.get("BusProtocol"),
        "device_tree_path": info.get("DeviceTreePath"),
        "solid_state": info.get("SolidState"),
        "smart_status": info.get("SMARTStatus"),
        "writable": info.get("Writable"),
        "io_responsive": check_mount_responsive(info.get("MountPoint")),
        "capacity_in_use": info.get("CapacityInUse"),
        "container_free": info.get("APFSContainerFree"),
        "container_size": info.get("APFSContainerSize"),
    }


def disk_signature(entry: dict[str, Any], info: dict[str, Any] | None = None) -> str:
    partitions = []
    for partition in entry.get("Partitions") or []:
        parts = [
            str(partition.get("DiskUUID") or ""),
            str(partition.get("VolumeUUID") or ""),
            str(partition.get("Content") or ""),
            str(partition.get("Size") or ""),
        ]
        partitions.append(":".join(parts))
    partitions_text = "|".join(sorted(partitions))
    media_name = str((info or {}).get("MediaName") or entry.get("Content") or "")
    size = str(entry.get("Size") or (info or {}).get("TotalSize") or "")
    return f"{media_name}:{size}:{partitions_text}"


def external_disk_state(entry: dict[str, Any]) -> dict[str, Any] | None:
    device_identifier = str(entry.get("DeviceIdentifier") or "")
    code, info, _error = run_plist(["/usr/sbin/diskutil", "info", "-plist", device_identifier], timeout=10.0)
    if code != 0 or info is None or (
        info.get("BusProtocol") is None and info.get("DeviceTreePath") is None
    ):
        # No physical identity: the info lookup failed or raced a fast eject
        # (e.g. a transient disk image). Don't track it as a physical disk;
        # a real disk whose lookup transiently fails is covered by the
        # missing-polls grace in main().
        return None
    signature = disk_signature(entry, info)
    tracked_key = f"external-disk:{signature}"
    media_name = str((info or {}).get("MediaName") or entry.get("Content") or device_identifier)
    size = entry.get("Size") or (info or {}).get("TotalSize")
    label = f"{media_name} {size / 1_000_000_000_000:.1f} TB" if isinstance(size, int) else media_name
    return {
        "tracked_key": tracked_key,
        "volume": label,
        "label": label,
        "watch_kind": "external_disk",
        "mounted": True,
        "present": True,
        "device_identifier": device_identifier,
        "parent_whole_disk": device_identifier,
        "bus_protocol": (info or {}).get("BusProtocol"),
        "device_tree_path": (info or {}).get("DeviceTreePath"),
        "media_name": media_name,
        "io_registry_entry_name": (info or {}).get("IORegistryEntryName"),
        "size": size,
        "content": entry.get("Content"),
        "ejectable": (info or {}).get("Ejectable"),
        "removable": (info or {}).get("Removable"),
        "partitions": entry.get("Partitions") or [],
    }


def external_volume_state(volume: dict[str, Any], container: dict[str, Any] | None = None) -> dict[str, Any] | None:
    volume_name = str(volume.get("VolumeName") or volume.get("DeviceIdentifier") or "Unnamed Volume")
    device_identifier = str(volume.get("DeviceIdentifier") or "")
    volume_uuid = volume.get("VolumeUUID")
    disk_uuid = volume.get("DiskUUID")
    tracked_identity = volume_uuid or disk_uuid or device_identifier
    tracked_key = f"external-volume:{tracked_identity}"
    code, info, _error = run_plist(["/usr/sbin/diskutil", "info", "-plist", device_identifier], timeout=10.0)
    if code != 0 or info is None:
        info = {}
    if info.get("BusProtocol") == "Disk Image":
        return None
    return {
        "tracked_key": tracked_key,
        "volume": volume_name,
        "label": volume_name,
        "watch_kind": "external_volume",
        "mounted": bool(volume.get("MountPoint")),
        "present": True,
        "mount_point": volume.get("MountPoint"),
        "device_identifier": device_identifier,
        "parent_whole_disk": info.get("ParentWholeDisk") or (container or {}).get("DeviceIdentifier"),
        "apfs_container": info.get("APFSContainerReference") or (container or {}).get("DeviceIdentifier"),
        "physical_stores": physical_stores(info) or [
            str(store.get("DeviceIdentifier"))
            for store in (container or {}).get("APFSPhysicalStores", [])
            if isinstance(store, dict) and store.get("DeviceIdentifier")
        ],
        "volume_uuid": volume_uuid,
        "disk_uuid": disk_uuid,
        "bus_protocol": info.get("BusProtocol"),
        "device_tree_path": info.get("DeviceTreePath"),
        "solid_state": info.get("SolidState"),
        "smart_status": info.get("SMARTStatus"),
        "writable": info.get("Writable"),
        "io_responsive": check_mount_responsive(volume.get("MountPoint")),
        "capacity_in_use": volume.get("CapacityInUse") or info.get("CapacityInUse"),
        "container_free": info.get("APFSContainerFree"),
        "container_size": info.get("APFSContainerSize") or (container or {}).get("Size"),
    }


def discover_external_states() -> dict[str, dict[str, Any]]:
    code, listing, error = run_plist(["/usr/sbin/diskutil", "list", "-plist", "external"], timeout=20.0)
    if code != 0 or listing is None:
        key = "external-scan:error"
        return {
            key: {
                "tracked_key": key,
                "volume": "external scan",
                "label": "external scan",
                "watch_kind": "external_scan",
                "mounted": False,
                "present": False,
                "error": error.strip(),
            }
        }

    states: dict[str, dict[str, Any]] = {}
    entries = [entry for entry in listing.get("AllDisksAndPartitions") or [] if not entry.get("OSInternal")]
    # Whole disks whose volumes to ignore this poll: disk images, and disks
    # with no physical identity (info failed / null bus protocol, see
    # external_disk_state) such as a transient image ejected mid-probe.
    image_disks: set[str] = set()
    for entry in entries:
        if entry.get("DeviceIdentifier") and entry.get("Content") != "Apple_APFS_Container":
            state = external_disk_state(entry)
            if state is None:
                image_disks.add(str(entry.get("DeviceIdentifier")))
            elif state["bus_protocol"] == "Disk Image":
                image_disks.add(state["device_identifier"])
            else:
                states[state["tracked_key"]] = state

    for entry in entries:
        # Synthesized APFS containers can appear before their backing disk and
        # expose only the physical-store slice (such as disk10s2).
        if entry.get("DeviceIdentifier") in image_disks or any(
            store == disk or store.startswith(f"{disk}s")
            for store in physical_stores(entry)
            for disk in image_disks
        ):
            continue
        for volume in entry.get("APFSVolumes") or []:
            if volume.get("MountPoint"):
                state = external_volume_state(volume, entry)
                if state is not None:
                    states[state["tracked_key"]] = state
        for partition in entry.get("Partitions") or []:
            if partition.get("MountPoint") and partition.get("VolumeName"):
                state = external_volume_state(partition, entry)
                if state is not None:
                    states[state["tracked_key"]] = state
    return states


def has_discovered_volume(states: dict[str, dict[str, Any]], volume: str) -> bool:
    return any(state.get("watch_kind") == "external_volume" and state.get("volume") == volume for state in states.values())


def state_key(state: dict[str, Any]) -> tuple[Any, ...]:
    return (
        state.get("mounted"),
        state.get("present"),
        state.get("device_identifier"),
        state.get("parent_whole_disk"),
        state.get("apfs_container"),
        tuple(state.get("physical_stores") or []),
        state.get("volume_uuid"),
    )


def classify_event(previous: dict[str, Any] | None, current: dict[str, Any]) -> str | None:
    if previous is None:
        return "watcher_start"
    if not previous.get("present", previous.get("mounted")) and current.get("present", current.get("mounted")):
        return "remount"
    if previous.get("present", previous.get("mounted")) and not current.get("present", current.get("mounted")):
        return "disconnect"
    if previous.get("mounted") and current.get("mounted"):
        if state_key(previous) != state_key(current):
            return "disk_remap"
        if previous.get("io_responsive", True) and not current.get("io_responsive", True):
            return "io_hang"
        if not previous.get("io_responsive", True) and current.get("io_responsive", True):
            return "io_recovered"
        if previous.get("writable") is True and current.get("writable") is False:
            return "read_only_remount"
        prev_smart = previous.get("smart_status")
        curr_smart = current.get("smart_status")
        if prev_smart == "Verified" and curr_smart not in (None, "Verified", "Not Supported"):
            return "smart_degraded"
    return None


def tmutil_status() -> dict[str, Any]:
    code, stdout, stderr = run_command(["/usr/bin/tmutil", "status"], timeout=10.0)
    summary: dict[str, Any] = {
        "exit_code": code,
        "raw": stdout.strip() or stderr.strip(),
    }
    raw = summary["raw"]
    for key in ("Running", "BackupPhase", "DestinationMountPoint", "Percent", "DateOfStateChange"):
        marker = f"{key} = "
        if marker in raw:
            after = raw.split(marker, 1)[1].split(";", 1)[0].strip().strip('"')
            summary[key] = after
    return summary


def log_predicate(previous: dict[str, Any] | None, current: dict[str, Any], volumes: list[str]) -> str:
    terms = set(volumes)
    for state in (previous or {}, current):
        for key in ("volume", "label", "device_identifier", "parent_whole_disk", "apfs_container", "media_name", "io_registry_entry_name"):
            value = state.get(key)
            if value:
                terms.add(str(value))
        for value in state.get("physical_stores") or []:
            terms.add(str(value))

    message_bits = [
        'eventMessage CONTAINS[c] "removed disk"',
        'eventMessage CONTAINS[c] "created disk"',
        'eventMessage CONTAINS[c] "mounted disk"',
        'eventMessage CONTAINS[c] "unmounted disk"',
        'eventMessage CONTAINS[c] "danglingVolumeList"',
    ]
    for term in sorted(terms):
        safe = term.replace('"', "")
        message_bits.append(f'eventMessage CONTAINS[c] "{safe}"')
    return f'process == "diskarbitrationd" AND ({" OR ".join(message_bits)})'


def nearby_disk_logs(previous: dict[str, Any] | None, current: dict[str, Any], volumes: list[str]) -> str:
    predicate = log_predicate(previous, current, volumes)
    code, stdout, stderr = run_command(
        [
            "/usr/bin/log",
            "show",
            "--last",
            "3m",
            "--style",
            "syslog",
            "--predicate",
            predicate,
        ],
        timeout=35.0,
    )
    text = stdout.strip() or stderr.strip() or f"log show exited with {code}"
    lines = text.splitlines()
    if len(lines) > MAX_LOG_LINES:
        lines = ["[truncated to recent lines]"] + lines[-MAX_LOG_LINES:]
    return "\n".join(lines)


def scan_disk_activity(states: dict[str, dict[str, Any]], volumes: list[str]) -> list[str]:
    terms = set(volumes)
    for state in states.values():
        for key in ("volume", "label", "device_identifier", "parent_whole_disk", "apfs_container", "media_name", "io_registry_entry_name"):
            value = state.get(key)
            if value:
                terms.add(str(value))
        for value in state.get("physical_stores") or []:
            terms.add(str(value))

    message_bits = [
        'eventMessage CONTAINS[c] "removed disk"',
        'eventMessage CONTAINS[c] "created disk"',
        'eventMessage CONTAINS[c] "mounted disk"',
        'eventMessage CONTAINS[c] "unmounted disk"',
        'eventMessage CONTAINS[c] "danglingVolumeList"',
    ]
    for term in sorted(terms):
        safe = term.replace('"', "")
        message_bits.append(f'eventMessage CONTAINS[c] "{safe}"')

    predicate = f'process == "diskarbitrationd" AND ({" OR ".join(message_bits)})'
    code, stdout, stderr = run_command(
        [
            "/usr/bin/log",
            "show",
            "--last",
            "2m",
            "--style",
            "syslog",
            "--predicate",
            predicate,
        ],
        timeout=35.0,
    )
    text = stdout.strip() or stderr.strip() or f"log show exited with {code}"
    return [line for line in text.splitlines() if line and not line.startswith("Timestamp")]


def scan_kernel_io_errors() -> list[str]:
    predicate = (
        'process == "kernel" AND ('
        'eventMessage CONTAINS[c] "I/O error" OR '
        'eventMessage CONTAINS[c] "disk_io_error" OR '
        'eventMessage CONTAINS[c] "nx_mount" OR '
        'eventMessage CONTAINS[c] "apfs_obj_read" OR '
        '(eventMessage CONTAINS[c] "usb" AND ('
        'eventMessage CONTAINS[c] "reset" OR '
        'eventMessage CONTAINS[c] "timeout" OR '
        'eventMessage CONTAINS[c] "stall"'
        '))'
        ')'
    )
    code, stdout, stderr = run_command(
        [
            "/usr/bin/log",
            "show",
            "--last",
            "2m",
            "--style",
            "syslog",
            "--predicate",
            predicate,
        ],
        timeout=25.0,
    )
    if code != 0:
        return []
    return [line for line in stdout.splitlines() if line and not line.startswith("Timestamp") and not line.startswith("Filtering")]


def compact_state(state: dict[str, Any]) -> str:
    if not state.get("present", state.get("mounted")):
        error = state.get("error")
        where = state.get("mount_point") or state.get("device_identifier") or state.get("label") or state.get("tracked_key")
        return f"missing {where}" + (f" ({error})" if error else "")

    if state.get("watch_kind") == "external_disk":
        parts = [
            "present",
            f"device {state.get('device_identifier')}",
        ]
        media = state.get("media_name")
        if media:
            parts.append(f"media {media}")
        path = state.get("device_tree_path")
        if path:
            parts.append(f"path {path}")
        return "; ".join(parts)

    parts = [
        f"mounted at {state.get('mount_point')}",
        f"device {state.get('device_identifier')}",
        f"container {state.get('apfs_container')}",
    ]
    stores = state.get("physical_stores") or []
    if stores:
        parts.append("physical store " + ",".join(stores))
    free = state.get("container_free")
    if isinstance(free, int):
        parts.append(f"free {free / 1_000_000_000:.1f} GB")
    return "; ".join(parts)


def volume_activity(state: dict[str, Any]) -> dict[str, Any]:
    volume = state.get("volume")
    mount_point = state.get("mount_point") or (f"/Volumes/{volume}" if volume else None)
    if not state.get("mounted") or not mount_point:
        return {
            "volume": volume,
            "timestamp": iso_timestamp(),
            "timestamp_display": display_timestamp(),
            "available": False,
            "reason": "volume not mounted",
            "lines": [],
            "process_counts": {},
        }

    code, stdout, stderr = run_command(["/usr/sbin/lsof", "-nP", "+f", "--", str(mount_point)], timeout=8.0)
    raw_lines = (stdout.strip() or stderr.strip()).splitlines()
    if len(raw_lines) > MAX_ACTIVITY_LINES:
        lines = raw_lines[:1] + ["[truncated]"] + raw_lines[-(MAX_ACTIVITY_LINES - 2) :]
    else:
        lines = raw_lines

    process_counts: dict[str, int] = {}
    for line in raw_lines[1:]:
        command = line.split(None, 1)[0] if line.split(None, 1) else ""
        if command:
            process_counts[command] = process_counts.get(command, 0) + 1

    return {
        "volume": volume,
        "timestamp": iso_timestamp(),
        "timestamp_display": display_timestamp(),
        "available": code == 0,
        "exit_code": code,
        "mount_point": mount_point,
        "line_count": len(raw_lines),
        "lines": lines,
        "process_counts": dict(sorted(process_counts.items(), key=lambda item: (-item[1], item[0]))),
    }


def activity_snapshot(states: dict[str, dict[str, Any]]) -> dict[str, dict[str, Any]]:
    snapshots: dict[str, dict[str, Any]] = {}
    for key, state in states.items():
        if state.get("mount_point"):
            snapshots[key] = volume_activity(state)
    return snapshots


def compress_closed_logs(archive: Path) -> None:
    """Gzip every closed log in `archive`; the plain file goes only after its .gz is in place."""
    for closed in sorted(archive.glob("events-*.jsonl")):
        target = closed.with_name(closed.name + ".gz")
        partial = closed.with_name(closed.name + ".gz.tmp")
        try:
            with closed.open("rb") as source, partial.open("wb") as raw:
                with gzip.GzipFile(filename=closed.name, mode="wb", fileobj=raw) as packed:
                    shutil.copyfileobj(source, packed)
                raw.flush()
                os.fsync(raw.fileno())
            os.replace(partial, target)
        except OSError:
            partial.unlink(missing_ok=True)  # give the space back on a full disk
            raise
        closed.unlink()


def rotate_if_needed(path: Path, incoming: int, max_bytes: int) -> None:
    """Close `path` into archive/ when the next line would push it past `max_bytes`."""
    try:
        size = path.stat().st_size
    except FileNotFoundError:
        return
    if max_bytes <= 0 or size == 0 or size + incoming <= max_bytes:
        return
    archive = path.parent / "archive"
    try:
        archive.mkdir(exist_ok=True)
        stamp = now_local().strftime("%Y%m%dT%H%M%S.%f%z")
        os.replace(path, archive / f"{path.stem}-{stamp}.jsonl")
        compress_closed_logs(archive)
    except OSError as exc:
        # A full disk must not stop the watcher. A closed but uncompressed file
        # stays in archive/ and is retried at the next rotation.
        print(f"log rotation failed: {exc}", file=sys.stderr)


def append_jsonl(path: Path, event: dict[str, Any], max_bytes: int = DEFAULT_ROTATE_BYTES) -> None:
    line = json.dumps(event, sort_keys=True) + "\n"
    rotate_if_needed(path, len(line.encode("utf-8")), max_bytes)
    with path.open("a", encoding="utf-8") as handle:
        handle.write(line)


def event_markdown(event: dict[str, Any]) -> str:
    previous = event.get("previous")
    current = event.get("current")
    with io.StringIO() as handle:
        kind = event.get("watch_kind")
        kind_text = f" ({kind})" if kind else ""
        handle.write(f"## {event['timestamp_display']} - {event['volume']} - {event['event_type']}{kind_text}\n\n")
        if current:
            if previous:
                handle.write(f"- Previous: {compact_state(previous)}\n")
            handle.write(f"- Current: {compact_state(current)}\n")
        if event.get("states"):
            for volume, state in event["states"].items():
                label = state.get("label") or volume
                handle.write(f"- {label}: {compact_state(state)}\n")
        tm = event.get("time_machine") or {}
        running = tm.get("Running", "unknown")
        phase = tm.get("BackupPhase")
        destination = tm.get("DestinationMountPoint")
        handle.write(f"- Time Machine: running={running}")
        if phase:
            handle.write(f", phase={phase}")
        if destination:
            handle.write(f", destination={destination}")
        handle.write("\n\n")
        handle.write("```text\n")
        handle.write((event.get("diskarbitrationd_log") or "").strip())
        handle.write("\n```\n\n")
        activity = event.get("activity") or {}
        if activity:
            handle.write("Activity snapshot:\n\n")
            for _key, snapshot in activity.items():
                handle.write(f"### {snapshot.get('volume') or snapshot.get('mount_point') or _key}\n\n")
                handle.write(f"- Captured: {snapshot.get('timestamp_display', 'unknown')}\n")
                counts = snapshot.get("process_counts") or {}
                if counts:
                    ranked = sorted(counts.items(), key=lambda item: (-item[1], item[0]))
                    summary = ", ".join(f"{name}={count}" for name, count in ranked[:12])
                    handle.write(f"- Open-file process counts: {summary}\n")
                else:
                    reason = snapshot.get("reason") or "no open files captured"
                    handle.write(f"- Open-file process counts: {reason}\n")
                lines = snapshot.get("lines") or []
                if lines:
                    handle.write("\n```text\n")
                    handle.write("\n".join(lines))
                    handle.write("\n```\n")
                handle.write("\n")
        return handle.getvalue()


def render_markdown(paths: list[Path]) -> None:
    print("# Storage Dropout Watch Events\n")
    for path in paths:
        opener = gzip.open if path.suffix == ".gz" else open
        with opener(path, "rt", encoding="utf-8") as handle:
            for line in handle:
                if not line.strip():
                    continue
                try:
                    event = json.loads(line)
                except json.JSONDecodeError:
                    print(f"skipped an unreadable line in {path}", file=sys.stderr)
                    continue
                sys.stdout.write(event_markdown(event))


def write_latest(path: Path, states: dict[str, dict[str, Any]]) -> None:
    payload = {
        "updated_at": iso_timestamp(),
        "updated_at_display": display_timestamp(),
        "states": states,
    }
    path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def record_event(
    state_dir: Path,
    event_type: str,
    volume: str,
    previous: dict[str, Any] | None,
    current: dict[str, Any],
    volumes: list[str],
    activity: dict[str, dict[str, Any]] | None,
    rotate_bytes: int = DEFAULT_ROTATE_BYTES,
) -> None:
    log_text = "" if event_type == "watcher_start" else nearby_disk_logs(previous, current, volumes)
    event = {
        "timestamp": iso_timestamp(),
        "timestamp_display": display_timestamp(),
        "event_type": event_type,
        "event_id": str(uuid.uuid4()),
        "volume": current.get("label") or current.get("volume") or volume,
        "tracked_key": current.get("tracked_key") or volume,
        "watch_kind": current.get("watch_kind"),
        "previous": previous,
        "current": current,
        "time_machine": tmutil_status(),
        "diskarbitrationd_log": log_text,
        "activity": activity or {},
    }
    if event_type == "disconnect":
        lowered = log_text.lower()
        if "eject" in lowered or "unmounted disk" in lowered:
            event["disconnect_context"] = "manual_eject_or_unmount_possible"
        if "removed disk" in lowered or "disappeared" in lowered:
            event["disconnect_context"] = "physical_disconnect_or_bus_drop_possible"
    append_jsonl(state_dir / "events.jsonl", event, rotate_bytes)
    return event


def build_webhook_payload(event: dict[str, Any]) -> dict[str, Any]:
    """Build a compact JSON payload for external webhook consumers."""
    activity_summary: dict[str, dict[str, int]] = {}
    for key, snapshot in (event.get("activity") or {}).items():
        counts = snapshot.get("process_counts") or {}
        if counts:
            label = str(snapshot.get("volume") or key)
            activity_summary[label] = dict(list(counts.items())[:10])

    current = event.get("current") or {}
    previous = event.get("previous") or {}
    log_lines = (event.get("diskarbitrationd_log") or "").strip().splitlines()
    return {
        "type": f"storage.{event.get('event_type') or 'event'}",
        "source": "storage-dropout-watch",
        "host": socket.gethostname(),
        "timestamp": event.get("timestamp"),
        "timestamp_display": event.get("timestamp_display"),
        "event_type": event.get("event_type"),
        "event_id": event.get("event_id"),
        "volume": event.get("volume"),
        "tracked_key": event.get("tracked_key"),
        "watch_kind": event.get("watch_kind"),
        "disconnect_context": event.get("disconnect_context"),
        "previous_summary": compact_state(previous) if previous else None,
        "current_summary": compact_state(current) if current else None,
        "time_machine": event.get("time_machine"),
        "open_files_by_process": activity_summary,
        "diskarbitrationd_tail": log_lines[-25:],
    }


# Most severe first: a batch is reported as its worst event.
WEBHOOK_SEVERITY = (
    "disconnect",
    "disk_remap",
    "kernel_io_error",
    "transient_drop",
    "io_hang",
    "read_only_remount",
    "smart_degraded",
    "io_recovered",
    "remount",
)


def build_batch_webhook_payload(events: list[dict[str, Any]]) -> dict[str, Any]:
    """Collapse one burst of events into a single payload.

    One bus drop is seen per disk, per volume and per named mount, in both
    directions, so it arrives as ~20 events. The payload keeps the single-event
    shape of the most severe event and adds a `batch` summary.
    """
    rank = {name: index for index, name in enumerate(WEBHOOK_SEVERITY)}
    primary = min(events, key=lambda item: rank.get(str(item.get("event_type")), len(rank)))
    payload = build_webhook_payload(primary)
    # Every event in the delivery, uncapped. `event_id` names only the primary,
    # so a receiver deduplicating a redelivery must compare this list.
    payload["event_ids"] = [item.get("event_id") for item in events]
    if len(events) == 1:
        return payload

    counts: dict[str, int] = {}
    last_type_by_key: dict[str, str] = {}
    disconnected: set[str] = set()
    for item in events:
        event_type = str(item.get("event_type"))
        counts[event_type] = counts.get(event_type, 0) + 1
        key = str(item.get("tracked_key"))
        last_type_by_key[key] = event_type
        if event_type == "disconnect":
            disconnected.add(key)
    payload["batch"] = {
        "count": len(events),
        "first_timestamp": events[0].get("timestamp"),
        "last_timestamp": events[-1].get("timestamp"),
        "event_counts": counts,
        "volumes": sorted({str(item.get("volume")) for item in events}),
        "all_recovered": bool(disconnected) and all(last_type_by_key[key] == "remount" for key in disconnected),
        "events": [
            {
                "timestamp": item.get("timestamp"),
                "event_type": item.get("event_type"),
                "event_id": item.get("event_id"),
                "volume": item.get("volume"),
                "watch_kind": item.get("watch_kind"),
            }
            for item in events[:60]
        ],
    }
    return payload


def send_webhook(
    url: str,
    payload: dict[str, Any],
    *,
    secret: str | None = None,
    auth_mode: str = "openbot",
    header_name: str = "X-Webhook-Secret",
    timeout: float = 8.0,
) -> tuple[bool, str]:
    """POST a JSON webhook payload with optional auth; never raises."""
    if auth_mode == "openbot":
        # OpenBot routes read `data`. The top-level copy keeps the current receiving
        # routine working. The signature below covers these exact bytes.
        payload = {**payload, "data": payload}
    body_text = json.dumps(payload, sort_keys=True)
    body = body_text.encode("utf-8")
    headers = {
        "Content-Type": "application/json",
        "User-Agent": "storage-dropout-watch/1.0",
    }
    if secret:
        if auth_mode == "openbot":
            ts = str(int(time.time()))
            delivery_id = secrets.token_hex(16)
            signed_payload = f"{ts}.{delivery_id}.{body_text}".encode("utf-8")
            digest = hmac.new(secret.encode("utf-8"), signed_payload, hashlib.sha256).hexdigest()
            headers["X-OpenBot-Timestamp"] = ts
            headers["X-OpenBot-Delivery-Id"] = delivery_id
            headers["X-OpenBot-Signature"] = f"sha256={digest}"
        elif auth_mode == "bearer":
            headers["Authorization"] = f"Bearer {secret}"
        elif auth_mode == "header":
            headers[header_name] = secret
        elif auth_mode == "hmac-sha256":
            digest = hmac.new(secret.encode("utf-8"), body, hashlib.sha256).hexdigest()
            headers[header_name] = f"sha256={digest}"

    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return True, f"HTTP {resp.status}"
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}: {exc.reason}"
    except Exception as exc:  # noqa: BLE001 - webhook failure must not crash watcher.
        return False, str(exc)


def send_heartbeat(url_file: Path) -> None:
    """GET the Uptime Kuma push URL kept in url_file. No file, no heartbeat."""
    try:
        urllib.request.urlopen(url_file.read_text(encoding="utf-8").strip(), timeout=8).close()
    except FileNotFoundError:
        pass
    except Exception as exc:  # noqa: BLE001 - a failed ping must not stop the watcher.
        # Type only: the message can contain the URL, which holds the push token.
        print(f"heartbeat failed: {type(exc).__name__}", file=sys.stderr)


def record_disk_activity(
    state_dir: Path,
    lines: list[str],
    states: dict[str, dict[str, Any]],
    activity: dict[str, dict[str, Any]] | None,
    rotate_bytes: int = DEFAULT_ROTATE_BYTES,
) -> None:
    if len(lines) > MAX_LOG_LINES:
        lines = ["[truncated to recent lines]"] + lines[-MAX_LOG_LINES:]
    event = {
        "timestamp": iso_timestamp(),
        "timestamp_display": display_timestamp(),
        "event_type": "diskarbitrationd_activity",
        "volume": "external storage",
        "watch_kind": "diskarbitrationd_activity",
        "states": states,
        "time_machine": tmutil_status(),
        "diskarbitrationd_log": "\n".join(lines),
        "activity": activity or {},
    }
    append_jsonl(state_dir / "events.jsonl", event, rotate_bytes)
    return event


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Watch macOS external storage for transient disconnects.")
    parser.add_argument("--volumes", default=",".join(DEFAULT_VOLUMES), help="Comma-separated volume names.")
    parser.add_argument("--all-external", action="store_true", help="Dynamically watch all external disks and mounted external volumes.")
    parser.add_argument("--poll-interval", type=float, default=DEFAULT_POLL_INTERVAL)
    parser.add_argument("--log-scan-interval", type=float, default=DEFAULT_LOG_SCAN_INTERVAL)
    parser.add_argument("--activity-scan-interval", type=float, default=DEFAULT_ACTIVITY_SCAN_INTERVAL)
    parser.add_argument("--state-dir", type=Path, default=DEFAULT_STATE_DIR)
    parser.add_argument("--webhook-url", default=None, help="Optional webhook URL to POST matching events.")
    parser.add_argument("--webhook-secret-file", type=Path, default=None, help="Path to file containing webhook secret.")
    parser.add_argument("--webhook-auth-mode", choices=("openbot", "bearer", "header", "hmac-sha256"), default="openbot")
    parser.add_argument("--webhook-header-name", default="X-Webhook-Secret", help="Header name for header/hmac-sha256 auth modes.")
    parser.add_argument(
        "--webhook-events",
        default="disconnect,remount,disk_remap,io_hang,io_recovered,read_only_remount,smart_degraded,transient_drop,kernel_io_error",
        help="Comma-separated event types to send.",
    )
    parser.add_argument(
        "--webhook-settle",
        type=float,
        default=20.0,
        help="Send one batched webhook once no new event has arrived for this many seconds (0 sends each event).",
    )
    parser.add_argument(
        "--missing-polls",
        type=int,
        default=2,
        help="Report a disconnect only after a tracked disk or volume is missing on this many polls in a row.",
    )
    parser.add_argument(
        "--scan-failure-grace",
        type=int,
        default=3,
        help="Reuse the last good external scan for at most this many failed scans in a row.",
    )
    parser.add_argument("--webhook-max-wait", type=float, default=120.0, help="Send a batch at most this many seconds after its first event.")
    parser.add_argument("--rotate-bytes", type=int, default=DEFAULT_ROTATE_BYTES, help="Close and gzip events.jsonl before it passes this size (0 never rotates).")
    parser.add_argument("--render-markdown", type=Path, nargs="+", metavar="LOG", help="Print events.jsonl or .jsonl.gz files as Markdown and exit.")
    parser.add_argument("--once", action="store_true", help="Record a startup snapshot and exit.")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.render_markdown:
        render_markdown(args.render_markdown)
        return 0
    volumes = [item.strip() for item in args.volumes.split(",") if item.strip()]
    if not volumes and not args.all_external:
        print("No volumes configured", file=sys.stderr)
        return 2

    state_dir: Path = args.state_dir
    state_dir.mkdir(parents=True, exist_ok=True)

    stop = False

    def request_stop(_signum: int, _frame: Any) -> None:
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, request_stop)
    signal.signal(signal.SIGINT, request_stop)

    last_states: dict[str, dict[str, Any] | None] = {}
    if not args.all_external:
        last_states = {f"volume-name:{volume}": None for volume in volumes}
    ignored_image_names: set[str] = set()
    last_activity: dict[str, dict[str, Any]] = {}
    seen_log_lines: set[str] = set()
    seen_kernel_lines: set[str] = set()
    next_log_scan = 0.0
    next_activity_scan = 0.0
    next_heartbeat = 0.0
    webhook_events = {item.strip() for item in args.webhook_events.split(",") if item.strip()}
    webhook_secret: str | None = None
    if args.webhook_secret_file:
        webhook_secret = args.webhook_secret_file.read_text(encoding="utf-8").strip()

    missing_polls: dict[str, int] = {}
    last_good_discovery: dict[str, dict[str, Any]] = {}
    scan_failures = 0

    def discover_or_keep() -> dict[str, dict[str, Any]]:
        """Return the external scan, or briefly the last good one if diskutil failed.

        `diskutil list` sometimes times out or cannot reach DiskManagement.
        Treating one failure as "every disk vanished" produced all-drive false
        drops. A failure that persists may be a hung disk, so after
        --scan-failure-grace failures in a row the scan error is returned:
        discovered disks then count as missing and each named volume is
        checked directly again.
        """
        nonlocal last_good_discovery, scan_failures
        states = discover_external_states()
        failure = states.get("external-scan:error")
        if failure is None:
            scan_failures = 0
            last_good_discovery = states
            return dict(states)
        scan_failures += 1
        if scan_failures > max(args.scan_failure_grace, 0):
            print(f"external scan failed {scan_failures} times in a row: {failure.get('error')}", file=sys.stderr)
            return states
        print(f"external scan failed, keeping last state: {failure.get('error')}", file=sys.stderr)
        return dict(last_good_discovery)

    pending_webhooks: list[dict[str, Any]] = []
    pending_first = 0.0
    pending_last = 0.0

    def maybe_notify_webhook(event_type: str, tracked_key: str, recorded_event: dict[str, Any]) -> None:
        nonlocal pending_first, pending_last
        if not args.webhook_url or event_type not in webhook_events:
            return
        # Every recorded transition is sent; none is suppressed by key or type.
        # A retry after a failed delivery resends the same event_ids.
        now_mono = time.monotonic()
        if not pending_webhooks:
            pending_first = now_mono
        pending_last = now_mono
        pending_webhooks.append(recorded_event)
        flush_webhooks()

    def flush_webhooks(force: bool = False) -> None:
        nonlocal pending_first, pending_last
        if not pending_webhooks:
            return
        now_mono = time.monotonic()
        settle = max(args.webhook_settle, 0.0)
        quiet = now_mono - pending_last >= settle
        too_old = now_mono - pending_first >= max(args.webhook_max_wait, settle)
        if not (force or quiet or too_old):
            return
        batch = list(pending_webhooks)
        pending_webhooks.clear()
        ok, detail = send_webhook(
            args.webhook_url,
            build_batch_webhook_payload(batch),
            secret=webhook_secret,
            auth_mode=args.webhook_auth_mode,
            header_name=args.webhook_header_name,
        )
        if not ok:
            print(f"webhook delivery failed ({len(batch)} events), will retry: {detail}", file=sys.stderr)
            # Keep the batch (newest 200 events) and retry after another settle.
            pending_webhooks[:0] = batch
            del pending_webhooks[:-200]
            pending_first = pending_last = now_mono

    while True:
        current_states: dict[str, dict[str, Any]] = {}
        monotonic_now = time.monotonic()
        if monotonic_now >= next_activity_scan:
            provisional_states = {}
            if args.all_external:
                provisional_states.update(discover_or_keep())
            for volume in volumes:
                if has_discovered_volume(provisional_states, volume):
                    continue
                state = volume_state(volume)
                if state is not None and (state["present"] or volume not in ignored_image_names):
                    provisional_states[state["tracked_key"]] = state
            last_activity = activity_snapshot(provisional_states)
            next_activity_scan = monotonic_now + max(args.activity_scan_interval, 5.0)

        discovered_states: dict[str, dict[str, Any]] = {}
        if args.all_external:
            discovered_states.update(discover_or_keep())
        for volume in volumes:
            if has_discovered_volume(discovered_states, volume):
                ignored_image_names.discard(volume)
                continue
            current = volume_state(volume)
            if current is None:
                ignored_image_names.add(volume)
                continue
            if volume in ignored_image_names and not current["present"]:
                continue
            ignored_image_names.discard(volume)
            discovered_states[current["tracked_key"]] = current

        ignored_image_keys = {f"volume-name:{volume}" for volume in ignored_image_names}
        # A named volume that discovery already reports by UUID would otherwise
        # flip between present and missing and send its own copy of each event.
        covered_named_keys = {
            f"volume-name:{volume}" for volume in volumes if has_discovered_volume(discovered_states, volume)
        }
        for tracked_key in sorted(set(last_states) | set(discovered_states)):
            if tracked_key in covered_named_keys:
                last_states.pop(tracked_key, None)
                continue
            current = discovered_states.get(tracked_key)
            previous = last_states.get(tracked_key)
            ignored_image = tracked_key in ignored_image_keys
            # Let a previously present physical volume disconnect once. Keep
            # its missing baseline for a remount, but don't publish the image.
            if ignored_image and not (previous or {}).get("present"):
                continue
            if current is None:
                label = (previous or {}).get("label") or (previous or {}).get("volume") or tracked_key
                current = base_missing_state(
                    str(label),
                    tracked_key,
                    str((previous or {}).get("watch_kind") or "unknown"),
                    (previous or {}).get("mount_point"),
                )
            # One scan can come back without disks that are still mounted, so a
            # disconnect has to persist across polls before it is reported.
            if (previous or {}).get("present") and not current.get("present"):
                missing_polls[tracked_key] = missing_polls.get(tracked_key, 0) + 1
                if missing_polls[tracked_key] < args.missing_polls:
                    if not ignored_image:
                        current_states[tracked_key] = previous
                    continue
            missing_polls.pop(tracked_key, None)
            event_type = classify_event(previous, current)
            if event_type:
                recorded_event = record_event(state_dir, event_type, tracked_key, previous, current, volumes, last_activity, args.rotate_bytes)
                if event_type == "disconnect" and "external-scan:error" in discovered_states and not tracked_key.startswith("volume-name:"):
                    # The disk may be fine: diskutil could not list it. Say so,
                    # so the consumer checks the mount before calling a dropout.
                    recorded_event["disconnect_context"] = "external_scan_failed"
                maybe_notify_webhook(event_type, tracked_key, recorded_event)
            if not ignored_image:
                current_states[tracked_key] = current
            last_states[tracked_key] = current

        write_latest(state_dir / "latest.json", current_states)

        monotonic_now = time.monotonic()
        if monotonic_now >= next_log_scan:
            is_initial_scan = next_log_scan == 0.0
            lines = scan_disk_activity(current_states, volumes)
            new_lines = [line for line in lines if line not in seen_log_lines]
            if len(seen_log_lines) > 5000:
                seen_log_lines.clear()
            seen_log_lines.update(lines)
            if new_lines and not is_initial_scan:
                record_disk_activity(state_dir, new_lines, current_states, last_activity, args.rotate_bytes)
                drop_lines = [
                    line for line in new_lines
                    if "danglingvolumelist" in line.lower() or "removed disk" in line.lower()
                ]
                if drop_lines:
                    transient_event = {
                        "timestamp": iso_timestamp(),
                        "timestamp_display": display_timestamp(),
                        "event_type": "transient_drop",
                        "volume": "external storage",
                        "tracked_key": "diskarbitrationd:transient_drop",
                        "watch_kind": "diskarbitrationd_activity",
                        "disconnect_context": "physical_disconnect_or_bus_drop_possible",
                        "time_machine": tmutil_status(),
                        "diskarbitrationd_log": "\n".join(drop_lines[-25:]),
                        "activity": last_activity or {},
                    }
                    maybe_notify_webhook("transient_drop", "diskarbitrationd:transient_drop", transient_event)

            kernel_lines = scan_kernel_io_errors()
            new_kernel_lines = [line for line in kernel_lines if line not in seen_kernel_lines]
            if len(seen_kernel_lines) > 5000:
                seen_kernel_lines.clear()
            seen_kernel_lines.update(kernel_lines)
            if new_kernel_lines and not is_initial_scan:
                kernel_event = {
                    "timestamp": iso_timestamp(),
                    "timestamp_display": display_timestamp(),
                    "event_type": "kernel_io_error",
                    "volume": "external storage",
                    "tracked_key": "kernel:io_error",
                    "watch_kind": "kernel_log",
                    "time_machine": tmutil_status(),
                    "diskarbitrationd_log": "\n".join(new_kernel_lines[-25:]),
                    "activity": last_activity or {},
                }
                append_jsonl(state_dir / "events.jsonl", kernel_event, args.rotate_bytes)
                maybe_notify_webhook("kernel_io_error", "kernel:io_error", kernel_event)

            next_log_scan = monotonic_now + max(args.log_scan_interval, 3.0)

        flush_webhooks(force=args.once or stop)
        if args.once or stop:
            return 0
        # Reached only after a whole poll, so a hung or blind watcher goes quiet.
        if time.monotonic() >= next_heartbeat and "external-scan:error" not in discovered_states:
            send_heartbeat(state_dir / "heartbeat.url")
            next_heartbeat = time.monotonic() + 60.0
        time.sleep(max(args.poll_interval, 0.5))


def cli() -> None:
    try:
        raise SystemExit(main())
    except Exception as exc:  # noqa: BLE001 - launchd should restart after a logged failure.
        print(f"storage_dropout_watch failed: {exc}", file=sys.stderr)
        print("argv:", " ".join(shlex.quote(arg) for arg in sys.argv), file=sys.stderr)
        raise


if __name__ == "__main__":
    cli()
