#!/usr/bin/env bash
# scripts/drive-temp-watchdog.sh: thresholds, alert retries and dedupe, recovery,
# and the sustained-critical shutdown (dry run). Mocks every host command.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# 1. Shell syntax check
bash -n "$ROOT/scripts/drive-temp-watchdog.sh"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

mock_bin="$tmp/bin"
mkdir -p "$mock_bin"

mock_temp_file="$tmp/mock_temp"
mock_temp_recheck_file="$tmp/mock_temp_recheck"
echo "35" > "$mock_temp_file"
echo "35" > "$mock_temp_recheck_file"
mock_temp_step_file="$tmp/mock_temp_step"
echo "0" > "$mock_temp_step_file"

mock_curl_log="$tmp/curl_requests.log"
touch "$mock_curl_log"
mock_curl_fail_file="$tmp/curl_fail"
echo "0" > "$mock_curl_fail_file"

# Mock smartctl returns initial temp on step 0, recheck temp on step 1
cat > "$mock_bin/smartctl" << 'MOCK_SMART'
#!/usr/bin/env bash
step="$(cat "$MOCK_TEMP_STEP")"
if [[ "$step" -eq 0 ]]; then
  temp="$(cat "$MOCK_TEMP_FILE")"
  echo "1" > "$MOCK_TEMP_STEP"
else
  temp="$(cat "$MOCK_TEMP_RECHECK_FILE")"
fi
echo "194 Temperature_Celsius     0x0022   100   100   000    Old_age   Always       -       $temp"
MOCK_SMART
chmod +x "$mock_bin/smartctl"

# Mock timeout: strip timeout duration and exec command directly
cat > "$mock_bin/timeout" << 'MOCK_TIMEOUT'
#!/usr/bin/env bash
shift 1
exec "$@"
MOCK_TIMEOUT
chmod +x "$mock_bin/timeout"

# Mock curl: log payload; mock_curl_fail_file 1 = network failure, http = the
# server answers with an HTTP error (like real curl: exit 22 only with --fail).
cat > "$mock_bin/curl" << 'MOCK_CURL'
#!/usr/bin/env bash
fail="$(cat "$MOCK_CURL_FAIL_FILE" 2>/dev/null || echo "0")"
if [[ "$fail" == "1" ]]; then
  exit 1
fi
if [[ "$fail" == "http" ]]; then
  for a in "$@"; do
    [[ "$a" == "--fail" || "$a" =~ ^-[a-zA-Z]*f[a-zA-Z]*$ ]] && exit 22
  done
  exit 0
fi
echo "$@" >> "$MOCK_CURL_LOG"
exit 0
MOCK_CURL
chmod +x "$mock_bin/curl"

# Mock btrfs: answers only for the vault's label, as the real command would
cat > "$mock_bin/btrfs" << 'MOCK_BTRFS'
#!/usr/bin/env bash
[[ "$*" == "filesystem show ProBox" ]] || exit 1
echo "	devid    1 size 10.91TiB used 5.00TiB path /dev/sda"
MOCK_BTRFS
chmod +x "$mock_bin/btrfs"

# Mock findmnt for data mount
cat > "$mock_bin/findmnt" << 'MOCK_FINDMNT'
#!/usr/bin/env bash
exit 1
MOCK_FINDMNT
chmod +x "$mock_bin/findmnt"

export PATH="$mock_bin:$PATH"
export MOCK_TEMP_FILE="$mock_temp_file"
export MOCK_TEMP_RECHECK_FILE="$mock_temp_recheck_file"
export MOCK_TEMP_STEP="$mock_temp_step_file"
export MOCK_CURL_LOG="$mock_curl_log"
export MOCK_CURL_FAIL_FILE="$mock_curl_fail_file"

state_dir="$tmp/state"
webhook_file="$tmp/webhook.env"
echo "DISCORD_WEBHOOK_URL=https://discord.com/api/webhooks/mock-webhook-token" > "$webhook_file"

run_watchdog() {
  echo "0" > "$mock_temp_step_file"
  STATE_DIR="${STATE_DIR:-$state_dir}" \
  WEBHOOK_FILE="${WEBHOOK_FILE:-$webhook_file}" \
  WARN_TEMP="${WARN_TEMP:-50}" \
  CRIT_TEMP="${CRIT_TEMP:-55}" \
  RECHECK_DELAY="${RECHECK_DELAY:-0}" \
  DRY_RUN="${DRY_RUN:-1}" \
  bash "$ROOT/scripts/drive-temp-watchdog.sh" "$@"
}

echo "=== Test 1: Configuration validation ==="
set +e
out="$(WARN_TEMP="abc" run_watchdog 2>&1)"
rc=$?
set -e
[[ "$rc" -eq 1 ]]
grep -q "FATAL: WARN_TEMP must be numeric" <<< "$out"

set +e
out="$(WARN_TEMP="60" CRIT_TEMP="50" run_watchdog 2>&1)"
rc=$?
set -e
[[ "$rc" -eq 1 ]]
grep -q "FATAL: WARN_TEMP must be < CRIT_TEMP" <<< "$out"

echo "=== Test 2: Normal / OK temperature run ==="
echo "38" > "$mock_temp_file"
echo "38" > "$mock_temp_recheck_file"
out="$(run_watchdog)"
grep -q "OK: /dev/sda 38C" <<< "$out"
[[ ! -f "$state_dir/warned_sda" ]]
[[ ! -f "$state_dir/crit_sda" ]]
[[ ! -s "$mock_curl_log" ]]

