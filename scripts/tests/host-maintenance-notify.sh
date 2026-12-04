#!/usr/bin/env bash
# Offline tests for host-maintenance ntfy mapping. Never send to a real topic.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NOTIFY="$ROOT/scripts/host-maintenance-notify"
CTL="$ROOT/scripts/host-maintenance-controller"
POLICY="$ROOT/config/host-maintenance.json"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -x "$NOTIFY" ]] || fail "host-maintenance-notify must be executable"

# The verify controller must stay a non-pager. Paging lives in the notify script
# and must not take a dependency on GPU-wave marker files.
python3 - "$CTL" "$NOTIFY" <<'PY'
from pathlib import Path
import sys
ctl, notify = Path(sys.argv[1]).read_text(), Path(sys.argv[2]).read_text()
assert "discord" not in ctl.lower() and "discord" not in notify.lower()
assert "ntfy" not in ctl.lower()
assert "curl" not in ctl
assert "uptime-kuma" in ctl
assert "ntfy" in notify.lower()
assert "uptime-kuma" in notify
assert "load_wave_marker" not in notify and "stop_waves" not in notify
assert "wave_marker_path" not in notify
PY

STATE="$TMP/state"
mkdir -p "$STATE/latest" "$STATE/failures" "$STATE/waves" "$TMP/bin"

write_latest() {
  python3 - "$STATE" "$@" <<'PY'
import json, os, sys
base = sys.argv[1]
host, result, phase, finished = sys.argv[2:6]
payload = {
    "schema_version": 1,
    "host": host,
    "run_id": sys.argv[6],
    "policy_revision": "a" * 40,
    "plan_digest": None if phase == "check" else "b" * 64,
    "started_at": "2026-01-01T00:00:00Z",
    "finished_at": finished,
    "phase": phase,
    "result": result,
    "resume_generation": 0,
    "changes": [],
    "reboot_required": False,
    "reboot_performed": False,
    "findings": json.loads(sys.argv[7]) if len(sys.argv) > 7 else [],
    "verification": json.loads(sys.argv[8]) if len(sys.argv) > 8 else [],
}
path = os.path.join(base, "latest", host + ".json")
json.dump(payload, open(path, "w"))
PY
}

dry_run() {
  python3 "$NOTIFY" --state-dir "$STATE" --dry-run --at "$1" ${2:+--host "$2"}
}

assert_quiet() {
  local at="$1" host="${2:-}"
  python3 - "$STATE" "$at" "$host" "$NOTIFY" <<'PY'
import json, subprocess, sys
state, at, host, notify = sys.argv[1:5]
cmd = [sys.executable, notify, "--state-dir", state, "--dry-run", "--at", at]
if host:
    cmd.extend(["--host", host])
out = subprocess.check_output(cmd, text=True)
payload = json.loads(out)
assert payload["notifications"] == [], payload
PY
}

# Routine success, updates, approval, reboot-pending, and policy deferrals stay quiet.
write_latest core HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000001
write_latest nexus UPDATE_AVAILABLE check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000002
write_latest mainframe APPROVAL_REQUIRED plan 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000003
write_latest colossus REBOOT_PENDING verify 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000004
assert_quiet 2026-09-01T01:00:00Z core
assert_quiet 2026-09-01T01:00:00Z nexus
assert_quiet 2026-09-01T01:00:00Z mainframe
assert_quiet 2026-09-01T01:00:00Z colossus

write_latest colossus DEFERRED_OFFLINE check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000005
write_latest mainframe DEFERRED_IN_USE apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000006
assert_quiet 2026-09-01T01:00:00Z colossus
assert_quiet 2026-09-01T01:00:00Z mainframe

# A GPU-wave marker without an actionable result is not a pager. Notify must
# not inspect or depend on verify/marker rework.
python3 - "$STATE" <<'PY'
import json, os, sys
json.dump({"wave": "gpu-workers", "stopped": True, "failed_host": "mainframe"},
          open(os.path.join(sys.argv[1], "waves", "gpu-workers.json"), "w"))
PY
write_latest mainframe HEALTHY verify 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000007
assert_quiet 2026-09-01T01:00:00Z mainframe

# HEALTHY verify with skipped/pending checks stays quiet: paging keys off the
# persisted result, not the in-flux skip-as-healthy verify rule.
write_latest nexus HEALTHY verify 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000008 \
  '[]' '[{"check":"tailscale-reachable","status":"skipped","message":"platform probe unavailable"}]'
