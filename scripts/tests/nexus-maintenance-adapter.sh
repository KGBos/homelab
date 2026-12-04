#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
python3 - "$ROOT" "$TMP" <<'PY'
import datetime as dt
import importlib.util, json, pathlib, shutil, subprocess, sys, uuid, hashlib, contextlib
root, tmp = map(pathlib.Path, sys.argv[1:])
spec = importlib.util.spec_from_file_location(
    "nexus_adapter", root / "hosts/nexus/maintenance/maintenance-adapter.py")
adapter_module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = adapter_module
spec.loader.exec_module(adapter_module)
def test_policy_snapshot(root_path):
    policy = json.loads((root_path / "config/host-maintenance.json").read_text())
    revision = subprocess.run(["git", "log", "-1", "--format=%H", "--",
                              "config/host-maintenance.json"], cwd=root_path,
                             text=True, capture_output=True, check=True).stdout.strip()
    policy["hosts"]["nexus"]["identity"]["tailscale_self_id_sha256"] = hashlib.sha256(
        b"nexus-test-node-id").hexdigest()
    return policy, revision
adapter_module.policy_snapshot = test_policy_snapshot
real_assert_clean_worktree = adapter_module.assert_clean_worktree
adapter_module.assert_clean_worktree = lambda _root: None

# Any edited runtime source makes the adapter refuse to run from that checkout.
clean_root = tmp / "clean-checkout"
clean_root.mkdir()
subprocess.run(["git", "init", "-q"], cwd=clean_root, check=True)
runtime_file = clean_root / "hosts/nexus/maintenance/maintenance-adapter.py"
runtime_file.parent.mkdir(parents=True)
runtime_file.write_text("committed adapter\n")
subprocess.run(["git", "add", "hosts/nexus/maintenance/maintenance-adapter.py"],
               cwd=clean_root, check=True)
subprocess.run(["git", "-c", "user.name=Adapter Test", "-c", "user.email=adapter-test@example.invalid",
                "commit", "-qm", "baseline"], cwd=clean_root, check=True)
real_assert_clean_worktree(clean_root)
runtime_file.write_text("unreviewed adapter change\n")
try:
    real_assert_clean_worktree(clean_root)
    raise AssertionError("adapter accepted a dirty runtime source tree")
except RuntimeError as exc:
    assert "uncommitted or untracked changes" in str(exc)
sys.path.insert(0, str(root / "scripts"))
import importlib.util as iu
from importlib.machinery import SourceFileLoader
ctl_spec = iu.spec_from_loader("maintenance_controller", SourceFileLoader(
    "maintenance_controller", str(root / "scripts/host-maintenance-controller")))
ctl = iu.module_from_spec(ctl_spec); sys.modules[ctl_spec.name] = ctl; ctl_spec.loader.exec_module(ctl)

