#!/usr/bin/env python3
"""User-invoked Nexus maintenance adapter.

This adapter only inventories Homebrew/macOS updates, plans exact Homebrew
upgrades, and applies a reviewed Homebrew-only plan as Leon. macOS updates are
always report-only; this program has no OS-update or reboot mutation path.
"""
from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import pwd
import re
import shutil
import subprocess
import sys
import uuid

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
from lib.maintenance_protocol import (
    committed_policy_revision, plan_digest, read_authorization, require_fresh_authorization, run_uuid,
)
POLICY = ROOT / "config/host-maintenance.json"
HOST = "nexus"
SECRET_RE = re.compile(r"(?i)(token|secret|password|api[_-]?key)\s*[:=]\s*\S+")
MIN_FREE_BYTES = 5 * 1024**3
IDLE_THRESHOLD_SECONDS = 15 * 60
MAINTENANCE_DENIED_MARKER = Path("/var/run/homelab/maintenance-denied")
UPDATE_INDEX = Path("/Library/Updates/index.plist")
HELIX_SMB_MOUNT = Path(os.environ.get("NEXUS_HELIX_SMB_MOUNT", "/Volumes/Vault"))


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")


def sanitize(value: str) -> str:
    return SECRET_RE.sub(lambda m: m.group(1) + "=[REDACTED]", value)[:2048]


def policy_snapshot(root: Path = ROOT) -> tuple[dict, str]:
    revision = committed_policy_revision(root)
    return json.loads((root / "config/host-maintenance.json").read_text()), revision


def assert_clean_worktree(root: Path = ROOT) -> None:
    dirty = subprocess.run(
        ["git", "status", "--porcelain"], cwd=root, text=True,
        capture_output=True, check=True,
    ).stdout.strip()
    if dirty:
        raise RuntimeError("Nexus maintenance checkout has uncommitted or untracked changes")


def policy_errors(policy: dict) -> list[str]:
    host = policy.get("hosts", {}).get(HOST, {})
    artifacts = {row.get("id"): row for row in host.get("artifacts", [])}
    errors = []
    if host.get("platform") != "macos" or host.get("allow_wake") is not False or host.get("allow_reboot") is not False:
        errors.append("Nexus must remain macOS, no-wake, and no-auto-reboot")
    brew = artifacts.get("homebrew", {})
    if (brew.get("class"), brew.get("owner"), brew.get("adapter"), brew.get("execution_context"), brew.get("apply")) != (
        "package-managed-app", "host-maintenance", "homebrew-user", "leon", "approved-plan"
    ):
        errors.append("Homebrew policy must retain Leon-user approved-plan ownership")
    sources = brew.get("approved_sources")
    if (not isinstance(sources, list) or
            not all(isinstance(source, str) for source in sources) or
            set(sources) != {"homebrew/core", "homebrew/cask"}):
        errors.append("Homebrew policy must allow only the reviewed core and cask taps")
    os_updates = artifacts.get("macos-updates", {})
    if os_updates.get("apply") != "plan-only" or os_updates.get("source") != "Apple:softwareupdate":
        errors.append("macOS OS updates must remain plan-only")
    major = artifacts.get("major-macos-upgrade", {})
    if (major.get("class"), major.get("apply")) != ("manual/unsupported", "never"):
        errors.append("major macOS upgrades must remain manual/unsupported")
    declared = host.get("verification", [])
    if not {"tailscale-reachable", "helix-smb"}.issubset(set(declared)):
        errors.append("Nexus policy must retain Tailscale and Helix SMB verification")
    return errors


def result(host: str, run_id: str, revision: str, phase: str, state: str,
           digest: str | None, changes: list[dict], findings: list[dict],
           verification: list[dict] | None = None, reboot_required: bool = False,
           finished: bool = True, started_at: str | None = None,
           resume_generation: int = 0) -> dict:
    return {
        "schema_version": 1, "host": host, "run_id": run_id,
        "policy_revision": revision, "plan_digest": digest,
        "started_at": started_at or now(), "finished_at": now() if finished else None, "phase": phase,
        "result": state, "resume_generation": resume_generation, "changes": changes,
        "reboot_required": reboot_required, "reboot_performed": False,
        "findings": findings, "verification": verification or [],
    }


