#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/hosts/nexus/storage-dropout-watch/storage_dropout_watch.py"
PLIST="$ROOT/hosts/nexus/com.leon.storage-dropout-watch.plist.template"

export PYTHONPYCACHEPREFIX="${TMPDIR:-/tmp}/pycache"
python3 -m py_compile "$SCRIPT"
python3 "$SCRIPT" --help >/dev/null

# The LaunchAgent runs the installed copy: no checkout path, no Homebrew Python.
grep -Fq '<string>__HOME__/.local/share/uv/tools/storage-dropout-watch/bin/python</string>' "$PLIST"
grep -Fq '<string>--all-external</string>' "$PLIST"
if grep -Eq 'python@|tools/ops|\.py</string>|Helix|Onyx' "$PLIST"; then
  echo "plist template points outside the installed copy" >&2
  exit 1
fi

python3 - "$SCRIPT" <<'PY'
import hashlib
import hmac
import importlib.util
import json
import sys
import tempfile
import urllib.request
from pathlib import Path
from unittest.mock import patch

script_path = sys.argv[1]
spec = importlib.util.spec_from_file_location("storage_dropout_watch", script_path)
assert spec is not None and spec.loader is not None
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

base = {
    "present": True,
    "mounted": True,
    "device_identifier": "disk5s1",
    "parent_whole_disk": "disk4",
    "apfs_container": "disk5",
    "physical_stores": ["disk4s2"],
    "volume_uuid": "UUID-1",
    "io_responsive": True,
    "writable": True,
    "smart_status": "Verified",
}

# Heartbeat: silent without a URL file; a failure neither raises nor prints the token.
with tempfile.TemporaryDirectory() as tmp, patch.object(urllib.request, "urlopen") as opened, patch.object(sys, "stderr") as err:
    url_file = Path(tmp) / "heartbeat.url"
    mod.send_heartbeat(url_file)
    assert not opened.called and not err.write.called
    url_file.write_text("https://kuma.example.invalid/api/push/SECRET\n")
    mod.send_heartbeat(url_file)
    assert opened.call_args.args == ("https://kuma.example.invalid/api/push/SECRET",)
    opened.side_effect = ValueError("SECRET")
    mod.send_heartbeat(url_file)
    assert "SECRET" not in "".join(c.args[0] for c in err.write.call_args_list)

assert mod.classify_event(None, base) == "watcher_start"
assert mod.classify_event(base, {**base, "present": False, "mounted": False}) == "disconnect"
assert mod.classify_event({**base, "present": False, "mounted": False}, base) == "remount"
assert mod.classify_event(base, {**base, "device_identifier": "disk9s1"}) == "disk_remap"
assert mod.classify_event(base, {**base, "io_responsive": False}) == "io_hang"
assert mod.classify_event({**base, "io_responsive": False}, base) == "io_recovered"
assert mod.classify_event(base, {**base, "writable": False}) == "read_only_remount"
assert mod.classify_event(base, {**base, "smart_status": "Failing"}) == "smart_degraded"
assert mod.classify_event(base, {**base, "smart_status": "Not Supported"}) is None

image_partition = {"DeviceIdentifier": "disk10s2", "VolumeName": "Image", "MountPoint": "/Volumes/Image"}
physical_volume = {"DeviceIdentifier": "disk5s1", "VolumeUUID": "USB-UUID", "VolumeName": "Reserve", "MountPoint": "/Volumes/Reserve"}
image_apfs = {"DeviceIdentifier": "disk11s1", "VolumeName": "Image APFS", "MountPoint": "/Volumes/Image APFS"}
listing = {"AllDisksAndPartitions": [
    {"DeviceIdentifier": "disk11", "Content": "Apple_APFS_Container", "APFSPhysicalStores": [{"DeviceIdentifier": "disk10s2"}], "APFSVolumes": [image_apfs]},
    {"DeviceIdentifier": "disk10", "Partitions": [image_partition]},
    {"DeviceIdentifier": "disk4", "Partitions": [{"DeviceIdentifier": "disk4s2"}]},
    {"DeviceIdentifier": "disk5", "Content": "Apple_APFS_Container", "APFSPhysicalStores": [{"DeviceIdentifier": "disk4s2"}], "APFSVolumes": [physical_volume]},
]}
disk_info = {
    "disk10": {"BusProtocol": "Disk Image"},
    "disk10s2": {"ParentWholeDisk": "disk10"},
    "disk11s1": {},
    "disk4": {"BusProtocol": "USB", "MediaName": "USB disk"},
    "disk5s1": {"BusProtocol": "USB"},
    "/Volumes/Image": {**image_partition, "BusProtocol": "Disk Image"},
    "/Volumes/Image APFS": {**image_apfs, "APFSPhysicalStores": [{"APFSPhysicalStore": "disk10s2"}]},
}

