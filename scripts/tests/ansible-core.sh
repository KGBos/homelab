#!/usr/bin/env bash
# Core updates against fake Debian tools: the overdue-update page, and
# ansible/core.yml's check mode, pre-checks, apply, held-back classes and
# verification.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export ANSIBLE_LOCAL_TEMP="$TMP/ansible-local" ANSIBLE_REMOTE_TEMP="$TMP/ansible-remote"
export PYTHONDONTWRITEBYTECODE=1
playbook=1
if ! command -v ansible-playbook >/dev/null; then
  [[ -z "${CI:-}" ]] || { echo "ansible-playbook is missing in CI" >&2; exit 1; }
  echo "playbook tests skipped: ansible-playbook is not installed"
  playbook=0
fi

# Where there is a real apt (CI), its output must parse. Read-only.
if command -v apt-mark >/dev/null; then
  found="$(python3 "$ROOT/hosts/core/systemd/homelab-update-check" plan)"
  echo "real apt parsed: $found" | cut -c1-300
fi

python3 - "$ROOT" "$TMP" "$playbook" <<'PY'
import json, os, pathlib, subprocess, sys, time

root, tmp, playbook = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3] == "1"
CHECKER = root / "hosts/core/systemd/homelab-update-check"
host_name = subprocess.check_output(["hostname", "-s"], text=True).strip()
PENDING = {
    "jq": "jq/stable 1.8 amd64 [upgradable from: 1.7]",
    "libssl3": "libssl3/stable,stable-security 3.5.2 amd64 [upgradable from: 3.5.1]",
    "linux-image-amd64": "linux-image-amd64/stable-security 6.13 amd64 [upgradable from: 6.12]",
    "docker-ce": "docker-ce/trixie 29 amd64 [upgradable from: 28]",
    "tailscale": "tailscale/unknown 1.90 amd64 [upgradable from: 1.88]",
    "samba": "samba/stable 4.23 amd64 [upgradable from: 4.22]",
}

FAKE = r'''#!/usr/bin/env python3
import json, pathlib, sys, time
box = pathlib.Path(__file__).resolve().parent.parent
name, args = pathlib.Path(sys.argv[0]).name, sys.argv[1:]
cfg = json.loads((box / "cfg.json").read_text())
state = json.loads((box / "state.json").read_text()) if (box / "state.json").exists() else {
    "pending": cfg["pending"], "deploys": "active", "unit": "", "enabled": False, "lost": False,
    "starting": False}
def save():
    (box / "state.json").write_text(json.dumps(state))
def changed():
    with (box / "changes.log").open("a") as log:
        log.write(" ".join([name, *args]) + "\n")
if name == "df":
    print("Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/x 1 1 %d 1%% /" % cfg["free_kib"])
elif name == "dpkg":
    print(cfg["audit"], end="")
elif name == "flock":
    sys.exit(cfg["locked"])
elif name == "curl":
    (box / "page.txt").write_text(sys.stdin.read() + "\n" + "\n".join(args))
    changed(); sys.exit(cfg["curl_fails"])
elif name == "apt":
    print("Listing...")
    print("\n".join(state["pending"].values()))
elif name == "apt-mark":
    if args[0] == "showhold":
        print("\n".join(cfg["held"]))
    elif args[0] == "showauto":
        print("jq\nlibssl3")
    else:
        changed()
elif name == "apt-get":
    if args[0] == "-s":
        for item in [a for a in args[4:]] + cfg["drags"]:
            print("Inst %s [1] (2 Debian:13/stable [amd64])" % item)
    else:
        changed(); sys.exit(cfg["update_fails"])
elif name == "systemd-run":
    changed()
    chosen = args[args.index("DPkg::Lock::Timeout=600") + 1:]
    if cfg["apt_fails"]:
        state["unit"] = "failed"
    else:
        state["unit"] = "active"
        for item in chosen:
            state["pending"].pop(item, None)
        state["lost"] = cfg["loses_container"]
        state["starting"] = cfg["stays_starting"]
    if cfg["apt_hangs"]:
        state["unit"] = "activating"
    save()
elif name == "journalctl":
    print("fake apt log")
elif name == "systemctl":
    if args[0] == "list-units":
        wanted = next(a for a in args if a.startswith("--state="))[8:]
        if "activating" in wanted:
            print(cfg["busy"], end="")
        elif wanted == "active":
            print("docker.service loaded active running\ntailscaled.service loaded active running")
            if state["deploys"] == "active":
                print("homelab-git-pull.timer loaded active waiting")
    elif args[0] == "is-active":
        print(state["deploys"])
    elif args[0] == "is-enabled":
        print("enabled" if state["enabled"] else "disabled")
        sys.exit(0 if state["enabled"] else 1)
    elif args[0] == "show":
        if cfg["outage"] and not (box / "down-until").exists():
            (box / "down-until").write_text(str(time.time() + cfg["outage"]))
            print("activating")
        else:
            print(state["unit"])
    else:
        changed()
        if args == ["stop", "homelab-git-pull.timer"]:
            state["deploys"] = "inactive"
        elif args == ["start", "homelab-git-pull.timer"]:
            state["deploys"] = "active"
        elif args[0] == "enable":
            state["enabled"] = True
        save()
elif name == "docker":
    only = args[args.index("--filter") + 1]
    if only == "status=running":
        print("pihole" if state["lost"] else "pihole\nimmich")
    elif only == "health=starting" and state["starting"]:
        print("immich")
elif name == "tailscale":
    print(json.dumps({"BackendState": cfg["tailscale"]} if args[0] == "status" else {"TCP": {"443": {}}}))
'''