assert_quiet 2026-09-01T01:00:00Z nexus

# Apply failure and any failed verify result page. Do not require
# PATCHED_VERIFY_FAILED as the only verify-failure state.
write_latest core FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000010 \
  '[{"severity":"error","code":"APPLY_FAILED","message":"apt apply failed"}]'
python3 - "$TMP/apply.json" "$NOTIFY" "$STATE" <<'PY'
import json, subprocess, sys
out_path, notify, state = sys.argv[1:]
out = subprocess.check_output(
    [sys.executable, notify, "--state-dir", state, "--dry-run", "--at", "2026-09-01T01:00:00Z", "--host", "core"],
    text=True)
json.dump(json.loads(out), open(out_path, "w"), indent=2)
payload = json.loads(out)
assert len(payload["notifications"]) == 1, payload
row = payload["notifications"][0]
assert row["host"] == "core" and row["reason"] == "APPLY_FAILED"
assert row["action"] == "dry-run" and row["priority"] == 5
assert "apply failed" in row["title"]
assert "APPLY_FAILED" in row["body"]
assert "00000000-0000-0000-0000-000000000010" in row["body"]
assert "discord" not in json.dumps(row).lower()
PY

write_latest colossus FAILED verify 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000011 \
  '[{"severity":"error","code":"VERIFY_HOOKS_UNAVAILABLE","message":"platform probe unavailable"}]' \
  '[{"check":"nvidia-smi","status":"skipped","message":"platform probe unavailable"}]'
python3 - "$NOTIFY" "$STATE" <<'PY'
import json, subprocess, sys
out = json.loads(subprocess.check_output(
    [sys.executable, sys.argv[1], "--state-dir", sys.argv[2], "--dry-run",
     "--at", "2026-09-01T01:00:00Z", "--host", "colossus"], text=True))
row = out["notifications"][0]
assert row["reason"] == "VERIFY_FAILED", row
assert "nvidia-smi" in row["body"]
assert row["title"].endswith("verify failed")
PY

write_latest mainframe PATCHED_VERIFY_FAILED verify 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000012 \
  '[{"severity":"error","code":"SERVICE_VERIFY_FAILED","message":"declared check failed"}]' \
  '[{"check":"ollama-http","status":"fail","message":"ollama-http failed"}]'
python3 - "$NOTIFY" "$STATE" <<'PY'
import json, subprocess, sys
out = json.loads(subprocess.check_output(
    [sys.executable, sys.argv[1], "--state-dir", sys.argv[2], "--dry-run",
     "--at", "2026-09-01T01:00:00Z", "--host", "mainframe"], text=True))
row = out["notifications"][0]
assert row["reason"] == "VERIFY_FAILED", row
assert "ollama-http" in row["body"]
assert "SERVICE_VERIFY_FAILED" in row["body"]
PY

# Non-critical stale is quiet; critical stale is policy-driven and pages even
# when the last result was a quiet deferral.
write_latest colossus DEFERRED_OFFLINE check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000013
# colossus stale_after=336h, critical_after=720h
assert_quiet 2026-09-16T00:00:00Z colossus  # 15 days: stale, not critical
python3 - "$NOTIFY" "$STATE" <<'PY'
import json, subprocess, sys
out = json.loads(subprocess.check_output(
    [sys.executable, sys.argv[1], "--state-dir", sys.argv[2], "--dry-run",
     "--at", "2026-10-02T00:00:00Z", "--host", "colossus"], text=True))
assert len(out["notifications"]) == 1, out
row = out["notifications"][0]
assert row["reason"] == "CRITICAL_STALE"
assert "critically stale" in row["title"]
assert "Asleep, offline, or in-use deferral is not the alert" in row["body"]
PY

# Missing history is critically stale.
rm -f "$STATE/latest/nexus.json"
python3 - "$NOTIFY" "$STATE" <<'PY'
import json, subprocess, sys
out = json.loads(subprocess.check_output(
    [sys.executable, sys.argv[1], "--state-dir", sys.argv[2], "--dry-run",
     "--at", "2026-09-01T00:00:00Z", "--host", "nexus"], text=True))
row = out["notifications"][0]
assert row["reason"] == "CRITICAL_STALE"
assert "never" in row["fingerprint"]
PY

