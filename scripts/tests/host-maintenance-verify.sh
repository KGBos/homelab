#!/usr/bin/env bash
# Offline tests for policy-declared, observation-driven host-maintenance verify.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CTL="$ROOT/scripts/host-maintenance-controller"
POLICY="$ROOT/config/host-maintenance.json"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REV="$(git -C "$ROOT" log -1 --format=%H -- config/host-maintenance.json)"

fail() { echo "FAIL: $*" >&2; exit 1; }

seed_apply() {
  local state="$1" host="$2" result_state="$3" reboot="$4"
  python3 - "$CTL" "$state" "$REV" "$host" "$result_state" "$reboot" <<'PY'
import hashlib, json, os, subprocess, sys, uuid
ctl, state, rev, host, result_state, reboot = sys.argv[1:]
run_id = str(uuid.uuid4())
os.makedirs(state, exist_ok=True)
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
applied = [{**changes[0], "status": "applied", "before": "1", "after": "2"}]
base = {
    "schema_version": 1, "host": host, "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-01T00:00:00Z", "finished_at": "2026-03-01T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-01T00:00:02Z")
apply = dict(plan, phase="apply", result=result_state, changes=applied,
             reboot_required=reboot == "reboot", finished_at="2026-03-01T00:00:03Z")
if reboot == "reboot":
    apply["boot_id"] = "pre-apply-boot-id"
for name, row in (("check.json", base), ("plan.json", plan)):
    path = os.path.join(state, name)
    json.dump(row, open(path, "w"))
    subprocess.run([sys.executable, ctl, "--state-dir", state, "record", path], check=True)
subprocess.run([sys.executable, ctl, "--state-dir", state, "authorize-apply",
                "--host", host, "--run-id", run_id], check=True,
               stdout=subprocess.DEVNULL)
if host == "mainframe":
    # Verification fixtures cover already-started legacy runs, including a
    # rebooting run that the current keyring-only signer would never issue.
    proof_path = os.path.join(state, "authorizations", host, run_id + ".json")
    with open(proof_path) as f:
        proof = json.load(f)
    proof["consumed_at"] = proof["authorized_at"]
    with open(proof_path, "w") as f:
        json.dump(proof, f)
else:
    subprocess.run([sys.executable, ctl, "--state-dir", state, "begin-apply",
                    "--host", host, "--run-id", run_id], check=True,
                   stdout=subprocess.DEVNULL)
apply_path = os.path.join(state, "apply.json")
json.dump(apply, open(apply_path, "w"))
subprocess.run([sys.executable, ctl, "--state-dir", state, "record", apply_path], check=True)
print(run_id)
PY
}

write_obs() {
  python3 - "$POLICY" "$1" "$2" "$3" "${4:-}" "${5:-}" <<'PY'
import datetime as dt, json, sys
policy = json.load(open(sys.argv[1]))
host, dest, run_id = sys.argv[2], sys.argv[3], sys.argv[4]
override = sys.argv[5] if len(sys.argv) > 5 else ""
probes = {check: {"status": "pass", "message": f"{check} succeeded"}
          for check in policy["hosts"][host]["verification"]}
observed_at = dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z")
payload = {"host": host, "run_id": run_id, "observed_at": observed_at, "probes": probes}
if override == "skipped":
    first = next(iter(probes))
    probes[first] = {"status": "skipped", "message": "executor skipped this check"}
elif override == "pending":
    first = next(iter(probes))
    probes[first] = {"status": "pending", "message": "executor left this check pending"}
elif override == "stale":
    payload["observed_at"] = "2020-01-01T00:00:00Z"
elif override == "wrong-host":
    payload["host"] = "nexus" if host != "nexus" else "core"
elif override == "wrong-run":
    payload["run_id"] = "00000000-0000-4000-8000-000000000000"
elif override == "future":
    payload["observed_at"] = (dt.datetime.now(dt.timezone.utc) + dt.timedelta(minutes=2)).isoformat().replace("+00:00", "Z")
elif override == "skew":
    payload["observed_at"] = (dt.datetime.now(dt.timezone.utc) + dt.timedelta(seconds=30)).isoformat().replace("+00:00", "Z")
payload["probes"] = probes
json.dump(payload, open(dest, "w"))
PY
}

python3 - "$CTL" "$POLICY" <<'PY'
import copy, importlib.util, json, sys
from importlib.machinery import SourceFileLoader
spec = importlib.util.spec_from_loader("hmc", SourceFileLoader("hmc", sys.argv[1]))
ctl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ctl)
policy = json.load(open(sys.argv[2]))
for host, spec_host in policy["hosts"].items():
    rows = ctl.evaluate_checks(policy, host, {}, pending=False)
    names = [row["check"] for row in rows]
    assert names == spec_host["verification"], (host, names)
    assert "lm-studio-http" not in names
    outcome, findings = ctl.verify_outcome({"result": "HEALTHY", "changes": [{"status": "applied"}]},
                                           rows, False, False)
    assert outcome == "FAILED", (host, outcome)
    assert any(item["code"] == "VERIFY_INCOMPLETE" for item in findings)