# Stands in for ssh: runs the command here, and refuses while the link is "down".
SSH = r'''#!/usr/bin/env python3
import os, pathlib, sys, time
down = pathlib.Path(__file__).resolve().parent.parent / "down-until"
if "-O" in sys.argv:
    sys.exit(0)
if down.exists() and time.time() < float(down.read_text()):
    os._exit(255)
os.execv("/bin/sh", ["/bin/sh", "-c", sys.argv[-1]])
'''

class Box:
    def __init__(self, name, **cfg):
        self.dir = tmp / name
        for sub in ("bin", "units", "state"):
            (self.dir / sub).mkdir(parents=True)
        for tool in ("df", "dpkg", "flock", "curl", "apt", "apt-mark", "apt-get", "systemd-run",
                     "journalctl", "systemctl", "docker", "tailscale"):
            (self.dir / "bin" / tool).write_text(FAKE)
            (self.dir / "bin" / tool).chmod(0o755)
        self.cfg = {"pending": PENDING, "held": ["samba"], "free_kib": 10**8, "audit": "",
                    "locked": 0, "busy": "", "tailscale": "Running", "drags": [], "apt_fails": False,
                    "loses_container": False, "stays_starting": False, "apt_hangs": False, "outage": 0,
                    "update_fails": 0, "curl_fails": 0} | cfg
        (self.dir / "ntfy.env").write_text("export NTFY_SERVER='https://ntfy.invalid'\nNTFY_TOPIC=secret-topic\n")
        (self.dir / "backup.lock").write_text("")
        self.path = f"{self.dir / 'bin'}:{os.path.dirname(sys.executable)}:/usr/bin:/bin"

    def write(self):
        (self.dir / "cfg.json").write_text(json.dumps(self.cfg))

    def changes(self):
        log = self.dir / "changes.log"
        return log.read_text() if log.exists() else ""

    def state(self):
        return json.loads((self.dir / "state.json").read_text())

    def check(self, *args):
        self.write()
        env = {"PATH": self.path, "STATE_DIRECTORY": str(self.dir / "state"),
               "NTFY_ENV": str(self.dir / "ntfy.env")}
        return subprocess.run([sys.executable, str(CHECKER), *args], env=env, text=True, capture_output=True)

    def age(self, days, *names):
        path = self.dir / "state/pending.json"
        data = json.loads(path.read_text())
        for name in names or data["seen"]:
            data["seen"][name]["since"] = int(time.time()) - days * 86400
        path.write_text(json.dumps(data))

    def play(self, *flags, ssh=False, **extra):
        self.write()
        (self.dir / "bin/ssh").write_text(SSH)
        (self.dir / "bin/ssh").chmod(0o755)
        env = {"PATH": self.path, "LC_ALL": "C"}
        values = {"ansible_become": False, "core_env": env, "core_checkout": str(root),
                  "unit_dir": str(self.dir / "units"), "lock_dir": str(self.dir / "lock"),
                  "reboot_required": str(self.dir / "reboot-required"),
                  "busy_locks": [str(self.dir / "backup.lock")], "reconnect_delay": 0,
                  "apt_retries": 2, "apt_delay": 1, "verify_retries": 2, "verify_delay": 1} | extra
        inventory = {"all": {"hosts": {"core": {"ansible_connection": "local", "core_hostname": host_name,
                     "ansible_python_interpreter": "{{ ansible_playbook_python }}"}}}}
        if ssh:
            inventory["all"]["hosts"]["core"] |= {
                "ansible_connection": "ssh", "ansible_ssh_executable": str(self.dir / "bin/ssh"),
                "ansible_ssh_transfer_method": "piped", "ansible_python_interpreter": sys.executable}
        (self.dir / "inventory.json").write_text(json.dumps(inventory))
        done = subprocess.run(["ansible-playbook", "-i", str(self.dir / "inventory.json"),
                               str(root / "ansible/core.yml"), "-e", json.dumps(values), *flags],
                              text=True, capture_output=True)
        return done.returncode, done.stdout + done.stderr

