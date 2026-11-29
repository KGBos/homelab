#!/usr/bin/env bash
# Offline regression for issue #725 decisions 1 and 4:
#
#   1. New backup stamps are written under /srv/data, every consumer's default
#      follows the same path, and pre-move stamps on the boot SSD are pruned by
#      age so that set drains.
#   4. A vault snapshot unit that fails on a missing device schedules a retry,
#      bounded to three attempts, instead of waiting for the next weekly elapse.
#
# No root, Docker, host or network.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/backups/homelab-backup.sh"
FRESHNESS="$ROOT/hosts/core/systemd/homelab-backup-freshness"
RETRY="$ROOT/backups/kopia-vault-retry.sh"
SNAPSHOT_UNIT="$ROOT/hosts/core/systemd/kopia-vault-snapshot@.service"
RETRY_UNIT="$ROOT/hosts/core/systemd/kopia-vault-retry@.service"
RETRY_TIMER="$ROOT/hosts/core/systemd/kopia-vault-retry@.timer"

fail() { echo "$*" >&2; exit 1; }

for file in "$BACKUP" "$FRESHNESS" "$RETRY"; do
  bash -n "$file" || fail "syntax error: $file"
done
[[ -x "$RETRY" ]] || fail "backups/kopia-vault-retry.sh must be executable"

NEW_ROOT="/srv/data/homelab/backups/automated"
OLD_ROOT="/srv/homelab/backups/automated"

# ==============================================================================
# Decision 1 — the stamp root is one variable, and every consumer follows it
# ==============================================================================

grep -Fq "readonly BACKUP_ROOT=\"\${HL_BACKUP_ROOT:-${NEW_ROOT}}\"" "$BACKUP" || \
  fail "homelab-backup.sh must write new stamps under $NEW_ROOT behind HL_BACKUP_ROOT"
grep -Fq "readonly LEGACY_BACKUP_ROOT=\"\${HL_LEGACY_BACKUP_ROOT:-${OLD_ROOT}}\"" "$BACKUP" || \
  fail "homelab-backup.sh must name the pre-move root for pruning"
grep -Fq 'prune_legacy_stamps' "$BACKUP" || fail "homelab-backup.sh never prunes the pre-move root"
grep -Fq 'manifest "backup_root=$BACKUP_ROOT"' "$BACKUP" || \
  fail "a stamp must record which root wrote it"

# Consumers: every reader must default to the new root, not the old one.
for consumer in \
  "hosts/core/systemd/homelab-backup-freshness" \
  "scripts/backup" \
  "backups/verify-backup.sh" \
  "backups/restore-test.sh" \
  "backups/kopia-core-snapshot.sh"; do
  grep -Fq "$NEW_ROOT" "$ROOT/$consumer" || fail "$consumer does not follow the new stamp root"
  if grep -Eq "^[^#]*BACKUP_ROOT=.*${OLD_ROOT}\"" "$ROOT/$consumer"; then
    fail "$consumer still defaults BACKUP_ROOT to the pre-move root"
  fi
done
# The reader that decides whether a healthy backup "looks stale" must also
# consider the pre-move root while its stamps drain.
for reader in "$FRESHNESS"; do
  grep -Fq 'LEGACY_BACKUP_ROOT' "$reader" || fail "$(basename "$reader") ignores pre-move stamps"
done
echo "ok - new stamps go to $NEW_ROOT and every consumer follows, with the pre-move root still read"

# Pre-move stamps are pruned by age there, with no floor, so the set drains.
is_stamp_name_src="$(sed -n '/^is_stamp_name()/,/^}/p' "$BACKUP")"
is_complete_stamp_dir_src="$(sed -n '/^is_complete_stamp_dir()/,/^}/p' "$BACKUP")"
prune_legacy_src="$(sed -n '/^prune_legacy_stamps()/,/^}/p' "$BACKUP")"
[[ -n "$is_stamp_name_src" && -n "$is_complete_stamp_dir_src" && -n "$prune_legacy_src" ]] || \
  fail "missing prune_legacy_stamps or its completeness predicate"
grep -Fq 'rm -rf -- "$dir"' <<<"$prune_legacy_src" || fail "legacy prune deletes nothing"