def fake_diskutil(args, timeout):
    if args[1:] == ["list", "-plist", "external"]:
        return 0, listing, ""
    assert args[1:3] == ["info", "-plist"], args
    info = disk_info.get(args[3])
    return (0, info, "") if info is not None else (1, None, "Not found")

with patch.object(mod, "run_plist", fake_diskutil), patch.object(mod, "check_mount_responsive", return_value=True):
    states = mod.discover_external_states()
    assert {state["device_identifier"] for state in states.values()} == {"disk4", "disk5s1"}, states
    physical = states["external-volume:USB-UUID"]
    missing = mod.base_missing_state("Reserve", physical["tracked_key"], physical["watch_kind"])
    assert mod.classify_event(physical, missing) == "disconnect"

# A transient disk image whose info lookup races its eject must not be
# tracked as a physical disk, and its volumes must not be tracked either:
# neither when the lookup fails outright, nor when it returns null fields.
transient = {
    "DeviceIdentifier": "disk20", "Content": "GUID_partition_scheme", "Size": 378009088,
    "Partitions": [{"DeviceIdentifier": "disk20s1", "VolumeName": "Transient", "MountPoint": "/Volumes/Transient"}],
}
listing["AllDisksAndPartitions"] = [transient, *listing["AllDisksAndPartitions"]]
try:
    with patch.object(mod, "run_plist", fake_diskutil), patch.object(mod, "check_mount_responsive", return_value=True):
        states = mod.discover_external_states()
        assert {state["device_identifier"] for state in states.values()} == {"disk4", "disk5s1"}, states
    with patch.dict(disk_info, {"disk20": {}}), patch.object(mod, "run_plist", fake_diskutil), patch.object(mod, "check_mount_responsive", return_value=True):
        states = mod.discover_external_states()
        assert {state["device_identifier"] for state in states.values()} == {"disk4", "disk5s1"}, states
finally:
    listing["AllDisksAndPartitions"] = [
        entry for entry in listing["AllDisksAndPartitions"] if entry["DeviceIdentifier"] != "disk20"
    ]

with tempfile.TemporaryDirectory() as directory:
    stop_handlers = {}

    def detach_images(_interval):
        disk_info.pop("/Volumes/Image", None)
        disk_info.pop("/Volumes/Image APFS", None)
        stop_handlers[mod.signal.SIGTERM](mod.signal.SIGTERM, None)

    with (
        patch.object(mod, "run_plist", fake_diskutil),
        patch.object(mod, "check_mount_responsive", return_value=True),
        patch.object(mod, "activity_snapshot", return_value={}),
        patch.object(mod, "scan_disk_activity", return_value=[]),
        patch.object(mod, "scan_kernel_io_errors", return_value=[]),
        patch.object(mod.signal, "signal", side_effect=stop_handlers.__setitem__),
        patch.object(mod.time, "sleep", side_effect=detach_images) as sleep,
        patch.object(mod, "record_event") as record,
        patch.object(sys, "argv", [script_path, "--volumes", "Image,Image APFS", "--state-dir", directory]),
    ):
        assert mod.main() == 0
        sleep.assert_called_once()
        assert not record.called, record.call_args_list
        assert not json.loads((Path(directory) / "latest.json").read_text())["states"]

