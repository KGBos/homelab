#!/usr/bin/env bash
# Scaffold tests. Writes only under a temp directory.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NEW="$ROOT/scripts/new"

bash -n "$NEW"
bash -n "$ROOT/scripts/seed-kuma"

set +e
out="$("$NEW" --dry-run lab 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'already exists' <<<"$out"

set +e
out="$("$NEW" --dashboard daily demo-app 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq -- '--dashboard and --monitor require --service' <<<"$out"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/apps" "$TMP/config"
cat >"$TMP/config/managed-apps.txt" <<'EOF'
# test
actual-budget
lab
EOF
cat >"$TMP/config/surfaces.tsv" <<'EOF'
# app                    dashboard      monitor
actual-budget            daily          loopback, public, page
lab                      experiments    none
EOF

export HL_APPS_DIR="$TMP/apps"
export HL_MANAGED_FILE="$TMP/config/managed-apps.txt"
export HL_SURFACES_FILE="$TMP/config/surfaces.tsv"

# Read-only previews do not wait on the mutator lock; writes fail closed with
# the contention code before touching the app tree or roster.
lock="$TMP/mutator.lock"
mkdir -p "$lock.d"
printf '%s\n' "$$" >"$lock.d/pid"
out="$(HL_MUTATOR_LOCK="$lock" HL_LOCK_FORCE_FALLBACK=1 "$NEW" --dry-run held-preview 2>&1)"
grep -Fq '[dry-run] mkdir' <<<"$out"
set +e
out="$(HL_MUTATOR_LOCK="$lock" HL_LOCK_FORCE_FALLBACK=1 "$NEW" held-write 2>&1)"; code=$?
set -e
[[ "$code" -eq 75 ]]
grep -Fq 'holds' <<<"$out"
[[ ! -e "$TMP/apps/held-write" ]]

# Seed-kuma shares the same mutex as rollback/deploy, so it cannot stop the
# container or rewrite the database while another mutator owns the lock.
mkdir -p "$TMP/kuma/scripts"
printf 'services: {}\n' >"$TMP/kuma/compose.yaml"
for script in seed-monitors.sh seed-docker-host.sh seed-status-page.sh seed-notifications.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/kuma/scripts/$script"
  chmod +x "$TMP/kuma/scripts/$script"
done
touch "$TMP/kuma/kuma.db"
set +e
out="$(HL_KUMA_DIR="$TMP/kuma" HL_KUMA_DB="$TMP/kuma/kuma.db" \
  HL_MUTATOR_LOCK="$lock" HL_LOCK_FORCE_FALLBACK=1 \
  "$ROOT/scripts/seed-kuma" 2>&1)"; code=$?
set -e
[[ "$code" -eq 75 ]]
grep -Fq 'holds' <<<"$out"

rm -rf "$lock.d"

set +e
out="$("$NEW" --dry-run demo-app 2>&1)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq '[dry-run] mkdir' <<<"$out"
grep -Fq '[dry-run] write' <<<"$out"
! grep -Fq 'deploy.sh' <<<"$out" || { echo "new.sh:79: forbidden match present" >&2; exit 1; }
[[ ! -d "$TMP/apps/demo-app" ]]

"$NEW" --listen 127.0.0.1:3998 demo-app
[[ -f "$TMP/apps/demo-app/APP.md" ]]
[[ -f "$TMP/apps/demo-app/compose.yaml" ]]
[[ ! -e "$TMP/apps/demo-app/deploy.sh" ]]
grep -Fq 'sudo scripts/deploy demo-app' "$TMP/apps/demo-app/APP.md"
grep -Fqx 'demo-app' "$TMP/config/managed-apps.txt"
grep -Fq 'service: none' "$TMP/apps/demo-app/APP.md"
grep -Fq '127.0.0.1:3998' "$TMP/apps/demo-app/compose.yaml"
if grep -Fq 'demo-app' "$TMP/config/surfaces.tsv"; then
  echo "service: none app must not be added to surfaces.tsv" >&2
  exit 1
fi

"$NEW" --service demo-svc --dashboard daily --monitor 'loopback, public' demo-svc
grep -Fqx 'demo-svc' "$TMP/config/managed-apps.txt"
grep -Fq 'service: svc:demo-svc' "$TMP/apps/demo-svc/APP.md"
grep -Eq '^demo-svc[[:space:]]+daily[[:space:]]+loopback, public$' "$TMP/config/surfaces.tsv"

names=()
while IFS= read -r line; do [[ -n "$line" ]] && names+=("$line"); done < <(sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$TMP/config/managed-apps.txt")
[[ "${names[0]}" == "actual-budget" ]]
[[ "${names[1]}" == "demo-app" ]]
[[ "${names[2]}" == "demo-svc" ]]
[[ "${names[3]}" == "lab" ]]

set +e
out="$("$NEW" demo-app 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'already exists' <<<"$out"

set +e
out="$("$ROOT/scripts/seed-kuma" --dry-run 2>&1)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'seed-monitors.sh' <<<"$out"
grep -Fq 'seed-notifications.sh' <<<"$out"

echo "Scaffold tests passed."
