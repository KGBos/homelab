#!/usr/bin/env bash
# Runs the Nexus Ansible trial against a throwaway home and fake macOS tools:
# check mode and every failing pre-check change nothing; apply, rollback and a
# watcher that does not start behave as the README says.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
if ! command -v ansible-playbook >/dev/null; then
  [[ -z "${CI:-}" ]] || { echo "ansible-playbook is missing in CI" >&2; exit 1; }
  echo "skipped: ansible-playbook is not installed"
  exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export ANSIBLE_LOCAL_TEMP="$TMP/ansible-local" ANSIBLE_REMOTE_TEMP="$TMP/ansible-remote"
export PYTHONDONTWRITEBYTECODE=1

python3 - "$ROOT" "$TMP" <<'PY'
import hashlib, json, os, pathlib, plistlib, subprocess, sys, textwrap

root, tmp = map(pathlib.Path, sys.argv[1:])
URL = "https://hooks.example.invalid/route/abc?x=1&y=2"
LABEL = "com.leon.storage-dropout-watch"
commit = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
host_name = subprocess.check_output(["hostname", "-s"], text=True).strip()

FAKE = r'''#!/usr/bin/env python3
import json, os, pathlib, plistlib, sys
box = pathlib.Path(__file__).resolve().parent.parent
home, name, args = box / "home", pathlib.Path(sys.argv[0]).name, sys.argv[1:]
cfg = json.loads((box / "cfg.json").read_text())
job = box / "job.json"
def beat():
    if job.exists() and not cfg["hung"] and not (cfg["broken"] and "uv/tools" in json.loads(job.read_text())[0]):
        (home / ".state/storage-dropout-watch/latest.json").write_text("{}")
def changed():
    with (box / "changes.log").open("a") as log:
        log.write(" ".join([name, *args]) + "\n")
if name == "df":
    print("Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/x 1 1 %d 1%% /" % cfg["free_kib"])
elif name == "ioreg":
    print('    "HIDIdleTime" = %d' % cfg["idle_ns"])
elif name == "tmutil":
    print("Backup session status:\n{\n    Running = %d;\n}" % cfg["backup"])
elif name == "plutil":
    path = pathlib.Path(args[-1])
    try:
        value = plistlib.loads(path.read_bytes())
    except Exception:
        sys.exit("unreadable plist")
    if args[0] == "-extract":
        if args[1] not in value:
            sys.exit("No value at that key path or invalid key path: " + args[1])
        found = value[args[1]]
        print(len(found) if args[2] == "raw" else json.dumps(found))
elif name == "launchctl":
    if args[0] == "print":
        if not job.exists():
            sys.exit(113)
        beat()
        print("\tstate = running\n\tpid = 42")
    elif args[0] == "bootout":
        changed(); job.unlink(missing_ok=True)
    else:
        changed()
        argv = plistlib.loads(pathlib.Path(args[-1]).read_bytes())["ProgramArguments"]
        job.write_text(json.dumps(argv))
        beat()
elif name == "ps":
    argv = json.loads(job.read_text()) if job.exists() else []
    if argv[:1] == ["/legacy/python"]:
        argv[0] = "/framework/Python"   # a framework Python re-executes itself
    print(" ".join(argv))
elif name == "uv":
    if args == ["--version"]:
        sys.exit(cfg["no_uv"])
    elif cfg["uv_fails"] and cfg["uv_fails"] in args[-1]:
        changed(); sys.exit(1)
    else:
        changed()
        tool = home / ".local/share/uv/tools/storage-dropout-watch"
        info = tool / "lib/python3.13/site-packages/x.dist-info"
        info.mkdir(parents=True, exist_ok=True)
        (info / "direct_url.json").write_text(json.dumps(
            {"vcs_info": {"commit_id": args[-1].split("@")[1].split("#")[0]}}))
        (tool / "bin").mkdir(exist_ok=True)
        (tool / "bin/python").write_text("")
elif name == "brew":
    upgraded = box / "upgraded"
    if args[0] == "update":
        changed()
    elif args[0] == "upgrade":
        changed(); upgraded.write_text("")
        if cfg["brew_fails"]:
            sys.exit(1)
    elif args[0] == "outdated" and not upgraded.exists():
        print("jq")
    elif args[0] == "doctor":
        print("Warning: something harmless", file=sys.stderr); sys.exit(1)
'''

