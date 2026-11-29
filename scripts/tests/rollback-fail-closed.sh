#!/usr/bin/env bash
# Issue #546: rollback must fail closed at every mandatory stage, and it must
# publish the deployment record through the same staged path as deploy (#466).
#
# Injects one failure at a time in a throwaway fixture repository and asserts:
# nonzero exit, clear recovery steps, previously published record and snapshot
# left byte-identical, no stray staging files, and no later Compose stage.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fixture="$(mktemp -d)"
cleanup() { rm -rf "$fixture"; }
trap cleanup EXIT

bash -n "$ROOT/scripts/rollback"
bash -n "$ROOT/scripts/lib/deploy-record.sh"
grep -Fq 'source "$ROOT/scripts/lib/deploy-record.sh"' "$ROOT/scripts/deploy"
grep -Fq 'source "$ROOT/scripts/lib/deploy-record.sh"' "$ROOT/scripts/rollback"
grep -Fq 'hl_publish_deployment_record' "$ROOT/scripts/deploy"
grep -Fq 'hl_publish_deployment_record' "$ROOT/scripts/rollback"

repo="$fixture/repo"
runtime="$fixture/runtime"
mkdir -p "$repo/scripts/lib" "$repo/apps/alpha" "$repo/apps/bravo" "$repo/backups" "$fixture/bin"

cp "$ROOT/scripts/rollback" "$repo/scripts/rollback"
chmod +x "$repo/scripts/rollback"
cp "$ROOT/scripts/lib/ui.sh" "$repo/scripts/lib/ui.sh"
cp "$ROOT/scripts/lib/lock.sh" "$repo/scripts/lib/lock.sh"
cp "$ROOT/scripts/lib/deploy-record.sh" "$repo/scripts/lib/deploy-record.sh"
cp "$ROOT/scripts/lib/core-apps.sh" "$repo/scripts/lib/core-apps.sh"
# Path exists so the sudo mock can match */homelab-backup.sh; the mock never
# executes the file.
: >"$repo/backups/homelab-backup.sh"
chmod +x "$repo/backups/homelab-backup.sh"

cat >"$repo/apps/alpha/compose.yaml" <<'EOF'
services:
  alpha:
    image: example.invalid/alpha:1
EOF
cat >"$repo/apps/bravo/compose.yaml" <<'EOF'
services:
  bravo:
    image: example.invalid/bravo:1
EOF
printf 'alpha\nbravo\n' >"$fixture/managed-apps.txt"
printf 'bravo\n' >"$fixture/stateful-apps.txt"

git -C "$repo" init -q
git -C "$repo" symbolic-ref HEAD refs/heads/master
git -C "$repo" add -A
git -C "$repo" \
  -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
  -c commit.gpgsign=false commit -qm 'fixture: rollback v1'
old_commit="$(git -C "$repo" rev-parse HEAD)"

cat >"$repo/apps/alpha/compose.yaml" <<'EOF'
services:
  alpha:
    image: example.invalid/alpha:2
EOF
cat >"$repo/apps/bravo/compose.yaml" <<'EOF'
services:
  bravo:
    image: example.invalid/bravo:2
EOF
git -C "$repo" add -A
git -C "$repo" \
  -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
  -c commit.gpgsign=false commit -qm 'fixture: rollback v2'

cat >"$fixture/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == '-n' ]] && shift
case "${1:-}" in
  docker)
    shift
    exec docker "$@"
    ;;
  */homelab-backup.sh)
    printf 'backup\n' >>"${FAKE_BACKUP_LOG:?}"
    echo 'simulated pre-rollback backup' >&2
    exit "${FAKE_BACKUP_RC:-0}"
    ;;
  install)
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-dir && "${2:-}" == '-d' ]]; then
      echo 'simulated deployment metadata directory install failure' >&2
      exit 61
    fi
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-json && "${2:-}" == '-m' && "${5:-}" == *.json.new ]]; then
      echo 'simulated deployment metadata install failure' >&2
      exit 62
    fi
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-snapshot && "${2:-}" == '-m' && "${5:-}" == *.yaml.new ]]; then
      echo 'simulated deployment compose-snapshot install failure' >&2
      exit 63
    fi
    shift
    exec install "$@"
    ;;
  mv)
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-snapshot-commit && "${3:-}" == *.yaml.new ]]; then
      echo 'simulated deployment compose-snapshot commit failure' >&2
      exit 64
    fi
    shift
    exec mv "$@"
    ;;
  *)
    exec "$@"
    ;;
