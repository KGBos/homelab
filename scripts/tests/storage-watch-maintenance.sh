#!/usr/bin/env bash
# Nexus storage watcher maintenance: contract and policy, then check, plan,
# Core authorization, apply, verify, refusals and rollback against fakes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export PYTHONDONTWRITEBYTECODE=1

CONTRACT="$ROOT/platform/host-maintenance.md"
grep -Fq 'A Nexus plan and apply may be authorized from this repository.' "$CONTRACT"
grep -Fq 'A Windows (Mainframe, Colossus) or liteflix-server plan or apply must not be' "$CONTRACT"

python3 - "$ROOT" "$TMP" <<'PY'
import datetime as dt
import fcntl, hashlib, importlib.util, json, os, pathlib, plistlib, shutil, subprocess, sys, uuid

root, tmp = map(pathlib.Path, sys.argv[1:])
policy = json.loads((root / "config/host-maintenance.json").read_text())
nexus = policy["hosts"]["nexus"]
entry = {row["id"]: row for row in nexus["artifacts"]}["storage-dropout-watch"]
assert (entry["owner"], entry["apply"], entry["rollback"], entry["adapter"]) == (
    "steward", "explicit-approval", "automatic", "storage-dropout-watch")
assert set(nexus["eligibility_gates"]) == {
    "maintenance-lock", "disk-space", "pending-reboot-conflict",
    "maintenance-denied-marker", "active-interactive-session"}
brew = {row["id"]: row for row in nexus["artifacts"]}
assert brew["homebrew"]["owner"] == "host-maintenance"
assert sorted(brew["homebrew"]["approved_sources"]) == ["homebrew/cask", "homebrew/core"]
assert brew["macos-updates"]["apply"] == "plan-only"

# A throwaway checkout holding the real adapters, controller, policy and template.
repo = tmp / "repo"
for item in ("scripts/host-maintenance-controller", "scripts/lib/maintenance_protocol.py",
             "config/host-maintenance-result.schema.json", "hosts/nexus/maintenance",
             "hosts/nexus/storage-dropout-watch",
             "hosts/nexus/com.leon.storage-dropout-watch.plist.template"):
    target = repo / item
    target.parent.mkdir(parents=True, exist_ok=True)
    if (root / item).is_dir():
        shutil.copytree(root / item, target, ignore=shutil.ignore_patterns("__pycache__"))
    else:
        shutil.copy2(root / item, target)
nexus["identity"]["tailscale_self_id_sha256"] = hashlib.sha256(b"test-node").hexdigest()
(repo / "config/host-maintenance.json").write_text(json.dumps(policy, indent=2))

def git(*argv):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *argv],
                          cwd=repo, check=True, text=True, capture_output=True).stdout.strip()

def publish(message):
    git("add", "-A"); git("commit", "-qm", message)
    git("update-ref", "refs/remotes/origin/master", "HEAD")
    return git("rev-parse", "HEAD")

git("init", "-q")
first = publish("baseline")

spec = importlib.util.spec_from_file_location("watch", repo / "hosts/nexus/maintenance/storage-watch-adapter.py")
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)
CTL = repo / "scripts/host-maintenance-controller"
URL = "https://hooks.example.invalid/route/abc?x=1&y=2"