with tempfile.TemporaryDirectory() as directory:
    stop_handlers = {}
    reserve_path = "/Volumes/Reserve"
    reserve_usb = {**physical_volume, "BusProtocol": "USB"}
    reserve_image = {**image_partition, "MountPoint": reserve_path, "BusProtocol": "Disk Image"}
    snapshots = []
    latest_path = Path(directory) / "latest.json"

    def advance_reserve(_interval):
        snapshots.append(json.loads(latest_path.read_text())["states"])
        if len(snapshots) == 1:
            disk_info[reserve_path] = reserve_image
        elif len(snapshots) == 3:
            del disk_info[reserve_path]
        elif len(snapshots) == 4:
            disk_info[reserve_path] = reserve_usb
            stop_handlers[mod.signal.SIGTERM](mod.signal.SIGTERM, None)

    with (
        patch.dict(disk_info, {reserve_path: reserve_usb}),
        patch.object(mod, "run_plist", fake_diskutil),
        patch.object(mod, "check_mount_responsive", return_value=True),
        patch.object(mod, "activity_snapshot", return_value={}),
        patch.object(mod, "scan_disk_activity", return_value=[]),
        patch.object(mod, "scan_kernel_io_errors", return_value=[]),
        patch.object(mod.signal, "signal", side_effect=stop_handlers.__setitem__),
        patch.object(mod.time, "sleep", side_effect=advance_reserve),
        patch.object(mod, "record_event") as record,
        patch.object(sys, "argv", [script_path, "--volumes", "Reserve", "--state-dir", directory]),
    ):
        assert mod.main() == 0
        events = [call.args[1] for call in record.call_args_list]
        assert events == ["watcher_start", "disconnect", "remount"], events
        _, _, key, previous, current, *_ = record.call_args_list[1].args
        assert key == "volume-name:Reserve" and previous["volume_uuid"] == "USB-UUID"
        assert not current["present"], current
        assert snapshots[0][key]["bus_protocol"] == "USB"
        assert snapshots[1:] == [{}, {}, {}], snapshots
        assert json.loads(latest_path.read_text())["states"][key]["bus_protocol"] == "USB"

def run_bus(schedule, send_effect=None, stop_at=None, settle="600"):
    """Run main() under --all-external with disk4/disk5 dropped or restored per tick.

    schedule maps tick number -> "drop" or "restore". Returns the send_webhook mock.
    """
    full = list(listing["AllDisksAndPartitions"])
    stop_handlers = {}
    ticks = []
    stop_at = stop_at or max(schedule) + 3

    def tick(_interval):
        ticks.append(None)
        action = schedule.get(len(ticks))
        if action == "drop":
            listing["AllDisksAndPartitions"] = [e for e in full if e["DeviceIdentifier"] not in ("disk4", "disk5")]
        elif action == "restore":
            listing["AllDisksAndPartitions"] = full
        if len(ticks) == stop_at:
            stop_handlers[mod.signal.SIGTERM](mod.signal.SIGTERM, None)

    with tempfile.TemporaryDirectory() as directory, (
        patch.dict(disk_info, {"/Volumes/Reserve": {**physical_volume, "BusProtocol": "USB"}})
    ), (
        patch.object(mod, "run_plist", fake_diskutil)
    ), patch.object(mod, "check_mount_responsive", return_value=True), (
        patch.object(mod, "activity_snapshot", return_value={})
    ), patch.object(mod, "scan_disk_activity", return_value=[]), (
        patch.object(mod, "scan_kernel_io_errors", return_value=[])
    ), patch.object(mod, "tmutil_status", return_value={}), (
        patch.object(mod, "nearby_disk_logs", return_value="")
    ), patch.object(mod.signal, "signal", side_effect=stop_handlers.__setitem__), (
        patch.object(mod.time, "sleep", side_effect=tick)
    ), patch.object(mod, "send_webhook", side_effect=send_effect or (lambda *a, **k: (True, "HTTP 202"))) as send, (
        patch.object(sys, "argv", [
            script_path, "--volumes", "Reserve", "--all-external", "--state-dir", directory,
            "--webhook-url", "https://example.invalid/hook", "--webhook-settle", settle,
        ])
    ):
        try:
            assert mod.main() == 0
        finally:
            listing["AllDisksAndPartitions"] = full
    return send

# One bus drop and recovery, watched with --all-external plus a named volume,
# must reach the webhook as one batched delivery and no named-volume copies.
# Gone for two polls (a real drop under --missing-polls 2), then back for long
# enough that a stale named-volume key would report itself.
send = run_bus({1: "drop", 3: "restore"})
assert send.call_count == 1, send.call_args_list
sent = send.call_args.args[1]
assert sent["type"] == "storage.disconnect", sent
batch = sent["batch"]
assert batch["count"] == 4 and batch["all_recovered"], batch
assert batch["event_counts"] == {"disconnect": 2, "remount": 2}, batch
assert all(item["watch_kind"] != "named_volume" for item in batch["events"]), batch
# A disk and its volume stay separate events, each with its own event_id.
assert {item["watch_kind"] for item in batch["events"]} == {"external_disk", "external_volume"}, batch
assert len({item["event_id"] for item in batch["events"]}) == 4, batch
assert sent["event_id"] in {item["event_id"] for item in batch["events"]}, sent
assert sent["event_ids"] == [item["event_id"] for item in batch["events"]], sent

