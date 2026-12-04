#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CTL="$ROOT/scripts/host-maintenance-controller"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STATE="$TMP/state"
REV="$(git -C "$ROOT" log -1 --format=%H -- config/host-maintenance.json)"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_result() {
  local host="$1" expected="$2"
  python3 - "$STATE/latest/$host.json" "$expected" <<'PY'
import json,sys
p=json.load(open(sys.argv[1]))
assert p["result"] == sys.argv[2], (p["result"], sys.argv[2])
assert p["phase"] == "check"
assert p["plan_digest"] is None
assert p["changes"] == []
assert p["reboot_performed"] is False
PY
}

cat >"$TMP/observations.json" <<'JSON'
{
  "mainframe": {"online": true, "updates_available": true},
  "colossus": {"online": false},
  "nexus": {"online": true, "in_use": true},
  "core": {"online": true, "reboot_required": true}
}
JSON

python3 "$CTL" --state-dir "$STATE" audit --observation-file "$TMP/observations.json" >/dev/null
assert_result mainframe UPDATE_AVAILABLE
assert_result colossus DEFERRED_OFFLINE
assert_result nexus DEFERRED_IN_USE
assert_result core HEALTHY
python3 - "$STATE/latest/core.json" <<'PY'
import json,sys
row=json.load(open(sys.argv[1]))
assert row["reboot_required"] is True and row["reboot_performed"] is False
assert any(x["code"] == "REBOOT_REQUIRED_EXTERNAL" for x in row["findings"])
PY

# A repeated timer-style audit has no executor evidence. It evaluates stored
# freshness only and must not create a new run or mutate the previous result.
before="$(find "$STATE/runs" -type f | wc -l | tr -d ' ')"
python3 "$CTL" --state-dir "$STATE" audit >"$TMP/freshness.json"
after="$(find "$STATE/runs" -type f | wc -l | tr -d ' ')"
[[ "$before" == "$after" ]] || fail "timer audit created a run without executor evidence"
python3 - "$TMP/freshness.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1]))
assert len(rows)==5, len(rows)
# liteflix-server has no audit history yet, so STALE_AUDIT is the correct answer for it
# rather than something this fixture should hide.
assert all(row["state"] != "STALE_AUDIT" for row in rows if row["host"] != "liteflix-server"), rows
assert any(row["host"] == "liteflix-server" and row["state"] == "STALE_AUDIT" for row in rows), rows
PY

# Missing history is stale rather than a generic failure.
rm -f "$STATE/latest/colossus.json"
python3 "$CTL" --state-dir "$STATE" audit --host colossus >"$TMP/stale.json"
python3 - "$TMP/stale.json" <<'PY'
import json,sys
row=json.load(open(sys.argv[1]))[0]
assert row["state"] == "STALE_AUDIT"
assert row["critical"] is True
PY

# A newer failure changes the reported state but retains the last observed
# reboot-required value from the stored result.
mkdir -p "$TMP/failure-reboot/latest" "$TMP/failure-reboot/failures"
python3 - "$TMP/failure-reboot" <<'PY'
import json,os,sys
base=sys.argv[1]
latest={"host":"core","run_id":"00000000-0000-0000-0000-000000000001","finished_at":"2026-01-01T00:00:00Z","phase":"check","result":"HEALTHY","reboot_required":True}
failure={"host":"core","occurred_at":"2999-01-01T00:00:00Z","failure_code":"AUDIT_FAILED"}
json.dump(latest,open(os.path.join(base,"latest/core.json"),"w"))
json.dump(failure,open(os.path.join(base,"failures/core.json"),"w"))
PY
python3 "$CTL" --state-dir "$TMP/failure-reboot" audit --host core >"$TMP/failure-reboot-status.json"
python3 - "$TMP/failure-reboot-status.json" <<'PY'
import json,sys
row=json.load(open(sys.argv[1]))[0]
assert row["state"] == "FAILED" and row["failure_code"] == "AUDIT_FAILED"
assert row["reboot_required"] is True, row
PY

# A stale policy revision is rejected when recording externally-produced state.
cat >"$TMP/stale-result.json" <<JSON
{"schema_version":1,"host":"core","run_id":"$(python3 -c 'import uuid; print(uuid.uuid4())')","policy_revision":"0000000000000000000000000000000000000000","plan_digest":null,"started_at":"2026-01-01T00:00:00Z","finished_at":"2026-01-01T00:00:01Z","phase":"check","result":"HEALTHY","resume_generation":0,"changes":[],"reboot_required":false,"reboot_performed":false,"findings":[],"verification":[]}
JSON
if python3 "$CTL" --state-dir "$STATE" record "$TMP/stale-result.json" >/dev/null 2>&1; then
  fail "accepted stale policy revision"
fi