class NexusAdapter:
    """Adapter with injectable command/platform evidence for offline tests."""

    def __init__(self, root: Path = ROOT, runner=subprocess.run,
                 system: str | None = None, username: str | None = None,
                 brew: str | None = None, softwareupdate: str = "/usr/sbin/softwareupdate",
                 state_dir: Path | None = None, denied_marker: Path = MAINTENANCE_DENIED_MARKER,
                 helix_mount: Path = HELIX_SMB_MOUNT, disk_probe=shutil.disk_usage,
                 idle_probe: list[str] | None = None, tailscale: str | None = None,
                 mount_command: str = "/sbin/mount", share_probe=os.scandir,
                 window_probe=None, process_probe=None, update_index: Path = UPDATE_INDEX):
        self.root = root
        self.runner = runner
        self.system = system if system is not None else platform.system()
        self.username = username if username is not None else pwd.getpwuid(os.getuid()).pw_name
        self.brew = brew or shutil.which("brew") or "/opt/homebrew/bin/brew"
        self.softwareupdate = softwareupdate
        self.state_dir = state_dir or (Path.home() / "Library/Application Support/Homelab/HostMaintenance/Nexus")
        self.denied_marker = denied_marker
        self.helix_mount = helix_mount
        self.disk_probe = disk_probe
        self.idle_probe = idle_probe or ["/usr/sbin/ioreg", "-c", "IOHIDSystem", "-d", "4"]
        self.tailscale = tailscale or shutil.which("tailscale") or "/usr/local/bin/tailscale"
        self.mount_command = mount_command
        self.share_probe = share_probe
        self.window_probe = window_probe or self.system_visible_windows
        self.process_probe = process_probe or self.system_process_table
        self.update_index = update_index
        self.magic_dns_suffix = None

    def assert_execution_context(self) -> tuple[dict, str]:
        if self.system != "Darwin":
            raise RuntimeError("Nexus adapter may run only on macOS")
        if self.username != "leon":
            raise RuntimeError("Nexus Homebrew maintenance must run as Leon")
        assert_clean_worktree(self.root)
        policy, revision = policy_snapshot(self.root)
        errors = policy_errors(policy)
        if errors:
            raise RuntimeError("; ".join(errors))
        identity = policy.get("hosts", {}).get(HOST, {}).get("identity", {})
        try:
            local = json.loads(self.command([self.tailscale, "status", "--json"]).stdout or "{}")
            self_identity = local.get("Self", {})
            tailscale_hostname = self_identity.get("HostName")
            tailscale_id = self_identity.get("ID")
        except (json.JSONDecodeError, AttributeError, TypeError) as exc:
            raise RuntimeError("could not verify Nexus Tailscale identity") from exc
        if (tailscale_hostname != identity.get("tailscale_hostname") or
                not isinstance(tailscale_id, str) or
                hashlib.sha256(tailscale_id.encode()).hexdigest() != identity.get("tailscale_self_id_sha256")):
            raise RuntimeError("this Tailscale node is not the configured Nexus host")
        suffix = local.get("MagicDNSSuffix")
        self.magic_dns_suffix = suffix if isinstance(suffix, str) and suffix else None
        return policy, revision

    def command(self, argv: list[str]) -> subprocess.CompletedProcess:
        try:
            completed = self.runner(argv, text=True, capture_output=True, check=False)
        except OSError as exc:
            raise RuntimeError(f"could not execute {Path(argv[0]).name}") from exc
        if completed.returncode != 0:
            # Do not surface package-manager transcripts: they can contain private paths.
            raise RuntimeError(f"{Path(argv[0]).name} exited with status {completed.returncode}")
        return completed

    def brew_command(self, argv: list[str]) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        try:
            completed = self.runner(argv, text=True, capture_output=True, check=False, env=env)
        except OSError as exc:
            raise RuntimeError(f"could not execute {Path(argv[0]).name}") from exc
        if completed.returncode != 0:
            raise RuntimeError(f"{Path(argv[0]).name} exited with status {completed.returncode}")
        return completed

    def system_process_table(self) -> list[tuple[int, str]]:
        """(pid, command line) for every process, in one call."""
        completed = self.runner(["/bin/ps", "-axo", "pid=,command="],
                                text=True, capture_output=True, check=False)
        table = []
        for line in (completed.stdout or "").splitlines():
            line = line.strip()
            if not line:
                continue
            pid_text, _, command = line.partition(" ")
            if pid_text.isdigit():
                table.append((int(pid_text), command))
        return table

    def system_visible_windows(self) -> dict[int, int] | None:
        """Visible-window census (pid -> count), or None when unavailable.

        Uses a compiled CoreGraphics helper rather than System Events. System
        Events needs Accessibility, which a headless or scheduled run does not
        inherit, and it reports zero windows while the display is asleep --
        which would misread a sleeping screen as "nothing is open" and let an
        apply quit the very apps the user left running.
        """
        source = Path(__file__).with_name("window_count.swift")
        binary = self.state_dir / "bin" / "window_count"
        try:
            if not binary.exists() or (source.exists()
                                       and binary.stat().st_mtime < source.stat().st_mtime):
                if not source.exists():
                    return None
                compiler = shutil.which("swiftc") or "/usr/bin/swiftc"
                if not Path(compiler).exists():
                    return None
                binary.parent.mkdir(parents=True, exist_ok=True)
                build = self.runner([compiler, "-O", "-o", str(binary), str(source)],
                                    text=True, capture_output=True, check=False, timeout=30)
                if build.returncode != 0:
                    return None
            completed = self.runner([str(binary)], text=True, capture_output=True, check=False, timeout=30)
            if completed.returncode != 0:
                return None
            counts: dict[int, int] = {}
            for line in (completed.stdout or "").splitlines():
                parts = line.split()
                if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                    counts[int(parts[0])] = int(parts[1])
            return counts
        except (OSError, subprocess.SubprocessError):
            return None

    def cask_app_paths(self, names: list[str]) -> dict[str, list[str]]:
        """App-bundle paths installed by each cask, from one Homebrew query."""
        if not names:
            return {}
        info = json.loads(self.brew_command(
            [self.brew, "info", "--json=v2", "--cask", *names]
        ).stdout or "{}")
        paths: dict[str, list[str]] = {}
        if not isinstance(info, dict):
            return paths
        for cask in info.get("casks", []):
            if not isinstance(cask, dict) or not isinstance(cask.get("token"), str):
                continue
            targets: list[str] = []
            for artifact in cask.get("artifacts") or []:
                if not isinstance(artifact, dict) or "app" not in artifact:
                    continue
                target = artifact.get("target")
                if target:
                    targets.append(str(target).rstrip("/"))
                    continue
                for item in artifact["app"]:
                    bundle = item if item.endswith(".app") else f"{item}.app"
                    targets.append(f"/Applications/{bundle}")
            paths[cask["token"]] = targets
        return paths

    def self_updating_casks(self, names: list[str]) -> set[str]:
        """Cask tokens whose app updates itself (`auto_updates` / `:latest`)."""
        if not names:
            return set()
        info = json.loads(self.brew_command(
            [self.brew, "info", "--json=v2", "--cask", *names]
        ).stdout or "{}")
        excluded: set[str] = set()
        if not isinstance(info, dict):
            return excluded
        for cask in info.get("casks", []):
            if not isinstance(cask, dict):
                continue
            token = cask.get("token")
            if not isinstance(token, str):
                continue
            # `version :latest` casks cannot be version-compared, so Homebrew
            # would reinstall them on every run; treat them as self-managed too.
            if cask.get("auto_updates") is True or cask.get("version") == "latest":
                excluded.add(token)
        return excluded

    @staticmethod
    def cask_in_use(targets: list[str] | None, table: list[tuple[int, str]] | None,
                    windows: dict[int, int] | None) -> bool:
        """True when the cask's app is running with a window on screen.

        A cask that is not running is safe to upgrade. A running app is held
        back only when it has a visible window; an unknowable window census
        fails closed, so an unreadable desktop is never assumed idle.
        """
        if windows is None or targets is None or table is None:
            return True
        if not targets:
            return False
        pids = [pid for pid, command in table if any(t in command for t in targets)]
        if not pids:
            return False
        return any(windows.get(pid, 0) > 0 for pid in pids)

    def inventory(self, policy: dict) -> tuple[list[dict], list[dict]]:
        host_policy = policy.get("hosts", {}).get(HOST, {})
        artifacts = {row.get("id"): row for row in host_policy.get("artifacts", [])}
        brew_policy = artifacts.get("homebrew", {})
        macos_policy = artifacts.get("macos-updates", {})
        approved_sources = set(brew_policy["approved_sources"])
        brew_json = json.loads(self.brew_command([self.brew, "outdated", "--json=v2"]).stdout or "{}")
        installed_json = json.loads(self.brew_command(
            [self.brew, "info", "--json=v2", "--installed"]
        ).stdout or "{}")
        if not isinstance(installed_json, dict):
            raise RuntimeError("Homebrew provenance inventory is invalid")
        installed_sources = {}
        for kind in ("formulae", "casks"):
            rows = installed_json.get(kind, [])
            if not isinstance(rows, list):
                raise RuntimeError(f"Homebrew {kind} provenance inventory is invalid")
            for row in rows:
                if not isinstance(row, dict):
                    continue
                # Casks identify themselves by `token`; their `name` is an array
                # of display names. Formulae use `name` for both. Keying casks by
                # `name` silently dropped every cask as unclassified provenance.
                identifier = row.get("token") if kind == "casks" else row.get("name")
                if not isinstance(identifier, str):
                    continue
                key = (kind, identifier)
                tap = row.get("tap")
                if key in installed_sources or not isinstance(tap, str):
                    installed_sources[key] = None
                else:
                    installed_sources[key] = tap
        actions = []
        unclassified = 0
        for kind, artifact_class in (("formulae", "package-managed-app"), ("casks", "package-managed-app")):
            rows = brew_json.get(kind, [])
            if not isinstance(rows, list):
                raise RuntimeError(f"Homebrew {kind} inventory is invalid")
            for row in rows:
                name = row.get("name")
                current = row.get("installed_versions") or row.get("installed")
                if isinstance(current, list):
                    current = ",".join(str(value) for value in current)
                available = row.get("current_version") or row.get("current")
                if not isinstance(current, (str, int, float, bool)) and current is not None:
                    raise RuntimeError("Homebrew returned an invalid installed version")
                if not isinstance(available, (str, int, float, bool)) and available is not None:
                    raise RuntimeError("Homebrew returned an invalid available version")
                # Formula/cask names commonly contain hyphens (for example
                # yt-dlp and google-chrome). Keep the first character
                # non-option-like because this value becomes one argv item.
                if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9@][A-Za-z0-9@+._/-]{0,199}", name):
                    raise RuntimeError("Homebrew returned an invalid package identifier")
                source = installed_sources.get((kind, name))
                if source not in approved_sources:
                    unclassified += 1
                    continue
                actions.append({
                    "artifact": name, "class": artifact_class, "owner": brew_policy["owner"],
                    "source": source,
                    "action": "upgrade-formula" if kind == "formulae" else "upgrade-cask",
                    "before": current, "after": available, "status": "planned",
                    "rollback": "operator-procedure",
                })
        # Self-updating apps keep their own updater; the contract deliberately
        # does not fight them. This is plan scope, not an eligibility gate, so
        # the exclusion is reported rather than silently dropped.
        self_updating = self.self_updating_casks(
            [row["artifact"] for row in actions if row["action"] == "upgrade-cask"])
        if self_updating:
            actions = [row for row in actions if row["artifact"] not in self_updating]
        actions.sort(key=lambda row: (row["action"], row["artifact"]))
        os_output = self.command([self.softwareupdate, "-l"]).stdout or ""
        # Keep the report bounded and content-free. OS labels are not passed to apply.
        os_updates = [line for line in os_output.splitlines() if line.lstrip().startswith("*") or "Label:" in line]
        findings = []
        if self_updating:
            findings.append({"severity": "info", "code": "CASK_SELF_UPDATING_EXCLUDED",
                             "message": f"{len(self_updating)} self-updating cask app(s) were excluded "
                                        f"from the plan; they update themselves."})
        if unclassified:
            findings.append({"severity": "warning", "code": "HOMEBREW_SOURCE_UNCLASSIFIED",
                             "message": f"{unclassified} Homebrew package update(s) have missing or unapproved source provenance and were excluded from the plan."})
        if os_updates:
            findings.append({"severity": "info", "code": "MACOS_UPDATES_PLAN_ONLY",
                             "message": f"macOS reports {len(os_updates)} update detail line(s); review manually; no OS update action is allowed."})
            actions.append({"artifact": "macos-updates", "class": "os-quality",
                            "owner": macos_policy["owner"], "source": macos_policy["source"],
                            "action": "review-plan-only", "status": "planned", "rollback": "none"})
        else:
            findings.append({"severity": "info", "code": "MACOS_UPDATES_NONE_REPORTED",
                             "message": "macOS reported no update detail lines; OS updates remain plan-only."})
        actions.sort(key=lambda row: (row["action"], row["artifact"]))
        return actions, findings

    def eligibility(self) -> tuple[list[dict], list[dict]]:
        """Fail closed on the Nexus apply gates in host-maintenance policy."""
        checks = []
        try:
            free_bytes = self.disk_probe("/").free
            enough = free_bytes >= MIN_FREE_BYTES
            checks.append({"check": "eligibility-disk-space", "status": "pass" if enough else "fail",
                           "message": "root volume meets 5 GiB maintenance floor" if enough else
                           "root volume has less than the 5 GiB maintenance floor"})
        except (OSError, AttributeError):
            checks.append({"check": "eligibility-disk-space", "status": "fail",
                           "message": "could not determine free space; mutation is deferred"})
        try:
            try:
                self.denied_marker.stat()
                denied = True
            except FileNotFoundError:
                denied = False
            checks.append({"check": "eligibility-maintenance-denied-marker",
                           "status": "fail" if denied else "pass",
                           "message": "maintenance-denied marker is present" if denied else
                           "maintenance-denied marker is absent"})
        except OSError:
            checks.append({"check": "eligibility-maintenance-denied-marker", "status": "fail",
                           "message": "could not inspect maintenance-denied marker; mutation is deferred"})
        try:
            try:
                with self.update_index.open("rb") as stream:
                    staged = bool(plistlib.load(stream).get("InstallAtLogout"))
            except FileNotFoundError:
                staged = False
            checks.append({"check": "eligibility-pending-reboot-conflict",
                           "status": "fail" if staged else "pass",
                           "message": "a macOS update is staged for restart; mutation is deferred" if staged else
                           "no macOS update is staged for restart"})
        except Exception:  # unreadable or malformed: never assume no reboot is pending
            checks.append({"check": "eligibility-pending-reboot-conflict", "status": "fail",
                           "message": "could not inspect staged macOS updates; mutation is deferred"})
        try:
            cp = self.runner(self.idle_probe, text=True, capture_output=True, check=False)
            match = re.search(r'HIDIdleTime"?\s*=\s*(\d+)', cp.stdout or "") if cp.returncode == 0 else None
            if match:
                idle_seconds = int(match.group(1)) / 1_000_000_000
                idle = idle_seconds >= IDLE_THRESHOLD_SECONDS
                checks.append({"check": "eligibility-active-interactive-session",
                               "status": "pass" if idle else "fail",
                               "message": "interactive input idle for at least 15 minutes" if idle else
                               "recent interactive input; mutation is deferred"})
            else:
                checks.append({"check": "eligibility-active-interactive-session", "status": "fail",
                               "message": "could not establish interactive idle state; mutation is deferred"})
        except OSError:
            checks.append({"check": "eligibility-active-interactive-session", "status": "fail",
                           "message": "could not inspect interactive idle state; mutation is deferred"})
        failures = [row for row in checks if row["status"] == "fail"]
        findings = [{"severity": "warning", "code": row["check"].upper().replace("-", "_"),
                     "message": row["message"]} for row in failures]
        return checks, findings

    def verify_services(self) -> list[dict]:
        checks = []
        try:
            cp = self.runner([self.tailscale, "ping", "--c", "1", "core"],
                             text=True, capture_output=True, check=False)
            good = cp.returncode == 0 and "pong" in (cp.stdout or "").lower()
            checks.append({"check": "tailscale-reachable", "status": "pass" if good else "fail",
                           "message": "Tailscale ping to Core succeeded" if good else
                           "Tailscale ping to Core failed"})
        except OSError:
            checks.append({"check": "tailscale-reachable", "status": "fail",
                           "message": "Tailscale ping to Core could not run"})
        try:
            cp = self.runner([self.mount_command], text=True, capture_output=True, check=False)
            mount_pattern = re.compile(r"\son " + re.escape(str(self.helix_mount)) + r" \(smbfs(?:,|\))")
            suffix = f"(?:\\.{re.escape(self.magic_dns_suffix)})?" if self.magic_dns_suffix else ""
            source_pattern = re.compile(
                r"//(?:[^/@]+@)?core" + suffix + r"/Vault(?= on )", re.IGNORECASE
            )
            good = cp.returncode == 0 and any(
                mount_pattern.search(line) and source_pattern.match(line)
                for line in (cp.stdout or "").splitlines()
            )
            if good:
                try:
                    with self.share_probe(self.helix_mount) as entries:
                        next(entries, None)
                except OSError:
                    good = False
            checks.append({"check": "helix-smb", "status": "pass" if good else "fail",
                           "message": "Core Vault SMB share is present" if good else
                           "Core Vault SMB share is missing, disconnected, or mounted from an unexpected source"})
        except OSError:
            checks.append({"check": "helix-smb", "status": "fail",
                           "message": "could not inspect Vault SMB mount"})
        return checks

    @staticmethod
    def _atomic_json(path: Path, value: dict) -> None:
        temporary = path.with_name(path.name + f".tmp-{os.getpid()}")
        temporary.write_text(json.dumps(value, sort_keys=True, indent=2) + "\n")
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)

    def check(self) -> dict:
        policy, revision = self.assert_execution_context()
        actions, findings = self.inventory(policy)
        # An unclassified update is still work for an operator even though it
        # is deliberately excluded from the executable plan.
        unresolved_sources = any(
            finding.get("code") == "HOMEBREW_SOURCE_UNCLASSIFIED" for finding in findings
        )
        state = "UPDATE_AVAILABLE" if actions or unresolved_sources else "HEALTHY"
        brew_count = sum(action["artifact"] != "macos-updates" for action in actions)
        if brew_count:
            findings.append({"severity": "info", "code": "HOMEBREW_UPDATES_AVAILABLE",
                             "message": f"{brew_count} Homebrew package update(s) are available."})
        return result(HOST, str(uuid.uuid4()), revision, "check", state, None, [], findings)

    def plan(self, run_id: str) -> dict:
        run_uuid(run_id)
        policy, revision = self.assert_execution_context()
        actions, findings = self.inventory(policy)
        digest = plan_digest(actions)
        findings.append({"severity": "info", "code": "PLAN_SCOPE",
                         "message": "Plan includes exact Homebrew packages only. macOS updates and major upgrades cannot be applied by this adapter."})
        unresolved_sources = any(
            finding.get("code") == "HOMEBREW_SOURCE_UNCLASSIFIED" for finding in findings
        )
        plan = result(HOST, run_id, revision, "plan",
                      "UPDATE_AVAILABLE" if actions or unresolved_sources else "HEALTHY",
                      digest, actions, findings)
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.state_dir, 0o700)
        self._atomic_json(self.state_dir / f"{plan['run_id']}.plan.json", plan)
        return plan

    def apply(self, plan_file: Path, approval_digest: str | None, authorization: Path | None = None,
              *, close_failed: bool = False) -> dict:
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.state_dir, 0o700)
        lock_path = self.state_dir / "maintenance.lock"
        with lock_path.open("a+") as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("another Nexus maintenance run is active") from exc
            return self._apply_locked(plan_file, approval_digest, authorization, close_failed)

    @staticmethod
    def _reported_changes(actions: list[dict], statuses: list[str]) -> list[dict]:
        return [{**action, "status": statuses[index]} for index, action in enumerate(actions)]

    def installed_reviewed_version(self, item: dict) -> bool:
        data = json.loads(self.brew_command([self.brew, "info", "--json=v2", "--installed"]).stdout)
        cask = item["action"] == "upgrade-cask"
        key = "token" if cask else "name"
        matches = [row for row in data["casks" if cask else "formulae"]
                   if row.get(key) == item["artifact"]]
        if len(matches) != 1 or matches[0].get("tap") != item["source"] or not item["after"]:
            return False
        installed = matches[0].get("installed")
        if cask:
            return installed == item["after"]
        return isinstance(installed, list) and any(
            isinstance(row, dict) and row.get("version") == item["after"] for row in installed
        )

    def _save_run(self, progress_path: Path, result_path: Path, state: dict,
                  result_value: dict) -> None:
        state["result"] = result_value
        self._atomic_json(progress_path, state)
        self._atomic_json(result_path, result_value)

    def _blocked_result(self, plan: dict, checks: list[dict], findings: list[dict],
                        statuses: list[str] | None = None) -> dict:
        actions = plan["changes"]
        statuses = statuses or ["skipped"] * len(actions)
        statuses = ["planned" if value == "applying" else value for value in statuses]
        return result(HOST, plan["run_id"], plan["policy_revision"], "apply",
                      "DEFERRED_IN_USE", plan["plan_digest"],
                      self._reported_changes(actions, statuses), findings, checks)

    def _apply_locked(self, plan_file: Path, approval_digest: str | None, authorization: Path | None,
                      close_failed: bool) -> dict:
        policy, revision = self.assert_execution_context()
        try:
            plan = json.loads(plan_file.read_text())
        except (OSError, json.JSONDecodeError) as exc:
            raise RuntimeError("could not read plan JSON") from exc
        if (plan.get("schema_version"), plan.get("host"), plan.get("phase"), plan.get("policy_revision")) != (1, HOST, "plan", revision):
            raise RuntimeError("plan does not match the current Nexus policy revision")
        actions = plan.get("changes")
        artifact_policy = {
            row.get("id"): row for row in policy["hosts"][HOST]["artifacts"]
        }.get("homebrew", {})
        approved_sources = set(artifact_policy.get("approved_sources", []))
        if not isinstance(actions, list) or any(not isinstance(a, dict) or a.get("status") != "planned" or (
            a.get("artifact") == "macos-updates" and
            (a.get("class"), a.get("action"), a.get("rollback")) != ("os-quality", "review-plan-only", "none")
        ) or (a.get("artifact") != "macos-updates" and (
            a.get("class") != "package-managed-app" or
            a.get("action") not in {"upgrade-formula", "upgrade-cask"} or
            not isinstance(a.get("artifact"), str) or
            not re.fullmatch(r"[A-Za-z0-9@+._/-]{1,200}", a["artifact"]) or
            a.get("source") not in approved_sources
        )) for a in actions):
            raise RuntimeError("plan contains a non-Homebrew or invalid action")
        expected = plan_digest(actions)
        if plan.get("plan_digest") != expected:
            raise RuntimeError("plan digest is invalid")
        if not isinstance(approval_digest, str) or not re.fullmatch(r"[a-f0-9]{64}", approval_digest):
            raise RuntimeError("apply requires --approve-plan with the exact reviewed SHA-256 digest")
        if approval_digest != expected:
            raise RuntimeError("approved digest does not match this plan")
        run_id = run_uuid(plan.get("run_id"))
        persisted_plan_path = self.state_dir / f"{run_id}.plan.json"
        try:
            persisted_plan = json.loads(persisted_plan_path.read_text())
        except (OSError, json.JSONDecodeError) as exc:
            raise RuntimeError("plan was not created and persisted by this Nexus adapter") from exc
        if persisted_plan != plan:
            raise RuntimeError("plan differs from the persisted Nexus plan")
        for item in actions:
            if item.get("artifact") == "macos-updates":
                if (item.get("class"), item.get("action"), item.get("rollback")) != (
                    "os-quality", "review-plan-only", "none"
                ):
                    raise RuntimeError("macOS update item is not a valid plan-only action")
            elif item.get("class") != "package-managed-app":
                raise RuntimeError("plan contains an unsupported artifact class")
        # Re-assert policy artifact ownership before handing identifiers to brew.
        errors = policy_errors(policy)
        if errors:
            raise RuntimeError("; ".join(errors))
        progress_path = self.state_dir / f"{run_id}.progress.json"
        result_path = self.state_dir / f"{run_id}.json"
        approval_path = self.state_dir / f"{run_id}.approval.json"
        started = progress_path.exists()
        if started:
            state = json.loads(progress_path.read_text())
            if (state.get("run_id"), state.get("policy_revision"), state.get("plan_digest"), state.get("actions")) != (
                run_id, revision, expected, actions
            ):
                raise RuntimeError("run_id was already used for a different plan")
            if state.get("status") == "completed":
                return state["result"]
        proof = read_authorization(authorization, host=HOST, run_id=run_id, revision=revision, digest=expected)
        if started:
            approval = json.loads(approval_path.read_text()) if approval_path.exists() else {}
            if approval.get("authorization") != proof:
                raise RuntimeError("APPLY_NOT_AUTHORIZED: resume requires the original consumed Core proof")
            if close_failed:
                terminal = state["result"]
                if terminal["result"] not in {"FAILED", "PATCHED_VERIFY_FAILED"}:
                    raise RuntimeError("close-failed requires a saved failed apply result")
                state["status"] = "completed"
                self._save_run(progress_path, result_path, state, terminal)
                return terminal
            statuses = list(state.get("item_statuses", []))
            if len(statuses) != len(actions):
                raise RuntimeError("persisted run progress is invalid")
            state["resume_generation"] = int(state.get("resume_generation", 0)) + 1
        else:
            if close_failed:
                raise RuntimeError("close-failed requires saved apply progress")
            checks, blockers = self.eligibility()
            if blockers:
                return self._blocked_result(plan, checks, blockers)
            current, _findings = self.inventory(policy)
            if plan_digest(current) != expected:
                finding = {"severity": "warning", "code": "STALE_PLAN",
                           "message": "Homebrew inventory changed since planning; create and review a new plan."}
                return result(HOST, run_id, revision, "apply", "FAILED", expected,
                              self._reported_changes(actions, ["skipped"] * len(actions)),
                              [finding], checks)
            statuses = ["planned"] * len(actions)
            state = {"run_id": run_id, "policy_revision": revision, "plan_digest": expected,
                     "actions": actions, "item_statuses": statuses, "status": "running",
                     "started_at": now(), "resume_generation": 0}

        def persist(state_name: str, result_state: str, findings: list[dict],
                    verification: list[dict], finished: bool = False) -> dict:
            state["status"] = state_name
            state["item_statuses"] = statuses
            payload = result(HOST, run_id, revision, "apply", result_state, expected,
                             self._reported_changes(actions, ["planned" if value == "applying" else value
                                                             for value in statuses]), findings,
                             verification, finished=finished, started_at=state["started_at"])
            if started or state_name == "completed":
                self._save_run(progress_path, result_path, state, payload)
            return payload

        # Per-cask "app is in use" gate. A cask whose app has a visible window
        # is skipped rather than quit underneath the user; the global idle gate
        # cannot see this because a window can stay open while input is idle.
        in_use: list[str] = []
        cask_paths: dict[str, list[str]] | None = None
        process_table: list[tuple[int, str]] | None = None
        visible_windows: dict[int, int] | None = None
        cask_items = [item["artifact"] for item in actions if item["action"] == "upgrade-cask"]
        if cask_items:
            try:
                cask_paths = self.cask_app_paths(cask_items)
            except (OSError, RuntimeError, ValueError, json.JSONDecodeError, subprocess.SubprocessError):
                cask_paths = None
            try:
                process_table = self.process_probe()
            except (OSError, RuntimeError, ValueError, json.JSONDecodeError, subprocess.SubprocessError):
                process_table = None
            try:
                visible_windows = self.window_probe()
            except (OSError, RuntimeError, ValueError, json.JSONDecodeError, subprocess.SubprocessError):
                visible_windows = None

        try:
            current, _ = self.inventory(policy)
            current_actions = {(item["action"], item.get("source"), item["artifact"]): item for item in current}
        except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
            return persist("running", "FAILED", [{"severity": "error", "code": "INVENTORY_FAILED",
                           "message": sanitize(str(exc))}], [], True)

        # Check every pending target before making any more changes. A package
        # missing from the outdated list alone does not prove an upgrade ran.
        if started:
            for index, item in enumerate(actions):
                if item["artifact"] == "macos-updates" or statuses[index] in {"applied", "skipped", "unchanged"}:
                    continue
                key = (item["action"], item.get("source"), item["artifact"])
                if current_actions.get(key) == item:
                    continue
                if statuses[index] == "applying" and key not in current_actions and self.installed_reviewed_version(item):
                    statuses[index] = "applied"
                    continue
                raise RuntimeError("STALE_PLAN: pending package no longer matches the reviewed target and version")

        for index, item in enumerate(actions):
            if statuses[index] in {"applied", "skipped", "unchanged"}:
                continue
            if item["artifact"] == "macos-updates":
                statuses[index] = "skipped"
                persist("running", "UPDATE_AVAILABLE", [], [], False)
                continue
            gate_checks, blockers = self.eligibility()
            if blockers:
                already_changed = any(value == "applied" for value in statuses)
                if already_changed:
                    service_checks = self.verify_services()
                    service_failed = any(check["status"] == "fail" for check in service_checks)
                    findings = list(blockers)
                    if service_failed:
                        findings.append({"severity": "error", "code": "SERVICE_VERIFY_FAILED",
                                         "message": "one or more declared Nexus services failed verification"})
                    return persist("running", "PATCHED_VERIFY_FAILED", findings,
                                   gate_checks + service_checks, True)
                return self._blocked_result(plan, gate_checks, blockers, statuses)
            action_key = (item["action"], item.get("source"), item["artifact"])
            if current_actions.get(action_key) != item:
                raise RuntimeError("STALE_PLAN: pending package no longer matches the reviewed target and version")
            targets = cask_paths.get(item["artifact"]) if cask_paths is not None else None
            if item["action"] == "upgrade-cask" and self.cask_in_use(
                    targets, process_table, visible_windows):
                statuses[index] = "skipped"
                in_use.append(item["artifact"])
                persist("running", "UPDATE_AVAILABLE", [], [], False)
                continue
            if committed_policy_revision(self.root) != revision:
                raise RuntimeError("STALE_PLAN: committed maintenance policy changed")
            if not started:
                require_fresh_authorization(proof)
                self._atomic_json(approval_path, {"authorization": proof})
                started = True
            statuses[index] = "applying"
            # Keep the result schema valid: the checkpoint carries the transient
            # `applying` marker; the public result reports it as still planned.
            state["item_statuses"] = statuses
            public_statuses = list(statuses)
            public_statuses[index] = "planned"
            payload = result(HOST, run_id, revision, "apply", "UPDATE_AVAILABLE", expected,
                             self._reported_changes(actions, public_statuses),
                             [{"severity": "info", "code": "APPLY_IN_PROGRESS",
                               "message": f"Applying Homebrew artifact {sanitize(item['artifact'])}."}],
                             [], finished=False, started_at=state["started_at"])
            state["result"] = payload
            self._atomic_json(progress_path, state)
            self._atomic_json(result_path, payload)
            kind = "--formula" if item["action"] == "upgrade-formula" else "--cask"
            try:
                source = item.get("source")
                if source not in artifact_policy["approved_sources"]:
                    raise RuntimeError("Homebrew plan source is not approved by current policy")
                target = f"{source}/{item['artifact']}"
                if not re.fullmatch(r"(?:homebrew/core|homebrew/cask)/[A-Za-z0-9@][A-Za-z0-9@+._/-]{0,199}", target):
                    raise RuntimeError("Homebrew plan target is invalid")
                self.brew_command([self.brew, "upgrade", kind, target])
                statuses[index] = "applied"
                persist("running", "UPDATE_AVAILABLE", [], [], False)
            except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
                statuses[index] = "failed"
                changed = any(value == "applied" for value in statuses)
                findings = [{"severity": "error", "code": "PACKAGE_APPLY_FAILED",
                             "message": f"Homebrew apply failed for {sanitize(item['artifact'])}: {sanitize(str(exc))}"}]
                service_checks = self.verify_services()
                service_failed = any(check["status"] == "fail" for check in service_checks)
                state["item_statuses"] = statuses
                if service_failed:
                    findings.append({"severity": "error", "code": "SERVICE_VERIFY_FAILED",
                                     "message": "one or more declared Nexus services failed verification"})
                return persist("running", "PATCHED_VERIFY_FAILED" if changed or service_failed else "FAILED",
                               findings, service_checks, True)

        service_checks = self.verify_services()
        try:
            remaining, _ = self.inventory(policy)
            remain_names = {
                (item["action"], item.get("source"), item["artifact"]) for item in remaining
            }
            missing = [item for index, item in enumerate(actions)
                       if item["artifact"] != "macos-updates" and statuses[index] == "applied"
                       and (item["action"], item.get("source"), item["artifact"]) in remain_names]
            package_check = {"check": "planned-homebrew-packages-updated",
                             "status": "fail" if missing else "pass",
                             "message": "one or more planned packages remain outdated" if missing else
                             "all applied planned packages are current"}
        except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
            missing = [item for item in actions if item["artifact"] != "macos-updates"]
            package_check = {"check": "planned-homebrew-packages-updated", "status": "fail",
                             "message": f"could not recheck Homebrew inventory: {sanitize(str(exc))}"}
        service_failures = [check for check in service_checks if check["status"] == "fail"]
        verification = [package_check,
                        {"check": "macos-os-updates-mutated", "status": "skipped",
                         "message": "OS updates are plan-only"}, *service_checks]
        findings = []
        if in_use:
            findings.append({"severity": "info", "code": "CASK_IN_USE",
                             "message": f"{len(in_use)} cask app(s) had a visible window open "
                                        f"and were skipped: {', '.join(sorted(in_use))}"})
        if missing:
            findings.append({"severity": "error", "code": "PACKAGE_VERIFY_FAILED",
                             "message": "one or more planned Homebrew packages remain outdated or could not be checked"})
        if service_failures:
            findings.append({"severity": "error", "code": "SERVICE_VERIFY_FAILED",
                             "message": "one or more declared Nexus services failed verification"})
        failed = bool(missing or service_failures)
        # All items are now terminal even if service verification failed; replay
        # returns the result without repeating successful package mutations.
        # A deliberate in-use skip leaves real work outstanding, so report
        # UPDATE_AVAILABLE instead of a misleading HEALTHY.
        final_state = "PATCHED_VERIFY_FAILED" if failed else ("UPDATE_AVAILABLE" if in_use else "HEALTHY")
        return persist("completed", final_state,
                       findings, verification, True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("check", help="read-only package and macOS update inventory")
    plan = sub.add_parser("plan", help="create a digest-bound Homebrew-only plan")
    plan.add_argument("--run-id", required=True, type=run_uuid)
    apply = sub.add_parser("apply", help="apply a reviewed Homebrew-only plan as Leon")
    apply.add_argument("plan", type=Path)
    apply.add_argument("--approve-plan", metavar="SHA256", help="explicitly authorize the reviewed plan digest")
    apply.add_argument("--authorization", type=Path, help="private Core begin-apply JSON")
    apply.add_argument("--close-failed", action="store_true", help="return the prior failure as the final apply result")
    args = parser.parse_args()
    adapter = NexusAdapter()
    try:
        if args.command == "check":
            output = adapter.check()
        elif args.command == "plan":
            output = adapter.plan(args.run_id)
        else:
            output = adapter.apply(args.plan, args.approve_plan, args.authorization, close_failed=args.close_failed)
        print(json.dumps(output, sort_keys=True, indent=2))
        return 0
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError, subprocess.SubprocessError) as exc:
        print(f"nexus-maintenance-adapter: {sanitize(str(exc))}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