class FakeRunner:
    def __init__(self, idle_ns=1_000_000_000_000, tailscale_ok=True, smb_ok=True,
        fail_artifact=None, tailscale_hostname="nexus", tailscale_id="nexus-test-node-id",
                 smb_source="//leon@core.example.ts.net/Vault", smb_connected=True,
                 missing_sources=False, source_overrides=None, software_updates=True,
                 self_updating=(), interrupt_after=None):
        self.idle_ns = idle_ns
        self.tailscale_ok = tailscale_ok
        self.smb_ok = smb_ok
        self.fail_artifact = fail_artifact
        self.interrupt_after = interrupt_after
        self.tailscale_hostname = tailscale_hostname
        self.tailscale_id = tailscale_id
        self.smb_source = smb_source
        self.smb_connected = smb_connected
        self.software_updates = software_updates
        self.self_updating = set(self_updating)
        self.pending = {
            "formulae": [{"name": "yt-dlp", "installed_versions": ["1.0", "1.1"], "current_version": "2.0"}],
            "casks": [{"name": "google-chrome", "installed": "3.0", "current": "4.0"}],
        }
        # Real `brew info --json=v2 --installed` identifies a cask by `token`;
        # its `name` is an array of display names. A string `name` here would let
        # a token/name mix-up pass unnoticed, which is exactly what happened.
        self.installed = {
            "formulae": [{"name": "yt-dlp", "tap": "homebrew/core"}],
            "casks": [{"token": "google-chrome", "name": ["Google Chrome"],
                       "tap": "homebrew/cask"}],
        }
        for kind, source in (source_overrides or {}).items():
            for row in self.installed[kind]:
                row["tap"] = source
        if missing_sources:
            for rows in self.installed.values():
                for row in rows:
                    row.pop("tap")
        self.calls = []
        self.brew_auto_update_settings = []
    def __call__(self, argv, **kwargs):
        argv = list(map(str, argv)); self.calls.append(argv)
        if argv[0] == "/brew":
            self.brew_auto_update_settings.append(
                (argv[1:], kwargs.get("env", {}).get("HOMEBREW_NO_AUTO_UPDATE")))
        if argv[0] == "/brew" and argv[1:3] == ["outdated", "--json=v2"]:
            value = {"formulae": self.pending["formulae"], "casks": self.pending["casks"]}
            return subprocess.CompletedProcess(argv, 0, json.dumps(value), "")
        if argv[0] == "/brew" and argv[1:] == ["info", "--json=v2", "--installed"]:
            return subprocess.CompletedProcess(argv, 0, json.dumps(self.installed), "")
        if argv[0] == "/softwareupdate":
            output = ("Software Update found the following:\n* Label: macOS Update\n"
                      if self.software_updates else "Software Update found the following:\n")
            return subprocess.CompletedProcess(argv, 0, output, "")
        if argv[0] == "/ioreg":
            return subprocess.CompletedProcess(argv, 0, f'    "HIDIdleTime" = {self.idle_ns}\n', "")
        if argv[0] == "/tailscale":
            if argv[1:] == ["status", "--json"]:
                value = {"Self": {"HostName": self.tailscale_hostname, "ID": self.tailscale_id},
                         "MagicDNSSuffix": "example.ts.net"}
                return subprocess.CompletedProcess(argv, 0, json.dumps(value), "")
            out = "pong from core via DERP(test) in 1ms\n" if self.tailscale_ok else "no route\n"
            return subprocess.CompletedProcess(argv, 0 if self.tailscale_ok else 1, out, "")
        if argv[0] == "/mount":
            out = f"{self.smb_source} on /Volumes/Vault (smbfs, nodev, nosuid)\n" if self.smb_ok else ""
            return subprocess.CompletedProcess(argv, 0, out, "")
        if argv[0] == "/brew" and argv[1] == "upgrade":
            package = argv[3]
            artifact = package.rsplit("/", 1)[-1]
            if artifact == self.fail_artifact:
                return subprocess.CompletedProcess(argv, 1, "", "failure details may be private")
            kind = "formulae" if argv[2] == "--formula" else "casks"
            current = next(row for row in self.pending[kind] if row["name"] == artifact)
            approved_version = current.get("current_version") or current["current"]
            identity = "name" if kind == "formulae" else "token"
            for row in self.installed[kind]:
                if row[identity] == artifact:
                    row["installed"] = ([{"version": approved_version}] if kind == "formulae" else approved_version)
            self.pending[kind] = [row for row in self.pending[kind] if row["name"] != artifact]
            if artifact == self.interrupt_after:
                raise KeyboardInterrupt
            return subprocess.CompletedProcess(argv, 0, "", "")
        if argv[0] == "/brew" and argv[1:4] == ["info", "--json=v2", "--cask"]:
            casks = [{"token": name,
                      "auto_updates": name in self.self_updating,
                      "artifacts": [{"app": [f"{name}.app"],
                                     "target": f"/Applications/{name}.app"}]}
                     for name in argv[4:]]
            return subprocess.CompletedProcess(argv, 0, json.dumps({"casks": casks}), "")
        raise AssertionError(f"unexpected command: {argv}")

def make_adapter(fake=None, name="runtime", denied_marker=None, disk_free=100 * 1024**3,
                 process_probe=None, window_probe=None):
    fake = fake or FakeRunner()
    work = tmp / name
    marker = denied_marker or (tmp / name / "maintenance-denied")
    def fake_share_probe(_path):
        if not fake.smb_connected:
            raise OSError("disconnected")
        return contextlib.nullcontext(iter(()))
    adapter = adapter_module.NexusAdapter(root=root, runner=fake, system="Darwin",
        username="leon", brew="/brew", softwareupdate="/softwareupdate", state_dir=work,
        denied_marker=marker, helix_mount=pathlib.Path("/Volumes/Vault"),
        disk_probe=lambda _path: shutil._ntuple_diskusage(200 * 1024**3, 100 * 1024**3, disk_free),
        idle_probe=["/ioreg"], tailscale="/tailscale", mount_command="/mount",
        share_probe=fake_share_probe,
        process_probe=process_probe or (lambda: []),
        window_probe=window_probe or (lambda: {}))
    return adapter, fake, work, marker