esac
EOF

cat >"$fixture/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
app="${3:-}"; app="${app##*/}"
cmd="${6:-unknown}"
sub="${7:-}"
token="$cmd"
[[ -z "$sub" ]] || token="$cmd $sub"
printf '%s\n' "$token" >>"${FAKE_DOCKER_LOG:?}"
printf '%s\n' "$*" >>"${FAKE_DOCKER_FULL_LOG:?}"
if [[ -n "${FAKE_DOCKER_FAIL:-}" && "$token" == "$FAKE_DOCKER_FAIL" ]]; then
  echo "simulated ${token} failure in ${app}" >&2
  exit 51
fi
exit 0
EOF
chmod +x "$fixture/bin/sudo" "$fixture/bin/docker"

FAKE_DOCKER_FAIL='' FAKE_SUDO_FAIL='none' FAKE_BACKUP_RC=0
export FAKE_DOCKER_FAIL FAKE_SUDO_FAIL FAKE_BACKUP_RC

docker_log=''
full_log=''
backup_log=''
out=''
code=0

fail() {
  echo "$1" >&2
  printf 'exit=%s\n' "$code" >&2
  printf '%s\n' "${out:-<no output>}" >&2
  [[ -f "$docker_log" ]] && { echo '--- docker log ---' >&2; cat "$docker_log" >&2; }
  exit 1
}

record_sentinel='{"app":"SENTINEL","commit":"previous","deployed_at":"2020-01-01T00:00:00Z"}'
snapshot_sentinel='# previous compose snapshot'

seed_published() {
  local app="$1"
  mkdir -p "$runtime/deployments/$app"
  printf '%s\n' "$record_sentinel" >"$runtime/deployments/$app.json"
  printf '%s\n' "$snapshot_sentinel" >"$runtime/deployments/$app/compose.yaml"
}

assert_pair_unchanged() {
  local label="$1" app="$2"
  [[ "$(cat "$runtime/deployments/$app.json")" == "$record_sentinel" ]] \
    || fail "$label: replaced the previous record"
  [[ "$(cat "$runtime/deployments/$app/compose.yaml")" == "$snapshot_sentinel" ]] \
    || fail "$label: replaced the previous snapshot"
  [[ -z "$(find "$runtime/deployments" -name '*.new' -print -quit)" ]] \
    || fail "$label: left staging files behind"
}

run_rollback() {
  local label="$1" app="$2"
  shift 2
  docker_log="$fixture/docker.$label.log"
  full_log="$fixture/docker.$label.full.log"
  backup_log="$fixture/backup.$label.log"
  : >"$docker_log"
  : >"$full_log"
  : >"$backup_log"
  set +e
  out="$(
    PATH="$fixture/bin:$PATH" \
      FAKE_DOCKER_LOG="$docker_log" \
      FAKE_DOCKER_FULL_LOG="$full_log" \
      FAKE_BACKUP_LOG="$backup_log" \
      HL_MANAGED_FILE="$fixture/managed-apps.txt" \
      HL_STATEFUL_FILE="$fixture/stateful-apps.txt" \
      HL_RUNTIME_ROOT="$runtime" \
      HL_MUTATOR_LOCK="$fixture/mutator.lock.$label" \
      HL_LOCK_FORCE_FALLBACK=1 \
      NO_COLOR=1 \
      "$repo/scripts/rollback" "$app" --to "$old_commit" "$@" 2>&1
  )"
  code=$?
  set -e
}

