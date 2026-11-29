#!/usr/bin/env bash
# Ownership inventory is the contract for seed and read-only stale preview.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SEED="$ROOT/apps/uptime-kuma/scripts/seed-monitors.sh"
OWNED="$ROOT/apps/uptime-kuma/owned-monitors.txt"
LOADER="$ROOT/apps/uptime-kuma/scripts/owned-monitors.sh"

bash -n "$SEED"
bash -n "$LOADER"
bash -n "$ROOT/scripts/reconcile"

if grep -Fq 'UPDATE monitor SET active = 0 WHERE name IN' "$ROOT/scripts/reconcile"; then
  echo "reconcile still scrapes retired monitor names from SQL" >&2
  exit 1
fi
if grep -Fq "s/^[[:space:]]*('" "$ROOT/scripts/reconcile"; then
  echo "reconcile still scrapes desired monitor names from SQL" >&2
  exit 1
fi

# shellcheck source=../../apps/uptime-kuma/scripts/owned-monitors.sh
source "$LOADER"
kuma_load_owned_monitors "$OWNED"
[[ -n "$KUMA_DESIRED_MONITORS" ]]
[[ -n "$KUMA_RETIRED_MONITORS" ]]
grep -Fqx 'Arcane' <<<"$KUMA_RETIRED_MONITORS"
grep -Fqx 'qBittorrent seeding' <<<"$KUMA_RETIRED_MONITORS"
grep -Fqx 'Host Monolith' <<<"$KUMA_RETIRED_MONITORS"
if grep -Fqx 'qBittorrent transfer status' <<<"$KUMA_MANAGED_MONITORS"; then
  echo "manually provisioned Push monitor must not be in the ownership inventory" >&2
  exit 1
fi

seed_desired="$(sed -n "s/^[[:space:]]*('\\([^']*\\)'.*/\\1/p" "$SEED")"
inv_desired="$(printf '%s\n' "$KUMA_DESIRED_MONITORS" | sed '/^$/d' | sort)"
seed_desired_sorted="$(printf '%s\n' "$seed_desired" | sed '/^$/d' | sort)"
if [[ "$inv_desired" != "$seed_desired_sorted" ]]; then
  echo "owned-monitors.txt desired names drift from seed INSERT names" >&2
  diff -u <(printf '%s\n' "$seed_desired_sorted") <(printf '%s\n' "$inv_desired") >&2 || true
  exit 1
fi

detach_names="$(
  python3 - "$SEED" <<'PY'
import re
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
match = re.search(r"DELETE FROM monitor_group.*?name IN \((.*?)\)", text, re.S)
if match is None:
    raise SystemExit("seed-monitors.sh has no monitor_group detach name list")
for name in re.findall(r"'([^']+)'", match.group(1)):
    print(name)
PY
)"
while IFS= read -r name; do
  [[ -n "$name" ]] || continue
  grep -Fqx "$name" <<<"$KUMA_RETIRED_MONITORS" || {
    echo "seed group-detach names '$name' is not retired in owned-monitors.txt" >&2
    exit 1
  }
done <<<"$detach_names"

fixture="$(mktemp -d)"
cleanup() { rm -rf "$fixture"; }
trap cleanup EXIT
mkdir -p "$fixture/repo/units"
printf 'active\n' >"$fixture/repo/config-managed-apps.txt"
printf 'active\thttp://127.0.0.1:3000\n' >"$fixture/repo/services.tsv"
printf 'active\n' >"$fixture/repo/units/homelab-active.service"
cat >"$fixture/docker.tsv" <<'EOF'
active-container|active|/srv/homelab/infra/apps/active|active:latest
EOF
cat >"$fixture/tailscale.json" <<'EOF'
{"Self":{"CapMap":{"services/active":[{"Name":"svc:active"}]}}}
EOF
cat >"$fixture/serve.json" <<'EOF'
{"Services":{"svc:active":{}}}
EOF
printf 'homelab-active.service enabled\n' >"$fixture/systemd.txt"