core_state = tmp / "core"
handoff = tmp / "handoff"
handoff.mkdir(mode=0o700)

def core(*args):
    output = subprocess.run([sys.executable, str(root / "scripts/host-maintenance-controller"),
                             "--state-dir", str(core_state), *map(str, args)],
                            capture_output=True, text=True)
    assert output.returncode == 0, (args, output.stderr, output.stdout)
    return output.stdout

def record(value):
    path = tmp / "core-record.json"
    path.write_text(json.dumps(value))
    core("record", path)

def prepare(adapter, check=None):
    check = adapter.check() if check is None else check
    return check, adapter.plan(check["run_id"])

def authorize(check, plan):
    record(check)
    record(plan)
    args = ("--host", "nexus", "--run-id", plan["run_id"])
    issue = handoff / (plan["run_id"] + ".issued.json")
    proof = handoff / (plan["run_id"] + ".begun.json")
    for path, command in ((issue, "authorize-apply"), (proof, "begin-apply")):
        path.touch(mode=0o600)
        path.write_text(core(command, *args))
    return issue, proof

adapter, fake, work, marker = make_adapter()
check = adapter.check()
ctl.validate_result(check)
assert check["phase"] == "check" and check["plan_digest"] is None
assert check["result"] == "UPDATE_AVAILABLE"

plan = adapter.plan(check['run_id'])
ctl.validate_result(plan)
assert plan["phase"] == "plan" and len(plan["plan_digest"]) == 64
assert oct((work / f"{plan['run_id']}.plan.json").stat().st_mode & 0o777) == "0o600"
assert {change["artifact"] for change in plan["changes"]} == {"yt-dlp", "google-chrome", "macos-updates"}
assert {change["artifact"]: change["owner"] for change in plan["changes"]} == {
    "yt-dlp": "host-maintenance", "google-chrome": "host-maintenance",
    "macos-updates": "host-maintenance",
}
assert {change["artifact"]: change["source"] for change in plan["changes"]} == {
    "yt-dlp": "homebrew/core", "google-chrome": "homebrew/cask",
    "macos-updates": "Apple:softwareupdate",
}
assert all(value == "1" for _argv, value in fake.brew_auto_update_settings)
macos = next(change for change in plan["changes"] if change["artifact"] == "macos-updates")
assert macos["action"] == "review-plan-only" and macos["rollback"] == "none"
assert not any("install" in call for call in fake.calls)

unclassified, _, _, _ = make_adapter(fake=FakeRunner(missing_sources=True), name="unclassified")
unclassified_check = unclassified.check()
ctl.validate_result(unclassified_check)
assert unclassified_check["result"] == "UPDATE_AVAILABLE"
unclassified_plan_check, unclassified_plan = prepare(unclassified)
ctl.validate_result(unclassified_plan)
assert [change["artifact"] for change in unclassified_plan["changes"]] == ["macos-updates"]
assert unclassified_plan["result"] == "UPDATE_AVAILABLE"
finding = next(row for row in unclassified_plan["findings"]
               if row["code"] == "HOMEBREW_SOURCE_UNCLASSIFIED")
assert "2 Homebrew package update(s)" in finding["message"]
assert "yt-dlp" not in finding["message"] and "google-chrome" not in finding["message"]

unapproved, _, _, _ = make_adapter(
    fake=FakeRunner(source_overrides={"formulae": "third-party/custom"}), name="unapproved")
unapproved_plan_check, unapproved_plan = prepare(unapproved)
ctl.validate_result(unapproved_plan)
assert {change["artifact"] for change in unapproved_plan["changes"]} == {
    "google-chrome", "macos-updates"}
assert {change["artifact"]: change["source"] for change in unapproved_plan["changes"]} == {
    "google-chrome": "homebrew/cask", "macos-updates": "Apple:softwareupdate"}
unapproved_finding = next(row for row in unapproved_plan["findings"]
                          if row["code"] == "HOMEBREW_SOURCE_UNCLASSIFIED")
assert "1 Homebrew package update(s)" in unapproved_finding["message"]
assert "third-party/custom" not in unapproved_finding["message"]