# Drop, recover, drop again inside one batch: no cooldown may hide the second
# drop, and the batch must not claim the disks recovered.
send = run_bus({1: "drop", 3: "restore", 5: "drop"})
batch = send.call_args.args[1]["batch"]
assert batch["event_counts"] == {"disconnect": 4, "remount": 2}, batch
assert not batch["all_recovered"], batch

# Unbatched (settle 0), the same key and type twice is two distinct events:
# nothing is suppressed by key or type.
send = run_bus({1: "drop", 3: "restore", 5: "drop"}, settle="0")
payloads = [call.args[1] for call in send.call_args_list]
assert [p["event_type"] for p in payloads].count("disconnect") == 4, payloads
assert len({p["event_id"] for p in payloads}) == len(payloads) == 6, payloads

# A failed delivery keeps the event and retries it with the next flush.
results = iter([(False, "HTTP 503")])
send = run_bus({1: "drop", 3: "restore"}, send_effect=lambda *a, **k: next(results, (True, "HTTP 202")), settle="0")
payloads = [call.args[1] for call in send.call_args_list]
assert "batch" not in payloads[0] and payloads[1]["batch"]["count"] == 2, payloads
assert sum(p.get("batch", {}).get("count", 1) for p in payloads[1:]) == 4, payloads
# The retry carries the failed event's id, so a receiver can spot the redelivery.
assert payloads[0]["event_ids"] == [payloads[0]["event_id"]], payloads
assert payloads[0]["event_id"] in payloads[1]["event_ids"], payloads

# A scan that misses the disks once, or fails outright, is not a disconnect.
for glitch in ("empty", "error"):
    with tempfile.TemporaryDirectory() as directory:
        stop_handlers = {}
        ticks = []
        real_listing = listing["AllDisksAndPartitions"]

        def flaky_diskutil(args, timeout):
            # Glitch for two polls so the two-poll rule alone cannot hide it.
            if args[1:] == ["list", "-plist", "external"] and len(ticks) in (1, 2) and (glitch == "error" or len(ticks) == 1):
                if glitch == "error":
                    return 124, None, "Timed out after 20.0s"
                return 0, {"AllDisksAndPartitions": []}, ""
            return fake_diskutil(args, timeout)

        def tick(_interval):
            ticks.append(None)
            if len(ticks) == 4:
                stop_handlers[mod.signal.SIGTERM](mod.signal.SIGTERM, None)

        with (
            patch.object(mod, "run_plist", flaky_diskutil),
            patch.object(mod, "check_mount_responsive", return_value=True),
            patch.object(mod, "activity_snapshot", return_value={}),
            patch.object(mod, "scan_disk_activity", return_value=[]),
            patch.object(mod, "scan_kernel_io_errors", return_value=[]),
            patch.object(mod.signal, "signal", side_effect=stop_handlers.__setitem__),
            patch.object(mod.time, "sleep", side_effect=tick),
            patch.object(mod, "record_event") as record,
            patch.object(sys, "argv", [script_path, "--volumes", "", "--all-external", "--state-dir", directory]),
        ):
            assert mod.main() == 0
            events = [call.args[1] for call in record.call_args_list]
            assert set(events) == {"watcher_start"}, (glitch, events)
            assert listing["AllDisksAndPartitions"] is real_listing

