"""Exercise the external updater with a real checkout and disposable SSH keys."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import select
import subprocess
import sys
import tempfile
import unittest


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args], text=True,
                                   env={**os.environ, "GIT_CONFIG_NOSYSTEM": "1",
                                        "GIT_CONFIG_GLOBAL": "/dev/null"}).strip()


# Stop the updater process immediately after real durable writes or checkout.
KILL = """
import os, runpy, signal, sys
sys.argv.pop(0)
boundary = sys.argv.pop(0)
def stop(frame, event, result):
    if event != "return" or frame.f_code.co_filename != sys.argv[0]:
        return
    name = frame.f_code.co_name
    if name == "save":
        phase = "pending" if frame.f_locals["pending"] else "accepted"
    elif name == "git" and frame.f_locals["args"][0] == "merge":
        phase = "checkout"
    else:
        return
    if boundary == "hold" and phase == "pending":
        print("locked", flush=True)
        sys.stdin.readline()
    if phase == boundary:
        os.kill(os.getpid(), signal.SIGKILL)
sys.setprofile(stop)
runpy.run_path(sys.argv[0], run_name="__main__")
"""


class Release(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.dev = self.root / "remote"
        self.core = self.root / "checkout"
        self.script = self.root / "updater"
        shutil.copy(Path(__file__).parents[1] / "core-release.py", self.script)
        self.signer = self.root / "signer"
        self.state = self.root / "release.json"
        for name in ("trusted", "other"):
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                            "-f", self.root / name], check=True)
        public = (self.root / "trusted.pub").read_text().split()
        self.signer.write_text("core " + " ".join(public[:2]) + "\n")
        git(self.root, "init", "-q", "-b", "master", self.dev)
        for key, value in (("user.name", "Fixture"), ("user.email", "test@example.org"),
                           ("gpg.format", "ssh"), ("user.signingkey", self.root / "trusted")):
            git(self.dev, "config", key, value)
        self.seed = self.commit("seed")
        git(self.root, "clone", "-q", self.dev, self.core)
        self.state.write_text(json.dumps({"accepted": [0, None, self.seed], "pending": None}))
        self.target = self.commit("one")
        self.tag("core-1")
        self.command = [str(self.script), "--repo", str(self.core), "--remote", str(self.dev),
                        "--signer", str(self.signer), "--state", str(self.root)]

    def commit(self, text):
        (self.dev / "version").write_text(text)
        git(self.dev, "add", ".")
        git(self.dev, "commit", "-qm", text)
        return git(self.dev, "rev-parse", "HEAD")

    def tag(self, name, target="HEAD"):
        git(self.dev, "tag", "-sf", name, "-m", name, target)

    def snapshot(self):
        return (git(self.core, "rev-parse", "HEAD"), (self.core / "version").read_bytes(),
                self.state.read_bytes() if self.state.exists() else None)

    def tick(self, release="core-1", reject=False, kill=None):
        before = self.snapshot()
        cmd = [sys.executable, "-I"]
        if kill:
            cmd.extend(["-c", KILL, kill])
        result = subprocess.run([*cmd, *self.command, release], capture_output=True, text=True, timeout=15)
        if reject:
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertEqual(before, self.snapshot())
        else:
            self.assertEqual(result.returncode, -signal.SIGKILL if kill else 0, result.stderr)

    def test_pinned_target_and_replay(self):
        later = self.commit("two")
        self.tick()
        self.assertEqual(self.snapshot()[0], self.target)
        before = self.snapshot()
        self.tick()
        self.assertEqual(self.snapshot(), before)
        self.tag("core-2")
        self.tick("core-2")
        self.assertEqual(self.snapshot()[0], later)
        self.tick(reject=True)
        self.commit("three")
        self.tag("core-1")
        self.tick(reject=True)

    def test_signature_and_name(self):
        self.tick("core-2", reject=True)
        git(self.dev, "tag", "core-2")
        self.tick("core-2", reject=True)
        git(self.dev, "tag", "-af", "core-2", "-m", "unsigned")
        self.tick("core-2", reject=True)
        git(self.dev, "update-ref", "refs/tags/core-2", "refs/tags/core-1")
        self.tick("core-2", reject=True)
        git(self.dev, "config", "user.signingkey", self.root / "other")
        self.tag("core-2")
        self.tick("core-2", reject=True)
        self.tick()

    def test_off_branch_and_local_edit(self):
        git(self.dev, "switch", "-qc", "side")
        self.commit("side")
        self.tag("core-2")
        self.tick("core-2", reject=True)
        (self.core / "version").write_text("edit")
        self.tick(reject=True)

    def test_parent_death_during_fetch(self):
        self.check_orphan_lock("reference-transaction")

    def test_parent_death_during_merge(self):
        self.check_orphan_lock("post-merge")

    def check_orphan_lock(self, hook):
        # Only the disposable copy enables a hook to pause real Git mid-command.
        paused = self.root / "paused"
        paused.write_text(self.script.read_text().replace(
            "core.hooksPath=/dev/null", f"core.hooksPath={self.root}"))
        gate = self.root / "gate"
        os.mkfifo(gate)
        script = self.root / hook
        script.write_text(f"""#!/bin/sh