class Box:
    def __init__(self, name):
        self.dir = tmp / name
        self.home = self.dir / "home"
        self.watch = self.home / ".state/storage-dropout-watch"
        self.plist = self.home / f"Library/LaunchAgents/{LABEL}.plist"
        for path in (self.dir / "bin", self.watch, self.plist.parent, self.home / "tools", self.home / "src"):
            path.mkdir(parents=True, exist_ok=True)
        for tool in ("df", "ioreg", "tmutil", "plutil", "launchctl", "ps", "uv", "brew"):
            (self.dir / "bin" / tool).write_text(FAKE)
            (self.dir / "bin" / tool).chmod(0o755)
        (self.home / "src/watch.py").write_text("legacy\n")
        self.link = self.home / "tools/watch.py"
        self.link.symlink_to(self.home / "src/watch.py")
        args = ["/legacy/python", str(self.link), "--webhook-url", URL]
        self.legacy = plistlib.dumps({"Label": LABEL, "ProgramArguments": args})
        self.plist.write_bytes(self.legacy)
        (self.dir / "job.json").write_text(json.dumps(args))
        (self.watch / "latest.json").write_text("{}")
        os.utime(self.watch / "latest.json", (0, 0))
        self.cfg = {"free_kib": 10**8, "idle_ns": 10**13, "backup": 0, "broken": False,
                    "hung": False, "no_uv": 0, "uv_fails": "", "brew_fails": False}
        self.index = self.dir / "index.plist"
        self.index.write_bytes(plistlib.dumps({"ProductPaths": {}}))
        variables = {"nexus_hostname": host_name, "nexus_home": str(self.home),
                     "ansible_connection": "local", "ansible_python_interpreter": "{{ ansible_playbook_python }}"}
        (self.dir / "inventory.json").write_text(json.dumps({"all": {"hosts": {"nexus": variables}}}))

    def play(self, name="nexus.yml", *flags):
        (self.dir / "cfg.json").write_text(json.dumps(self.cfg))
        extra = {f"{t}_bin": str(self.dir / "bin" / t) for t in
                 ("df", "ioreg", "tmutil", "plutil", "launchctl", "ps", "uv", "brew")}
        extra |= {"update_index": str(self.index), "watcher_commit": commit,
                  "verify_retries": 2, "verify_delay": 1, "settle_seconds": 0}
        done = subprocess.run(["ansible-playbook", "-i", str(self.dir / "inventory.json"),
                               str(root / "ansible" / name), "-e", json.dumps(extra), *flags],
                              text=True, capture_output=True)
        output = done.stdout + done.stderr
        assert "hooks.example" not in output, "webhook URL was printed"
        return done.returncode, output

    def changes(self):
        log = self.dir / "changes.log"
        return log.read_text() if log.exists() else ""

    def snapshot(self):
        return {str(p.relative_to(self.home)): os.readlink(p) if p.is_symlink() else
                hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "dir"
                for p in sorted(self.home.rglob("*"))}

# Check mode changes nothing and says what would change.
box = Box("check")
before = box.snapshot()
code, out = box.play("nexus.yml", "--check", "--diff")
assert code == 0, out
assert '"change_needed": true' in out and "jq" in out, out
assert box.snapshot() == before and box.changes() == "", box.changes()

# Each pre-check, made to fail, stops a real run with nothing changed.
def blocked(name, arrange, message):
    box = Box(name)
    arrange(box)
    before = box.snapshot()
    code, out = box.play()
    assert code != 0 and message in out, (name, out)
    assert box.snapshot() == before and box.changes() == "", (name, box.changes())