# Failure marker newer than latest result pages as audit failure.
write_latest nexus HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000014
python3 - "$STATE" <<'PY'
import json, os, sys
json.dump({"host": "nexus", "occurred_at": "2026-09-01T02:00:00Z", "failure_code": "AUDIT_FAILED"},
          open(os.path.join(sys.argv[1], "failures", "nexus.json"), "w"))
PY
python3 - "$NOTIFY" "$STATE" <<'PY'
import json, subprocess, sys
out = json.loads(subprocess.check_output(
    [sys.executable, sys.argv[1], "--state-dir", sys.argv[2], "--dry-run",
     "--at", "2026-09-01T03:00:00Z", "--host", "nexus"], text=True))
row = out["notifications"][0]
assert row["reason"] == "AUDIT_FAILED"
assert "AUDIT_FAILED" in row["body"]
assert row["fingerprint"] == "AUDIT_FAILED:AUDIT_FAILED:2026-09-01T02:00:00Z", row
assert "00000000-0000-0000-0000-000000000014" not in row["fingerprint"]
PY

# Dry-run never reads ntfy secrets or invokes curl.
cat >"$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl-was-invoked" >&2
exit 42
EOF
chmod +x "$TMP/bin/curl"
PATH="$TMP/bin:$PATH" python3 "$NOTIFY" --state-dir "$STATE" --dry-run \
  --at 2026-09-01T03:00:00Z --host nexus >/dev/null

# Send path uses a fixture env and PATH curl shim. Topic stays out of stdout/stderr.
cat >"$TMP/ntfy.env" <<'EOF'
NTFY_SERVER=http://127.0.0.1:9
NTFY_TOPIC=super-secret-maintenance-topic
EOF
: >"$TMP/curl-args"
: >"$TMP/curl-stdin"
: >"$TMP/curl-body"
cat >"$TMP/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$TMP/curl-args"
cat > "$TMP/curl-stdin"
for arg in "\$@"; do
  case "\$arg" in
    @*) cp "\${arg#@}" "$TMP/curl-body" ;;
  esac
done
exit 0
EOF
chmod +x "$TMP/bin/curl"
cat >"$TMP/bin/logger" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP/bin/logger"

write_latest core FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000020 \
  '[{"severity":"error","code":"APPLY_FAILED","message":"token=should-already-be-gone"}]'
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host core \
  >"$TMP/sent.json" 2>"$TMP/sent.err"

python3 - "$TMP/sent.json" "$TMP/sent.err" "$TMP/curl-args" "$TMP/curl-stdin" "$STATE" "$TMP/curl-body" <<'PY'
import json, os, sys
sent, err = open(sys.argv[1]).read(), open(sys.argv[2]).read()
args, stdin, state = open(sys.argv[3]).read(), open(sys.argv[4]).read(), sys.argv[5]
body_file = open(sys.argv[6]).read()
topic = "super-secret-maintenance-topic"
assert topic not in sent and topic not in err
assert topic not in args
payload = json.loads(sent)
assert payload["notifications"][0]["action"] == "sent"
assert payload["notifications"][0]["reason"] == "APPLY_FAILED"
assert "[REDACTED]" in payload["notifications"][0]["body"]
assert "token=should-already-be-gone" not in payload["notifications"][0]["body"]
assert "--connect-timeout" in args and "5" in args.split()
assert "--max-time" in args and "15" in args.split()
assert "--config" in args.split() and "-" in args.split()
assert "--data-binary" in args.split()
assert any(tok.startswith("@") for tok in args.split())
assert "http://127.0.0.1:9/super-secret-maintenance-topic" in stdin
assert stdin.count("url =") == 1
assert "data-binary" not in stdin
assert "Title:" not in stdin and "Priority:" not in stdin
assert "Title: host-maintenance: core apply failed" in args
assert "Priority: 5" in args
assert "APPLY_FAILED" in body_file
receipts = os.listdir(os.path.join(state, "notifications", "core"))
assert any(name.endswith(".json") for name in receipts)
PY

# Replay of the same apply failure does not send again.
: >"$TMP/curl-args"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host core \
  >"$TMP/dup.json" 2>"$TMP/dup.err"
python3 - "$TMP/dup.json" "$TMP/curl-args" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
assert payload["notifications"][0]["action"] == "skipped-duplicate"
assert open(sys.argv[2]).read() == ""
PY