plan_path = tmp / "plan.json"; plan_path.write_text(json.dumps(plan))
# Each configured Nexus eligibility blocker fails closed before a run is accepted.
for label, kwargs in (
    ("low-disk", {"disk_free": 1 * 1024**3}),
    ("denied-marker", {}),
    ("active-session", {"fake": FakeRunner(idle_ns=30_000_000_000)}),
):
    blocked, blocked_fake, blocked_work, blocked_marker = make_adapter(name=label, **kwargs)
    if label == "denied-marker":
        blocked_marker.parent.mkdir(parents=True, exist_ok=True)
        blocked_marker.touch()
    blocked_plan_check, blocked_plan = prepare(blocked)
    blocked_path = tmp / f"{label}-plan.json"; blocked_path.write_text(json.dumps(blocked_plan))
    _, proof = authorize(blocked_plan_check, blocked_plan)
    blocked_result = blocked.apply(blocked_path, approval_digest=blocked_plan["plan_digest"], authorization=proof)
    ctl.validate_result(blocked_result)
    assert blocked_result["result"] == "DEFERRED_IN_USE", label
    assert blocked_result["finished_at"] is not None
    assert not any(call[:2] == ["/brew", "upgrade"] for call in blocked_fake.calls), label
    assert not (blocked_work / f"{plan['run_id']}.progress.json").exists(), label
    failed_gates = {row["check"] for row in blocked_result["verification"] if row["status"] == "fail"}
    expected_gate = {"low-disk": "eligibility-disk-space",
                     "denied-marker": "eligibility-maintenance-denied-marker",
                     "active-session": "eligibility-active-interactive-session"}[label]
    assert expected_gate in failed_gates, (label, failed_gates)

try:
    adapter.apply(plan_path, approval_digest="0" * 64)
    raise AssertionError("apply accepted an unreviewed digest")
except RuntimeError as exc:
    assert "does not match this plan" in str(exc)

try:
    adapter.apply(plan_path, approval_digest=None)
    raise AssertionError("apply did not require explicit approval")
except RuntimeError as exc:
    assert "--approve-plan with the exact reviewed SHA-256 digest" in str(exc)

tampered = json.loads(json.dumps(plan))
tampered["changes"][0]["after"] = "unreviewed-version"
tampered["plan_digest"] = adapter_module.plan_digest(tampered["changes"])
tampered_path = tmp / "tampered-plan.json"; tampered_path.write_text(json.dumps(tampered))
try:
    adapter.apply(tampered_path, approval_digest=tampered["plan_digest"])
    raise AssertionError("apply accepted a newly digested plan that was never persisted")
except RuntimeError as exc:
    assert "differs from the persisted Nexus plan" in str(exc)

try:
    adapter.apply(plan_path, approval_digest=plan["plan_digest"])
except RuntimeError as exc:
    missing_authorization = str(exc)
else:
    missing_authorization = ""
unauthorized_calls = [call for call in fake.calls if call[:2] == ["/brew", "upgrade"]]
assert not unauthorized_calls, unauthorized_calls
assert "APPLY_NOT_AUTHORIZED" in missing_authorization, missing_authorization

issue, proof = authorize(check, plan)
auth = json.loads(proof.read_text())
expired = {**auth, "authorized_at": "2020-01-01T00:00:00Z",
           "consumed_at": "2020-01-01T00:01:00Z", "expires_at": "2020-01-01T00:15:00Z"}

def proof_variant(name, value):
    path = handoff / name
    path.touch(mode=0o600)
    path.write_text(json.dumps(value))
    return path

def assert_denied(adapter, fake, plan, path, authorization, code="APPLY_NOT_AUTHORIZED"):
    calls = len([call for call in fake.calls if call[:2] == ["/brew", "upgrade"]])
    try:
        adapter.apply(path, approval_digest=plan["plan_digest"], authorization=authorization)
    except RuntimeError as exc:
        assert code in str(exc), exc
    else:
        raise AssertionError(f"expected {code}")
    assert len([call for call in fake.calls if call[:2] == ["/brew", "upgrade"]]) == calls

malformed = proof_variant("malformed", [])
malformed.write_text("{")
for invalid in (issue, malformed, *(proof_variant(k, {**auth, k: v}) for k, v in (
    ("host", "liteflix-server"), ("run_id", str(uuid.uuid4())),
    ("plan_digest", "0" * 64), ("policy_revision", "0" * 40),
))):
    assert_denied(adapter, fake, plan, plan_path, invalid)