assert ctl.reboot_performed_from({"boot_id": "pre"}, {}, False) is False
assert ctl.reboot_performed_from({"reboot_performed": True, "boot_id": "pre"}, {}, False) is False
try:
    ctl.reboot_performed_from({"boot_id": "pre"}, {"reboot_performed": True, "boot_id": "pre"}, False)
    raise AssertionError("matching boot_id was accepted")
except ValueError as exc:
    assert "matches the pre-apply baseline" in str(exc)
try:
    ctl.reboot_performed_from({}, {"reboot_performed": True, "boot_id": "post"}, True)
    raise AssertionError("missing baseline was accepted")
except ValueError as exc:
    assert "pre-apply boot_id baseline" in str(exc)
assert ctl.reboot_performed_from({"boot_id": "pre"}, {"reboot_performed": True, "boot_id": "post"}, False) is True

# 1. Fail closed: empty checks, skipped, pending, and unsupported platform.
empty_state, empty_findings = ctl.verify_outcome({"result": "HEALTHY", "changes": []}, [], False, False)
assert empty_state == "FAILED"
assert any(item["code"] == "VERIFY_POLICY_EMPTY" for item in empty_findings)
skipped = [{"check": "tailscale-reachable", "status": "skipped", "message": "executor skipped"}]
pending = [{"check": "tailscale-reachable", "status": "pending", "message": "waiting"}]
for rows, label in ((skipped, "skipped"), (pending, "pending")):
    state, findings = ctl.verify_outcome({"result": "HEALTHY", "changes": [{"status": "applied"}]},
                                         rows, False, False)
    assert state != "HEALTHY", label
    assert state == "FAILED", label
bad = copy.deepcopy(policy)
bad["hosts"]["nexus"]["verification"] = ["nvidia-smi"]
try:
    ctl.declared_checks(bad, "nexus")
    raise AssertionError("unsupported platform check was accepted")
except ValueError as exc:
    assert "not owned by the macos platform" in str(exc)
empty_policy = copy.deepcopy(policy)
empty_policy["hosts"]["core"]["verification"] = []
try:
    ctl.declared_checks(empty_policy, "core")
    raise AssertionError("empty verification policy was accepted")
except ValueError as exc:
    assert "verification policy is empty" in str(exc)

mainframe = ctl.evaluate_checks(policy, "mainframe", {
    "probes": {"lm-studio-http": {"status": "fail", "message": "should be ignored"},
               "sunshine-health": {"status": "pass"}},
}, pending=False)
by_name = {row["check"]: row for row in mainframe}
assert "lm-studio-http" not in by_name
assert by_name["sunshine-health"]["status"] == "pass"
assert by_name["ollama-http"]["status"] == "skipped"
assert "sunshine-health" not in {row["check"] for row in ctl.evaluate_checks(policy, "colossus", {}, pending=False)}
PY

STATE_OK="$TMP/state-ok"
RUN_CORE="$(seed_apply "$STATE_OK" core HEALTHY no-reboot)"
[[ ! -f "$STATE_OK/authorizations/core/$RUN_CORE.json" ]] || fail "apply did not consume authorization"
write_obs core "$TMP/core-pass.json" "$RUN_CORE"
python3 "$CTL" --state-dir "$STATE_OK" verify --host core --run-id "$RUN_CORE" \
  --observation-file "$TMP/core-pass.json" >"$TMP/core-verify.json"
python3 - "$TMP/core-verify.json" "$STATE_OK/latest/core.json" <<'PY'
import json, sys
row, latest = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert row == latest
assert row["phase"] == "verify" and row["result"] == "HEALTHY"
assert row["resume_generation"] == 0
assert {item["check"]: item["status"] for item in row["verification"]} == {
    "tailscale-reachable": "pass", "docker-health": "pass", "hl-status": "pass",
    "homepage-health": "pass",
}
assert row["started_at"] == "2026-03-01T00:00:00Z"
PY

# Executor skipped/pending evidence is not HEALTHY.
STATE_SKIP="$TMP/state-skip"
RUN_SKIP="$(seed_apply "$STATE_SKIP" core HEALTHY no-reboot)"
write_obs core "$TMP/core-skipped.json" "$RUN_SKIP" skipped
set +e
python3 "$CTL" --state-dir "$STATE_SKIP" verify --host core --run-id "$RUN_SKIP" \
  --observation-file "$TMP/core-skipped.json" >"$TMP/core-skipped-out.json" 2>"$TMP/core-skipped.err"