# The record boundary must enforce the complete versioned result schema before
# either history or latest state becomes authoritative.
python3 - "$TMP/schema-cases" "$REV" <<'PY'
import copy,hashlib,json,os,sys,uuid
out,rev=sys.argv[1:]
os.makedirs(out)
base={"schema_version":1,"host":"core","run_id":str(uuid.uuid4()),"policy_revision":rev,"plan_digest":None,"started_at":"2026-01-01T00:00:00Z","finished_at":"2026-01-01T00:00:01Z","phase":"check","result":"HEALTHY","resume_generation":0,"changes":[],"reboot_required":False,"reboot_performed":False,"findings":[],"verification":[]}
cases={}
def add(name, mutate):
    row=copy.deepcopy(base); row["run_id"]=str(uuid.uuid4()); mutate(row); cases[name]=row
add("noncheck-null-digest", lambda r: r.update(phase="apply"))
add("invalid-phase", lambda r: r.update(phase="execute"))
add("missing-required", lambda r: r.pop("verification"))
add("extra-field", lambda r: r.update(unexpected=True))
add("invalid-host", lambda r: r.update(host="other"))
add("invalid-started-at", lambda r: r.update(started_at="yesterday"))
add("invalid-finished-at", lambda r: r.update(finished_at="2026-01-01"))
add("bad-finding", lambda r: r.update(findings=[{"severity":"urgent","code":"bad-code","message":"x","extra":1}]))
add("bad-verification", lambda r: r.update(verification=[{"check":"","status":"okay","message":"x"}]))
add("bad-change", lambda r: r.update(changes=[{"artifact":"","class":"other","action":"","status":"done","rollback":"maybe"}]))
def missing_provenance(row):
    row.update(phase="plan",changes=[{"artifact":"pkg","class":"os-quality","action":"upgrade pkg","status":"planned","rollback":"operator-procedure"}])
    row["plan_digest"]=hashlib.sha256(json.dumps(row["changes"],sort_keys=True,separators=(",",":")).encode("utf-8")).hexdigest()
add("change-missing-provenance", missing_provenance)
add("negative-generation", lambda r: r.update(resume_generation=-1))
add("wrong-schema-version", lambda r: r.update(schema_version=2))
for name,row in cases.items():
    with open(os.path.join(out,name+".json"),"w") as f: json.dump(row,f)