# A scan that keeps failing (a hung disk) must not hide the disks forever:
# after --scan-failure-grace failures they are reported missing.
with tempfile.TemporaryDirectory() as directory:
    stop_handlers = {}
    ticks = []

    def failing_diskutil(args, timeout):
        if args[1:] == ["list", "-plist", "external"] and len(ticks) >= 1:
            return 124, None, "Timed out after 20.0s"
        return fake_diskutil(args, timeout)

    def tick(_interval):
        ticks.append(None)
        if len(ticks) == 8:
            stop_handlers[mod.signal.SIGTERM](mod.signal.SIGTERM, None)

    with (
        patch.object(mod, "run_plist", failing_diskutil),
        patch.object(mod, "check_mount_responsive", return_value=True),
        patch.object(mod, "activity_snapshot", return_value={}),
        patch.object(mod, "scan_disk_activity", return_value=[]),
        patch.object(mod, "scan_kernel_io_errors", return_value=[]),
        patch.object(mod.signal, "signal", side_effect=stop_handlers.__setitem__),
        patch.object(mod.time, "sleep", side_effect=tick),
        patch.object(mod, "tmutil_status", return_value={}),
        patch.object(mod, "nearby_disk_logs", return_value=""),
        patch.object(mod, "send_webhook", return_value=(True, "HTTP 202")) as send,
        patch.object(sys, "argv", [
            script_path, "--volumes", "", "--all-external", "--state-dir", directory,
            "--webhook-url", "https://example.invalid/hook", "--webhook-settle", "600",
        ]),
    ):
        assert mod.main() == 0
        sent = send.call_args.args[1]
        assert sent["batch"]["event_counts"] == {"disconnect": 2}, sent
        # Marked as a scan failure, not a confirmed dropout.
        assert sent["disconnect_context"] == "external_scan_failed", sent

single = mod.build_batch_webhook_payload([{"event_type": "remount", "volume": "EVO", "tracked_key": "k"}])
assert single["type"] == "storage.remount" and "batch" not in single, single

ev = {
    "timestamp": "2026-11-26T14:00:00-08:00",
    "timestamp_display": "2026-11-26 14:00:00 PST",
    "event_type": "disconnect",
    "volume": "Reserve",
    "tracked_key": "external-volume:UUID-1",
    "watch_kind": "external_volume",
    "disconnect_context": "physical_disconnect_or_bus_drop_possible",
    "previous": base,
    "current": {"present": False, "mounted": False, "mount_point": "/Volumes/Reserve"},
    "time_machine": {"Running": "0"},
    "activity": {},
    "diskarbitrationd_log": "removed disk\n",
}

ev["event_id"] = "3f2b6c1e-0000-4000-8000-000000000001"
payload = mod.build_webhook_payload(ev)
assert payload["type"] == "storage.disconnect"
assert payload["volume"] == "Reserve"

captured = {}

class _FakeResp:
    status = 202
    def __enter__(self):
        return self
    def __exit__(self, *args):
        return False

def _fake_urlopen(req, timeout=8.0):
    captured["url"] = req.full_url
    captured["headers"] = {k.lower(): v for k, v in req.header_items()}
    captured["data"] = req.data.decode("utf-8")
    return _FakeResp()

orig_urlopen = urllib.request.urlopen
urllib.request.urlopen = _fake_urlopen
try:
    ok, detail = mod.send_webhook(
        "https://example.invalid/v1/webhooks/test-route",
        payload,
        secret="unit-test-secret",
        auth_mode="openbot",
    )
finally:
    urllib.request.urlopen = orig_urlopen

assert ok and detail == "HTTP 202", (ok, detail)
ts = captured["headers"]["x-openbot-timestamp"]
did = captured["headers"]["x-openbot-delivery-id"]
sig = captured["headers"]["x-openbot-signature"]
expected = "sha256=" + hmac.new(
    b"unit-test-secret",
    f"{ts}.{did}.{captured['data']}".encode("utf-8"),
    hashlib.sha256,
).hexdigest()
assert sig == expected, (sig, expected)
sent = json.loads(captured["data"])
assert sent["type"] == "storage.disconnect"
# OpenBot routes read `data`; the top-level copy keeps the current routine working.
assert sent["data"] == payload, sent
assert {k: sent[k] for k in payload} == payload, sent
assert sent["data"]["event_id"] == ev["event_id"] and sent["data"]["volume"] == "Reserve", sent
assert sent["data"]["tracked_key"] == "external-volume:UUID-1", sent

def deliver(payload, **kwargs):
    captured.clear()
    urllib.request.urlopen = _fake_urlopen
    try:
        ok, detail = mod.send_webhook("https://example.invalid/hook", payload, secret="unit-test-secret", **kwargs)
    finally:
        urllib.request.urlopen = orig_urlopen
    assert ok, detail
    return json.loads(captured["data"])

# Other auth modes keep the flat body, and their HMAC covers the sent bytes.
flat = deliver(payload, auth_mode="hmac-sha256", header_name="X-Sig")
assert flat == payload and "data" not in flat, flat
assert captured["headers"]["x-sig"] == "sha256=" + hmac.new(
    b"unit-test-secret", captured["data"].encode("utf-8"), hashlib.sha256
).hexdigest()