fixture="$(mktemp -d)"
cleanup_fixture() { rm -rf "$fixture"; }
trap cleanup_fixture EXIT

run_legacy_prune() { # <new root> <legacy root>
  (
    set -Eeuo pipefail
    BACKUP_ROOT="$1"
    # shellcheck disable=SC2034 # read by the extracted function below
    LEGACY_BACKUP_ROOT="$2"
    # shellcheck disable=SC2034
    LOCAL_RETENTION_DAYS=3
    # shellcheck disable=SC2034
    STAMP=20261116-120000
    log() { printf '%s\n' "$*"; }
    date() {
      # Fixed clock: any stamp older than 20261113-120000 is outside retention.
      if [[ "${1:-}" == -d ]]; then printf '20261113-120000\n'; return 0; fi
      command date "$@"
    }
    eval "$is_stamp_name_src"
    eval "$is_complete_stamp_dir_src"
    eval "$prune_legacy_src"
    prune_legacy_stamps
  )
}

make_stamp() { # <stamp dir>
  # Non-empty: is_complete_stamp_dir uses -s, so empty placeholders do not count.
  printf 'secrets\n' >"$1/secrets.tar.age"
  printf 'sums\n' >"$1/SHA256SUMS"
}

legacy="$fixture/legacy/automated"
mkdir -p "$legacy/20260101-000000" "$legacy/20260102-000000" "$legacy/not-a-stamp"
make_stamp "$legacy/20260101-000000"
make_stamp "$legacy/20260102-000000"

# Both legacy stamps are outside retention, but the new root has no complete
# stamp: the newest one is the only recovery point and must survive.
out="$(run_legacy_prune "$fixture/empty-new/automated" "$legacy")"
[[ ! -e "$legacy/20260101-000000" ]] || fail "an aged-out pre-move stamp was kept"
[[ -d "$legacy/20260102-000000" ]] || fail "the newest complete pre-move stamp was pruned before the new root held one"
grep -Fq 'retaining newest complete legacy stamp 20260102-000000' <<<"$out"
[[ -d "$legacy/not-a-stamp" ]] || fail "legacy prune deleted a non-stamp directory"

# Once the new root holds a complete stamp, the old root may drain completely.
new_stamp="$fixture/new/automated/20261115-000000"
mkdir -p "$new_stamp"
make_stamp "$new_stamp"
run_legacy_prune "$fixture/new/automated" "$legacy" >/dev/null
[[ ! -e "$legacy/20260102-000000" ]] || fail "the pre-move root did not drain after the new root had a complete stamp"
echo "ok - pre-move stamps drain by age, keeping the newest until the new root is proven"

# ==============================================================================
# Decision 1 — the freshness check reads the new location and still sees old stamps
# ==============================================================================