run_prune() {
  HL_MANAGED_FILE="$fixture/repo/config-managed-apps.txt" \
  HL_SERVICES_FILE="$fixture/repo/services.tsv" \
  HL_SYSTEMD_UNITS_DIR="$fixture/repo/units" \
  HL_KUMA_MONITORS="$1" \
  HL_RECONCILE_DOCKER_PS_FILE="$fixture/docker.tsv" \
  HL_RECONCILE_TS_STATUS_FILE="$fixture/tailscale.json" \
  HL_RECONCILE_TS_SERVE_FILE="$fixture/serve.json" \
  HL_RECONCILE_SYSTEMD_FILE="$fixture/systemd.txt" \
  HL_RECONCILE_MONITORS_FILE="$2" \
  HL_RECONCILE_ROOT="$fixture/repo" \
  HL_RUNTIME_ROOT="$fixture/runtime" \
  "$ROOT/scripts/reconcile" --prune --json
}

# Production inventory: retired leftovers are STALE; a manual monitor stays UNMANAGED.
printf '%s\n' \
  'Vaultwarden' \
  'Arcane' \
  'Host Monolith' \
  'qBittorrent seeding' \
  'qBittorrent transfer status' \
  'Manual Monitor' >"$fixture/live-monitors.txt"
json="$(run_prune "$OWNED" "$fixture/live-monitors.txt")"
jq -e '
  .read_only
  and (.resources | map(select(.kind=="monitor" and .name=="Arcane" and .state=="STALE")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="Host Monolith" and .state=="STALE")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="qBittorrent seeding" and .state=="STALE")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="Manual Monitor" and .state=="UNMANAGED")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="qBittorrent transfer status" and .state=="UNMANAGED")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="Vaultwarden")) | length==0)
  and (.resources | map(select(.kind=="monitor" and .state=="STALE" and (.name=="Manual Monitor" or .name=="qBittorrent transfer status"))) | length==0)
' <<<"$json" >/dev/null

# SQL text is not the ownership contract: a one-line UPDATE IN() must not claim a name.
cat >"$fixture/repo/owned-monitors.txt" <<'EOF'
Active Monitor|desired
Retired Monitor|retired
EOF
printf "UPDATE monitor SET active = 0 WHERE name IN ('SQL Only Name');\n" >"$fixture/repo/seed-monitors.sql"
printf '%s\n' 'Active Monitor' 'Retired Monitor' 'SQL Only Name' 'Manual Monitor' >"$fixture/sql-live.txt"
json="$(run_prune "$fixture/repo/owned-monitors.txt" "$fixture/sql-live.txt")"
jq -e '
  .read_only
  and (.resources | map(select(.kind=="monitor" and .name=="Retired Monitor" and .state=="STALE")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="SQL Only Name" and .state=="UNMANAGED")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="Manual Monitor" and .state=="UNMANAGED")) | length==1)
  and (.resources | map(select(.kind=="monitor" and .name=="SQL Only Name" and .state=="STALE")) | length==0)
' <<<"$json" >/dev/null

# Missing inventory is UNAVAILABLE; preview must not classify monitors.
set +e
json="$(run_prune "$fixture/missing-owned-monitors.txt" "$fixture/sql-live.txt")"
code=$?
set -e
[[ "$code" -eq 1 ]]
jq -e '
  .read_only
  and .unavailable_count >= 1
  and (.resources | map(select(.kind=="monitor-roster" and .state=="UNAVAILABLE")) | length==1)
  and (.resources | map(select(.kind=="monitor")) | length==0)
' <<<"$json" >/dev/null

cat >"$fixture/bad-owned.txt" <<'EOF'
Active Monitor|desired
Broken Row
EOF
set +e
json="$(run_prune "$fixture/bad-owned.txt" "$fixture/sql-live.txt")"
code=$?
set -e
[[ "$code" -eq 1 ]]
jq -e '
  .read_only
  and (.resources | map(select(.kind=="monitor-roster" and .state=="UNAVAILABLE")) | length==1)
  and (.resources | map(select(.kind=="monitor")) | length==0)
' <<<"$json" >/dev/null

# Seed consumes the same inventory and fails closed without it.
db="$(mktemp -u).db"
sqlite3 "$db" "CREATE TABLE monitor (id INTEGER PRIMARY KEY, name TEXT, active INTEGER); CREATE TABLE monitor_group (monitor_id INTEGER);"
set +e
out="$(HL_KUMA_MONITORS="$fixture/missing-owned-monitors.txt" bash "$SEED" "$db" 2>&1)"
code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'Missing or invalid monitor ownership inventory' <<<"$out"
[[ "$(sqlite3 "$db" 'SELECT count(*) FROM monitor;')" == "0" ]]
rm -f "$db"

echo "Uptime Kuma monitor ownership tests passed."