assert_denied(adapter, fake, plan, plan_path, proof_variant("expired", expired),
              "APPLY_AUTHORIZATION_EXPIRED")
assert not list(work.glob("*.approval.json")) and not list(work.glob("*.progress.json"))
applied = adapter.apply(plan_path, approval_digest=plan["plan_digest"], authorization=proof)
record(applied)
assert not (core_state / "authorizations" / "nexus" / f"{plan['run_id']}.json").exists()
assert json.loads((core_state / "runs" / "nexus" / f"{plan['run_id']}.json").read_text())["phase"] == "apply"
ctl.validate_result(applied)
assert applied["phase"] == "apply" and applied["result"] == "HEALTHY", applied
assert sum(call[:3] == ["/brew", "upgrade", "--formula"] for call in fake.calls) == 1
assert sum(call[:3] == ["/brew", "upgrade", "--cask"] for call in fake.calls) == 1
assert not any(call[0] == "/softwareupdate" and "--install" in call for call in fake.calls)
assert all(value == "1" for _argv, value in fake.brew_auto_update_settings)
assert {tuple(call) for call in fake.calls if call[:2] == ["/brew", "upgrade"]} == {
    ("/brew", "upgrade", "--formula", "homebrew/core/yt-dlp"),
    ("/brew", "upgrade", "--cask", "homebrew/cask/google-chrome"),
}
assert (work / f"{plan['run_id']}.json").exists()
assert oct((work / f"{plan['run_id']}.json").stat().st_mode & 0o777) == "0o600"
approval = json.loads((work / f"{plan['run_id']}.approval.json").read_text())
assert approval["authorization"]["plan_digest"] == plan["plan_digest"]

replayed = adapter.apply(plan_path, approval_digest=plan["plan_digest"])
ctl.validate_result(replayed)
assert replayed == applied

# A failure after one successful package leaves schema-valid progress and resumes
# the exact same run without repeating the completed cask.
resume_adapter, resume_fake, resume_work, _ = make_adapter(
    FakeRunner(fail_artifact="yt-dlp"), name="resume")
resume_plan_check, resume_plan = prepare(resume_adapter)
resume_path = tmp / "resume-plan.json"; resume_path.write_text(json.dumps(resume_plan))
_, resume_proof = authorize(resume_plan_check, resume_plan)
partial = resume_adapter.apply(resume_path, approval_digest=resume_plan["plan_digest"], authorization=resume_proof)
ctl.validate_result(partial)
assert partial["result"] == "PATCHED_VERIFY_FAILED"
assert partial["finished_at"] is not None
state = json.loads((resume_work / f"{resume_plan['run_id']}.progress.json").read_text())
assert state["status"] == "running" and "failed" in state["item_statuses"]
assert (resume_work / f"{resume_plan['run_id']}.json").exists()
ctl.validate_result(json.loads((resume_work / f"{resume_plan['run_id']}.json").read_text()))
resume_fake.fail_artifact = None
assert_denied(resume_adapter, resume_fake, resume_plan, resume_path, None)
resume_auth = json.loads(resume_proof.read_text())
assert_denied(resume_adapter, resume_fake, resume_plan, resume_path,
              proof_variant("other-start", {**resume_auth, "consumed_at": resume_auth["authorized_at"]}))
receipt = resume_work / f"{resume_plan['run_id']}.approval.json"
saved_receipt = receipt.read_text()
receipt.write_text(json.dumps({"plan_digest": resume_plan["plan_digest"]}))
assert_denied(resume_adapter, resume_fake, resume_plan, resume_path, resume_proof)
receipt.write_text(saved_receipt)
resume_fake.pending["formulae"][0]["current_version"] = "9.0"
assert_denied(resume_adapter, resume_fake, resume_plan, resume_path, resume_proof, "STALE_PLAN")
resume_fake.pending["formulae"][0]["current_version"] = "2.0"
# Advance only the adapter's first-start clock and retain Core's original output.
import lib.maintenance_protocol as protocol
real_datetime = dt.datetime
class FutureClock(real_datetime):
    @classmethod
    def now(cls, tz=None):
        return real_datetime.now(tz) + dt.timedelta(minutes=16)
protocol.datetime = FutureClock
try:
    resumed = resume_adapter.apply(resume_path, approval_digest=resume_plan["plan_digest"], authorization=resume_proof)