blocked("no-uv", lambda b: b.cfg.update(no_uv=1), "Pre-check, uv runs")
blocked("lock", lambda b: (b.home / ".state/nexus-ansible.lock").mkdir(), "a run is in progress")
blocked("disk", lambda b: b.cfg.update(free_kib=1024), "GiB free")
blocked("staged", lambda b: b.index.write_bytes(plistlib.dumps({"InstallAtLogout": ["x"]})),
        "staged for restart")
blocked("unreadable", lambda b: b.index.write_text("not a plist"), "unreadable plist")
blocked("input", lambda b: b.cfg.update(idle_ns=10**9), "had input")
blocked("backup", lambda b: b.cfg.update(backup=1), "Time Machine backup")

# Apply, an unchanged second run, then rollback.
box = Box("apply")
code, out = box.play()
assert code == 0, out
argv = plistlib.loads(box.plist.read_bytes())["ProgramArguments"]
assert argv[0].endswith("uv/tools/storage-dropout-watch/bin/python") and URL in argv, argv
assert "brew upgrade --formula" in box.changes()
assert not (box.home / ".state/nexus-ansible.lock").exists()
saved = (box.watch / "ansible-rollback/saved.json").read_text()
(box.dir / "changes.log").unlink()
code, out = box.play()
assert code == 0 and '"change_needed": false' in out, out
assert "uv " not in box.changes() and "launchctl" not in box.changes(), box.changes()
assert (box.watch / "ansible-rollback/saved.json").read_text() == saved
assert box.plist.stat().st_mode & 0o777 == 0o600
# An unchanged run still fails on a watcher that stopped writing.
box.cfg["hung"] = True
os.utime(box.watch / "latest.json", (0, 0))
(box.dir / "changes.log").unlink(missing_ok=True)
code, out = box.play()
assert code != 0 and '"change_needed": false' in out and box.changes() == "", out
box.cfg["hung"] = False
# A rerun after a killed run (new plist, old process) keeps the original save.
(box.dir / "job.json").write_text(json.dumps(plistlib.loads(box.legacy)["ProgramArguments"]))
code, out = box.play()
assert code == 0, out
assert (box.watch / "ansible-rollback/saved.json").read_text() == saved
assert (box.watch / f"ansible-rollback/{LABEL}.plist").read_bytes() == box.legacy
box.link.unlink()
code, out = box.play("nexus-rollback.yml")
assert code == 0, out
assert box.plist.read_bytes() == box.legacy and os.readlink(box.link) == str(box.home / "src/watch.py")
assert json.loads((box.dir / "job.json").read_text())[0] == "/legacy/python"

# A watcher that never writes is restored automatically; Homebrew is not touched.
box = Box("broken")
box.cfg["broken"] = True
code, out = box.play()
assert code != 0 and "the previous watcher was restored" in out, out
assert box.plist.read_bytes() == box.legacy
assert json.loads((box.dir / "job.json").read_text())[0] == "/legacy/python"
assert "brew" not in box.changes() and not (box.home / ".state/nexus-ansible.lock").exists()

# A reinstall that fails does not stop the files and job from being restored.
box = Box("reinstall")
code, out = box.play()
assert code == 0, out
good = box.plist.read_bytes()
info = next(box.home.rglob("direct_url.json"))
info.write_text(json.dumps({"vcs_info": {"commit_id": "1" * 40}}))
box.cfg.update(broken=True, uv_fails="1" * 40)
(box.dir / "changes.log").unlink()
code, out = box.play()
assert code != 0 and "reinstalling" in out, out
assert box.plist.read_bytes() == good and box.changes().count("launchctl bootstrap") == 2, box.changes()

# The watcher is checked again even when Homebrew fails.
box = Box("brew-fails")
box.cfg["brew_fails"] = True
code, out = box.play()
assert code != 0 and out.count("TASK [Verify the watcher runs and writes fresh state]") == 3, out
assert not (box.home / ".state/nexus-ansible.lock").exists()
print("ansible nexus trial tests passed")
PY