# An event with no reliable identity is still delivered, not dropped.
unknown = mod.build_webhook_payload({"event_type": "disconnect"})
sent = deliver(unknown, auth_mode="openbot")
assert sent["type"] == "storage.disconnect" and sent["data"]["event_type"] == "disconnect", sent
assert sent["data"]["volume"] is None and sent["data"]["event_id"] is None, sent
PY

# Log rotation: crossing the cap closes the file into a gzip archive, and the
# archives plus the live file hold every line exactly once, in order.
python3 - "$SCRIPT" <<'PY'
import contextlib
import gzip
import importlib.util
import io
import json
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("storage_dropout_watch", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

def event(n):
    # Fixed-width number, so every line has the same length.
    return {"n": 100 + n, "timestamp_display": "t", "volume": "Reserve", "event_type": "remount", "pad": "x" * 60,
            "activity": {"k": {"volume": "Reserve", "process_counts": {"aaa": 1, "zzz": 9}}}}

def numbers(state):
    found = []
    for path in sorted((state / "archive").glob("*.gz")):
        with gzip.open(path, "rt", encoding="utf-8") as handle:
            found += [json.loads(line)["n"] for line in handle]
    live = state / "events.jsonl"
    found += [json.loads(line)["n"] for line in live.read_text().splitlines()]
    return [n - 100 for n in found]

with tempfile.TemporaryDirectory() as tmp:
    state = Path(tmp)
    log = state / "events.jsonl"
    size = len(json.dumps(event(0), sort_keys=True)) + 1
    cap = size * 3
    for n in range(3):
        mod.append_jsonl(log, event(n), cap)
    assert not (state / "archive").exists()  # exactly at the cap: no rotation
    mod.append_jsonl(log, event(3), cap)
    assert len(list((state / "archive").glob("*.gz"))) == 1
    assert len(log.read_text().splitlines()) == 1
    for n in range(4, 20):
        mod.append_jsonl(log, event(n), cap)
    assert len(list((state / "archive").glob("*.gz"))) == 6
    assert numbers(state) == list(range(20)), numbers(state)
    assert not list((state / "archive").glob("*.jsonl")) and not list((state / "archive").glob("*.tmp"))

    # Compression fails (full disk): the line is still written, the closed file
    # is kept, and the next rotation compresses it.
    with patch.object(mod.shutil, "copyfileobj", side_effect=OSError(28, "No space left")), \
         contextlib.redirect_stderr(io.StringIO()) as err:
        for n in range(20, 22):
            mod.append_jsonl(log, event(n), cap)
    assert "log rotation failed" in err.getvalue()
    assert len(list((state / "archive").glob("*.jsonl"))) == 1
    assert not list((state / "archive").glob("*.tmp"))
    for n in range(22, 26):
        mod.append_jsonl(log, event(n), cap)
    assert not list((state / "archive").glob("*.jsonl"))
    assert numbers(state) == list(range(26)), numbers(state)

    before = log.stat().st_size
    mod.append_jsonl(log, event(26), 0)
    assert log.stat().st_size > before  # 0 never rotates

    archived = sorted((state / "archive").glob("*.gz"))[0]
    with contextlib.redirect_stdout(io.StringIO()) as out:
        mod.render_markdown([archived, log])
    text = out.getvalue()
    assert "## t - Reserve - remount" in text and "zzz=9, aaa=1" in text, text

# A real run writes events.jsonl, rotates at the flag's cap and stores no events.md.
with tempfile.TemporaryDirectory() as tmp:
    state = Path(tmp)
    present = {"tracked_key": "volume-name:Reserve", "volume": "Reserve", "label": "Reserve", "present": True, "mounted": True}
    for _ in range(2):
        with patch.object(sys, "argv", ["w", "--once", "--volumes", "Reserve", "--state-dir", tmp, "--rotate-bytes", "1"]), \
             patch.object(mod, "volume_state", return_value=dict(present)), \
             patch.object(mod, "volume_activity", return_value={}), \
             patch.object(mod, "scan_disk_activity", return_value=[]), \
             patch.object(mod, "scan_kernel_io_errors", return_value=[]), \
             patch.object(mod, "tmutil_status", return_value={}):
            assert mod.main() == 0
    assert len(list((state / "archive").glob("*.gz"))) == 1
    assert len((state / "events.jsonl").read_text().splitlines()) == 1
    assert not (state / "events.md").exists()
PY