class Host:
    """A fake Nexus: uv, launchd, ps, ioreg, tailscale and mount."""
    def __init__(self, name):
        self.home = tmp / name / "home"
        self.state = tmp / name / "adapter-state"
        self.core = tmp / name / "core-state"
        self.private = tmp / name / "private"
        self.private.mkdir(parents=True, mode=0o700)
        self.plist = self.home / "Library/LaunchAgents/com.leon.storage-dropout-watch.plist"
        self.plist.parent.mkdir(parents=True)
        self.legacy = plistlib.dumps({"Label": "com.leon.storage-dropout-watch", "ProgramArguments": [
            "/legacy/python", "/legacy/watch.py", "--webhook-url", URL]})
        self.plist.write_bytes(self.legacy)
        self.watch = self.home / ".state/storage-dropout-watch"
        self.watch.mkdir(parents=True)
        (self.watch / "webhook.secret").write_text("x")
        self.python = self.home / ".local/share/uv/tools/storage-dropout-watch/bin/python"
        self.loaded = ["/legacy/python", "/legacy/watch.py"]
        self.offset = dt.timedelta()
        self.idle_ns = 10**12
        self.free = 10**12
        self.broken = self.fail_install = self.interrupt = self.no_uv = self.silent = False
        self.mutations = []
        self.adapter = watch.StorageWatchAdapter(
            root=repo, runner=self.run, system="Darwin", username="leon", brew="/brew",
            state_dir=self.state, denied_marker=self.home / "denied", disk_probe=lambda _p: self,
            idle_probe=["/ioreg"], tailscale="/tailscale", mount_command="/mount",
            share_probe=lambda _p: __import__("contextlib").nullcontext(iter(())),
            update_index=self.home / "index.plist", home=self.home, uv="/uv",
            launchctl="/launchctl", ps="/ps", sleep=self.sleep, clock=self.clock)

    def clock(self):
        return dt.datetime.now(dt.timezone.utc) + self.offset

    def sleep(self, seconds):
        self.offset += dt.timedelta(seconds=seconds)

    def beat(self, latest=True, start=True):
        stamp = self.clock().isoformat(timespec="seconds")
        if latest:
            (self.watch / "latest.json").write_text(json.dumps({"updated_at": stamp}))
        if start:
            with (self.watch / "events.jsonl").open("a") as log:
                log.write(json.dumps({"event_type": "watcher_start", "timestamp": stamp}) + "\n")

    def installed(self):
        found = list(self.python.parent.parent.glob("lib/*/site-packages/*/direct_url.json"))
        return json.loads(found[0].read_text())["vcs_info"]["commit_id"] if found else None

    def run(self, argv, **kwargs):
        argv = [str(a) for a in argv]
        done = lambda out="", code=0: subprocess.CompletedProcess(argv, code, out, "")
        if argv[0] == "git":
            return subprocess.run(argv, **kwargs)
        if argv[0] == "/uv":
            if argv[1:] == ["--version"]:
                return done("uv 0\n", 127 if self.no_uv else 0)
            self.mutations.append(argv)
            commit = argv[-1].split("@")[1].split("#")[0]
            if self.fail_install and commit == self.fail_install:
                return done(code=1)
            info = self.python.parent.parent / "lib/python3.13/site-packages/storage_dropout_watch-0.1.0.dist-info"
            info.mkdir(parents=True, exist_ok=True)
            (info / "direct_url.json").write_text(json.dumps({"vcs_info": {"commit_id": commit}}))
            self.python.parent.mkdir(parents=True, exist_ok=True)
            self.python.write_text("")
            return done()
        if argv[0] == "/launchctl":
            if argv[1] == "print":
                return done("\tstate = running\n\tpid = 42\n") if self.loaded else done(code=113)
            self.mutations.append(argv)
            if argv[1] == "bootout":
                if self.silent and self.loaded:
                    self.beat()  # the old process writes until it is stopped
                self.loaded = None
                return done()
            if self.interrupt:
                self.interrupt = False
                raise KeyboardInterrupt
            self.loaded = plistlib.loads(self.plist.read_bytes())["ProgramArguments"]
            new = self.loaded[0] == str(self.python)
            if not new:
                self.beat(start=False)
            elif self.broken is not True and self.broken != self.installed():
                self.beat(latest=not self.silent)
            return done()
        if argv[0] == "/ps":
            return done(" ".join(self.loaded) + "\n") if self.loaded else done(code=1)
        if argv[0] == str(self.python):
            return done("3.13.18\n")
        if argv[0] == "/ioreg":
            return done(f'"HIDIdleTime" = {self.idle_ns}\n')
        if argv[0] == "/tailscale":
            if argv[1] == "status":
                return done(json.dumps({"Self": {"HostName": "nexus", "ID": "test-node"},
                                        "MagicDNSSuffix": "example.ts.net"}))
            return done("pong from core\n")
        if argv[0] == "/mount":
            return done("//leon@core.example.ts.net/Vault on /Volumes/Vault (smbfs)\n")
        raise AssertionError(argv)

    def ctl(self, *argv, value=None):
        if value is not None:
            path = self.private / "value.json"
            path.write_text(json.dumps(value))
            argv = (*argv, str(path))
        done = subprocess.run([sys.executable, str(CTL), "--state-dir", str(self.core), *argv],
                              text=True, capture_output=True)
        assert done.returncode == 0, (argv, done.stdout, done.stderr)
        return done.stdout

    def prepare(self):
        """check and plan on Nexus; record, authorize and begin on Core."""
        check = self.adapter.check()
        assert check["result"] == "UPDATE_AVAILABLE", check
        self.ctl("record", value=check)
        plan = self.adapter.plan(check["run_id"])
        self.ctl("record", value=plan)
        self.ctl("authorize-apply", "--host", "nexus", "--run-id", plan["run_id"])
        proof = self.private / "begun.json"
        proof.write_text(self.ctl("begin-apply", "--host", "nexus", "--run-id", plan["run_id"]))
        proof.chmod(0o600)
        plan_file = self.private / "plan.json"
        plan_file.write_text(json.dumps(plan))
        return plan, plan_file, proof

    def apply(self, prepared):
        plan, plan_file, proof = prepared
        return self.adapter.apply(plan_file, plan["plan_digest"], proof)

    def core_verify(self, run_id):
        path = self.private / "observation.json"
        path.write_text(json.dumps(self.adapter.verify(run_id)))
        done = subprocess.run([sys.executable, str(CTL), "--state-dir", str(self.core), "verify",
                               "--host", "nexus", "--run-id", run_id, "--observation-file", str(path)],
                              text=True, capture_output=True)
        assert done.returncode in (0, 2), done.stderr
        return json.loads(done.stdout)

    def untouched(self):
        assert self.plist.read_bytes() == self.legacy
        assert not self.mutations, self.mutations
        assert not self.plist.with_name(self.plist.name + ".pre-install").exists()