stub_bin="$fixture/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/logger" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$stub_bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$stub_bin/find" <<'EOF'
#!/usr/bin/env bash
# Only the form homelab-backup-freshness uses: list immediate subdirectory
# names under the root. Keeps the suite independent of GNU find -printf.
root="${1:?}"
for dir in "$root"/*/; do
  [[ -d "$dir" ]] || continue
  basename "$dir"
done
EOF
cat >"$stub_bin/date" <<'EOF'
#!/usr/bin/env bash
# Fixed clock so the 26h window is deterministic.
if [[ "${1:-}" == -d ]]; then printf '20261101-000000\n'; exit 0; fi
if [[ "${1:-}" == +%s ]]; then printf '1793600000\n'; exit 0; fi
exec /bin/date "$@"
EOF
chmod +x "$stub_bin"/*

run_freshness() { # <new root> <legacy root>
  (
    set -Eeuo pipefail
    export PATH="$stub_bin:$PATH"
    export BACKUP_ROOT="$1"
    export HL_LEGACY_BACKUP_ROOT="$2"
    export BACKUP_ENV="$fixture/absent.env"
    export NTFY_ENV="$fixture/absent-ntfy.env"
    bash "$FRESHNESS"
  )
}

fresh_new="$fixture/fresh-new/automated"
  fresh_old="$fixture/fresh-old/automated"
  stale="$fixture/stale/automated"
  mkdir -p "$fresh_new/20261115-000000" "$fresh_old/20261115-000000" "$stale/20260101-000000"
  for dir in "$fresh_new/20261115-000000" "$fresh_old/20261115-000000" "$stale/20260101-000000"; do
  : >"$dir/secrets.tar.age"
  done

  run_freshness "$fixture/empty-new/automated" "$fresh_old" >/dev/null || \
  fail "freshness paged although a fresh pre-move stamp exists"
  run_freshness "$fresh_new" "$fixture/no-legacy/automated" >/dev/null || \
  fail "freshness does not read the new stamp root"
  if run_freshness "$stale" "$fixture/no-legacy/automated" >/dev/null; then
  fail "freshness accepted a stale stamp"
  fi
echo "ok - freshness reads the new root, still counts pre-move stamps, and still pages on stale"

# ==============================================================================
# Decision 4 — a failed vault snapshot schedules a bounded retry
# ==============================================================================

for unit in "$RETRY_UNIT" "$RETRY_TIMER"; do
  [[ -f "$unit" ]] || fail "missing unit: $(basename "$unit")"
done
grep -Fqx 'OnFailure=kopia-vault-retry@%i.timer' "$SNAPSHOT_UNIT" || \
  fail "a failed vault snapshot does not schedule its retry timer"
grep -Fqx 'OnFailure=homelab-backup-onfailure@%n.service' "$SNAPSHOT_UNIT" || \
  fail "the snapshot unit must keep paging through the failure handler"
grep -Fxq 'ExecStart=/srv/homelab/infra/backups/kopia-vault-retry.sh %i' "$RETRY_UNIT" || \
  fail "retry service must run the tracked payload script"
timer_section="$(sed -n '/^\[Timer\]/,/^\[/p' "$RETRY_TIMER")"
grep -Fxq 'OnActiveSec=30min' <<<"$timer_section" || fail "retry timer must fire 30 minutes after the failure"
grep -Fxq 'RemainAfterElapse=no' <<<"$timer_section" || fail "retry timer must re-arm after firing"
grep -Fxq 'Unit=kopia-vault-retry@%i.service' <<<"$timer_section" || fail "retry timer must start the retry service"
if grep -Eq '^RequiresMountsFor=' "$RETRY_UNIT"; then
  fail "the retry service must run while the vault is still missing"
fi
grep -Fq 'rm -f -- "${VAULT_STATE_DIR}/retry.${UNIT}"' "$ROOT/backups/kopia-vault-snapshot.sh" || \
  fail "a completed snapshot must clear the retry budget"
echo "ok - a failed vault snapshot schedules a 30 minute retry through the tracked script"

cat >"$stub_bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${STUB_SYSTEMCTL_LOG:?}"
EOF
chmod +x "$stub_bin/systemctl"

state_dir="$fixture/kopia-state"
retry_log="$fixture/systemctl.log"
: >"$retry_log"
run_retry() {
  (
    set -Eeuo pipefail
    export PATH="$stub_bin:$PATH"
    export STUB_SYSTEMCTL_LOG="$retry_log"
    HL_KOPIA_STATE_DIR="$state_dir" bash "$RETRY" personal
  )
}

for attempt in 1 2 3; do
  run_retry >/dev/null || fail "retry attempt $attempt failed"
  [[ "$(cat "$state_dir/retry.personal")" -eq "$attempt" ]] || fail "retry counter not at $attempt"
  grep -Fq "start --no-block kopia-vault-snapshot@personal.service" "$retry_log" || \
    fail "retry $attempt did not schedule the snapshot unit"
done
: >"$retry_log"
run_retry >/dev/null || fail "the fourth retry call errored instead of stopping quietly"
[[ ! -s "$retry_log" ]] || fail "the fourth failure retried past the three-attempt cap"
echo "ok - three retries are attempted, then retrying stops for the freshness watchdog"

HL_KOPIA_STATE_DIR="$state_dir" bash -c 'rm -f "$1/retry.personal"' _ "$state_dir"
run_retry >/dev/null || fail "retry after an explicit clear failed"
[[ "$(cat "$state_dir/retry.personal")" -eq 1 ]] || fail "explicit clear did not restart the retry budget"
echo "ok - clearing the counter restarts the retry budget"

echo "all stamp-root and retry checks passed"