# A second audit failure at a new occurred_at pages again; the same marker does not.
write_latest nexus HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000030
python3 - "$STATE" <<'PY'
import json, os, sys
json.dump({"host": "nexus", "occurred_at": "2026-09-01T04:00:00Z", "failure_code": "AUDIT_FAILED"},
          open(os.path.join(sys.argv[1], "failures", "nexus.json"), "w"))
PY
: >"$TMP/curl-args"
: >"$TMP/curl-stdin"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T05:00:00Z --host nexus \
  >"$TMP/audit1.json" 2>"$TMP/audit1.err"
python3 - "$TMP/audit1.json" "$TMP/curl-args" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
assert payload["notifications"][0]["action"] == "sent", payload
assert payload["notifications"][0]["fingerprint"] == "AUDIT_FAILED:AUDIT_FAILED:2026-09-01T04:00:00Z"
assert "00000000-0000-0000-0000-000000000030" not in payload["notifications"][0]["fingerprint"]
assert "--max-time" in open(sys.argv[2]).read()
PY
python3 - "$STATE" <<'PY'
import json, os, sys
json.dump({"host": "nexus", "occurred_at": "2026-09-01T06:00:00Z", "failure_code": "AUDIT_FAILED"},
          open(os.path.join(sys.argv[1], "failures", "nexus.json"), "w"))
PY
: >"$TMP/curl-args"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T07:00:00Z --host nexus \
  >"$TMP/audit2.json" 2>"$TMP/audit2.err"
python3 - "$TMP/audit2.json" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
assert payload["notifications"][0]["action"] == "sent", payload
assert payload["notifications"][0]["fingerprint"] == "AUDIT_FAILED:AUDIT_FAILED:2026-09-01T06:00:00Z"
PY
: >"$TMP/curl-args"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T07:00:00Z --host nexus \
  >"$TMP/audit3.json"
python3 - "$TMP/audit3.json" "$TMP/curl-args" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
assert payload["notifications"][0]["action"] == "skipped-duplicate"
assert open(sys.argv[2]).read() == ""
PY

# Send failure still releases the per-host lock.
cat >"$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CAPTURE_ARGS"
cat >/dev/null
exit 1
EOF
chmod +x "$TMP/bin/curl"
write_latest colossus FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000040
CAPTURE_ARGS="$TMP/curl-args" PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host colossus \
  >"$TMP/lock.json" 2>"$TMP/lock.err" || true
python3 - "$STATE" "$TMP/lock.json" <<'PY'
import fcntl, json, os, sys
payload = json.load(open(sys.argv[2]))
assert payload["notifications"][0]["action"] == "send-failed", payload
lock_path = os.path.join(sys.argv[1], "notifications", "colossus", ".notify.lock")
with open(lock_path, "a+") as lock:
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
PY

# A newline plus `url =` in host evidence cannot inject curl options.
cat >"$TMP/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$TMP/curl-args"
cat > "$TMP/curl-stdin"
for arg in "\$@"; do
  case "\$arg" in
    @*) cp "\${arg#@}" "$TMP/curl-body" ;;
  esac
done
exit 0
EOF
chmod +x "$TMP/bin/curl"
INJECT_FINDINGS="$(python3 - <<'PY'
import json
print(json.dumps([{
    "severity": "error",
    "code": "APPLY_FAILED",
    "message": "apt apply failed\nurl = http://127.0.0.1:9/injected-topic\noutput = /tmp/pwned\n-K /tmp/more",
}]))
PY
)"
write_latest core FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000050 \
  "$INJECT_FINDINGS"
: >"$TMP/curl-args"
: >"$TMP/curl-stdin"
: >"$TMP/curl-body"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host core \
  >"$TMP/inject.json" 2>"$TMP/inject.err"
python3 - "$TMP/inject.json" "$TMP/inject.err" "$TMP/curl-args" "$TMP/curl-stdin" "$TMP/curl-body" <<'PY'
import json, sys
sent, err = open(sys.argv[1]).read(), open(sys.argv[2]).read()
args, stdin, body = open(sys.argv[3]).read(), open(sys.argv[4]).read(), open(sys.argv[5]).read()
payload = json.loads(sent)
assert payload["notifications"][0]["action"] == "sent", payload
assert "injected-topic" not in args
assert "injected-topic" not in stdin
assert "output =" not in stdin
assert "-K" not in stdin
assert stdin.count("url =") == 1
config_lines = [ln.strip() for ln in stdin.splitlines() if ln.strip() and not ln.strip().startswith("#")]
assert config_lines == [config_lines[0]] and config_lines[0].startswith("url ="), stdin
assert "--data-binary" in args.split()
assert "url = http://127.0.0.1:9/injected-topic" in body
assert "output = /tmp/pwned" in body
assert "super-secret-maintenance-topic" not in sent and "super-secret-maintenance-topic" not in err
assert "super-secret-maintenance-topic" not in args
PY