def refused(call, text):
    try:
        call()
    except RuntimeError as exc:
        assert text in str(exc), exc
    else:
        raise AssertionError("not refused: " + text)

def results(row):
    return {c["check"]: c["status"] for c in row["verification"]}

# check -> plan -> apply -> verify
host = Host("good")
prepared = host.prepare()
plan = prepared[0]
assert plan["changes"][0]["after"] == first and plan["changes"][0]["before"] is None
host.untouched()
done = host.apply(prepared)
assert done["result"] == "HEALTHY", done
assert done["changes"][0]["status"] == "applied"
assert all(results(done)[n] == "pass" for n in
           ("storage-watch-running", "storage-watch-latest", "storage-watch-event")), done
rendered = plistlib.loads(host.plist.read_bytes())["ProgramArguments"]
assert rendered[0] == str(host.python) and rendered[rendered.index("--webhook-url") + 1] == URL
assert host.plist.with_name(host.plist.name + ".pre-install").read_bytes() == host.legacy
assert "hooks.example" not in json.dumps([plan, done])
assert host.installed() == first
count = len(host.mutations)
assert host.apply(prepared) == done and len(host.mutations) == count  # replay
host.ctl("record", value=done)
verified = host.core_verify(plan["run_id"])
assert verified["result"] == "HEALTHY", verified
assert results(verified)["storage-watch-latest"] == "pass", verified
assert host.adapter.check()["result"] == "HEALTHY"

# A watcher that dies after a good apply cannot verify HEALTHY on Core.
host = Host("died")
prepared = host.prepare()
host.ctl("record", value=host.apply(prepared))
host.loaded = None
host.offset += dt.timedelta(minutes=5)
verified = host.core_verify(prepared[0]["run_id"])
assert verified["result"] == "PATCHED_VERIFY_FAILED", verified
assert results(verified)["storage-watch-running"] == "fail", verified

# The old process's last write does not count for a new one that never writes.
host = Host("silent")
host.silent = True
result = host.apply(host.prepare())
assert result["result"] == "PATCHED_VERIFY_FAILED", result
assert results(result)["storage-watch-latest"] == "fail", result
assert any(f["code"] == "ROLLED_BACK" for f in result["findings"]), result

# A missing uv refuses before anything changes.
host = Host("no-uv")
prepared = host.prepare()
host.no_uv = True
refused(lambda: host.apply(prepared), "uv is not runnable")
host.untouched()