echo "=== Test 3: Warning alert retries on delivery failure ==="
echo "52" > "$mock_temp_file"
echo "52" > "$mock_temp_recheck_file"
echo "1" > "$mock_curl_fail_file" # Webhook fails

out="$(run_watchdog)"
grep -q "WARN: discord post failed; will retry next run" <<< "$out"
[[ ! -f "$state_dir/warned_sda" ]] # Flag MUST NOT be written on failure

# Second run: webhook now succeeds
echo "0" > "$mock_curl_fail_file"
out="$(run_watchdog)"
grep -q "ALERT: WARNING: /dev/sda at 52C" <<< "$out"
[[ -f "$state_dir/warned_sda" ]] # Flag MUST be written on success
grep -q "WARNING: /dev/sda at 52C" "$mock_curl_log"

# Third run: warning is deduped
out="$(run_watchdog)"
grep -q "INFO: /dev/sda still warm at 52C (already warned)" <<< "$out"

# Reset flags for critical test
rm -f "$state_dir/warned_sda" "$state_dir/crit_sda"
: > "$mock_curl_log"

echo "=== Test 4: Critical alert retries on delivery failure ==="
# Drive spikes to 56C (>= 55C), then drops to 52C on re-check (no shutdown)
echo "56" > "$mock_temp_file"
echo "52" > "$mock_temp_recheck_file"
echo "1" > "$mock_curl_fail_file" # Webhook fails

out="$(run_watchdog)"
grep -q "CRITICAL: /dev/sda at 56C" <<< "$out"
grep -q "WARN: discord post failed; will retry next run" <<< "$out"
grep -q "INFO: /dev/sda dropped to 52C on re-check; no shutdown." <<< "$out"

# CRITICAL ASSERTION: The critical marker flag MUST NOT be created if webhook delivery failed!
if [[ -f "$state_dir/crit_sda" ]]; then
  echo "FAIL: crit_sda marker was written despite failed delivery!" >&2
  exit 1
fi

echo "=== Test 4b: Later run retries critical alert until delivery succeeds ==="
# Drive spikes to 56C again, drops to 52C on re-check. Webhook succeeds this time.
echo "56" > "$mock_temp_file"
echo "52" > "$mock_temp_recheck_file"
echo "0" > "$mock_curl_fail_file"

out="$(run_watchdog)"
grep -q "ALERT: CRITICAL: /dev/sda at 56C" <<< "$out"
grep -q "INFO: /dev/sda dropped to 52C on re-check; no shutdown." <<< "$out"
grep -q "CRITICAL: /dev/sda at 56C" "$mock_curl_log"

# Marker MUST now exist after successful delivery
if [[ ! -f "$state_dir/crit_sda" ]]; then
  echo "FAIL: crit_sda marker was not written after successful delivery!" >&2
  exit 1
fi

echo "=== Test 4c: Subsequent critical episode with marker present is deduped ==="
curl_log_count_before="$(wc -l < "$mock_curl_log" | tr -d ' ')"
out="$(run_watchdog)"
grep -q "INFO: /dev/sda still critical at 56C (already alerted)" <<< "$out"
curl_log_count_after="$(wc -l < "$mock_curl_log" | tr -d ' ')"
[[ "$curl_log_count_before" -eq "$curl_log_count_after" ]]

echo "=== Test 5: Recovery clears flags ==="
echo "40" > "$mock_temp_file"
echo "40" > "$mock_temp_recheck_file"
out="$(run_watchdog)"
grep -q "OK: /dev/sda 40C" <<< "$out"
[[ ! -f "$state_dir/crit_sda" ]]
[[ ! -f "$state_dir/warned_sda" ]]

echo "=== Test 6: Sustained critical temperature triggers shutdown in DRY_RUN ==="
echo "58" > "$mock_temp_file"
echo "58" > "$mock_temp_recheck_file"
out="$(run_watchdog)"
grep -q "ALERT: CRITICAL: /dev/sda at 58C" <<< "$out"
grep -q "ALERT: CRITICAL sustained: /dev/sda still 58C" <<< "$out"
grep -q "DRY_RUN: would run 'systemctl poweroff' here" <<< "$out"

echo "=== Test 6b: An HTTP error from Discord is retried, not marked sent ==="
rm -f "$state_dir/warned_sda" "$state_dir/crit_sda"
echo "52" > "$mock_temp_file"
echo "52" > "$mock_temp_recheck_file"
echo "http" > "$mock_curl_fail_file"
out="$(run_watchdog)"
grep -q "WARN: discord post failed; will retry next run" <<< "$out"
[[ ! -f "$state_dir/warned_sda" ]]
echo "0" > "$mock_curl_fail_file"
out="$(run_watchdog)"
[[ -f "$state_dir/warned_sda" ]]

echo "=== Test 7: Unresolvable vault pages BLIND and fails ==="
set +e
out="$(VAULT_LABEL=NoSuchLabel run_watchdog 2>&1)"
rc=$?
set -e
[[ "$rc" -eq 1 ]]
grep -q "WATCHDOG BLIND: cannot resolve Vault member drives" <<< "$out"

echo "=== Test 8: core.yml installs the script where the unit runs it ==="
grep -qx 'ExecStart=/usr/local/bin/drive-temp-watchdog.sh' "$ROOT/hosts/core/systemd/drive-temp-watchdog.service"
grep -q 'src: "{{ playbook_dir }}/../scripts/drive-temp-watchdog.sh"' "$ROOT/ansible/core.yml"
grep -q 'dest: /usr/local/bin/drive-temp-watchdog.sh' "$ROOT/ansible/core.yml"

echo "All drive-temp-watchdog tests passed successfully!"