# Classes.
box = Box("plan")
found = json.loads(box.check("plan").stdout)
assert {k: [i["name"] for i in v] for k, v in found.items()} == {
    "held": ["samba"], "reboot": ["linux-image-amd64"], "security": ["libssl3"],
    "docker": ["docker-ce"], "tailscale": ["tailscale"], "ordinary": ["jq"]}, found
box.cfg["pending"] = {"x": "x is upgradable in some new format"}
(box.dir / "state.json").unlink(missing_ok=True)
assert box.check("plan").returncode != 0

# The page: silent until 14 days, then once, again for news or after 7 days.
box = Box("page")
done = box.check()
assert done.returncode == 0 and not (box.dir / "page.txt").exists(), done.stderr
box.age(13)
assert box.check().returncode == 0 and not (box.dir / "page.txt").exists()
box.age(15, "tailscale")
assert box.check().returncode == 0
sent = (box.dir / "page.txt").read_text()
assert "tailscale (1): tailscale" in sent and "jq" not in sent, sent
assert sent.startswith('url = "https://ntfy.invalid/secret-topic"') and sent.count("secret-topic") == 1
assert "secret-topic" not in box.changes()
(box.dir / "page.txt").unlink()
assert box.check().returncode == 0 and not (box.dir / "page.txt").exists()
box.age(15, "jq")
box.cfg["curl_fails"] = 22
assert box.check().returncode != 0   # a page that fails is tried again
box.cfg["curl_fails"] = 0
(box.dir / "page.txt").unlink()
assert box.check().returncode == 0 and "ordinary (1): jq" in (box.dir / "page.txt").read_text()
(box.dir / "page.txt").unlink()
data = json.loads((box.dir / "state/pending.json").read_text())
data["paged"] -= 8 * 86400
(box.dir / "state/pending.json").write_text(json.dumps(data))
assert box.check().returncode == 0 and (box.dir / "page.txt").exists()
# An upgrade restarts the clock; a newer candidate alone does not.
box.age(20)
box.cfg["pending"] = PENDING | {"jq": "jq/stable 1.9 amd64 [upgradable from: 1.8]",
                                "samba": "samba/stable 4.24 amd64 [upgradable from: 4.22]"}
(box.dir / "state.json").unlink(missing_ok=True)
assert box.check().returncode == 0
seen = json.loads((box.dir / "state/pending.json").read_text())["seen"]
assert time.time() - seen["jq"]["since"] < 60 and time.time() - seen["samba"]["since"] > 19 * 86400, seen
box.cfg["update_fails"] = 100
assert box.check().returncode != 0

if not playbook:
    print("homelab-update-check tests passed")
    sys.exit()

# Check mode shows the plan and changes nothing.
box = Box("check")
code, out = box.play("--check", "--diff")
assert code == 0, out
assert '"needs_owner_and_reboot"' in out and "linux-image-amd64" in out, out
assert box.changes() == "" and not list((box.dir / "units").iterdir()) and not (box.dir / "lock").exists(), box.changes()

