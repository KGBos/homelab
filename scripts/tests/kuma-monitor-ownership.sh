#!/usr/bin/env bash
# Ownership inventory is the contract for seed-monitors.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SEED="$ROOT/apps/uptime-kuma/scripts/seed-monitors.sh"
OWNED="$ROOT/apps/uptime-kuma/owned-monitors.txt"
LOADER="$ROOT/apps/uptime-kuma/scripts/owned-monitors.sh"

bash -n "$SEED"
bash -n "$LOADER"

# shellcheck source=../../apps/uptime-kuma/scripts/owned-monitors.sh
source "$LOADER"
kuma_load_owned_monitors "$OWNED"
[[ -n "$KUMA_DESIRED_MONITORS" ]]
[[ -n "$KUMA_RETIRED_MONITORS" ]]
grep -Fqx 'Arcane' <<<"$KUMA_RETIRED_MONITORS"
grep -Fqx 'qBittorrent seeding' <<<"$KUMA_RETIRED_MONITORS"
grep -Fqx 'Host Monolith' <<<"$KUMA_RETIRED_MONITORS"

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