finally:
    protocol.datetime = real_datetime
record(resumed)
assert resume_adapter.apply(resume_path, approval_digest=resume_plan["plan_digest"]) == resumed
record(resumed)
ctl.validate_result(resumed)
assert resumed["result"] == "HEALTHY"
assert resumed["resume_generation"] == 0
assert json.loads((resume_work / f"{resume_plan['run_id']}.progress.json").read_text())["resume_generation"] == 1
observations = tmp / "nexus-observations.json"
observations.write_text(json.dumps({"host": "nexus", "run_id": resume_plan["run_id"],
                                   "observed_at": adapter_module.now(),
                                   "probes": {row["check"]: row for row in resumed["verification"]}}))
verified = json.loads(core("verify", "--host", "nexus", "--run-id", resume_plan["run_id"],
                           "--observation-file", observations))
assert verified["phase"] == "verify" and verified["run_id"] == resumed["run_id"]
assert verified["plan_digest"] == resumed["plan_digest"]
assert verified["result"] == "HEALTHY"
assert sum(call[:3] == ["/brew", "upgrade", "--cask"] for call in resume_fake.calls) == 1
assert sum(call[:3] == ["/brew", "upgrade", "--formula"] for call in resume_fake.calls) == 2

close_adapter, close_fake, close_work, _ = make_adapter(FakeRunner(fail_artifact="yt-dlp"), name="close")
close_check, close_plan = prepare(close_adapter)
close_path = close_work / f"{close_plan['run_id']}.plan.json"
_, close_proof = authorize(close_check, close_plan)
failed_apply = close_adapter.apply(close_path, close_plan["plan_digest"], close_proof)
upgrade_calls = [call for call in close_fake.calls if call[:2] == ["/brew", "upgrade"]]
assert close_adapter.apply(close_path, close_plan["plan_digest"], close_proof,
                           close_failed=True) == failed_apply
assert close_adapter.apply(close_path, close_plan["plan_digest"]) == failed_apply
assert [call for call in close_fake.calls if call[:2] == ["/brew", "upgrade"]] == upgrade_calls
record(failed_apply)

crash_adapter, crash_fake, crash_work, _ = make_adapter(
    FakeRunner(interrupt_after="google-chrome"), name="interrupted")
crash_check, crash_plan = prepare(crash_adapter)
crash_path = crash_work / f"{crash_plan['run_id']}.plan.json"
_, crash_proof = authorize(crash_check, crash_plan)
try:
    crash_adapter.apply(crash_path, crash_plan["plan_digest"], crash_proof)
except KeyboardInterrupt:
    pass
else:
    raise AssertionError("fake Homebrew did not interrupt the adapter")
crash_fake.installed["casks"][0]["installed"] = "3.0"
assert_denied(crash_adapter, crash_fake, crash_plan, crash_path, crash_proof, "STALE_PLAN")
crash_fake.installed["casks"][0]["installed"] = "4.0"
recovered = crash_adapter.apply(crash_path, crash_plan["plan_digest"], crash_proof)
assert recovered["result"] == "HEALTHY"
assert sum(call[:2] == ["/brew", "upgrade"] for call in crash_fake.calls) == 2
record(recovered)

# Unclassified updates with no approved package or macOS detail remain visible
# as UPDATE_AVAILABLE, while no executable change is created.
unclassified_only, _, _, _ = make_adapter(
    fake=FakeRunner(missing_sources=True, software_updates=False), name="unclassified-only")
unclassified_only_check = unclassified_only.check()
ctl.validate_result(unclassified_only_check)
assert unclassified_only_check["result"] == "UPDATE_AVAILABLE"
unclassified_only_plan_check, unclassified_only_plan = prepare(unclassified_only)
ctl.validate_result(unclassified_only_plan)
assert unclassified_only_plan["result"] == "UPDATE_AVAILABLE"
assert unclassified_only_plan["changes"] == []