[ "$1" = prepared ] || [ "$1" = 0 ] || exit 0
echo paused >&2
read release < "{gate}"
""")
        script.chmod(0o755)
        cmd = [sys.executable, "-I", paused, *self.command[1:], "core-1"]
        with gate.open("r+b", buffering=0) as pipe, subprocess.Popen(
                cmd, stderr=subprocess.PIPE, bufsize=0, start_new_session=True) as parent:
            try:
                while True:
                    self.assertTrue(select.select([parent.stderr], [], [], 10)[0])
                    line = parent.stderr.readline()
                    self.assertTrue(line, "Git exited before reaching the hook")
                    if line.strip() == b"paused":
                        break
                parent.kill()
                self.assertEqual(parent.wait(timeout=5), -signal.SIGKILL)
                with (self.root / "lock").open("a") as lock:
                    with self.assertRaises(BlockingIOError):
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.tick(reject=True)
            finally:
                script.unlink()
                pipe.write(b"resume\n")
                # Git inherits stderr. EOF confirms the orphan has closed it.
                if not select.select([parent.stderr], [], [], 10)[0]:
                    os.killpg(parent.pid, signal.SIGKILL)
                    self.fail("Git did not exit")
                parent.stderr.read()
        self.tick()
        self.assertEqual(self.snapshot()[0], self.target)

    def test_concurrent_ticks(self):
        cmd = [sys.executable, "-I", "-c", KILL, "hold", *self.command, "core-1"]
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as first:
            try:
                self.assertTrue(select.select([first.stdout], [], [], 10)[0])
                self.assertEqual(first.stdout.readline().strip(), "locked")
                self.tick(reject=True)
            finally:
                first.communicate(input="resume\n", timeout=10)
            self.assertEqual(first.returncode, 0)
        self.assertEqual(self.snapshot()[0], self.target)

    def test_invalid_state(self):
        self.state.write_text("{}")
        self.tick(reject=True)
        self.state.unlink()
        self.tick(reject=True)

    def test_recovery(self):
        for number, phase in enumerate(("pending", "checkout", "accepted"), 1):
            with self.subTest(phase=phase):
                name = f"core-{number}"
                if number > 1:
                    self.commit(phase)
                    self.tag(name)
                self.tick(name, kill=phase)
                self.tick(name)
                record = json.loads(self.state.read_text())
                self.assertIsNone(record["pending"])
                self.assertEqual(record["accepted"], [number, git(self.dev, "rev-parse", name),
                                                       git(self.dev, "rev-parse", "HEAD")])
                self.assertEqual(self.snapshot()[0], record["accepted"][2])

    def test_interrupted_edit(self):
        self.tick(kill="pending")
        (self.core / "version").write_text("keep this change")
        self.tick(reject=True)
        self.assertEqual(self.snapshot()[1], b"keep this change")

    def test_hooks_and_candidate_files(self):
        marker = self.root / "ran"
        for script in (self.core / ".git/hooks/post-merge", self.dev / "updater"):
            script.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            script.chmod(0o755)
        (self.dev / "signer").write_text("untrusted")
        trusted = self.signer.read_bytes()
        self.commit("scripts")
        self.tag("core-2")
        self.tick("core-2")
        self.assertFalse(marker.exists())
        self.assertEqual(trusted, self.signer.read_bytes())

    def test_pending_reverified(self):
        self.tick(kill="checkout")
        self.commit("retarget")
        self.tag("core-1")
        self.tick(reject=True)
        self.assertEqual(json.loads(self.state.read_text())["accepted"][2], self.seed)


if __name__ == "__main__":
    unittest.main()