PY
for case in "$TMP/schema-cases"/*.json; do
  before="$(find "$STATE/runs" -type f | wc -l | tr -d ' ')"
  if python3 "$CTL" --state-dir "$STATE" record "$case" >/dev/null 2>&1; then
    fail "accepted schema-invalid payload: $(basename "$case")"
  fi
  after="$(find "$STATE/runs" -type f | wc -l | tr -d ' ')"
  [[ "$before" == "$after" ]] || fail "schema-invalid payload reached history: $(basename "$case")"
done

# Check may advance once to a plan under the same run ID; the digest and
# original start time are persisted, and a duplicate plan replay is a no-op.
python3 - "$TMP/valid-check.json" "$TMP/valid-plan.json" "$REV" <<'PY'
import hashlib,json,sys,uuid
run_id=str(uuid.uuid4()); revision=sys.argv[3]
base={"schema_version":1,"host":"core","run_id":run_id,"policy_revision":revision,"plan_digest":None,"started_at":"2026-01-01T00:00:00Z","finished_at":"2026-01-01T00:00:01Z","phase":"check","result":"UPDATE_AVAILABLE","resume_generation":0,"changes":[],"reboot_required":False,"reboot_performed":False,"findings":[],"verification":[]}
json.dump(base,open(sys.argv[1],"w"))
base["changes"]=[{"artifact":"fixture","class":"os-quality","owner":"host-maintenance","source":"test-fixture","action":"upgrade fixture","status":"planned","rollback":"operator-procedure"}]
digest=hashlib.sha256(json.dumps(base["changes"],sort_keys=True,separators=(",",":")).encode("utf-8")).hexdigest()
plan=dict(base); plan.update(plan_digest=digest,started_at="2026-01-01T00:00:05Z",finished_at="2026-01-01T00:00:06Z",phase="plan")
json.dump(plan,open(sys.argv[2],"w"))
invalid=dict(plan,plan_digest="a"*64)
json.dump(invalid,open(sys.argv[2]+".invalid","w"))
PY
python3 "$CTL" --state-dir "$STATE" record "$TMP/valid-check.json" >/dev/null
if python3 "$CTL" --state-dir "$STATE" record "$TMP/valid-plan.json.invalid" >/dev/null 2>&1; then
  fail "accepted a plan whose digest did not match its canonical changes"
fi
python3 "$CTL" --state-dir "$STATE" record "$TMP/valid-plan.json" >/dev/null
python3 - "$STATE" <<'PY'
import hashlib,json,os,sys
check=json.load(open(os.path.join(os.path.dirname(sys.argv[1]),"valid-check.json")))
run_path=os.path.join(sys.argv[1],"runs","core",check["run_id"]+".json")
row=json.load(open(run_path))
expected=hashlib.sha256(json.dumps(row["changes"],sort_keys=True,separators=(",",":")).encode("utf-8")).hexdigest()
assert row["phase"] == "plan" and row["plan_digest"] == expected
assert row["started_at"] == "2026-01-01T00:00:00Z", row
PY
python3 "$CTL" --state-dir "$STATE" record "$TMP/valid-plan.json" >/dev/null

# A duplicate run cannot replace its digest, and a plan cannot begin without
# the preceding check phase.
python3 - "$TMP/changed-digest.json" "$TMP/direct-plan.json" "$TMP/valid-plan.json" "$REV" <<'PY'
import hashlib,json,sys,uuid
valid=json.load(open(sys.argv[3]))
changes=[{"artifact":"other-package","class":"os-quality","owner":"host-maintenance","source":"test-fixture","action":"upgrade other-package","status":"planned","rollback":"operator-procedure"}]
digest=hashlib.sha256(json.dumps(changes,sort_keys=True,separators=(",",":")).encode("utf-8")).hexdigest()
changed=dict(valid,changes=changes,plan_digest=digest)
json.dump(changed,open(sys.argv[1],"w"))
direct=dict(changed,run_id=str(uuid.uuid4()))
json.dump(direct,open(sys.argv[2],"w"))
PY
if python3 "$CTL" --state-dir "$STATE" record "$TMP/changed-digest.json" >/dev/null 2>&1; then
  fail "accepted changed plan digest for known run_id"
fi
if python3 "$CTL" --state-dir "$STATE" record "$TMP/direct-plan.json" >/dev/null 2>&1; then
  fail "accepted plan without a prior check"
fi

# Latest freshness follows the newest completed run: replaying run A after a
# newer run B must not move the host pointer backwards.
python3 - "$TMP/older-run.json" "$TMP/newer-run.json" "$REV" <<'PY'
import json,sys,uuid
base={"schema_version":1,"host":"core","policy_revision":sys.argv[3],"plan_digest":None,"started_at":"2026-01-01T00:00:00Z","result":"HEALTHY","resume_generation":0,"changes":[],"reboot_required":False,"reboot_performed":False,"findings":[],"verification":[]}
older=dict(base,run_id=str(uuid.uuid4()),finished_at="2027-01-01T00:00:01Z",phase="check")
newer=dict(base,run_id=str(uuid.uuid4()),finished_at="2027-01-02T00:00:01Z",phase="check")
json.dump(older,open(sys.argv[1],"w")); json.dump(newer,open(sys.argv[2],"w"))
PY
python3 "$CTL" --state-dir "$STATE" record "$TMP/older-run.json" >/dev/null
python3 "$CTL" --state-dir "$STATE" record "$TMP/newer-run.json" >/dev/null
python3 "$CTL" --state-dir "$STATE" record "$TMP/older-run.json" >/dev/null
python3 - "$STATE/latest/core.json" "$TMP/newer-run.json" <<'PY'
import json,sys
latest=json.load(open(sys.argv[1])); newer=json.load(open(sys.argv[2]))
assert latest["run_id"] == newer["run_id"], (latest, newer)
assert latest["finished_at"] == newer["finished_at"]
PY

# Two processes racing different digests for one checked run must serialize:
# exactly one plan binds, and its immutable history/latest records agree.
python3 - "$CTL" "$STATE" "$REV" <<'PY'
import hashlib,json,os,subprocess,sys,tempfile,uuid
ctl,state,revision=sys.argv[1:]
run_id=str(uuid.uuid4())
base={"schema_version":1,"host":"core","run_id":run_id,"policy_revision":revision,"plan_digest":None,"started_at":"2028-01-01T00:00:00Z","finished_at":"2028-01-01T00:00:01Z","phase":"check","result":"UPDATE_AVAILABLE","resume_generation":0,"changes":[],"reboot_required":False,"reboot_performed":False,"findings":[],"verification":[]}
with tempfile.TemporaryDirectory() as temp:
    check=os.path.join(temp,"check.json")
    json.dump(base,open(check,"w"))
    subprocess.run([sys.executable,ctl,"--state-dir",state,"record",check],check=True)
    plans=[]
    for artifact in ("race-a","race-b"):
        changes=[{"artifact":artifact,"class":"os-quality","owner":"host-maintenance","source":"test-fixture","action":"upgrade "+artifact,"status":"planned","rollback":"operator-procedure"}]
        digest=hashlib.sha256(json.dumps(changes,sort_keys=True,separators=(",",":")).encode("utf-8")).hexdigest()
        row=dict(base,phase="plan",changes=changes,plan_digest=digest,finished_at="2028-01-01T00:00:02Z")
        path=os.path.join(temp,artifact+".json")
        json.dump(row,open(path,"w")); plans.append(path)
    processes=[subprocess.Popen([sys.executable,ctl,"--state-dir",state,"record",path],stdout=subprocess.PIPE,stderr=subprocess.PIPE) for path in plans]
    outcomes=[proc.communicate()+(proc.returncode,) for proc in processes]
    assert sum(code == 0 for _,_,code in outcomes) == 1, outcomes
    history=os.path.join(state,"runs","core",run_id+".json")
    latest=os.path.join(state,"latest","core.json")
    stored=json.load(open(history))
    assert stored["phase"] == "plan" and stored["changes"][0]["artifact"] in {"race-a","race-b"}
    assert json.load(open(latest)) == stored
PY

# Persistence rejects secret-shaped free-form evidence.
python3 - "$TMP/secret.json" "$REV" <<'PY'
import json,sys,uuid
json.dump({"schema_version":1,"host":"core","run_id":str(uuid.uuid4()),"policy_revision":sys.argv[2],"plan_digest":None,"started_at":"2026-01-01T00:00:00Z","finished_at":"2026-01-01T00:00:01Z","phase":"check","result":"FAILED","resume_generation":0,"changes":[],"reboot_required":False,"reboot_performed":False,"findings":[{"severity":"error","code":"AUDIT_FAILED","message":"token=do-not-store"}],"verification":[]},open(sys.argv[1],"w"))
PY
if python3 "$CTL" --state-dir "$STATE" record "$TMP/secret.json" >/dev/null 2>&1; then
  fail "persisted secret-like material"
fi

# The audit unit's ExecStart is pinned: it must run the controller's read-only
# `audit` verb unprivileged, and it must suppress bytecode writing. Without
# `-B`, CPython drops a `__pycache__` entry beside the controller (which has no
# `.py` extension), so a run as root leaves a root-owned file inside the
# Leon-owned checkout - gitignored, invisible to `git status`, and enough to
# fail `homelab-git-pull`'s ownership preflight every five minutes.
grep -Fqx 'ExecStart=/usr/bin/python3 -B /srv/homelab/host-maintenance/current/scripts/host-maintenance-controller audit' \
  "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'User=leon' "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'Group=leon' "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'CapabilityBoundingSet=' "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'ProtectSystem=strict' "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'NoNewPrivileges=yes' "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'RestrictSUIDSGID=yes' "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'InaccessiblePaths=-/srv/homelab/appdata -/srv/homelab/secrets -/srv/homelab/runtime -/var/lib/docker -/run/docker.sock -/var/run/docker.sock' \
  "$ROOT/hosts/core/systemd/host-maintenance-audit.service"
! grep -Eq '^User=root$|^Group=root$' "$ROOT/hosts/core/systemd/host-maintenance-audit.service" || \
  fail "audit unit executes as root"
grep -q '^OnCalendar=' "$ROOT/hosts/core/systemd/host-maintenance-audit.timer"
! grep -Eqi '(wake|reboot|apply)' "$ROOT/hosts/core/systemd/host-maintenance-audit.timer" || fail "timer contains mutation authority"

# Check may continue through plan, apply, and verify. Skipping a phase or
# mutating a stopped GPU-wave member is rejected.
python3 - "$TMP/apply-chain" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
os.makedirs(out, exist_ok=True)
run_id = str(uuid.uuid4())
base = {
    "schema_version": 1, "host": "mainframe", "run_id": run_id, "policy_revision": rev,
    "plan_digest": None, "started_at": "2026-02-01T00:00:00Z", "finished_at": "2026-02-01T00:00:01Z",
    "phase": "check", "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
    "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
}
json.dump(base, open(os.path.join(out, "check.json"), "w"))
changes = [{"artifact": "python-keyring", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "install-exact-keyring-lock", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
plan = dict(base, phase="plan", plan_digest=digest, changes=changes, finished_at="2026-02-01T00:00:02Z")
json.dump(plan, open(os.path.join(out, "plan.json"), "w"))
applied = [{**changes[0], "status": "applied", "before": "1", "after": "2"}]
apply = dict(plan, phase="apply", result="HEALTHY", changes=applied, finished_at="2026-02-01T00:00:03Z")
json.dump(apply, open(os.path.join(out, "apply.json"), "w"))
verify = dict(apply, phase="verify", result="HEALTHY", finished_at="2026-02-01T00:00:04Z",
              verification=[{"check": "tailscale-reachable", "status": "pass", "message": "ok"}])
json.dump(verify, open(os.path.join(out, "verify.json"), "w"))
skip = dict(apply, run_id=str(uuid.uuid4()), host="core")
json.dump(skip, open(os.path.join(out, "skip-apply.json"), "w"))
PY
python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/check.json" >/dev/null
python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/plan.json" >/dev/null
APPLY_RUN="$(python3 -c 'import json; print(json.load(open("'"$TMP"'/apply-chain/check.json"))["run_id"])')"
python3 "$CTL" --state-dir "$STATE" authorize-apply --host mainframe --run-id "$APPLY_RUN" >/dev/null
MAINFRAME_RECORD="$STATE/authorizations/mainframe/$APPLY_RUN.json"
cp "$MAINFRAME_RECORD" "$TMP/unconsumed.json"
if HOST_MAINTENANCE_KEYRING_SIGNING_KEY_FILE="$TMP/missing-key" \
  python3 "$CTL" --state-dir "$STATE" begin-apply --host mainframe --run-id "$APPLY_RUN" >"$TMP/start.json" 2>"$TMP/sign.err"; then
  fail "began Mainframe apply without the signing key"
fi
grep -Fq 'MAINFRAME_SIGNING_FAILED' "$TMP/sign.err"
[[ ! -s "$TMP/start.json" ]] || fail "failed signer published a grant"
cmp "$TMP/unconsumed.json" "$MAINFRAME_RECORD"
KEYRING_TEST_KEY="$TMP/ephemeral-keyring-signing.pem"
(umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$KEYRING_TEST_KEY" 2>/dev/null)
HOST_MAINTENANCE_KEYRING_SIGNING_KEY_FILE="$KEYRING_TEST_KEY" \
  python3 - "$CTL" "$STATE" "$APPLY_RUN" <<'PY'
import argparse
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import runpy
import sys
from unittest.mock import patch

controller, state, run_id = sys.argv[1:]
cmd = runpy.run_path(controller)["cmd_begin_apply"]
proof = Path(state) / "authorizations" / "mainframe" / f"{run_id}.json"
before = proof.read_bytes()
output = StringIO()
args = argparse.Namespace(state_dir=state, host="mainframe", run_id=run_id)
def fail_write(*args):
    raise OSError("test write failure")

with patch.dict(cmd.__globals__, {"atomic_write": fail_write}):
    with redirect_stdout(output):
        try:
            cmd(args)
        except OSError:
            pass
        else:
            raise AssertionError("begin returned success without persisting")
assert not output.getvalue(), "failed write published a signed grant"
assert proof.read_bytes() == before, "failed write consumed authorization"
PY
HOST_MAINTENANCE_KEYRING_SIGNING_KEY_FILE="$KEYRING_TEST_KEY" \
  python3 "$CTL" --state-dir "$STATE" begin-apply --host mainframe --run-id "$APPLY_RUN" >"$TMP/start.json"
python3 - "$TMP/start.json" "$MAINFRAME_RECORD" "$REV" <<'PY'
import base64, json, sys
with open(sys.argv[1]) as f:
    envelope = json.load(f)
with open(sys.argv[2]) as f:
    proof = json.load(f)
assert set(envelope) == {"payload", "signature"}
assert len(base64.b64decode(envelope["signature"], validate=True)) == 384
payload = json.loads(base64.b64decode(envelope["payload"], validate=True))
assert payload.pop("purpose") == "homelab.mainframe.keyring.begin-apply.v1"
assert payload == proof
assert proof["policy_revision"] == sys.argv[3]
PY
if python3 "$CTL" --state-dir "$STATE" begin-apply --host mainframe --run-id "$APPLY_RUN" >"$TMP/second-start.json" 2>"$TMP/second-start.err"; then
  fail "consumed Mainframe authorization twice"
fi
grep -Fq 'APPLY_AUTHORIZATION_CONSUMED' "$TMP/second-start.err"
[[ ! -s "$TMP/second-start.json" ]]
# Core accepts a matching record after the signed start window has closed.
python3 - "$MAINFRAME_RECORD" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as f:
    proof = json.load(f)
proof.update(authorized_at="2026-02-01T00:00:00Z", consumed_at="2026-02-01T00:00:02Z", expires_at="2026-02-01T00:15:00Z")
with open(path, "w") as f:
    json.dump(proof, f)
PY
python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/apply.json" >/dev/null
python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/apply.json" >/dev/null
python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/verify.json" >/dev/null
python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/verify.json" >/dev/null
if python3 "$CTL" --state-dir "$STATE" record "$TMP/apply-chain/skip-apply.json" >/dev/null 2>&1; then
  fail "accepted apply without a prior check/plan"
fi
python3 - "$STATE" "$TMP/apply-chain/check.json" <<'PY'
import json, os, sys
run_id = json.load(open(sys.argv[2]))["run_id"]
row = json.load(open(os.path.join(sys.argv[1], "runs", "mainframe", run_id + ".json")))
assert row["phase"] == "verify" and row["result"] == "HEALTHY"
assert row["started_at"] == "2026-02-01T00:00:00Z"
assert not os.path.exists(os.path.join(sys.argv[1], "authorizations", "mainframe", run_id + ".json"))
PY

# The authorization is consumed by `begin-apply` before mutation, not judged
# against the wall clock when the result is recorded. Four fixtures, one per case.
python3 - "$TMP/authority" "$REV" <<'PY'
import hashlib, json, os, sys, uuid
out, rev = sys.argv[1:]
changes = [{"artifact": "fixture", "class": "os-quality", "owner": "host-maintenance",
            "source": "test-fixture", "action": "upgrade fixture", "status": "planned",
            "rollback": "operator-procedure"}]
digest = hashlib.sha256(json.dumps(changes, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
for name in ("long", "unbegun", "twice", "expired"):
    directory = os.path.join(out, name)
    os.makedirs(directory, exist_ok=True)
    run_id = str(uuid.uuid4())
    base = {
        "schema_version": 1, "host": "core", "run_id": run_id, "policy_revision": rev,
        "plan_digest": None, "started_at": "2026-02-02T00:00:00Z",
        "finished_at": "2026-02-02T00:00:01Z", "phase": "check",
        "result": "UPDATE_AVAILABLE", "resume_generation": 0, "changes": [],
        "reboot_required": False, "reboot_performed": False, "findings": [], "verification": [],
    }
    plan = dict(base, phase="plan", plan_digest=digest, changes=changes,
                finished_at="2026-02-02T00:00:02Z")
    apply = dict(plan, phase="apply", result="HEALTHY",
                 changes=[{**changes[0], "status": "applied", "before": "1", "after": "2"}],
                 finished_at="2026-02-02T00:00:03Z")
    json.dump(base, open(os.path.join(directory, "check.json"), "w"))
    json.dump(plan, open(os.path.join(directory, "plan.json"), "w"))
    json.dump(apply, open(os.path.join(directory, "apply.json"), "w"))
    json.dump({"run_id": run_id}, open(os.path.join(directory, "meta.json"), "w"))
PY

# Exercise the gate with a fixed interleaving and a fixed clock.
python3 - "$CTL" "$TMP/authority/unbegun" <<'PY'
import argparse
from contextlib import contextmanager, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import runpy
import sys
from tempfile import TemporaryDirectory
import unittest
import uuid
from unittest.mock import patch

controller, fixture = map(Path, sys.argv[1:])
ctl = runpy.run_path(str(controller))["cmd_begin_apply"].__globals__


FAILED_CANARY = {"host": "mainframe", "run_id": "failed-canary", "result": "FAILED"}


class AuthorizationTests(unittest.TestCase):
    def seed(self, host, state=None, run_id=None):
        state = state or Path(self.enterContext(TemporaryDirectory()))
        for phase in ("check", "plan"):
            result = json.loads((fixture / f"{phase}.json").read_text())
            result["host"] = host
            result["run_id"] = run_id or result["run_id"]
            ctl["persist"](state, result)
        args = argparse.Namespace(state_dir=state, host=host, run_id=result["run_id"])
        self.enterContext(redirect_stdout(StringIO()))
        ctl["cmd_authorize_apply"](args)
        return args, ctl["authorization_path"](state, host, args.run_id)

    def apply(self, args, **changes):
        result = json.loads((fixture / "apply.json").read_text())
        result.update(host=args.host, run_id=args.run_id, **changes)
        return result

    def phase(self, args):
        run = args.state_dir / "runs" / args.host / f"{args.run_id}.json"
        return json.loads(run.read_text())["phase"]

    def stop(self, args):
        ctl["stop_waves"](args.state_dir, ctl["load_policy"](), FAILED_CANARY)

    def test_begin_then_stop_preserves_proof_and_accepts_report(self):
        args, approval = self.seed("colossus")
        ctl["cmd_begin_apply"](args)
        consumed = json.loads(approval.read_text())["consumed_at"]
        self.stop(args)
        self.assertEqual(json.loads(approval.read_text())["consumed_at"], consumed)
        ctl["persist"](args.state_dir, self.apply(args))
        self.assertEqual(self.phase(args), "apply")
        self.assertFalse(approval.exists())
        with self.assertRaisesRegex(ValueError, "wave gpu-workers stopped"):
            self.seed("colossus", args.state_dir, str(uuid.uuid4()))

    def test_stop_deletes_unconsumed_keeps_consumed(self):
        begun, begun_proof = self.seed("colossus", run_id=str(uuid.uuid4()))
        _, unbegun_proof = self.seed("colossus", begun.state_dir, str(uuid.uuid4()))
        ctl["cmd_begin_apply"](begun)
        for _ in range(2):  # a replayed verify re-runs the stop
            self.stop(begun)
            self.assertTrue(begun_proof.exists())
            self.assertFalse(unbegun_proof.exists())

    def test_record_rejects_missing_or_mismatched_proof_on_stopped_wave(self):
        args, approval = self.seed("colossus")
        ctl["cmd_begin_apply"](args)
        self.stop(args)
        proof = json.loads(approval.read_text())
        approval.write_text(json.dumps(dict(proof, plan_digest="0" * 64)))
        with self.assertRaisesRegex(ValueError, "APPLY_NOT_AUTHORIZED.*does not match"):
            ctl["persist"](args.state_dir, self.apply(args))
        self.assertEqual(self.phase(args), "plan")
        approval.unlink()
        with self.assertRaisesRegex(ValueError, "APPLY_NOT_AUTHORIZED"):
            ctl["persist"](args.state_dir, self.apply(args))
        self.assertEqual(self.phase(args), "plan")

    def test_stop_deletes_master_format_proof(self):
        args, approval = self.seed("colossus")
        legacy = json.loads(approval.read_text())
        legacy.pop("consumed_at", None)
        approval.write_text(json.dumps(legacy))
        self.stop(args)
        self.assertFalse(approval.exists())

    def test_wave_stop_wins_before_peer_can_begin(self):
        args, approval = self.seed("colossus")
        policy = ctl["load_policy"]()
        locked_wave = ctl["locked_wave"]

        @contextmanager
        def stop_before_peer_takes_wave_lock(base, name):
            with locked_wave(base, name):
                ctl["stop_waves"](base, policy, {
                    "host": "mainframe", "run_id": "failed-canary", "result": "FAILED",
                })
            with locked_wave(base, name):
                yield

        with patch.dict(ctl, locked_wave=stop_before_peer_takes_wave_lock):
            with self.assertRaisesRegex(ValueError, "wave gpu-workers stopped"):
                ctl["cmd_begin_apply"](args)
        self.assertFalse(approval.exists())
        with self.assertRaisesRegex(ValueError, "APPLY_NOT_AUTHORIZED"):
            ctl["persist"](args.state_dir, self.apply(args))
        self.assertEqual(self.phase(args), "plan")

    def test_issuance_retry_keeps_proof_for_in_flight_apply(self):
        args, approval = self.seed("core")
        ctl["cmd_begin_apply"](args)
        consumed = approval.read_bytes()
        try:
            ctl["cmd_authorize_apply"](args)
        except ValueError as exc:
            self.assertIn("APPLY_AUTHORIZATION_CONSUMED", str(exc))
        self.assertEqual(approval.read_bytes(), consumed, "issuance retry replaced consumption")
        with self.assertRaisesRegex(ValueError, "APPLY_AUTHORIZATION_CONSUMED"):
            ctl["cmd_begin_apply"](args)
        apply = json.loads((fixture / "apply.json").read_text())
        ctl["persist"](args.state_dir, apply)
        self.assertFalse(approval.exists())

    def test_begin_uses_pre_expiry_instant_as_consumption_stamp(self):
        args, approval = self.seed("core")
        expires = ctl["parse_time"](json.loads(approval.read_text())["expires_at"])
        tick = ctl["dt"].timedelta(microseconds=1)
        with patch.dict(ctl, now=iter((expires - tick, expires + tick)).__next__):
            ctl["cmd_begin_apply"](args)
        stamp = json.loads(approval.read_text())["consumed_at"]
        self.assertEqual(ctl["parse_time"](stamp), expires - tick)
        apply = json.loads((fixture / "apply.json").read_text())
        ctl["persist"](args.state_dir, apply)


unittest.main(argv=[sys.argv[0]], verbosity=2)
PY


seed_authority() { # <name> -> records the check and plan, prints the run_id
  local name="$1" run_id
  run_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["run_id"])' \
    "$TMP/authority/$name/meta.json")"
  python3 "$CTL" --state-dir "$STATE" record "$TMP/authority/$name/check.json" >/dev/null
  python3 "$CTL" --state-dir "$STATE" record "$TMP/authority/$name/plan.json" >/dev/null
  python3 "$CTL" --state-dir "$STATE" authorize-apply --host core --run-id "$run_id" >/dev/null
  printf '%s\n' "$run_id"
}

# A long apply: authorized and consumed inside the 15-minute window, recorded
# after it expired. The stamp is in the past, so record-time now() is later.
LONG_RUN="$(seed_authority long)"
python3 "$CTL" --state-dir "$STATE" begin-apply --host core --run-id "$LONG_RUN" >/dev/null
python3 - "$STATE/authorizations/core/$LONG_RUN.json" <<'PY'
import json, sys
path = sys.argv[1]
row = json.load(open(path))
row["authorized_at"] = "2020-01-01T00:00:00Z"
row["expires_at"] = "2020-01-01T00:15:00Z"
row["consumed_at"] = "2020-01-01T00:10:00Z"
json.dump(row, open(path, "w"))
PY
python3 "$CTL" --state-dir "$STATE" record "$TMP/authority/long/apply.json" >/dev/null \
  || fail "refused an apply that was consumed before expiry and recorded after it (EXPIRED expected never)"
python3 - "$STATE/runs/core/$LONG_RUN.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert row["phase"] == "apply" and row["result"] == "HEALTHY", row["phase"]
PY

# No begin-apply: the apply result is refused with APPLY_NOT_AUTHORIZED and the
# run stays at plan.
UNBEGUN_RUN="$(seed_authority unbegun)"
set +e
python3 "$CTL" --state-dir "$STATE" record "$TMP/authority/unbegun/apply.json" \
  >/dev/null 2>"$TMP/unbegun.err"
UNBEGUN_CODE=$?
set -e
[[ "$UNBEGUN_CODE" -eq 2 ]] || fail "recorded an apply with no begin-apply"
grep -Fq 'APPLY_NOT_AUTHORIZED' "$TMP/unbegun.err" || fail "missing APPLY_NOT_AUTHORIZED for an unbegun apply"
python3 - "$STATE/runs/core/$UNBEGUN_RUN.json" <<'PY'
import json, sys
row = json.load(open(sys.argv[1]))
assert row["phase"] == "plan", row["phase"]
PY

# A second begin-apply for the same record is refused with
# APPLY_AUTHORIZATION_CONSUMED, and the stamp is not moved.
TWICE_RUN="$(seed_authority twice)"
python3 "$CTL" --state-dir "$STATE" begin-apply --host core --run-id "$TWICE_RUN" >/dev/null
CONSUMED_BEFORE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["consumed_at"])' \
  "$STATE/authorizations/core/$TWICE_RUN.json")"
set +e
python3 "$CTL" --state-dir "$STATE" begin-apply --host core --run-id "$TWICE_RUN" \
  >/dev/null 2>"$TMP/twice.err"
TWICE_CODE=$?
set -e
[[ "$TWICE_CODE" -eq 2 ]] || fail "consumed the same authorization twice"
grep -Fq 'APPLY_AUTHORIZATION_CONSUMED' "$TMP/twice.err" || fail "missing APPLY_AUTHORIZATION_CONSUMED on the second begin-apply"
CONSUMED_AFTER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["consumed_at"])' \
  "$STATE/authorizations/core/$TWICE_RUN.json")"
[[ "$CONSUMED_BEFORE" == "$CONSUMED_AFTER" ]] || fail "second begin-apply moved consumed_at"

# An expired authorization cannot be begun: APPLY_AUTHORIZATION_EXPIRED.
EXPIRED_RUN="$(seed_authority expired)"
python3 - "$STATE/authorizations/core/$EXPIRED_RUN.json" <<'PY'
import json, sys
path = sys.argv[1]
row = json.load(open(path))
row["authorized_at"] = "2020-01-01T00:00:00Z"
row["expires_at"] = "2020-01-01T00:15:00Z"
json.dump(row, open(path, "w"))
PY
set +e
python3 "$CTL" --state-dir "$STATE" begin-apply --host core --run-id "$EXPIRED_RUN" \
  >/dev/null 2>"$TMP/expired.err"
EXPIRED_CODE=$?
set -e
[[ "$EXPIRED_CODE" -eq 2 ]] || fail "began an expired authorization"
grep -Fq 'APPLY_AUTHORIZATION_EXPIRED' "$TMP/expired.err" || fail "missing APPLY_AUTHORIZATION_EXPIRED"
python3 -c 'import json,sys; row=json.load(open(sys.argv[1])); assert "consumed_at" not in row' \
  "$STATE/authorizations/core/$EXPIRED_RUN.json" || fail "expired begin-apply stamped consumed_at"

# A run_id is one path segment. One carrying a separator or `..` is refused with
# RUN_ID_INVALID before a path is built, so begin-apply cannot read or write
# outside the authorization directory.
for BAD_RUN in 'a/b' '../escaped' '..' ''; do
  set +e
  python3 "$CTL" --state-dir "$STATE" begin-apply --host core --run-id "$BAD_RUN" \
    >/dev/null 2>"$TMP/badrun.err"
  BAD_CODE=$?
  set -e
  [[ "$BAD_CODE" -eq 2 ]] || fail "accepted a path-shaped run_id: '$BAD_RUN'"
  grep -Fq 'RUN_ID_INVALID' "$TMP/badrun.err" || fail "missing RUN_ID_INVALID for run_id '$BAD_RUN'"
done
[[ ! -e "$STATE/escaped.json" ]] || fail "begin-apply wrote outside the authorization directory"
[[ ! -e "$STATE/passwd.json" ]] || fail "begin-apply read outside the authorization directory"

echo "host-maintenance-controller tests passed"