expect_failure() {
  local label="$1" app="$2" message="$3"
  [[ "$code" -ne 0 ]] || fail "$label: rollback exited 0 after an injected failure"
  grep -Fq "$message" <<<"$out" || fail "$label: missing failure message '$message'"
  grep -Fq "previous deployments/${app}.json and compose snapshot were left unchanged" <<<"$out" \
    || fail "$label: missing recovery text that the published pair was left unchanged"
  grep -Eq 'retry|inspect|wait for the other backup|restore from the pre-' <<<"$out" \
    || fail "$label: missing actionable recovery steps"
  assert_pair_unchanged "$label" "$app"
}

assert_stage_ran() {
  local label="$1" stage="$2"
  grep -Fqx "$stage" "$docker_log" || fail "$label: stage '$stage' did not run"
}

assert_stage_skipped() {
  local label="$1" stage="$2"
  if grep -Fqx "$stage" "$docker_log"; then
    fail "$label: stage '$stage' ran after the injected failure"
  fi
}

assert_backup_skipped() {
  local label="$1"
  [[ ! -s "$backup_log" ]] || fail "$label: backup ran unexpectedly"
}

# --- stateful backup failures stop before Compose changes --------------------

seed_published bravo
FAKE_BACKUP_RC=42
run_rollback backup-fail bravo
expect_failure backup-fail bravo 'bravo: pre-rollback backup failed (exit 42)'
[[ "$code" -eq 42 ]] || fail "backup-fail: expected exit 42, got $code"
[[ -s "$backup_log" ]] || fail 'backup-fail: backup was not invoked'
assert_stage_skipped backup-fail pull
assert_stage_skipped backup-fail 'up -d'
assert_stage_skipped backup-fail ps
assert_stage_skipped backup-fail 'config --images'
FAKE_BACKUP_RC=0

seed_published bravo
FAKE_BACKUP_RC=75
run_rollback backup-lock bravo
[[ "$code" -eq 75 ]] || fail "backup-lock: expected exit 75, got $code"
grep -Fq 'pre-rollback backup did not run because another backup holds the lock' <<<"$out" \
  || fail 'backup-lock: missing backup-lock refusal'
grep -Fq 'refusing to roll back without a fresh recovery point' <<<"$out" \
  || fail 'backup-lock: missing fresh-recovery-point refusal'
grep -Fq "previous deployments/bravo.json and compose snapshot were left unchanged" <<<"$out" \
  || fail 'backup-lock: missing unchanged-pair recovery text'
grep -Fq 'wait for the other backup to finish' <<<"$out" \
  || fail 'backup-lock: missing wait-and-retry recovery steps'
assert_pair_unchanged backup-lock bravo
assert_stage_skipped backup-lock pull
assert_stage_skipped backup-lock 'up -d'
FAKE_BACKUP_RC=0

# --- Compose-stage failures (stateless alpha: no backup) ---------------------

seed_published alpha
FAKE_DOCKER_FAIL='pull'
run_rollback pull-fail alpha
expect_failure pull-fail alpha 'alpha: image pull failed (exit 51)'
assert_stage_ran pull-fail pull
assert_stage_skipped pull-fail 'up -d'
assert_stage_skipped pull-fail ps
assert_stage_skipped pull-fail 'config --images'
assert_backup_skipped pull-fail

seed_published alpha
FAKE_DOCKER_FAIL='up -d'
run_rollback up-wait-fail alpha
expect_failure up-wait-fail alpha 'alpha: compose up failed (exit 51)'
assert_stage_ran up-wait-fail 'up -d'
grep -Fq -- '--wait' "$full_log" || fail 'up-wait-fail: compose up did not pass --wait'
assert_stage_skipped up-wait-fail ps
assert_stage_skipped up-wait-fail 'config --images'

seed_published alpha
FAKE_DOCKER_FAIL='ps'
run_rollback ps-fail alpha
expect_failure ps-fail alpha 'alpha: compose ps failed (exit 51)'
assert_stage_ran ps-fail ps
assert_stage_skipped ps-fail 'config --images'

# --- Publication failures: staged writes and the snapshot commit point -------

FAKE_DOCKER_FAIL=''
seed_published alpha
FAKE_SUDO_FAIL=meta-snapshot
run_rollback snapshot-stage alpha
expect_failure snapshot-stage alpha 'alpha: deployment-record publication failed (exit 63)'
assert_stage_ran snapshot-stage 'config --images'