# If the per-host receipt directory is not writable after a successful send,
# a sibling fallback receipt still suppresses the next page, later hosts still
# run, and both failures of receipt writes are logged without aborting the loop.
write_latest mainframe HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000051
write_latest colossus HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000052
write_latest nexus HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000053
write_latest core HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000054
write_latest liteflix-server HEALTHY check 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000057
rm -f "$STATE/failures/nexus.json"
write_latest mainframe FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000055 \
  '[{"severity":"error","code":"APPLY_FAILED","message":"mainframe apply failed"}]'
write_latest colossus FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000056 \
  '[{"severity":"error","code":"APPLY_FAILED","message":"colossus apply failed"}]'
: >"$TMP/curl-n"
cat >"$TMP/bin/curl" <<EOF
#!/usr/bin/env bash
n=0
[[ -f "$TMP/curl-n" ]] && n=\$(cat "$TMP/curl-n")
n=\$((n + 1))
echo "\$n" > "$TMP/curl-n"
printf '%s\n' "\$@" > "$TMP/curl-args"
cat >/dev/null
if [[ "\$n" -eq 1 ]]; then
  chmod a-w "$STATE/notifications/mainframe"
fi
exit 0
EOF
chmod +x "$TMP/bin/curl"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z \
  >"$TMP/receipt.json" 2>"$TMP/receipt.err"
python3 - "$TMP/receipt.json" "$TMP/receipt.err" "$STATE" "$TMP/curl-n" <<'PY'
import json, os, sys
payload = json.load(open(sys.argv[1]))
err = open(sys.argv[2]).read()
state = sys.argv[3]
actions = {row["host"]: row["action"] for row in payload["notifications"]}
assert actions["mainframe"] == "sent", payload
assert actions["colossus"] == "sent", payload
assert "receipt written to fallback path" in err
assert "super-secret-maintenance-topic" not in err
mainframe_files = os.listdir(os.path.join(state, "notifications", "mainframe"))
assert not any(name.endswith(".json") for name in mainframe_files), mainframe_files
fallback = [name for name in os.listdir(os.path.join(state, "notifications"))
            if name.startswith("mainframe__") and name.endswith(".json")]
assert fallback, "expected sibling fallback receipt"
colossus_files = os.listdir(os.path.join(state, "notifications", "colossus"))
assert any(name.endswith(".json") for name in colossus_files), colossus_files
assert open(sys.argv[4]).read().strip() == "2"
PY
chmod u+w "$STATE/notifications/mainframe" || true
: >"$TMP/curl-args"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host mainframe \
  >"$TMP/receipt2.json"
python3 - "$TMP/receipt2.json" "$TMP/curl-args" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
assert payload["notifications"][0]["action"] == "skipped-duplicate"
assert open(sys.argv[2]).read() == ""
PY
: >"$TMP/curl-args"
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host colossus \
  >"$TMP/receipt3.json"
python3 - "$TMP/receipt3.json" "$TMP/curl-args" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
assert payload["notifications"][0]["action"] == "skipped-duplicate"
assert open(sys.argv[2]).read() == ""
PY

# If no receipt can be written, log loudly, keep later hosts moving, and exit 2.
write_latest mainframe FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000057 \
  '[{"severity":"error","code":"APPLY_FAILED","message":"mainframe apply failed again"}]'
write_latest colossus FAILED apply 2026-09-01T00:00:00Z 00000000-0000-0000-0000-000000000058 \
  '[{"severity":"error","code":"APPLY_FAILED","message":"colossus apply failed again"}]'
: >"$TMP/curl-n"
cat >"$TMP/bin/curl" <<EOF
#!/usr/bin/env bash
n=0
[[ -f "$TMP/curl-n" ]] && n=\$(cat "$TMP/curl-n")
n=\$((n + 1))
echo "\$n" > "$TMP/curl-n"
cat >/dev/null
if [[ "\$n" -eq 1 ]]; then
  chmod a-w "$STATE/notifications/mainframe"
  chmod a-w "$STATE/notifications"