# Post-apply service failures are explicit and preserve the exact policy checks.
for label, config, failed_check in (
    ("tailscale-fail", {"tailscale_ok": False}, "tailscale-reachable"),
    ("smb-fail", {"smb_ok": False}, "helix-smb"),
    ("wrong-smb-source", {"smb_source": "//leon@core.example.ts.net/other"}, "helix-smb"),
    ("smb-disconnected", {"smb_connected": False}, "helix-smb"),
):
    service_adapter, service_fake, service_work, _ = make_adapter(FakeRunner(**config), name=label)
    service_plan_check, service_plan = prepare(service_adapter)
    service_path = tmp / f"{label}.json"; service_path.write_text(json.dumps(service_plan))
    _, service_proof = authorize(service_plan_check, service_plan)
    service_result = service_adapter.apply(service_path, approval_digest=service_plan["plan_digest"], authorization=service_proof)
    ctl.validate_result(service_result)
    assert service_result["result"] == "PATCHED_VERIFY_FAILED", label
    assert {row["check"]: row["status"] for row in service_result["verification"]}[failed_check] == "fail"
    ctl.validate_result(json.loads((service_work / f"{service_plan['run_id']}.json").read_text()))
    service_fake.tailscale_ok = True
    service_fake.smb_ok = True
    service_fake.smb_source = "//leon@core.example.ts.net/Vault"
    service_fake.smb_connected = True
    resumed_verification = service_adapter.apply(service_path, approval_digest=service_plan["plan_digest"])
    ctl.validate_result(resumed_verification)
    assert resumed_verification == service_result, label
    assert sum(call[:3] == ["/brew", "upgrade", "--formula"] for call in service_fake.calls) == 1, label
    assert sum(call[:3] == ["/brew", "upgrade", "--cask"] for call in service_fake.calls) == 1, label

# Even with a recomputed digest, generic apply rejects a macOS upgrade action.
bad = dict(plan); bad["run_id"] = str(uuid.uuid4()); bad["changes"] = [
    {"artifact": "major-macos-upgrade", "class": "manual/unsupported",
     "action": "upgrade-macos", "status": "planned", "rollback": "none"}
]
bad["plan_digest"] = adapter_module.plan_digest(bad["changes"])
bad_path = tmp / "bad.json"; bad_path.write_text(json.dumps(bad))
try:
    adapter.apply(bad_path, approval_digest=bad["plan_digest"])
    raise AssertionError("generic apply accepted a major macOS upgrade")
except RuntimeError as exc:
    assert "non-Homebrew or invalid action" in str(exc)

for system, user in (("Linux", "leon"), ("Darwin", "root")):
    denied = adapter_module.NexusAdapter(root=root, runner=fake, system=system,
        username=user, brew="/brew", softwareupdate="/softwareupdate", state_dir=tmp / "never")
    try:
        denied.check()
        raise AssertionError("adapter accepted an invalid execution context")
    except RuntimeError:
        pass
for wrong_identity in (FakeRunner(tailscale_hostname="other-mac"),
                       FakeRunner(tailscale_id="other-node-id")):
    denied_identity, _, _, _ = make_adapter(fake=wrong_identity, name="wrong-identity")
    try:
        denied_identity.check()
        raise AssertionError("adapter accepted a different Tailscale node")
    except RuntimeError as exc:
        assert "not the configured Nexus host" in str(exc)
# A cask whose app has a window on screen is skipped, never quit underneath the
# user, and the run reports outstanding work instead of a false HEALTHY.
CHROME_RUNNING = [(4242, "/Applications/google-chrome.app/Contents/MacOS/google-chrome")]

def apply_case(label, process_probe, window_probe):
    case_adapter, case_fake, _, _ = make_adapter(
        name=label, process_probe=process_probe, window_probe=window_probe)
    case_plan_check, case_plan = prepare(case_adapter)
    case_path = tmp / f"{label}-plan.json"; case_path.write_text(json.dumps(case_plan))
    _, case_proof = authorize(case_plan_check, case_plan)
    case_result = case_adapter.apply(case_path, approval_digest=case_plan["plan_digest"], authorization=case_proof)
    ctl.validate_result(case_result)
    return case_result, case_fake

in_use_result, in_use_fake = apply_case(
    "cask-in-use", lambda: CHROME_RUNNING, lambda: {4242: 2})
assert in_use_result["result"] == "UPDATE_AVAILABLE", in_use_result
in_use_status = {row["artifact"]: row["status"] for row in in_use_result["changes"]}
assert in_use_status["google-chrome"] == "skipped", in_use_status
assert in_use_status["yt-dlp"] == "applied", in_use_status
assert any(row["code"] == "CASK_IN_USE" for row in in_use_result["findings"])
assert not any(call[:3] == ["/brew", "upgrade", "--cask"] for call in in_use_fake.calls)