seed_published alpha
FAKE_SUDO_FAIL=meta-json
run_rollback record-stage alpha
expect_failure record-stage alpha 'alpha: deployment-record publication failed (exit 62)'

seed_published alpha
FAKE_SUDO_FAIL=meta-dir
run_rollback meta-dir alpha
expect_failure meta-dir alpha 'alpha: deployment-record publication failed (exit 61)'

seed_published alpha
FAKE_SUDO_FAIL=meta-snapshot-commit
run_rollback snapshot-commit alpha
expect_failure snapshot-commit alpha 'alpha: deployment-record publication failed (exit 64)'
FAKE_SUDO_FAIL=none

# --- dry-run still returns before mutation or publication --------------------

rm -rf "$runtime"
run_rollback dry-run alpha --dry-run
[[ "$code" -eq 0 ]] || fail "dry-run: expected exit 0, got $code"
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'dry-run: wrote deployment metadata'
grep -Fq '[dry-run]' <<<"$out" || fail 'dry-run: did not print the planned commands'
assert_backup_skipped dry-run
# Read-only Compose validation runs before the dry-run plan is printed.
assert_stage_ran dry-run 'config --quiet'
assert_stage_skipped dry-run pull
assert_stage_skipped dry-run 'up -d'
assert_stage_skipped dry-run ps

# --- healthy rollback publishes both artifacts through the shared path -------

rm -rf "$runtime"
run_rollback healthy alpha
[[ "$code" -eq 0 ]] || fail "healthy: rollback failed with exit $code: $out"
[[ -s "$runtime/deployments/alpha.json" ]] || fail 'healthy: did not write deployment metadata'
[[ -f "$runtime/deployments/alpha/compose.yaml" ]] || fail 'healthy: did not write the compose snapshot'
hist_file="$fixture/alpha.v1.yaml"
git -C "$repo" show "$old_commit:apps/alpha/compose.yaml" >"$hist_file"
cmp -s "$runtime/deployments/alpha/compose.yaml" "$hist_file" \
  || fail 'healthy: published snapshot is not the historical Compose file'
[[ "$(jq -r '.rollback' "$runtime/deployments/alpha.json")" == true ]] \
  || fail 'healthy: record is missing rollback:true'
[[ "$(jq -r '.commit' "$runtime/deployments/alpha.json")" == "$old_commit" ]] \
  || fail 'healthy: record commit is not the rollback target'
want_sha="$(sha256sum "$hist_file" | awk '{print $1}')"
[[ "$(jq -r '.compose_sha256' "$runtime/deployments/alpha.json")" == "$want_sha" ]] \
  || fail 'healthy: compose_sha256 does not match the historical Compose file'
assert_stage_ran healthy pull
assert_stage_ran healthy 'up -d'
assert_stage_ran healthy ps
assert_stage_ran healthy 'config --images'
grep -Fq -- '--wait' "$full_log" || fail 'healthy: compose up did not pass --wait'
assert_backup_skipped healthy
[[ -z "$(find "$runtime/deployments" -name '*.new' -print -quit)" ]] \
  || fail 'healthy: left staging files behind'

# Stateful success still requires backup, then publishes through the same path.
rm -rf "$runtime"
run_rollback healthy-stateful bravo
[[ "$code" -eq 0 ]] || fail "healthy-stateful: rollback failed with exit $code: $out"
grep -Fqx backup "$backup_log" || fail 'healthy-stateful: pre-rollback backup did not run'
[[ "$(jq -r '.rollback' "$runtime/deployments/bravo.json")" == true ]] \
  || fail 'healthy-stateful: record is missing rollback:true'
git -C "$repo" show "$old_commit:apps/bravo/compose.yaml" >"$fixture/bravo.v1.yaml"
cmp -s "$runtime/deployments/bravo/compose.yaml" "$fixture/bravo.v1.yaml" \
  || fail 'healthy-stateful: published snapshot is not the historical Compose file'
[[ -z "$(find "$runtime/deployments" -name '*.new' -print -quit)" ]] \
  || fail 'healthy-stateful: left staging files behind'

echo 'Rollback fail-closed tests passed.'