SKIP_CODE=$?
set -e
[[ "$SKIP_CODE" -eq 2 ]] || fail "skipped observation exit $SKIP_CODE"
python3 - "$TMP/core-skipped-out.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert row["result"] == "FAILED"
assert row["result"] != "HEALTHY"
assert any(item["status"] == "skipped" for item in row["verification"])
PY
STATE_PENDING="$TMP/state-pending-obs"
RUN_PENDING="$(seed_apply "$STATE_PENDING" core HEALTHY no-reboot)"
write_obs core "$TMP/core-pending.json" "$RUN_PENDING" pending
set +e
python3 "$CTL" --state-dir "$STATE_PENDING" verify --host core --run-id "$RUN_PENDING" \
  --observation-file "$TMP/core-pending.json" >"$TMP/core-pending-out.json" 2>/dev/null
PENDING_CODE=$?
set -e
[[ "$PENDING_CODE" -eq 2 ]] || fail "pending observation exit $PENDING_CODE"
python3 -c 'import json; row=json.load(open("'"$TMP"'/core-pending-out.json")); assert row["result"]=="FAILED"'

STATE_FAIL="$TMP/state-fail"
RUN_FAIL="$(seed_apply "$STATE_FAIL" core HEALTHY no-reboot)"
python3 - "$POLICY" "$TMP/core-fail.json" "$RUN_FAIL" <<'PY'
import datetime as dt, json, sys
policy = json.load(open(sys.argv[1]))
run_id = sys.argv[3]
probes = {check: {"status": "pass"} for check in policy["hosts"]["core"]["verification"]}
probes["homepage-health"] = {"status": "fail", "message": "homepage returned 500"}
json.dump({
    "host": "core", "run_id": run_id,
    "observed_at": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
    "probes": probes,
}, open(sys.argv[2], "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE_FAIL" verify --host core --run-id "$RUN_FAIL" \
  --observation-file "$TMP/core-fail.json" >"$TMP/core-fail-out.json" 2>"$TMP/core-fail.err"
FAIL_CODE=$?
set -e
[[ "$FAIL_CODE" -eq 2 ]] || fail "verify exit $FAIL_CODE; expected 2 after service failure"
python3 - "$TMP/core-fail-out.json" "$STATE_FAIL/latest/core.json" <<'PY'
import json, sys
row, latest = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert row == latest
assert row["result"] == "PATCHED_VERIFY_FAILED"
assert row["phase"] == "verify"
assert any(item["check"] == "homepage-health" and item["status"] == "fail" for item in row["verification"])
assert any(item["code"] == "SERVICE_VERIFY_FAILED" for item in row["findings"])
PY

# 2. Bound observations: stale / wrong host / wrong run are rejected.
STATE_BIND="$TMP/state-bind"
RUN_BIND="$(seed_apply "$STATE_BIND" core HEALTHY no-reboot)"
write_obs core "$TMP/stale.json" "$RUN_BIND" stale
write_obs core "$TMP/wrong-host.json" "$RUN_BIND" wrong-host
write_obs core "$TMP/wrong-run.json" "$RUN_BIND" wrong-run
python3 - "$TMP/unbound.json" <<'PY'
import json, sys
json.dump({"core": {"tailscale-reachable": {"status": "pass"}}}, open(sys.argv[1], "w"))
PY
for case in stale.json:"observation is stale" wrong-host.json:"observation host does not match" \
            wrong-run.json:"observation run_id does not match" unbound.json:"observation must bind host, run_id, and observed_at"; do
  file="${case%%:*}"
  needle="${case#*:}"
  set +e
  python3 "$CTL" --state-dir "$STATE_BIND" verify --host core --run-id "$RUN_BIND" \
    --observation-file "$TMP/$file" >/dev/null 2>"$TMP/bind.err"
  BIND_CODE=$?
  set -e
  [[ "$BIND_CODE" -eq 2 ]] || fail "accepted $file"
  grep -Fq "$needle" "$TMP/bind.err" || fail "missing '$needle' for $file"
done
write_obs core "$TMP/future.json" "$RUN_BIND" future
write_obs core "$TMP/skew.json" "$RUN_BIND" skew
set +e
python3 "$CTL" --state-dir "$STATE_BIND" verify --host core --run-id "$RUN_BIND" \
  --observation-file "$TMP/future.json" >/dev/null 2>"$TMP/future.err"
FUTURE_CODE=$?
set -e
[[ "$FUTURE_CODE" -eq 2 ]] || fail "accepted observed_at two minutes in the future"
grep -Fq 'observation timestamp is in the future' "$TMP/future.err" || fail "missing future-skew rejection"
python3 "$CTL" --state-dir "$STATE_BIND" verify --host core --run-id "$RUN_BIND" \
  --observation-file "$TMP/skew.json" >"$TMP/skew-out.json"
python3 -c 'import json; assert json.load(open("'"$TMP"'/skew-out.json"))["result"]=="HEALTHY"'

# Missing evidence cannot be HEALTHY, and on a GPU canary it stops the wave.
STATE_STUB="$TMP/state-stub"
RUN_STUB="$(seed_apply "$STATE_STUB" core HEALTHY no-reboot)"
set +e
python3 "$CTL" --state-dir "$STATE_STUB" verify --host core --run-id "$RUN_STUB" \
  >"$TMP/core-stub.json" 2>"$TMP/core-stub.err"
STUB_CODE=$?
set -e
[[ "$STUB_CODE" -eq 2 ]] || fail "stubbed verify exit $STUB_CODE; expected 2"
python3 - "$TMP/core-stub.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert row["result"] == "FAILED"
assert all(item["status"] == "skipped" for item in row["verification"])
assert any(item["code"] == "VERIFY_INCOMPLETE" for item in row["findings"])
assert "platform probe unavailable" in row["verification"][0]["message"]
PY

STATE_REBOOT="$TMP/state-reboot"
RUN_REBOOT="$(seed_apply "$STATE_REBOOT" mainframe HEALTHY reboot)"
write_obs mainframe "$TMP/mainframe-pass.json" "$RUN_REBOOT"
python3 "$CTL" --state-dir "$STATE_REBOOT" verify --host mainframe --run-id "$RUN_REBOOT" \
  --observation-file "$TMP/mainframe-pass.json" >"$TMP/reboot-pending.json"
python3 - "$TMP/reboot-pending.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert row["result"] == "REBOOT_PENDING"
assert row["reboot_required"] is True and row["reboot_performed"] is False
assert all(item["status"] == "pending" for item in row["verification"])
assert row["resume_generation"] == 0
PY
# CLI flag without boot_id is not enough.
set +e
python3 "$CTL" --state-dir "$STATE_REBOOT" verify --host mainframe --run-id "$RUN_REBOOT" \
  --observation-file "$TMP/mainframe-pass.json" --reboot-performed \
  >/dev/null 2>"$TMP/reboot-flag.err"
FLAG_CODE=$?
set -e
[[ "$FLAG_CODE" -eq 2 ]] || fail "accepted reboot_performed without boot_id"
grep -Fq 'reboot_performed requires boot_id' "$TMP/reboot-flag.err" || fail "missing boot_id rejection"
python3 - "$TMP/mainframe-pass.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
row["reboot_performed"] = True
row["boot_id"] = "pre-apply-boot-id"
json.dump(row, open(sys.argv[1], "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE_REBOOT" verify --host mainframe --run-id "$RUN_REBOOT" \
  --observation-file "$TMP/mainframe-pass.json" --reboot-performed \
  >/dev/null 2>"$TMP/reboot-same.err"
SAME_CODE=$?
set -e
[[ "$SAME_CODE" -eq 2 ]] || fail "accepted reboot_performed with the pre-apply boot_id"
grep -Fq 'matches the pre-apply baseline' "$TMP/reboot-same.err" || fail "missing matching boot_id rejection"
python3 - "$TMP/mainframe-pass.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
row["reboot_performed"] = True
row["boot_id"] = "post-reboot-boot-id"
json.dump(row, open(sys.argv[1], "w"))
PY
python3 "$CTL" --state-dir "$STATE_REBOOT" verify --host mainframe --run-id "$RUN_REBOOT" \
  --observation-file "$TMP/mainframe-pass.json" --reboot-performed >"$TMP/reboot-resume.json"
python3 - "$TMP/reboot-resume.json" "$TMP/reboot-pending.json" <<'PY'
import json, sys
row, previous = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert row["run_id"] == previous["run_id"]
assert row["phase"] == "verify" and row["result"] == "HEALTHY"
assert row["reboot_performed"] is True
assert row["boot_id"] == "pre-apply-boot-id"
assert row["resume_generation"] == 1
names = {item["check"]: item["status"] for item in row["verification"]}
assert names["nvidia-smi"] == "pass" and names["sunshine-health"] == "pass"
assert "lm-studio-http" not in names
PY
STATE_NOBASE="$TMP/state-no-baseline"
RUN_NOBASE="$(seed_apply "$STATE_NOBASE" core HEALTHY no-reboot)"
write_obs core "$TMP/nobase.json" "$RUN_NOBASE"
python3 - "$TMP/nobase.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
row["reboot_performed"] = True
row["boot_id"] = "post-reboot-boot-id"
json.dump(row, open(sys.argv[1], "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE_NOBASE" verify --host core --run-id "$RUN_NOBASE" \
  --observation-file "$TMP/nobase.json" --reboot-performed \
  >/dev/null 2>"$TMP/nobase.err"
NOBASE_CODE=$?
set -e
[[ "$NOBASE_CODE" -eq 2 ]] || fail "accepted reboot_performed without a pre-apply boot_id"
grep -Fq 'pre-apply boot_id baseline' "$TMP/nobase.err" || fail "missing baseline rejection"

# 3. FAILED missing-evidence on the canary stops the next GPU worker.
STATE_WAVE="$TMP/state-wave"
RUN_CANARY="$(seed_apply "$STATE_WAVE" mainframe HEALTHY no-reboot)"
set +e
python3 "$CTL" --state-dir "$STATE_WAVE" verify --host mainframe --run-id "$RUN_CANARY" \
  >"$TMP/canary-stub.json" 2>"$TMP/canary-stub.err"
CANARY_STUB=$?
set -e
[[ "$CANARY_STUB" -eq 2 ]] || fail "canary stub verify exit $CANARY_STUB"
python3 "$CTL" --state-dir "$STATE_WAVE" wave-status --wave gpu-workers >"$TMP/wave-stub.json"
python3 - "$TMP/wave-stub.json" "$TMP/canary-stub.json" <<'PY'
import json, sys
wave, row = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert row["result"] == "FAILED"
assert wave["stopped"] is True
assert wave["failed_host"] == "mainframe"
assert "colossus" in wave["blocked_hosts"]
PY

COLOSSUS_RUN="$(python3 - "$TMP/colossus-plan" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
run_id = str(uuid.uuid4())
base = {
    "schema_version": 1, "host": "colossus", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-02T00:00:00Z", "finished_at": "2026-03-02T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-02T00:00:02Z")
apply = dict(plan, phase="apply", result="HEALTHY",
             changes=[{**changes[0], "status": "applied", "before": "1", "after": "2"}],
             finished_at="2026-03-02T00:00:03Z")
json.dump(base, open(os.path.join(out, "check.json"), "w"))
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
json.dump(apply, open(os.path.join(out, "apply.json"), "w"))
print(run_id)
PY
)"
python3 "$CTL" --state-dir "$STATE_WAVE" record "$TMP/colossus-plan/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_WAVE" record "$TMP/colossus-plan/plan.json" >/dev/null
# 6. Pre-apply gate, not post-mutation record: authorize-apply must fail first.
set +e
python3 "$CTL" --state-dir "$STATE_WAVE" authorize-apply --host colossus --run-id "$COLOSSUS_RUN" \
  >/dev/null 2>"$TMP/colossus-auth.err"
AUTH_CODE=$?
set -e
[[ "$AUTH_CODE" -eq 2 ]] || fail "authorize-apply allowed Colossus after canary FAILED"
grep -Fq 'wave gpu-workers stopped after verification failure on mainframe' "$TMP/colossus-auth.err" \
  || fail "missing pre-apply wave-stop rejection"
if python3 "$CTL" --state-dir "$STATE_WAVE" record "$TMP/colossus-plan/apply.json" \
    >/dev/null 2>"$TMP/colossus-apply.err"; then
  fail "recorded Colossus apply without authorize-apply"
fi
grep -Fq 'APPLY_NOT_AUTHORIZED' "$TMP/colossus-apply.err" \
  || fail "missing apply rejection without pre-apply gate"

python3 - "$TMP/core-apply" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
run_id = str(uuid.uuid4())
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
base = {
    "schema_version": 1, "host": "core", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-03T00:00:00Z", "finished_at": "2026-03-03T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-03T00:00:02Z")
apply = dict(plan, phase="apply", result="HEALTHY",
             changes=[{**changes[0], "status": "applied", "before": "1", "after": "2"}],
             finished_at="2026-03-03T00:00:03Z")
json.dump(base, open(os.path.join(out, "check.json"), "w"))
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
json.dump(apply, open(os.path.join(out, "apply.json"), "w"))
PY
CORE_APPLY_RUN="$(python3 -c 'import json; print(json.load(open("'"$TMP"'/core-apply/check.json"))["run_id"])')"
python3 "$CTL" --state-dir "$STATE_WAVE" record "$TMP/core-apply/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_WAVE" record "$TMP/core-apply/plan.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_WAVE" authorize-apply --host core --run-id "$CORE_APPLY_RUN" >/dev/null
python3 "$CTL" --state-dir "$STATE_WAVE" begin-apply --host core --run-id "$CORE_APPLY_RUN" >/dev/null
python3 "$CTL" --state-dir "$STATE_WAVE" record "$TMP/core-apply/apply.json" >/dev/null

# 4. Crash-safe: a persisted FAILED verify still blocks after the marker is deleted,
# and a replay rewrites the marker.
rm -f "$STATE_WAVE/waves/gpu-workers.json"
python3 "$CTL" --state-dir "$STATE_WAVE" wave-status --wave gpu-workers >"$TMP/wave-derived.json"
python3 - "$TMP/wave-derived.json" <<'PY'
import json, sys
wave = json.load(open(sys.argv[1]))
assert wave["stopped"] is True
assert wave["failed_host"] == "mainframe"
assert "colossus" in wave["blocked_hosts"]
PY
python3 "$CTL" --state-dir "$STATE_WAVE" verify --host mainframe --run-id "$RUN_CANARY" \
  >"$TMP/canary-replay.json" 2>/dev/null || true
[[ -f "$STATE_WAVE/waves/gpu-workers.json" ]] || fail "replay did not rewrite the stop marker"
python3 - "$STATE_WAVE/waves/gpu-workers.json" <<'PY'
import json, sys
marker = json.load(open(sys.argv[1]))
assert marker["stopped"] is True
assert marker["failed_host"] == "mainframe"
assert marker["result"] == "FAILED"
PY

# Marker-only (crash before result) also blocks the peer.
STATE_MARKER="$TMP/state-marker-only"
mkdir -p "$STATE_MARKER/waves"
python3 - "$STATE_MARKER/waves/gpu-workers.json" <<'PY'
import json, sys
json.dump({
    "wave": "gpu-workers", "stopped": True, "stop_on_verify_failure": True,
    "failed_host": "mainframe", "failed_run_id": "00000000-0000-4000-8000-000000000099",
    "result": "FAILED", "stopped_at": "2026-03-01T00:00:04Z",
}, open(sys.argv[1], "w"))
PY
MARKER_PLAN="$(python3 - "$TMP/marker-colossus" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
run_id = str(uuid.uuid4())
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
base = {
    "schema_version": 1, "host": "colossus", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-05T00:00:00Z", "finished_at": "2026-03-05T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-05T00:00:02Z")
json.dump(base, open(os.path.join(out, "check.json"), "w"))
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
print(run_id)
PY
)"
python3 "$CTL" --state-dir "$STATE_MARKER" record "$TMP/marker-colossus/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_MARKER" record "$TMP/marker-colossus/plan.json" >/dev/null
set +e
python3 "$CTL" --state-dir "$STATE_MARKER" authorize-apply --host colossus --run-id "$MARKER_PLAN" \
  >/dev/null 2>"$TMP/marker-auth.err"
MARKER_AUTH=$?
set -e
[[ "$MARKER_AUTH" -eq 2 ]] || fail "authorize-apply ignored a marker-only stop"

# 5. Wave lock serializes marker write with a peer authorize-apply.
python3 - "$CTL" "$REV" "$TMP/lock-race" <<'PY'
import fcntl, hashlib, json, os, subprocess, sys, time, uuid
ctl, rev, tmp = sys.argv[1:]
state = os.path.join(tmp, "state")
os.makedirs(os.path.join(state, "waves"), exist_ok=True)
run_id = str(uuid.uuid4())
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
base = {
    "schema_version": 1, "host": "colossus", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-06T00:00:00Z", "finished_at": "2026-03-06T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-06T00:00:02Z")
for name, row in (("check.json", base), ("plan.json", plan)):
    path = os.path.join(tmp, name)
    json.dump(row, open(path, "w"))
    subprocess.run([sys.executable, ctl, "--state-dir", state, "record", path], check=True)
lock_path = os.path.join(state, "waves", ".gpu-workers.lock")
marker_path = os.path.join(state, "waves", "gpu-workers.json")
with open(lock_path, "a+") as lock:
    os.chmod(lock_path, 0o600)
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    proc = subprocess.Popen(
        [sys.executable, ctl, "--state-dir", state, "authorize-apply",
         "--host", "colossus", "--run-id", run_id],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    time.sleep(0.4)
    assert proc.poll() is None, "authorize-apply did not wait for the wave lock"
    json.dump({
        "wave": "gpu-workers", "stopped": True, "stop_on_verify_failure": True,
        "failed_host": "mainframe", "failed_run_id": str(uuid.uuid4()),
        "result": "PATCHED_VERIFY_FAILED", "stopped_at": "2026-03-06T00:00:04Z",
    }, open(marker_path, "w"))
# lock released here
stdout, stderr = proc.communicate(timeout=10)
assert proc.returncode == 2, (proc.returncode, stdout, stderr)
assert "wave gpu-workers stopped after verification failure on mainframe" in stderr
PY

STATE_TTL="$TMP/state-ttl"
TTL_RUN="$(python3 - "$TMP/ttl-plan" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
run_id = str(uuid.uuid4())
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
base = {
    "schema_version": 1, "host": "core", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-07T00:00:00Z", "finished_at": "2026-03-07T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-07T00:00:02Z")
apply = dict(plan, phase="apply", result="HEALTHY",
             changes=[{**changes[0], "status": "applied", "before": "1", "after": "2"}],
             finished_at="2026-03-07T00:00:03Z")
json.dump(base, open(os.path.join(out, "check.json"), "w"))
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
json.dump(apply, open(os.path.join(out, "apply.json"), "w"))
print(run_id)
PY
)"
python3 "$CTL" --state-dir "$STATE_TTL" record "$TMP/ttl-plan/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_TTL" record "$TMP/ttl-plan/plan.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_TTL" authorize-apply --host core --run-id "$TTL_RUN" >/dev/null
python3 - "$STATE_TTL/authorizations/core/$TTL_RUN.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert "expires_at" in row
row["authorized_at"] = "2020-01-01T00:00:00Z"
row["expires_at"] = "2020-01-01T00:15:00Z"
json.dump(row, open(sys.argv[1], "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE_TTL" begin-apply --host core --run-id "$TTL_RUN" \
  >/dev/null 2>"$TMP/ttl-apply.err"
TTL_CODE=$?
set -e
[[ "$TTL_CODE" -eq 2 ]] || fail "began an expired apply authorization"
grep -Fq 'APPLY_AUTHORIZATION_EXPIRED' "$TMP/ttl-apply.err" || fail "missing authorization expiry rejection"
python3 "$CTL" --state-dir "$STATE_TTL" authorize-apply --host core --run-id "$TTL_RUN" >/dev/null
python3 "$CTL" --state-dir "$STATE_TTL" begin-apply --host core --run-id "$TTL_RUN" >/dev/null
python3 "$CTL" --state-dir "$STATE_TTL" record "$TMP/ttl-plan/apply.json" >/dev/null
[[ ! -f "$STATE_TTL/authorizations/core/$TTL_RUN.json" ]] || fail "fresh apply did not consume authorization"

STATE_REBOOT_APPLY="$TMP/state-reboot-apply"
REBOOT_APPLY_RUN="$(python3 - "$TMP/reboot-apply" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
run_id = str(uuid.uuid4())
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
base = {
    "schema_version": 1, "host": "core", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-08T00:00:00Z", "finished_at": "2026-03-08T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-08T00:00:02Z")
apply = dict(plan, phase="apply", result="HEALTHY", reboot_required=True,
             changes=[{**changes[0], "status": "applied", "before": "1", "after": "2"}],
             finished_at="2026-03-08T00:00:03Z")
json.dump(base, open(os.path.join(out, "check.json"), "w"))
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
json.dump(apply, open(os.path.join(out, "apply.json"), "w"))
print(run_id)
PY
)"
python3 "$CTL" --state-dir "$STATE_REBOOT_APPLY" record "$TMP/reboot-apply/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_REBOOT_APPLY" record "$TMP/reboot-apply/plan.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_REBOOT_APPLY" authorize-apply --host core --run-id "$REBOOT_APPLY_RUN" >/dev/null
set +e
python3 "$CTL" --state-dir "$STATE_REBOOT_APPLY" record "$TMP/reboot-apply/apply.json" \
  >/dev/null 2>"$TMP/reboot-apply.err"
REBOOT_APPLY_CODE=$?
set -e
[[ "$REBOOT_APPLY_CODE" -eq 2 ]] || fail "accepted reboot_required apply without boot_id"
grep -Fq 'pre-apply boot_id' "$TMP/reboot-apply.err" || fail "missing pre-apply boot_id rejection"

STATE_PEER="$TMP/state-peer-auth"
RUN_PEER_CANARY="$(seed_apply "$STATE_PEER" mainframe HEALTHY no-reboot)"
PEER_PLAN="$(python3 - "$TMP/peer-colossus" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
run_id = str(uuid.uuid4())
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
base = {
    "schema_version": 1, "host": "colossus", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-03-09T00:00:00Z", "finished_at": "2026-03-09T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-03-09T00:00:02Z")
apply = dict(plan, phase="apply", result="HEALTHY",
             changes=[{**changes[0], "status": "applied", "before": "1", "after": "2"}],
             finished_at="2026-03-09T00:00:03Z")
json.dump(base, open(os.path.join(out, "check.json"), "w"))
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
json.dump(apply, open(os.path.join(out, "apply.json"), "w"))
print(run_id)
PY
)"
python3 "$CTL" --state-dir "$STATE_PEER" record "$TMP/peer-colossus/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_PEER" record "$TMP/peer-colossus/plan.json" >/dev/null
python3 "$CTL" --state-dir "$STATE_PEER" authorize-apply --host colossus --run-id "$PEER_PLAN" >/dev/null
[[ -f "$STATE_PEER/authorizations/colossus/$PEER_PLAN.json" ]] || fail "missing Colossus authorization before canary fail"
set +e
python3 "$CTL" --state-dir "$STATE_PEER" verify --host mainframe --run-id "$RUN_PEER_CANARY" \
  >/dev/null 2>"$TMP/peer-canary.err"
PEER_CANARY=$?
set -e
[[ "$PEER_CANARY" -eq 2 ]] || fail "peer-canary stub verify exit $PEER_CANARY"
[[ ! -f "$STATE_PEER/authorizations/colossus/$PEER_PLAN.json" ]] \
  || fail "wave stop left the peer authorization in place"
set +e
python3 "$CTL" --state-dir "$STATE_PEER" record "$TMP/peer-colossus/apply.json" \
  >/dev/null 2>"$TMP/peer-apply.err"
PEER_APPLY=$?
set -e
[[ "$PEER_APPLY" -eq 2 ]] || fail "recorded Colossus apply after canary fail consumed the leftover authorization"
grep -Fq 'APPLY_NOT_AUTHORIZED' "$TMP/peer-apply.err" \
  || fail "missing leftover-authorization rejection"

STATE_SECRET="$TMP/state-secret"
RUN_SECRET="$(seed_apply "$STATE_SECRET" nexus HEALTHY no-reboot)"
python3 - "$TMP/secret-obs.json" "$RUN_SECRET" <<'PY'
import datetime as dt, json, sys
json.dump({
    "host": "nexus", "run_id": sys.argv[2],
    "observed_at": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
    "probes": {
        "tailscale-reachable": {"status": "pass"},
        "helix-smb": {"status": "fail", "message": "token=do-not-store"},
    },
}, open(sys.argv[1], "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE_SECRET" verify --host nexus --run-id "$RUN_SECRET" \
  --observation-file "$TMP/secret-obs.json" >"$TMP/secret-out.json" 2>"$TMP/secret.err"
SECRET_CODE=$?
set -e
[[ "$SECRET_CODE" -eq 2 ]] || fail "secret verify exit $SECRET_CODE"
grep -Fq 'refusing to persist secret-like material' "$TMP/secret.err" \
  || fail "expected secret refusal"

python3 - "$TMP/secret-redacted.json" "$RUN_SECRET" <<'PY'
import datetime as dt, json, sys
json.dump({
    "host": "nexus", "run_id": sys.argv[2],
    "observed_at": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
    "probes": {
        "tailscale-reachable": {"status": "pass"},
        "helix-smb": {"status": "fail", "message": "share missing"},
    },
}, open(sys.argv[1], "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE_SECRET" verify --host nexus --run-id "$RUN_SECRET" \
  --observation-file "$TMP/secret-redacted.json" >"$TMP/nexus-fail.json" 2>"$TMP/nexus-fail.err"
NEXUS_CODE=$?
set -e
[[ "$NEXUS_CODE" -eq 2 ]] || fail "nexus verify exit $NEXUS_CODE"
python3 - "$TMP/nexus-fail.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert row["result"] == "PATCHED_VERIFY_FAILED"
assert "token=" not in json.dumps(row)
assert {item["check"]: item["status"] for item in row["verification"]}["helix-smb"] == "fail"
PY

python3 - "$TMP/nexus-pass.json" "$RUN_SECRET" <<'PY'
import datetime as dt, json, sys
json.dump({
    "host": "nexus", "run_id": sys.argv[2],
    "observed_at": dt.datetime.now(dt.timezone.utc).isoformat().replace("+00:00", "Z"),
    "probes": {
        "tailscale-reachable": {"status": "pass"},
        "helix-smb": {"status": "pass"},
    },
}, open(sys.argv[1], "w"))
PY
python3 "$CTL" --state-dir "$STATE_SECRET" verify --host nexus --run-id "$RUN_SECRET" \
  --observation-file "$TMP/nexus-pass.json" >"$TMP/nexus-resume.json"
python3 - "$TMP/nexus-resume.json" "$TMP/nexus-fail.json" <<'PY'
import json, sys
row, previous = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
assert row["run_id"] == previous["run_id"]
assert row["result"] == "HEALTHY"
assert row["resume_generation"] == previous["resume_generation"] + 1
PY

DEFERRED_ID="$(python3 - "$TMP/deferred.json" "$REV" <<'PY'
import json, sys, uuid
row = {
    "schema_version": 1, "host": "colossus", "run_id": str(uuid.uuid4()),
    "policy_revision": sys.argv[2], "plan_digest": None,
    "started_at": "2026-03-04T00:00:00Z", "finished_at": "2026-03-04T00:00:01Z",
    "phase": "check", "result": "DEFERRED_OFFLINE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
json.dump(row, open(sys.argv[1], "w"))
print(row["run_id"])
PY
)"
python3 "$CTL" --state-dir "$TMP/deferred-state" record "$TMP/deferred.json" >/dev/null
if python3 "$CTL" --state-dir "$TMP/deferred-state" verify --host colossus --run-id "$DEFERRED_ID" \
  >/dev/null 2>"$TMP/deferred.err"; then
  fail "verify accepted a deferred check"
fi
grep -Fq 'verification follows apply' "$TMP/deferred.err" || fail "missing deferred-verify rejection"

python3 - "$CTL" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
assert "discord" not in text.lower()
assert "ntfy" not in text.lower()
assert "curl" not in text
assert "subprocess.run" not in text.split("def evaluate_checks", 1)[1].split("def mutation_occurred", 1)[0]
assert "runtime_health_owner" in text
assert "authorize-apply" in text
assert "APPLY_AUTHORIZATION_TTL" in text
PY

echo "host-maintenance-verify tests passed"