# Running in the background with no visible window remains eligible.
background_result, background_fake = apply_case(
    "cask-background", lambda: CHROME_RUNNING, lambda: {})
assert background_result["result"] == "HEALTHY", background_result
assert sum(call[:3] == ["/brew", "upgrade", "--cask"] for call in background_fake.calls) == 1

# An unknowable desktop census fails closed for running apps.
unknown_result, unknown_fake = apply_case(
    "cask-window-unknown", lambda: CHROME_RUNNING, lambda: None)
assert unknown_result["result"] == "UPDATE_AVAILABLE", unknown_result
assert {row["artifact"]: row["status"]
        for row in unknown_result["changes"]}["google-chrome"] == "skipped"
assert not any(call[:3] == ["/brew", "upgrade", "--cask"] for call in unknown_fake.calls)

# Probing exceptions fail closed, never assuming the desktop is idle.
def error_probe():
    raise RuntimeError("probe exploded")

window_err_result, window_err_fake = apply_case(
    "cask-window-error", lambda: CHROME_RUNNING, error_probe)
assert window_err_result["result"] == "UPDATE_AVAILABLE", window_err_result
assert {row["artifact"]: row["status"]
        for row in window_err_result["changes"]}["google-chrome"] == "skipped"
assert not any(call[:3] == ["/brew", "upgrade", "--cask"] for call in window_err_fake.calls)

process_err_result, process_err_fake = apply_case(
    "cask-process-error", error_probe, lambda: {})
assert process_err_result["result"] == "UPDATE_AVAILABLE", process_err_result
assert {row["artifact"]: row["status"]
        for row in process_err_result["changes"]}["google-chrome"] == "skipped"
assert not any(call[:3] == ["/brew", "upgrade", "--cask"] for call in process_err_fake.calls)

# Unit test contract for cask_in_use fail-closed semantics.
assert adapter_module.NexusAdapter.cask_in_use(None, CHROME_RUNNING, {}) is True
assert adapter_module.NexusAdapter.cask_in_use(["/Applications/google-chrome.app"], None, {}) is True
assert adapter_module.NexusAdapter.cask_in_use(["/Applications/google-chrome.app"], CHROME_RUNNING, None) is True
assert adapter_module.NexusAdapter.cask_in_use(None, None, None) is True
assert adapter_module.NexusAdapter.cask_in_use([], CHROME_RUNNING, {}) is False
assert adapter_module.NexusAdapter.cask_in_use(["/Applications/other.app"], CHROME_RUNNING, {4242: 1}) is False
assert adapter_module.NexusAdapter.cask_in_use(["/Applications/google-chrome.app"], CHROME_RUNNING, {4242: 0}) is False
assert adapter_module.NexusAdapter.cask_in_use(["/Applications/google-chrome.app"], CHROME_RUNNING, {4242: 1}) is True

# system_visible_windows returns None on binary failure or timeout.
class FailingWindowRunner:
    def __init__(self, mode):
        self.mode = mode
    def __call__(self, argv, **kwargs):
        if self.mode == "exit1":
            return subprocess.CompletedProcess(argv, 1, "", "WindowServer unreachable")
        if self.mode == "timeout":
            raise subprocess.TimeoutExpired(argv, 30)
        raise RuntimeError(f"unhandled mode: {self.mode}")

exit1_adapter, _, _, _ = make_adapter(name="exit1-window")
exit1_adapter.runner = FailingWindowRunner("exit1")
assert exit1_adapter.system_visible_windows() is None

timeout_adapter, _, _, _ = make_adapter(name="timeout-window")
timeout_adapter.runner = FailingWindowRunner("timeout")
assert timeout_adapter.system_visible_windows() is None

# A cask whose app updates itself keeps that updater and is excluded from the
# plan, with the exclusion reported rather than silently dropped.
self_updating_adapter, _, _, _ = make_adapter(
    fake=FakeRunner(self_updating={"google-chrome"}), name="self-updating")
self_updating_plan_check, self_updating_plan = prepare(self_updating_adapter)
ctl.validate_result(self_updating_plan)
assert {change["artifact"] for change in self_updating_plan["changes"]} == {
    "yt-dlp", "macos-updates"}
assert any(row["code"] == "CASK_SELF_UPDATING_EXCLUDED"
           for row in self_updating_plan["findings"])

print("Nexus maintenance adapter tests passed.")
PY