# Each pre-check, made to fail, stops a real run with nothing changed.
def blocked(name, message, arrange=None, **cfg):
    box = Box(name, **cfg)
    if arrange:
        arrange(box)
    code, out = box.play()
    assert code != 0 and message in out, (name, out)
    assert box.changes() == "", (name, box.changes())

blocked("disk", "GiB free", free_kib=1024)
blocked("lock", "a run is in progress", lambda b: (b.dir / "lock").mkdir())
blocked("reboot", "waiting for a reboot", lambda b: (b.dir / "reboot-required").write_text(""))
blocked("audit", "dpkg --audit reports", audit="half-installed: x")
blocked("busy", "busy:", busy="kopia-core-snapshot.service loaded activating start\n")
blocked("locked", "backup and deploy locks", locked=1)
blocked("down", "Tailscale is NeedsLogin", tailscale="NeedsLogin")
box = Box("checkout")
code, out = box.play(core_checkout=str(box.dir))
assert code != 0 and "does not have homelab-update-check" in out and box.changes() == "", out

# A real run: ordinary then Tailscale; Docker, kernel, security and held stay.
box = Box("apply")
code, out = box.play()
assert code == 0, out
runs = [line for line in box.changes().splitlines() if line.startswith("systemd-run")]
assert len(runs) == 2 and runs[0].endswith(" jq") and runs[1].endswith(" tailscale"), runs
assert set(box.state()["pending"]) == {"libssl3", "linux-image-amd64", "docker-ce", "samba"}
assert box.state()["deploys"] == "active" and box.state()["enabled"]
assert "apt-mark auto jq" in box.changes() and "reboot " not in box.changes()
assert (box.dir / "units/homelab-update-check.timer").exists() and not (box.dir / "lock").exists()
(box.dir / "changes.log").unlink()
code, out = box.play()
assert code == 0 and "systemd-run" not in box.changes() and "daemon-reload" not in box.changes(), out

# Docker only when asked.
box = Box("docker")
code, out = box.play(core_include_docker=True)
assert code == 0 and "docker-ce" not in box.state()["pending"], out

# apt pulling in a kernel stops the run before any upgrade.
box = Box("drags", drags=["linux-image-amd64"])
code, out = box.play()
assert code != 0 and "would also change: linux-image-amd64" in out, out
assert "systemd-run" not in box.changes() and box.state()["deploys"] == "active"

# So does a new dependency that is not pending: kernel, firmware, DKMS, Docker.
for new in ("linux-image-6.99.0-amd64", "firmware-new", "zfs-dkms", "containerd.io"):
    box = Box("new-" + new, drags=[new])
    code, out = box.play()
    assert code != 0 and "would also change: " + new in out and "systemd-run" not in box.changes(), out

# The link drops while apt is being polled: the play waits and finishes.
box = Box("outage", outage=8)
code, out = box.play(ssh=True)
assert (box.dir / "down-until").exists() and code == 0, out
assert box.state()["deploys"] == "active" and not (box.dir / "lock").exists()
assert box.changes().count("systemd-run") == 2 and "Verify services, containers" in out, out

# apt outlives the wait: deploys stay paused, the lock stays, no marks are touched.
box = Box("hangs", apt_hangs=True)
code, out = box.play()
assert code != 0 and "apt is still running on Core" in out and "restore: jq" in out, out
assert box.state()["deploys"] == "inactive" and (box.dir / "lock").exists()
assert "apt-mark auto" not in box.changes() and "stop homelab-core-apt" not in box.changes()

# A container still waiting for its health check is not a pass.
box = Box("starting", stays_starting=True)
code, out = box.play()
assert code != 0 and "still starting: immich" in out, out

# A failed upgrade, or a lost container, fails the run; deploys resume.
box = Box("apt-fails", apt_fails=True)
code, out = box.play()
assert code != 0 and "did not finish cleanly" in out, out
assert box.changes().count("systemd-run") == 1 and "reset-failed" in box.changes()
assert box.state()["deploys"] == "active" and "Verify services, containers" in out
assert not (box.dir / "lock").exists()
box = Box("lost", loses_container=True)
code, out = box.play()
assert code != 0 and "container gone: immich" in out and box.state()["deploys"] == "active", out
print("ansible core tests passed")
PY