fi
exit 0
EOF
chmod +x "$TMP/bin/curl"
set +e
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/ntfy.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z \
  >"$TMP/receipt4.json" 2>"$TMP/receipt4.err"
receipt_rc=$?
set -e
chmod u+w "$STATE/notifications" "$STATE/notifications/mainframe" "$STATE/notifications/colossus" || true
[[ "$receipt_rc" -eq 2 ]] || fail "total receipt-write failure should exit 2, got $receipt_rc"
python3 - "$TMP/receipt4.json" "$TMP/receipt4.err" "$TMP/curl-n" <<'PY'
import json, sys
payload = json.load(open(sys.argv[1]))
err = open(sys.argv[2]).read()
actions = {row["host"]: row["action"] for row in payload["notifications"]}
assert actions["mainframe"] == "sent", payload
assert actions["colossus"] == "sent", payload
assert "receipt write failed" in err
assert "next run may duplicate this page" in err
assert "super-secret-maintenance-topic" not in err
assert open(sys.argv[3]).read().strip() == "2"
PY

# Missing env fails closed without logging a topic-shaped value.
PATH="$TMP/bin:$PATH" NTFY_ENV="$TMP/missing.env" python3 "$NOTIFY" \
  --state-dir "$STATE" --at 2026-09-01T01:00:00Z --host mainframe \
  >"$TMP/missing.json" 2>"$TMP/missing.err" && fail "missing ntfy env succeeded"
grep -Fq 'ntfy env file is missing or unreadable' "$TMP/missing.err" || fail "missing env error"
grep -Fqv 'super-secret-maintenance-topic' "$TMP/missing.err" || fail "topic leaked on missing env"

# systemd: notify is a non-mutating pager; audit remains secret-inaccessible.
NOTIFY_UNIT="$ROOT/hosts/core/systemd/host-maintenance-notify.service"
NOTIFY_TIMER="$ROOT/hosts/core/systemd/host-maintenance-notify.timer"
AUDIT_UNIT="$ROOT/hosts/core/systemd/host-maintenance-audit.service"
grep -Fqx 'ExecStart=/usr/bin/python3 /srv/homelab/host-maintenance/current/scripts/host-maintenance-notify' "$NOTIFY_UNIT"
grep -Fqx 'BindReadOnlyPaths=/srv/homelab/secrets/uptime-kuma/ntfy.env:/run/host-maintenance/ntfy.env' "$NOTIFY_UNIT"
grep -Fq 'InaccessiblePaths=-/srv/homelab/appdata -/srv/homelab/secrets' "$NOTIFY_UNIT"
grep -Fq 'ReadWritePaths=/var/lib/homelab/host-maintenance' "$NOTIFY_UNIT"
! grep -Eqi '(wake|reboot|apply)' "$NOTIFY_UNIT" "$NOTIFY_TIMER" || fail "notify unit grants mutation authority"
! grep -Eq '^User=leon$' "$NOTIFY_UNIT" || fail "notify unit cannot read ntfy.env as leon"
grep -q '^OnCalendar=' "$NOTIFY_TIMER"
grep -Fqx 'Unit=host-maintenance-notify.service' "$NOTIFY_TIMER"
grep -Fq 'InaccessiblePaths=-/srv/homelab/appdata -/srv/homelab/secrets' "$AUDIT_UNIT"
! grep -Fq 'BindReadOnlyPaths=/srv/homelab/secrets/uptime-kuma/ntfy.env' "$AUDIT_UNIT" || \
  fail "audit unit must not gain ntfy secret access"

# Policy keeps Kuma as runtime owner and ntfy as the maintenance pager.
jq -e '
  .monitoring.runtime_health_owner == "uptime-kuma" and
  .monitoring.maintenance_notifications == "ntfy" and
  .monitoring.routine_success == "quiet" and
  .monitoring.deferred_offline_alert == false and
  .monitoring.deferred_in_use_alert == false and
  .monitoring.notify_on_critical_stale == true and
  (.monitoring.notify_on_results | sort) == (["FAILED","PATCHED_VERIFY_FAILED"] | sort) and
  .monitoring.ntfy_priority == 5 and
  .monitoring.ntfy_env == "/run/host-maintenance/ntfy.env"
' "$POLICY" >/dev/null

echo "host-maintenance-notify tests passed"