# Refused apply: every gate stops the run with nothing changed.
def gate(name, arrange, check_name):
    host = Host(name)
    prepared = host.prepare()
    arrange(host)
    result = host.apply(prepared)
    assert result["result"] == "DEFERRED_IN_USE", (name, result)
    assert result["changes"][0]["status"] == "skipped"
    assert results(result)[check_name] == "fail", result
    host.untouched()
    host.ctl("record", value=result)

gate("disk", lambda h: setattr(h, "free", 1), "eligibility-disk-space")
gate("idle", lambda h: setattr(h, "idle_ns", 0), "eligibility-active-interactive-session")
gate("denied", lambda h: (h.home / "denied").write_text(""), "eligibility-maintenance-denied-marker")
gate("staged", lambda h: (h.home / "index.plist").write_bytes(plistlib.dumps({"InstallAtLogout": ["x"]})),
     "eligibility-pending-reboot-conflict")
gate("unreadable", lambda h: (h.home / "index.plist").write_text("not a plist"),
     "eligibility-pending-reboot-conflict")

host = Host("refusals")
plan, plan_file, proof = host.prepare()
refused(lambda: host.adapter.apply(plan_file, "0" * 64, proof), "--approve-plan")
refused(lambda: host.adapter.apply(plan_file, plan["plan_digest"], None), "APPLY_NOT_AUTHORIZED")
with (host.state / "maintenance.lock").open("a+") as lock:
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    refused(lambda: host.adapter.apply(plan_file, plan["plan_digest"], proof), "another Nexus maintenance run")
(host.watch / "webhook.secret").unlink()
refused(lambda: host.adapter.apply(plan_file, plan["plan_digest"], proof), "webhook secret file")
host.adapter.username = "someone"
refused(host.adapter.check, "must run as Leon")
host.untouched()

# A watcher that does not come up is rolled back to the plist in use before.
host = Host("broken")
host.broken = True
prepared = host.prepare()
result = host.apply(prepared)
assert result["result"] == "PATCHED_VERIFY_FAILED", result
assert result["changes"][0]["status"] == "failed"
assert any(f["code"] == "ROLLED_BACK" for f in result["findings"]), result
assert host.plist.read_bytes() == host.legacy and host.loaded[0] == "/legacy/python"
host.ctl("record", value=result)
verified = host.core_verify(result["run_id"])
assert verified["result"] == "PATCHED_VERIFY_FAILED", verified

host = Host("install-fails")
host.fail_install = first
result = host.apply(host.prepare())
assert result["result"] == "PATCHED_VERIFY_FAILED", result
assert host.plist.read_bytes() == host.legacy and host.loaded[0] == "/legacy/python"

# An interrupted run resumes with the same proof and records on Core.
host = Host("interrupted")
prepared = host.prepare()
host.interrupt = True
try:
    host.apply(prepared)
    raise AssertionError("not interrupted")
except KeyboardInterrupt:
    pass
assert host.loaded and host.loaded[0] == "/legacy/python" and host.plist.read_bytes() == host.legacy
result = host.apply(prepared)
assert result["result"] == "HEALTHY", result
assert host.plist.with_name(host.plist.name + ".pre-install").read_bytes() == host.legacy
host.ctl("record", value=result)

# A failed upgrade reinstalls the previous commit; .pre-install is never overwritten.
host = Host("upgrade")
assert host.apply(host.prepare())["result"] == "HEALTHY"
good_plist = host.plist.read_bytes()
with (repo / "hosts/nexus/storage-dropout-watch/storage_dropout_watch.py").open("a") as source:
    source.write("# change\n")
second = publish("watcher change")
host.broken = second
prepared = host.prepare()
assert (prepared[0]["changes"][0]["before"], prepared[0]["changes"][0]["after"]) == (first, second)
result = host.apply(prepared)
assert result["result"] == "PATCHED_VERIFY_FAILED", result
assert host.installed() == first and host.plist.read_bytes() == good_plist
assert host.plist.with_name(host.plist.name + ".pre-install").read_bytes() == host.legacy

# Only a commit already on origin/master can be planned.
with (repo / "hosts/nexus/storage-dropout-watch/storage_dropout_watch.py").open("a") as source:
    source.write("# unpublished\n")
git("commit", "-qam", "unpublished")
refused(Host("unpublished").adapter.check, "not on origin/master")
print("storage watcher maintenance tests passed")
PY
