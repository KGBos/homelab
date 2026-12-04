#!/usr/bin/env python3
"""User-invoked Nexus adapter for the storage dropout watcher.

Installs the watcher from a commit of this repository with uv, renders and
reloads its LaunchAgent, and checks that it is really running. Identity, gates,
lock and Core authorization are the Nexus maintenance adapter's own. A failed
apply restores the LaunchAgent and program that were in use before the run.
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import time
from xml.sax.saxutils import escape

_SPEC = importlib.util.spec_from_file_location(
    "nexus_maintenance_adapter", Path(__file__).resolve().with_name("maintenance-adapter.py"))
base = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(base)

ARTIFACT = "storage-dropout-watch"
MODULE = "storage_dropout_watch"
VERIFY_TIMEOUT_SECONDS = 180
FRESH_SECONDS = 60
ERRORS = (OSError, RuntimeError, ValueError, KeyError, TypeError, subprocess.SubprocessError,
          plistlib.InvalidFileException)


def parse_when(value: str) -> dt.datetime:
    when = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if when.utcoffset() is None:
        raise ValueError("timestamp has no timezone")
    return when


def utc_now() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


class StorageWatchAdapter(base.NexusAdapter):
    def __init__(self, *args, home: Path | None = None, uv: str | None = None,
                 launchctl: str = "/bin/launchctl", ps: str = "/bin/ps",
                 sleep=time.sleep, clock=utc_now,
                 verify_timeout: float = VERIFY_TIMEOUT_SECONDS, **kwargs):
        super().__init__(*args, **kwargs)
        self.home = home or Path.home()
        self.uv = uv or shutil.which("uv") or str(self.home / ".local/bin/uv")
        self.launchctl = launchctl
        self.ps = ps
        self.sleep = sleep
        self.clock = clock
        self.verify_timeout = verify_timeout
        self.entry: dict = {}

    # Policy

    def assert_execution_context(self) -> tuple[dict, str]:
        policy, revision = super().assert_execution_context()
        host = policy["hosts"][base.HOST]
        entry = {row.get("id"): row for row in host["artifacts"]}.get(ARTIFACT, {})
        if (entry.get("class"), entry.get("owner"), entry.get("adapter"), entry.get("execution_context"),
                entry.get("apply"), entry.get("rollback")) != (
                "package-managed-app", "steward", ARTIFACT, "leon", "explicit-approval", "automatic"):
            raise RuntimeError("storage watcher policy must retain Steward explicit-approval ownership")
        if (entry.get("source") != "https://github.com/KGBos/homelab"
                or not re.fullmatch(r"3\.13\.\d+", str(entry.get("python", {}).get("version")))):
            raise RuntimeError("storage watcher policy must pin this repository and an exact Python 3.13")
        if entry.get("verification") != ["storage-watch-running", "storage-watch-latest", "storage-watch-event"]:
            raise RuntimeError("storage watcher policy must declare its three verification checks")
        if "pending-reboot-conflict" not in host.get("eligibility_gates", []):
            raise RuntimeError("Nexus policy must retain the pending-reboot gate")
        self.entry = entry
        return policy, revision

    # Paths

    @property
    def label(self) -> str:
        return self.entry["launch_agent"]

    @property
    def tool_dir(self) -> Path:
        return self.home / ".local/share/uv/tools" / ARTIFACT

    @property
    def python(self) -> Path:
        return self.tool_dir / "bin/python"

    @property
    def plist(self) -> Path:
        return self.home / "Library/LaunchAgents" / f"{self.label}.plist"

    @property
    def watch_state(self) -> Path:
        return self.home / ".state" / ARTIFACT

    @property
    def domain(self) -> str:
        return f"gui/{os.getuid()}"

    # Observation

    def git(self, *argv: str) -> str:
        return self.command(["git", "-C", str(self.root), *argv]).stdout or ""

    def target_commit(self) -> str:
        """The last commit that changed the watcher, which must be on origin/master."""
        commit = self.git("log", "-1", "--format=%H", "--", self.entry["path"],
                          self.entry["plist_template"]).strip()
        if not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", commit):
            raise RuntimeError("could not resolve the storage watcher commit")
        try:
            self.git("merge-base", "--is-ancestor", commit, "refs/remotes/origin/master")
        except RuntimeError as exc:
            raise RuntimeError("storage watcher commit is not on origin/master; fetch and use a merged commit") from exc
        return commit

    def installed_commit(self) -> str | None:
        found = list(self.tool_dir.glob(f"lib/python*/site-packages/{MODULE}-*.dist-info/direct_url.json"))
        if not found:
            return None
        if len(found) != 1:
            raise RuntimeError("installed storage watcher provenance is ambiguous")
        try:
            commit = json.loads(found[0].read_text())["vcs_info"]["commit_id"]
        except ERRORS as exc:
            raise RuntimeError("installed storage watcher provenance is unreadable") from exc
        if not isinstance(commit, str) or not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", commit):
            raise RuntimeError("installed storage watcher commit is invalid")
        return commit

    def webhook_url(self) -> str:
        """Taken from the LaunchAgent in use; never printed or put in a result."""
        try:
            arguments = plistlib.loads(self.plist.read_bytes())["ProgramArguments"]
            url = arguments[arguments.index("--webhook-url") + 1]
        except ERRORS + (IndexError,) as exc:
            raise RuntimeError("the current LaunchAgent has no readable webhook URL") from exc
        if not isinstance(url, str) or not url.startswith(("http://", "https://")):
            raise RuntimeError("the current LaunchAgent webhook URL is invalid")
        return url

    def render(self, commit: str, url: str) -> bytes:
        text = self.git("show", f"{commit}:{self.entry['plist_template']}")
        text = text.replace("__HOME__", escape(str(self.home))).replace("__OPENBOT_WEBHOOK_URL__", escape(url))
        try:
            value = plistlib.loads(text.encode())
            valid = value["Label"] == self.label and value["ProgramArguments"][0] == str(self.python)
        except ERRORS + (IndexError,) as exc:
            raise RuntimeError("rendered LaunchAgent is not a valid plist") from exc
        if not valid:
            raise RuntimeError("rendered LaunchAgent does not run the installed copy")
        return text.encode()

    def job_pid(self, program: str | None = None) -> int | None:
        """PID of the loaded, running job; with `program`, only if it runs that."""
        try:
            text = self.command([self.launchctl, "print", f"{self.domain}/{self.label}"]).stdout or ""
            match = re.search(r"^\s*pid = (\d+)\s*$", text, re.MULTILINE)
            if not match or not re.search(r"^\s*state = running\s*$", text, re.MULTILINE):
                return None
            pid = int(match.group(1))
            if program:
                running = (self.command([self.ps, "-o", "command=", "-p", str(pid)]).stdout or "").strip()
                if not running.startswith(program + " "):
                    return None
            return pid
        except RuntimeError:
            return None

    def running_pid(self) -> int | None:
        return self.job_pid(f"{self.python} -I -m {MODULE}")

    def python_version(self) -> str | None:
        try:
            return (self.command([str(self.python), "-I", "-c",
                                  "import platform; print(platform.python_version())"]).stdout or "").strip()
        except RuntimeError:
            return None

    def latest_updated(self) -> dt.datetime | None:
        try:
            return parse_when(json.loads((self.watch_state / "latest.json").read_text())["updated_at"])
        except ERRORS:
            return None

    def start_logged(self, since: dt.datetime) -> bool:
        try:
            with (self.watch_state / "events.jsonl").open("rb") as stream:
                for line in stream:
                    try:
                        event = json.loads(line)
                        if event["event_type"] == "watcher_start" and parse_when(event["timestamp"]) >= since:
                            return True
                    except ERRORS:
                        continue
        except OSError:
            pass
        return False

    def watcher_checks(self, commit: str, since: dt.datetime) -> list[dict]:
        # The watcher writes whole seconds.
        since = since.replace(microsecond=0)
        pid = self.running_pid()
        version = self.python_version()
        running = (pid is not None and version == self.entry["python"]["version"]
                   and self.installed_commit() == commit)
        updated = self.latest_updated()
        fresh = (updated is not None and updated >= since
                 and (self.clock() - updated).total_seconds() <= FRESH_SECONDS)
        rows = (
            ("storage-watch-running", running,
             "job runs the reviewed commit from the installed path under the pinned Python",
             "job is not running the reviewed commit from the installed path under the pinned Python"),
            ("storage-watch-latest", fresh, "latest.json was freshly written", "latest.json is missing or stale"),
            ("storage-watch-event", self.start_logged(since), "watcher start reached the event log",
             "no new watcher start in the event log"),
        )
        return [{"check": name, "status": "pass" if good else "fail", "message": yes if good else no}
                for name, good, yes, no in rows]

    def wait_for_watcher(self, commit: str, since: dt.datetime) -> list[dict]:
        deadline = self.clock() + dt.timedelta(seconds=self.verify_timeout)
        while True:
            checks = self.watcher_checks(commit, since)
            if all(row["status"] == "pass" for row in checks):
                pid = self.running_pid()
                self.sleep(10)
                if pid is not None and self.running_pid() == pid:
                    return checks
                checks[0] = {"check": "storage-watch-running", "status": "fail",
                             "message": "job did not stay running"}
                return checks
            if self.clock() >= deadline:
                return checks
            self.sleep(5)

    def inventory(self, policy: dict) -> tuple[list[dict], list[dict]]:
        target = self.target_commit()
        installed = self.installed_commit()
        findings = []
        current = False
        if installed == target:
            try:
                wanted = plistlib.loads(self.render(target, self.webhook_url()))
                current = (plistlib.loads(self.plist.read_bytes()) == wanted
                           and self.running_pid() is not None
                           and self.python_version() == self.entry["python"]["version"])
            except ERRORS:
                findings.append({"severity": "warning", "code": "LAUNCH_AGENT_UNREADABLE",
                                 "message": "the LaunchAgent could not be compared with the template"})
        if current:
            return [], findings
        return [{"artifact": ARTIFACT, "class": self.entry["class"], "owner": self.entry["owner"],
                 "source": self.entry["source"], "action": "install-watcher", "before": installed,
                 "after": target, "status": "planned", "rollback": self.entry["rollback"]}], findings

    # Mutation

    def require_uv(self) -> None:
        try:
            self.command([self.uv, "--version"])
        except RuntimeError as exc:
            raise RuntimeError("uv is not runnable; install it or put it on PATH") from exc

    def install(self, commit: str) -> None:
        self.command([self.uv, "tool", "install", "--force", "--reinstall", "--managed-python",
                      "--python", self.entry["python"]["version"],
                      f"git+{self.entry['source']}@{commit}#subdirectory={self.entry['path']}"])

    def write_plist(self, content: bytes) -> None:
        temporary = self.plist.with_name(self.plist.name + f".tmp-{os.getpid()}")
        temporary.write_bytes(content)
        os.chmod(temporary, self.plist.stat().st_mode & 0o777)
        os.replace(temporary, self.plist)

    def reload(self) -> dt.datetime:
        """Restart the job; returns a time at which the old process was gone."""
        old = self.job_pid()
        try:
            self.command([self.launchctl, "bootout", f"{self.domain}/{self.label}"])
        except RuntimeError:
            pass  # not loaded
        for _ in range(30):
            if old is None or not self.alive(old):
                break
            self.sleep(1)
        else:
            raise RuntimeError("the previous watcher process did not exit")
        for attempt in range(3):
            # Its last latest.json write is now at least two seconds in the past.
            self.sleep(2)
            since = self.clock()
            try:
                self.command([self.launchctl, "bootstrap", self.domain, str(self.plist)])
                break
            except RuntimeError:
                if attempt == 2:
                    raise
        return since

    def alive(self, pid: int) -> bool:
        try:
            return bool((self.command([self.ps, "-o", "command=", "-p", str(pid)]).stdout or "").strip())
        except RuntimeError:
            return False  # ps exits nonzero for a PID that is gone

    def restore(self, previous_plist: Path, previous_commit: str | None) -> bool:
        good = True
        if previous_commit:
            try:
                self.install(previous_commit)
            except ERRORS:
                good = False
        try:
            self.write_plist(previous_plist.read_bytes())
            since = self.reload().replace(microsecond=0)
        except ERRORS:
            return False
        deadline = self.clock() + dt.timedelta(seconds=self.verify_timeout)
        while True:
            self.sleep(5)
            updated = self.latest_updated()
            if self.job_pid() is not None and updated is not None and updated >= since:
                return good
            if self.clock() >= deadline:
                return False

    def _apply_locked(self, plan_file: Path, approval_digest: str | None, authorization: Path | None,
                      close_failed: bool) -> dict:
        policy, revision = self.assert_execution_context()
        if close_failed:
            raise RuntimeError("a failed storage watcher run is already final")
        try:
            plan = json.loads(plan_file.read_text())
        except (OSError, json.JSONDecodeError) as exc:
            raise RuntimeError("could not read plan JSON") from exc
        if (plan.get("schema_version"), plan.get("host"), plan.get("phase"), plan.get("policy_revision")) != (
                1, base.HOST, "plan", revision):
            raise RuntimeError("plan does not match the current Nexus policy revision")
        actions = plan.get("changes")
        if (not isinstance(actions, list) or len(actions) != 1 or not isinstance(actions[0], dict)
                or (actions[0].get("artifact"), actions[0].get("action"), actions[0].get("status")) != (
                    ARTIFACT, "install-watcher", "planned")):
            raise RuntimeError("plan is not a single storage watcher install")
        expected = base.plan_digest(actions)
        if plan.get("plan_digest") != expected:
            raise RuntimeError("plan digest is invalid")
        if approval_digest != expected:
            raise RuntimeError("apply requires --approve-plan with the exact reviewed SHA-256 digest")
        run_id = base.run_uuid(plan.get("run_id"))
        try:
            persisted = json.loads((self.state_dir / f"{run_id}.plan.json").read_text())
        except (OSError, json.JSONDecodeError) as exc:
            raise RuntimeError("plan was not created and persisted by this Nexus adapter") from exc
        if persisted != plan:
            raise RuntimeError("plan differs from the persisted Nexus plan")
        progress_path = self.state_dir / f"{run_id}.progress.json"
        result_path = self.state_dir / f"{run_id}.json"
        approval_path = self.state_dir / f"{run_id}.approval.json"
        previous_path = self.state_dir / f"{run_id}.previous.plist"
        state = json.loads(progress_path.read_text()) if progress_path.exists() else None
        if state is not None:
            if (state.get("run_id"), state.get("policy_revision"), state.get("plan_digest")) != (
                    run_id, revision, expected):
                raise RuntimeError("run_id was already used for a different plan")
            if state.get("status") == "completed":
                return state["result"]
        proof = base.read_authorization(authorization, host=base.HOST, run_id=run_id,
                                        revision=revision, digest=expected)
        gates, blockers = self.eligibility()
        target = actions[0]["after"]
        if state is None:
            if blockers:
                return self._blocked_result(plan, gates, blockers)
            current, _ = self.inventory(policy)
            if base.plan_digest(current) != expected:
                return base.result(base.HOST, run_id, revision, "apply", "FAILED", expected,
                                   self._reported_changes(actions, ["skipped"]),
                                   [{"severity": "warning", "code": "STALE_PLAN",
                                     "message": "the watcher state changed since planning; plan again"}], gates)
            # Everything that can refuse the run happens before the first change.
            self.render(target, self.webhook_url())
            self.require_uv()
            if not (self.watch_state / "webhook.secret").is_file():
                raise RuntimeError("the webhook secret file is missing")
            base.require_fresh_authorization(proof)
            self._atomic_json(approval_path, {"authorization": proof})
            shutil.copy2(self.plist, previous_path)
            os.chmod(previous_path, 0o600)
            pre_install = self.plist.with_name(self.plist.name + ".pre-install")
            if not pre_install.exists():
                shutil.copy2(self.plist, pre_install)
            state = {"run_id": run_id, "policy_revision": revision, "plan_digest": expected,
                     "status": "running", "started_at": base.now(),
                     "previous_commit": actions[0]["before"]}
            self._atomic_json(progress_path, state)
        else:
            # Interrupted mid-change: the same install is safe to repeat.
            approval = json.loads(approval_path.read_text())
            if approval.get("authorization") != proof:
                raise RuntimeError("APPLY_NOT_AUTHORIZED: resume requires the original consumed Core proof")
            if blockers:
                raise RuntimeError("resume deferred by an eligibility gate; retry when it passes")
            self.require_uv()

        findings = []
        try:
            content = self.render(target, self.webhook_url())
            self.install(target)
            (self.home / "Library/Logs" / ARTIFACT).mkdir(parents=True, exist_ok=True)
            self.write_plist(content)
            since = self.reload()
            state["loaded_at"] = since.isoformat()
            self._atomic_json(progress_path, state)
            checks = self.wait_for_watcher(target, since)
        except ERRORS as exc:
            findings.append({"severity": "error", "code": "WATCHER_APPLY_FAILED",
                             "message": base.sanitize(str(exc)) if isinstance(exc, RuntimeError)
                             else type(exc).__name__})
            checks = []
        except BaseException:
            # Interrupted: never leave Nexus unwatched. The run stays resumable.
            self.restore(previous_path, state["previous_commit"])
            raise
        good = bool(checks) and all(row["status"] == "pass" for row in checks)
        if good:
            status, outcome = "applied", "HEALTHY"
        else:
            restored = self.restore(previous_path, state["previous_commit"])
            findings.append({"severity": "warning", "code": "ROLLED_BACK",
                             "message": "the previous LaunchAgent and program were restored and reloaded"}
                            if restored else
                            {"severity": "error", "code": "ROLLBACK_FAILED",
                             "message": "restoring the previous watcher failed; Nexus storage may be unwatched"})
            status, outcome = "failed", "PATCHED_VERIFY_FAILED"
        services = self.verify_services()
        if any(row["status"] == "fail" for row in services):
            findings.append({"severity": "error", "code": "SERVICE_VERIFY_FAILED",
                             "message": "one or more declared Nexus services failed verification"})
            outcome = "PATCHED_VERIFY_FAILED"
        payload = base.result(base.HOST, run_id, revision, "apply", outcome, expected,
                              self._reported_changes(actions, [status]), findings,
                              gates + checks + services, started_at=state["started_at"])
        state["status"] = "completed"
        self._save_run(progress_path, result_path, state, payload)
        return payload

    def verify(self, run_id: str) -> dict:
        """Read-only probes for a saved apply, in the shape Core's verify accepts."""
        base.run_uuid(run_id)
        self.assert_execution_context()
        try:
            state = json.loads((self.state_dir / f"{run_id}.progress.json").read_text())
            applied = state["result"]
            if state["status"] != "completed":
                raise ValueError("incomplete")
        except ERRORS as exc:
            raise RuntimeError("no completed storage watcher apply for this run ID") from exc
        checks = self.watcher_checks(applied["changes"][0]["after"],
                                     parse_when(state.get("loaded_at") or applied["finished_at"]))
        checks += self.verify_services()
        return {"host": base.HOST, "run_id": run_id, "observed_at": base.now(),
                "probes": {row["check"]: {"status": row["status"], "message": row["message"]}
                           for row in checks}}

    def check(self) -> dict:
        policy, revision = self.assert_execution_context()
        actions, findings = self.inventory(policy)
        return base.result(base.HOST, str(base.uuid.uuid4()), revision, "check",
                           "UPDATE_AVAILABLE" if actions else "HEALTHY", None, [], findings)

    def plan(self, run_id: str) -> dict:
        base.run_uuid(run_id)
        policy, revision = self.assert_execution_context()
        actions, findings = self.inventory(policy)
        plan = base.result(base.HOST, run_id, revision, "plan",
                           "UPDATE_AVAILABLE" if actions else "HEALTHY",
                           base.plan_digest(actions), actions, findings)
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.state_dir, 0o700)
        self._atomic_json(self.state_dir / f"{run_id}.plan.json", plan)
        return plan


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("check", help="read-only comparison of the installed watcher with this checkout")
    plan = sub.add_parser("plan", help="create a digest-bound watcher install plan")
    plan.add_argument("--run-id", required=True, type=base.run_uuid)
    apply = sub.add_parser("apply", help="apply a reviewed watcher plan as Leon")
    apply.add_argument("plan", type=Path)
    apply.add_argument("--approve-plan", metavar="SHA256", help="explicitly authorize the reviewed plan digest")
    apply.add_argument("--authorization", type=Path, help="private Core begin-apply JSON")
    verify = sub.add_parser("verify", help="print read-only probes for Core's verify phase")
    verify.add_argument("--run-id", required=True, type=base.run_uuid)
    args = parser.parse_args()

    def interrupted(_signum, _frame):
        raise KeyboardInterrupt

    # A dropped shell or a stop request must reach the restore in apply.
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    adapter = StorageWatchAdapter()
    try:
        if args.command == "check":
            output = adapter.check()
        elif args.command == "plan":
            output = adapter.plan(args.run_id)
        elif args.command == "verify":
            output = adapter.verify(args.run_id)
        else:
            output = adapter.apply(args.plan, args.approve_plan, args.authorization)
        print(json.dumps(output, sort_keys=True, indent=2))
        return 0
    except ERRORS as exc:
        print(f"storage-watch-adapter: {base.sanitize(str(exc))}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
