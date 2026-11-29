#!/usr/bin/env bash
# The scheduled Core Kopia units must stay wired to the tracked payload
# scripts, keep their install contract, and never carry credentials.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

fail() { echo "$*" >&2; exit 1; }

for unit in kopia-core-snapshot; do
  script="$ROOT/backups/$unit.sh"
  service="$ROOT/hosts/core/systemd/$unit.service"
  timer="$ROOT/hosts/core/systemd/$unit.timer"

  [[ -f "$script" ]] || fail "missing tracked Kopia payload script: backups/$unit.sh"
  bash -n "$script"
  [[ -x "$script" ]] || fail "backups/$unit.sh must be executable"

  [[ -f "$service" ]] || fail "missing unit file: hosts/core/systemd/$unit.service"
  [[ -f "$timer" ]] || fail "missing unit file: hosts/core/systemd/$unit.timer"

  # The unit must run the worktree copy. An /usr/local/bin copy is untracked
  # drift: the repository cannot reconstruct the schedule from it.
  grep -Fqx "ExecStart=/srv/homelab/infra/backups/$unit.sh" "$service" || \
    fail "$unit.service must ExecStart the tracked worktree script"
  if grep -Fq '/usr/local/bin/' "$service"; then
    fail "$unit.service must not run an untracked /usr/local/bin copy"
  fi
  grep -Eq '^Type=oneshot$' "$service" || fail "$unit.service must be Type=oneshot"
  grep -Fqx 'OnFailure=homelab-backup-onfailure@%n.service' "$service" || \
    fail "$unit.service must pass its unit name to the failure-handler template"

  # Unit= belongs in [Timer]; systemd ignores it in [Unit].
  timer_section="$(sed -n '/^\[Timer\]/,/^\[/p' "$timer")"
  grep -Fqx "Unit=$unit.service" <<<"$timer_section" || \
    fail "$unit.timer must set Unit=$unit.service inside [Timer]"
  grep -Eq '^OnCalendar=' <<<"$timer_section" || \
    fail "$unit.timer must schedule on a calendar"
  grep -Eq '^Persistent=true$' <<<"$timer_section" || \
    fail "$unit.timer must set Persistent=true"
  grep -Fqx 'WantedBy=timers.target' "$timer" || fail "$unit.timer must be installable"

  # Repository and server passwords stay out of argv and out of the repository.
  for file in "$script" "$service" "$timer"; do
    if grep -Fq -- '--password' "$file"; then
      fail "$(basename "$file") must pass Kopia credentials through the environment, not argv"
    fi
    if grep -Eq 'KOPIA_(SERVER_)?PASSWORD=' "$file"; then
      fail "$(basename "$file") must not carry a literal Kopia password"
    fi
  done
done

# Both jobs share the dedicated root client identity (operator@core), and the
# repository connection itself stays outside the repository.
for job in kopia-core-snapshot; do
  grep -Fqx 'CFG=/root/.config/kopia/repository.config' "$ROOT/backups/$job.sh" || \
    fail "backups/$job.sh must use the dedicated root client config"
done

# A failed paired Immich run must identify its own unit and point operators at
# that unit's journal, rather than using the generic small-state alert.
handler="$ROOT/hosts/core/systemd/homelab-backup-onfailure"
[[ -x "$handler" ]] || fail "homelab-backup-onfailure must be executable"
handler_template="$ROOT/hosts/core/systemd/homelab-backup-onfailure@.service"
[[ -f "$handler_template" ]] || fail "missing unit file: hosts/core/systemd/homelab-backup-onfailure@.service"
grep -Fqx 'ExecStart=/srv/homelab/infra/hosts/core/systemd/homelab-backup-onfailure %i' \
  "$handler_template" || fail "failure-handler template must pass its instance to the script"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cat > "$tmp/ntfy.env" <<'EOF'
NTFY_SERVER=http://localhost
NTFY_TOPIC=test-topic
EOF
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CAPTURE"
EOF
cat > "$tmp/bin/logger" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/bin/curl" "$tmp/bin/logger"
assert_handler_case() {
  local unit="$1" title="$2" body="$3"
  : > "$tmp/curl-args"
  CAPTURE="$tmp/curl-args" \
    PATH="$tmp/bin:$PATH" \
    NTFY_ENV="$tmp/ntfy.env" \
    MONITOR_UNIT=homelab-backup.service \
    "$handler" "$unit"
  grep -Fqx "Title: $title" "$tmp/curl-args" || \
    fail "$unit failure must use the expected alert title"
  grep -Fqx "$body" "$tmp/curl-args" || \
    fail "$unit failure alert must point to its unit journal"
}

assert_handler_case \
  homelab-kopia-backup.service \
  'homelab-kopia-backup failed' \
  'Core paired Immich Kopia backup failed. journalctl -u homelab-kopia-backup.service -n 50'

# ============================================================================
# The full (100%) verification is decoupled from the nightly job (#531).
#
# The nightly paired job used to self-schedule a full repository verification.
# That pass reads the whole repository (measured 97m38s on 2026-10-18) while the
# job holds the shared backup lock /run/homelab-backup.lock, so the small-state
# backup was refused with exit 75 and a night produced no stamp. The pass now
# lives in its own unit; the nightly job must be structurally unable to run it,
# and its whole-run bound must stay below the measured pass so it can never hold
# the shared lock for that duration.
# ============================================================================
NIGHTLY_SCRIPT="$ROOT/backups/homelab-kopia-backup.sh"
NIGHTLY_UNIT="$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
VERIFY_SCRIPT="$ROOT/backups/homelab-kopia-verify-full.sh"
VERIFY_UNIT="$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
VERIFY_TIMER="$ROOT/hosts/core/systemd/homelab-kopia-verify-full.timer"
# 2026-10-18 02:03:38 -> 03:41:16 = 97m38s.
MEASURED_FULL_PASS_SECONDS=5858

[[ -f "$VERIFY_SCRIPT" ]] || fail "missing tracked payload script: backups/homelab-kopia-verify-full.sh"
bash -n "$VERIFY_SCRIPT"
[[ -x "$VERIFY_SCRIPT" ]] || fail "backups/homelab-kopia-verify-full.sh must be executable"
[[ -f "$VERIFY_UNIT" ]] || fail "missing unit file: hosts/core/systemd/homelab-kopia-verify-full.service"
[[ -f "$VERIFY_TIMER" ]] || fail "missing unit file: hosts/core/systemd/homelab-kopia-verify-full.timer"

# The nightly job must not run the full pass inline any more, and must not even
# carry the helpers that would let it.
if grep -Fq 'verify-files-percent=100' "$NIGHTLY_SCRIPT"; then
  fail "the nightly job must not run the full (100%) verification inline (#531)"
fi
for helper in run_full_verification record_full_verification; do
  if grep -Eq "^${helper}\(\)" "$NIGHTLY_SCRIPT"; then
    fail "the nightly job must not define ${helper} (#531)"
  fi
done
grep -Fq 'require_recent_full_verification' "$NIGHTLY_SCRIPT" || \
  fail "the nightly job must still gate expiry on the recorded full verification"

# The verify unit owns the pass, runs the tracked worktree script, and is paged.
grep -Fqx 'ExecStart=/srv/homelab/infra/backups/homelab-kopia-verify-full.sh' "$VERIFY_UNIT" || \
  fail "homelab-kopia-verify-full.service must ExecStart the tracked worktree script"
if grep -Fq '/usr/local/bin/' "$VERIFY_UNIT"; then
  fail "homelab-kopia-verify-full.service must not run an untracked /usr/local/bin copy"
fi
grep -Eq '^Type=oneshot$' "$VERIFY_UNIT" || fail "homelab-kopia-verify-full.service must be Type=oneshot"
grep -Fqx 'OnFailure=homelab-backup-onfailure@%n.service' "$VERIFY_UNIT" || \
  fail "homelab-kopia-verify-full.service must page through the failure-handler template"
grep -Fq 'snapshot verify --verify-files-percent=100' "$VERIFY_SCRIPT" || \
  fail "homelab-kopia-verify-full.sh must run the full (100%) verification"

# Hardening consistent with the sibling backup units.
grep -Fqx 'ProtectSystem=strict' "$VERIFY_UNIT" || \
  fail "homelab-kopia-verify-full.service must set ProtectSystem=strict"
grep -Fqx 'ProtectHome=true' "$VERIFY_UNIT" || \
  fail "homelab-kopia-verify-full.service must set ProtectHome=true"
grep -Fqx 'RequiresMountsFor=/var/lib/kopia /var/cache/kopia' "$VERIFY_UNIT" || \
  fail "homelab-kopia-verify-full.service must require the Kopia state and cache mounts, matching its sibling"
if grep -Eq '^RequiresMountsFor=.*(/srv/vault|/srv/data)' "$VERIFY_UNIT"; then
  fail "homelab-kopia-verify-full.service must not require the vault mount; it never touches the vault"
fi
grep -Eq '^ReadWritePaths=.*/var/lib/kopia.*/var/cache/kopia' "$VERIFY_UNIT" || \
  fail "homelab-kopia-verify-full.service must write only the Kopia state and cache dirs"

# The verify unit must not take the shared backup lock or touch Immich: that is
# exactly what makes a long pass harmless to the nightly jobs. Comment lines that
# describe the lock are ignored.
kopia_verify_code="$(grep -v '^[[:space:]]*#' "$VERIFY_SCRIPT")" || [[ $? -eq 1 ]]
if grep -Eq 'flock|/run/homelab-backup\.lock' <<<"$kopia_verify_code"; then
  fail "homelab-kopia-verify-full.sh must not take the shared backup lock (#531)"
fi
if grep -Eq '^[[:space:]]*docker([[:space:]]|$)' "$VERIFY_SCRIPT"; then
  fail "homelab-kopia-verify-full.sh must not invoke Docker (#531)"
fi
if grep -Fq 'resume_immich' "$VERIFY_SCRIPT" || grep -Fq 'wait_for_immich_health' "$VERIFY_SCRIPT"; then
  fail "homelab-kopia-verify-full.sh must not touch Immich (#531)"
fi

# Timer wiring and schedule.
verify_timer_section="$(sed -n '/^\[Timer\]/,/^\[/p' "$VERIFY_TIMER")"
grep -Fqx 'Unit=homelab-kopia-verify-full.service' <<<"$verify_timer_section" || \
  fail "homelab-kopia-verify-full.timer must set Unit=homelab-kopia-verify-full.service inside [Timer]"
grep -Eq '^OnCalendar=' <<<"$verify_timer_section" || \
  fail "homelab-kopia-verify-full.timer must schedule on a calendar"
grep -Eq '^Persistent=true$' <<<"$verify_timer_section" || \
  fail "homelab-kopia-verify-full.timer must set Persistent=true"
grep -Fqx 'WantedBy=timers.target' "$VERIFY_TIMER" || \
  fail "homelab-kopia-verify-full.timer must be installable"

# Credential hygiene, the same rule as the sibling units.
for file in "$VERIFY_SCRIPT" "$VERIFY_UNIT" "$VERIFY_TIMER"; do
  if grep -Fq -- '--password' "$file"; then
    fail "$(basename "$file") must pass Kopia credentials through the environment, not argv"
  fi
  if grep -Eq 'KOPIA_(SERVER_)?PASSWORD=' "$file"; then
    fail "$(basename "$file") must not carry a literal Kopia password"
  fi
done

# The nightly job cannot hold the shared lock for the full-verification duration:
# it has no 100% pass (asserted above) and its whole-run bound is below the
# measured pass.
timeout_seconds() { # <unit file> <label>
  local raw
  raw="$(sed -n 's/^TimeoutStartSec=//p' "$1" | head -n 1)"
  [[ -n "$raw" ]] || fail "$2 must set TimeoutStartSec"
  case "$raw" in
    *h) printf '%s\n' "$(( ${raw%h} * 3600 ))" ;;
    *min) printf '%s\n' "$(( ${raw%min} * 60 ))" ;;
    *s) printf '%s\n' "${raw%s}" ;;
    *) fail "$2 has an unparseable TimeoutStartSec: $raw" ;;
  esac
}
nightly_timeout="$(timeout_seconds "$NIGHTLY_UNIT" homelab-kopia-backup.service)"
verify_timeout="$(timeout_seconds "$VERIFY_UNIT" homelab-kopia-verify-full.service)"
# 8h, not 4h: the 4h bound was derived from the 2026-10-17 drill extrapolation
# (~3.07 h) and was exceeded by the 2026-11-21 run, which systemd killed at 4h.
# A killed run writes no record, so expiry stalled for the whole week (#769). The
# bound must stay under half a day so a hung read cannot run into the next
# weekly slot.
(( verify_timeout >= 28800 )) || \
  fail "homelab-kopia-verify-full.service must allow at least 8h: the 4h bound was exceeded by a real run and a killed run writes no record (#769); got ${verify_timeout}s"
(( verify_timeout <= 43200 )) || \
  fail "homelab-kopia-verify-full.service must stay under half a day so a hung read cannot reach the next weekly slot (got ${verify_timeout}s)"
(( nightly_timeout < MEASURED_FULL_PASS_SECONDS )) || \
  fail "homelab-kopia-backup.service's bound (${nightly_timeout}s) must stay below the measured full pass (${MEASURED_FULL_PASS_SECONDS}s) so it cannot hold the shared lock for that duration"
(( nightly_timeout < verify_timeout )) || \
  fail "the nightly unit's bound must be below the full-verification unit's bound"

# The reachability preflight must be bounded on its own (#769): kopia's client has
# no read timeout, so a half-open connection there would burn the whole unit
# window before the verification started, and the kill would still leave no record.
grep -Fq 'timeout --signal=TERM --kill-after=30 "${PREFLIGHT_TIMEOUT_SECONDS}"' "$VERIFY_SCRIPT" || \
  fail "homelab-kopia-verify-full.sh must bound its repository reachability preflight with timeout"
grep -Fq 'HL_KOPIA_PREFLIGHT_TIMEOUT_SECONDS:-900' "$VERIFY_SCRIPT" || \
  fail "the preflight timeout must default to 15 min"
grep -Fq 'Kopia repository read timed out after' "$VERIFY_SCRIPT" || \
  fail "a timed-out preflight must fail with its own reason, not a generic read failure"

# --- the record the verify unit writes must satisfy the nightly gate ---------
# Non-tautology: this exercises the verify unit's real writer against the nightly
# job's real reader and gate, so a format change on either side fails here.
verify_writer_src="$(sed -n '/^record_full_verification()/,/^}/p' "$VERIFY_SCRIPT")"
nightly_reader_src="$(sed -n '/^last_full_verify_epoch()/,/^}/p' "$NIGHTLY_SCRIPT")"
nightly_gate_src="$(sed -n '/^require_recent_full_verification()/,/^}/p' "$NIGHTLY_SCRIPT")"
nightly_pairing_src="$(sed -n '/^pairing_record()/,/^}/p' "$NIGHTLY_SCRIPT")"
nightly_iso_src="$(sed -n '/^iso_from_epoch()/,/^}/p' "$NIGHTLY_SCRIPT")"
for name in verify_writer_src nightly_reader_src nightly_gate_src nightly_pairing_src nightly_iso_src; do
  [[ -n "${!name}" ]] || fail "could not extract ${name}"
done

cross="$tmp/cross"
mkdir -p "$cross"
cross_state="$cross/last-full-verify"
cross_pairing="$cross/PAIRING.txt"

# (a) the writer records a pass the nightly gate accepts.
(
  set -Eeuo pipefail
  FULL_VERIFY_STATE_PATH="$cross_state"
  PAIR_ID=20261018T020338Z
  media_snapshot_id=mediasnap
  dump_snapshot_id=dumpsnap
  log() { printf '[fixture] %s\n' "$*"; }
  die() { log "ERROR: $*"; exit 1; }
  eval "$verify_writer_src"
  record_full_verification
) >/dev/null || fail "the verify unit's record writer must succeed"
grep -Eq '^epoch=[0-9]+$' "$cross_state" || fail "the record must carry the epoch the gate reads"
grep -Fqx 'mode=full:100%' "$cross_state" || fail "the record must name the full:100% mode"
grep -Fqx 'source=this-run' "$cross_state" || fail "the record must name the source"
grep -Fqx 'pair_id=20261018T020338Z' "$cross_state" || fail "the record must name the pair it verified"
grep -Fqx 'media_snapshot=mediasnap' "$cross_state" || fail "the record must name the media snapshot"
grep -Fqx 'dump_snapshot=dumpsnap' "$cross_state" || fail "the record must name the dump snapshot"
grep -Eq '^at=.+T.+' "$cross_state" || fail "the record must carry the verification timestamp"

run_nightly_gate() { # <state file>
  : >"$cross_pairing"
  (
    set -Eeuo pipefail
    FULL_VERIFY_STATE_PATH="$1"
    KOPIA_FULL_VERIFY_MAX_AGE_DAYS=7
    PAIRING_PATH="$cross_pairing"
    log() { printf '[fixture] %s\n' "$*" >&2; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$nightly_pairing_src"
    eval "$nightly_iso_src"
    eval "$nightly_reader_src"
    eval "$nightly_gate_src"
    require_recent_full_verification
  ) 2>&1
}

set +e
out="$(run_nightly_gate "$cross_state")"; rc=$?
set -e
[[ "$rc" -eq 0 ]] || fail "the nightly gate must accept a fresh record written by the verify unit: $out"
grep -Fq 'full_verify=full:100% source=recorded at=' "$cross_pairing" || \
  fail "the nightly gate must record the reused verification in the pairing artifact"

# (b) a stale record is refused by the nightly gate (and so expiry does not run).
printf 'epoch=%s\nmode=full:100%%\nsource=this-run\n' \
  "$(( $(date +%s) - 30 * 86400 ))" >"$cross_state"
set +e
out="$(run_nightly_gate "$cross_state")"; rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a stale record must be refused by the nightly gate: $out"
grep -Fq 'refusing to expire' <<<"$out" || fail "the stale refusal must say it refuses to expire: $out"
grep -Fq 'full_verify=stale' "$cross_pairing" || \
  fail "the stale refusal must be recorded in the pairing artifact"

# (c) a missing record is refused, not silently allowed.
rm -f "$cross_state"
set +e
out="$(run_nightly_gate "$cross_state")"; rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a missing record must be refused by the nightly gate: $out"
grep -Fq 'full_verify=missing' "$cross_pairing" || \
  fail "the missing-record refusal must be recorded in the pairing artifact"

# --- the verify unit resolves the newest pair and runs the 100% pass ---------
verify_pairfield_src="$(sed -n '/^pair_field()/,/^}/p' "$VERIFY_SCRIPT")"
verify_readpair_src="$(sed -n '/^read_newest_pair()/,/^}/p' "$VERIFY_SCRIPT")"
verify_runfull_src="$(sed -n '/^run_full_verification()/,/^}/p' "$VERIFY_SCRIPT")"
for name in verify_pairfield_src verify_readpair_src verify_runfull_src; do
  [[ -n "${!name}" ]] || fail "could not extract ${name} from $VERIFY_SCRIPT"
done

run_read_pair() { # <pointer file>
  (
    set -Eeuo pipefail
    LAST_PAIR_STATE_PATH="$1"
    log() { printf '[fixture] %s\n' "$*" >&2; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$verify_pairfield_src"
    eval "$verify_readpair_src"
    read_newest_pair
    printf 'PAIR_ID=%s\nmedia=%s\ndump=%s\n' "$PAIR_ID" "$media_snapshot_id" "$dump_snapshot_id"
  ) 2>&1
}

pointer="$cross/last-pair"
# The decoy key proves the reader matches the exact key, not a prefix; the `=`
# in the media id proves the value is everything after the first `=`.
printf 'pair_id_extra=decoy\npair_id=20261018T020338Z\nmedia_snapshot=ka1b2c3=\ndump_snapshot=kd4e5f6\nat=2026-10-18T02:03:38Z\n' >"$pointer"
set +e
out="$(run_read_pair "$pointer")"; rc=$?
set -e
[[ "$rc" -eq 0 ]] || fail "a valid newest-pair pointer must resolve: $out"
grep -Fq 'PAIR_ID=20261018T020338Z' <<<"$out" || fail "the pair id must be read: $out"
grep -Fq 'media=ka1b2c3=' <<<"$out" || fail "a snapshot id containing '=' must survive: $out"
grep -Fq 'dump=kd4e5f6' <<<"$out" || fail "the dump snapshot id must be read: $out"

# missing pointer -> fail closed.
set +e
out="$(run_read_pair "$cross/absent")"; rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a missing newest-pair pointer must fail closed: $out"

# missing key -> fail closed.
printf 'pair_id=20261018T020338Z\nmedia_snapshot=m\n' >"$pointer"
set +e
out="$(run_read_pair "$pointer")"; rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a pointer missing a required key must fail closed: $out"

# unexpected pair id -> fail closed.
printf 'pair_id=not-a-pair\nmedia_snapshot=m\ndump_snapshot=d\n' >"$pointer"
set +e
out="$(run_read_pair "$pointer")"; rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a pointer with an unexpected pair id must fail closed: $out"

# --- the nightly pointer writer and the verify reader must agree on keys ------
# Non-tautology: the REAL writer runs and the REAL reader consumes its output, so
# renaming a key on either side fails here. The failure mode is fail-safe in
# production (the reader dies and pages) but silent until it does.
nightly_pointer_src="$(sed -n '/^record_pair_pointer()/,/^}/p' "$NIGHTLY_SCRIPT")"
[[ -n "$nightly_pointer_src" ]] || fail "could not extract record_pair_pointer from $NIGHTLY_SCRIPT"
roundtrip_pointer="$cross/roundtrip-last-pair"
(
  set -Eeuo pipefail
  LAST_PAIR_STATE_PATH="$roundtrip_pointer"
  PAIR_ID=20261018T020338Z
  media_snapshot_id=kmedia111
  dump_snapshot_id=kdump222
  log() { :; }
  die() { log "ERROR: $*"; exit 1; }
  eval "$nightly_pointer_src"
  record_pair_pointer
) || fail "the nightly record_pair_pointer must succeed"
grep -Fqx 'pair_id=20261018T020338Z' "$roundtrip_pointer" || \
  fail "record_pair_pointer must write the pair_id key the verify reader expects"
grep -Fqx 'media_snapshot=kmedia111' "$roundtrip_pointer" || \
  fail "record_pair_pointer must write the media_snapshot key the verify reader expects"
grep -Fqx 'dump_snapshot=kdump222' "$roundtrip_pointer" || \
  fail "record_pair_pointer must write the dump_snapshot key the verify reader expects"
set +e
out="$(run_read_pair "$roundtrip_pointer")"; rc=$?
set -e
[[ "$rc" -eq 0 ]] || fail "the verify reader must accept the pointer the nightly writer produced: $out"
grep -Fq 'PAIR_ID=20261018T020338Z' <<<"$out" || fail "pointer round trip lost the pair id: $out"
grep -Fq 'media=kmedia111' <<<"$out" || fail "pointer round trip lost the media snapshot id: $out"
grep -Fq 'dump=kdump222' <<<"$out" || fail "pointer round trip lost the dump snapshot id: $out"

# The verify unit verifies BOTH snapshots of the pair at 100%.
verify_kopia_log="$cross/kopia.log"
: >"$verify_kopia_log"
(
  set -Eeuo pipefail
  KOPIA_BIN=kopia
  CONFIG_PATH="$cross/repository.config"
  : >"$CONFIG_PATH"
  PAIR_ID=20261018T020338Z
  media_snapshot_id=mediasnap
  dump_snapshot_id=dumpsnap
  log() { :; }
  die() { log "ERROR: $*"; exit 1; }
  kopia() { printf 'kopia %s\n' "$*" >>"$verify_kopia_log"; }
  eval "$verify_runfull_src"
  run_full_verification
) || fail "run_full_verification must succeed with a passing stub"
grep -Fq 'snapshot verify --verify-files-percent=100 mediasnap dumpsnap' "$verify_kopia_log" || \
  fail "the verify unit must verify both snapshots of the pair at 100%: $(cat "$verify_kopia_log")"

# A failing verify must fail the unit, so no record is written.
set +e
(
  set -Eeuo pipefail
  KOPIA_BIN=kopia
  CONFIG_PATH="$cross/repository.config"
  PAIR_ID=20261018T020338Z
  media_snapshot_id=mediasnap
  dump_snapshot_id=dumpsnap
  log() { :; }
  die() { log "ERROR: $*"; exit 1; }
  kopia() { return 1; }
  eval "$verify_runfull_src"
  run_full_verification
) 2>/dev/null
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a failed full verification must fail the verify unit"

# ============================================================================
# The vault snapshot is per source (#654): one unit per source from the shared
# roster, and the payload must fail closed on an unmounted vault (#554) and on a
# source of its own that is missing or empty.
#
# /srv/vault is a multi-disk USB Btrfs filesystem carried with `nofail` in
# /etc/fstab, and the section's timers are Persistent=true, so a run missed while
# Core was down fires at the next boot - inside the enclosure's 30-45 s staggered
# spin-up window. The old unit had no mount dependency, the old script had no
# mount assertion, and `snapshot create /srv/vault` then recorded the empty
# root-filesystem directory as the newest vault recovery point and fed it to
# retention pruning. That is the exact safeguard
# docs/runbooks/vault-mount-resilience.md section 4.2 forbids.
# ============================================================================
VAULT_SCRIPT="$ROOT/backups/kopia-vault-snapshot.sh"
VAULT_ROSTER="$ROOT/config/kopia-vault-sources.tsv"
VAULT_TEMPLATE="$ROOT/hosts/core/systemd/kopia-vault-snapshot@.service"
VAULT_ROSTER_MD="$ROOT/hosts/core/systemd/README.md"

for file in "$VAULT_SCRIPT" "$VAULT_ROSTER" "$VAULT_TEMPLATE" "$VAULT_ROSTER_MD"; do
  [[ -f "$file" ]] || fail "missing: ${file#"$ROOT"/}"
done
bash -n "$VAULT_SCRIPT"
[[ -x "$VAULT_SCRIPT" ]] || fail "backups/kopia-vault-snapshot.sh must be executable"

# --- the retired whole-vault unit is gone from the tracked tree --------------
# Leaving the files behind would let an already-installed copy keep snapshotting
# all 14 TiB in one run, which is the failure this change removes.
for retired in kopia-vault-weekly.service kopia-vault-weekly.timer; do
  if git -C "$ROOT" ls-files --error-unmatch "hosts/core/systemd/${retired}" >/dev/null 2>&1; then
    fail "hosts/core/systemd/${retired} must be removed: the vault is per-source now"
  fi
done
if grep -Fq '`kopia-vault-weekly.service` / `.timer`' "$VAULT_ROSTER_MD"; then
  fail "hosts/core/systemd/README.md inventory must not list the retired kopia-vault-weekly unit"
fi

# --- the payload asserts the mount before it snapshots ----------------------
# Without `set -e` a failing assertion would fall through to the snapshot below
# it, which is the defect itself.
grep -Fqx 'set -euo pipefail' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must set -euo pipefail"
grep -Fqx 'VAULT=/srv/vault' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must snapshot under the /srv/vault mount"
# The same two-step check as assert_vault_mount in homelab-kopia-backup.sh: prove
# the path is a mount point, then prove it resolves back to that same mount.
grep -Fq 'findmnt -M "$VAULT"' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must assert that /srv/vault is a mount point"
grep -Fq 'findmnt -T "$VAULT" -n -o TARGET,SOURCE,FSTYPE,LABEL' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must resolve the vault mount target, source, fstype and label"
grep -Fq '[[ "$target" == "$VAULT" ]]' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must assert the resolved mount target is the vault"
# A path is not a filesystem: `mount --bind / /srv/vault`, a wrong-but-valid UUID
# in fstab, or a wrong `-o subvol=` all land at /srv/vault reading the wrong
# filesystem, so the fstype (btrfs) is asserted.
# The volume itself is identified POSITIVELY by its label: "not the
# root device" alone accepts any other Btrfs disk mounted at the same path.
grep -Fq '[[ "$fstype" == "$VAULT_FSTYPE" ]]' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a vault on the wrong filesystem type"
grep -Fq '[[ "$label" == "$VAULT_LABEL" ]]' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must identify the vault volume by filesystem label"
grep -Fq 'another volume' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a different volume mounted at /srv/vault"
grep -Fq 'findmnt -T / -n -o SOURCE' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must resolve the root filesystem's source device"
grep -Fq 'root filesystem device' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a vault mounted from the root filesystem device"

# The vault fstype and label constants now live only in the snapshot script.
grep -Fqx 'VAULT_FSTYPE=btrfs' "$VAULT_SCRIPT" || \
  fail "VAULT_FSTYPE must stay btrfs in backups/kopia-vault-snapshot.sh"
grep -Fqx 'VAULT_LABEL=ProBox' "$VAULT_SCRIPT" || \
  fail "VAULT_LABEL must stay ProBox in backups/kopia-vault-snapshot.sh"
# A mounted-but-empty or wrong tree is the same failure with the mount in place,
# so the tree is asserted too (the sibling's assert_media_tree rule).
grep -Fqx 'VAULT_MEMBERS=(photos private)' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must name the vault's expected top-level members"
grep -Fq 'vault tree is empty' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse an empty vault tree"
grep -Fq 'vault tree is unexpected' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a vault tree missing its expected members"
grep -Fq 'assert_vault_tree' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must run the tree assertion before the snapshot"
# The per-source half of the same guard: the vault-level members above cannot see
# that THIS unit's path was renamed or emptied.
grep -Fq 'assert_sources' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must assert the unit's own source paths"
grep -Fq 'vault source is missing' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a missing source path"
grep -Fq 'vault source is empty' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse an empty source path"
grep -Fq 'load_unit' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must resolve its unit from the roster"
# The operator-facing log keeps its parseable start/exit pair.
grep -Fq '=== start' "$VAULT_SCRIPT" || fail "backups/kopia-vault-snapshot.sh must keep the '=== start' log line"
grep -Fq '=== EXIT=' "$VAULT_SCRIPT" || fail "backups/kopia-vault-snapshot.sh must keep the '=== EXIT=' log line"

# --- the template runs the tracked script, not an untracked copy -------------
vault_exec="$(sed -n 's/^ExecStart=//p' "$VAULT_TEMPLATE" | head -n 1)"
[[ "$vault_exec" == /srv/homelab/infra/* ]] || \
  fail "kopia-vault-snapshot@.service must ExecStart a tracked worktree path (got '${vault_exec}')"
if grep -Fq '/usr/local/bin/' "$VAULT_TEMPLATE"; then
  fail "kopia-vault-snapshot@.service must not run an untracked /usr/local/bin copy"
fi
vault_exec_script="${vault_exec% %i}"
vault_tracked="${vault_exec_script#/srv/homelab/infra/}"
[[ -f "$ROOT/$vault_tracked" ]] || \
  fail "kopia-vault-snapshot@.service ExecStart names no tracked file: ${vault_tracked}"
[[ "$ROOT/$vault_tracked" -ef "$VAULT_SCRIPT" ]] || \
  fail "kopia-vault-snapshot@.service must ExecStart backups/kopia-vault-snapshot.sh"
[[ "${vault_exec##* }" == '%i' ]] || \
  fail "kopia-vault-snapshot@.service must pass the source name as %i"

# --- the template gates and orders the run on the vault mount ----------------
grep -Fqx 'RequiresMountsFor=/srv/vault' "$VAULT_TEMPLATE" || \
  fail "kopia-vault-snapshot@.service must RequireMountsFor=/srv/vault"
after_deps=" $(sed -n 's/^After=//p' "$VAULT_TEMPLATE" | tr '\n' ' ') "
[[ "$after_deps" == *" srv-vault.mount "* ]] || \
  fail "kopia-vault-snapshot@.service must order After=srv-vault.mount"
[[ "$after_deps" == *" network-online.target "* ]] || \
  fail "kopia-vault-snapshot@.service must keep After=network-online.target"
grep -Fqx 'Wants=network-online.target' "$VAULT_TEMPLATE" || \
  fail "kopia-vault-snapshot@.service must keep Wants=network-online.target"
grep -Fqx 'OnFailure=homelab-backup-onfailure@%n.service' "$VAULT_TEMPLATE" || \
  fail "the template must page through the failure-handler with its own unit name"
# Requirement: one source failing must not stop the rest. Ordering only, never a
# requirement, may ever link two sources.
if grep -Eq '^(Requires|BindsTo|PartOf|Wants)=.*kopia-vault-snapshot@' "$VAULT_TEMPLATE"; then
  fail "snapshot sources must not depend on each other"
fi

# --- the job ceiling is a real systemd setting; the page is elsewhere -------
# JobTimeoutSec= is systemd.unit(5), so it belongs in [Unit]; in [Service] systemd
# logs "Unknown key name 'JobTimeoutSec' in section 'Service', ignoring" and the
# ceiling does not exist at all. It also does NOT fail the unit - systemd cancels
# a timed-out job without entering "failed" - so it is not the alert path. The
# freshness cases pin the mechanism that actually pages.
unit_section="$(sed -n '/^\[Unit\]/,/^\[/p' "$VAULT_TEMPLATE")"
service_section="$(sed -n '/^\[Service\]/,/^\[/p' "$VAULT_TEMPLATE")"
grep -Fqx 'TimeoutStartSec=infinity' <<<"$service_section" || \
  fail "kopia-vault-snapshot@.service must not abort a legitimate full pass (TimeoutStartSec=infinity in [Service])"
vault_job_timeout="$(sed -n 's/^JobTimeoutSec=//p' <<<"$unit_section" | head -n 1)"
[[ -n "$vault_job_timeout" ]] || \
  fail "kopia-vault-snapshot@.service must declare JobTimeoutSec= in [Unit] (systemd ignores it in [Service])"
if grep -Eq '^JobTimeoutSec=' <<<"$service_section"; then
  fail "JobTimeoutSec= is a systemd.unit(5) setting; in [Service] systemd ignores it"
fi
case "$vault_job_timeout" in
  *h) vault_job_seconds=$(( ${vault_job_timeout%h} * 3600 )) ;;
  *min) vault_job_seconds=$(( ${vault_job_timeout%min} * 60 )) ;;
  *s) vault_job_seconds="${vault_job_timeout%s}" ;;
  *) fail "kopia-vault-snapshot@.service has an unparseable JobTimeoutSec: ${vault_job_timeout}" ;;
esac
(( vault_job_seconds >= 21600 )) || \
  fail "JobTimeoutSec=${vault_job_timeout} could abort a plausible multi-hour per-source pass; it must be at least 6h"
(( vault_job_seconds <= 172800 )) || \
  fail "JobTimeoutSec=${vault_job_timeout} blocks that source's later runs for too long; it must be at most 48h"
# A cancelled job does not page, so the docs must say so.
unit_notes="$(grep -E '^#' <<<"$unit_section")"
grep -Eq 'NOT the alert path|does not page' <<<"$unit_notes" || \
  fail "the [Unit] comment must state that a timed-out job does not page"
grep -Eq 'JobTimeoutSec.*does not page' "$VAULT_ROSTER_MD" || \
  fail "hosts/core/systemd/README.md must state that JobTimeoutSec= does not page"

# --- one tracked timer per roster source, and no orphans --------------------
roster_units="$(awk -F'\t' '!/^[[:space:]]*#/ && NF { print $1 }' "$VAULT_ROSTER" | sort -u)"
[[ -n "$roster_units" ]] || fail "the vault source roster declares no sources"
for unit in $roster_units; do
  timer="$ROOT/hosts/core/systemd/kopia-vault-${unit}.timer"
  [[ -f "$timer" ]] || fail "missing timer for roster source '$unit': hosts/core/systemd/kopia-vault-${unit}.timer"
  timer_section="$(sed -n '/^\[Timer\]/,/^\[/p' "$timer")"
  grep -Fqx "Unit=kopia-vault-snapshot@${unit}.service" <<<"$timer_section" || \
    fail "kopia-vault-${unit}.timer must set Unit=kopia-vault-snapshot@${unit}.service inside [Timer]"
  grep -Eq '^OnCalendar=' <<<"$timer_section" || \
    fail "kopia-vault-${unit}.timer must schedule on a calendar"
  grep -Fqx 'Persistent=true' <<<"$timer_section" || \
    fail "kopia-vault-${unit}.timer must set Persistent=true (the boot catch-up the mount gate exists for)"
  grep -Fqx 'WantedBy=timers.target' "$timer" || fail "kopia-vault-${unit}.timer must be installable"
done
for timer in "$ROOT"/hosts/core/systemd/kopia-vault-*.timer; do
  [[ -e "$timer" ]] || continue
  orphan="$(basename "$timer" .timer)"
  orphan="${orphan#kopia-vault-}"
  # Template timers (kopia-vault-retry@) are armed by the snapshot unit's
  # OnFailure=, not by a roster row, so they have no source to match.
  case "$orphan" in *@*) continue ;; esac
  grep -qxF "$orphan" <<<"$roster_units" || \
    fail "hosts/core/systemd/kopia-vault-${orphan}.timer has no roster source"
done

# --- the roster and the roster page are pinned ------------------------------
grep -Fq '`kopia-vault-snapshot@.service`' "$VAULT_ROSTER_MD" || \
  fail "hosts/core/systemd/README.md inventory must list kopia-vault-snapshot@.service"
grep -Fq 'config/kopia-vault-sources.tsv' "$VAULT_ROSTER_MD" || \
  fail "hosts/core/systemd/README.md must document the vault source roster"
grep -Fq 'kopia-vault-*.timer' "$VAULT_ROSTER_MD" || \
  fail "hosts/core/systemd/README.md enable block must include the per-source timers"
grep -Fq '/srv/homelab/infra/backups/kopia-vault-snapshot.sh' "$VAULT_ROSTER_MD" || \
  fail "hosts/core/systemd/README.md install block must make the vault payload executable"

# Credential hygiene, the same rule as the sibling units.
for file in "$VAULT_SCRIPT" "$VAULT_TEMPLATE"; do
  if grep -Fq -- '--password' "$file"; then
    fail "$(basename "$file") must pass Kopia credentials through the environment, not argv"
  fi
  if grep -Eq 'KOPIA_(SERVER_)?PASSWORD=' "$file"; then
    fail "$(basename "$file") must not carry a literal Kopia password"
  fi
done

# --- behavioural: the real payload, only its paths remapped ----------------
# The script runs exactly as deployed; LOG, KOPIA, CFG, the vault root, the
# roster and the record directory are redirected into the fixture so nothing
# outside it is read or written. The stubbed findmnt answers only for the path
# under test, so a payload that checks a different path than it snapshots breaks
# this harness instead of passing quietly.
sim="$tmp/vault-sim"
sim_vault="$sim/vault"
mkdir -p "$sim/bin" "$sim/state"
sed -e "s#^LOG=.*#LOG=$sim/kopia-vault-snapshot.log#" \
  -e "s#^KOPIA=.*#KOPIA=$sim/bin/kopia#" \
  -e "s#^CFG=.*#CFG=$sim/repository.config#" \
  -e "s#^VAULT=.*#VAULT=$sim_vault#" \
  -e "s#^VAULT_SOURCES=.*#VAULT_SOURCES=$sim/kopia-vault-sources.tsv#" \
  -e "s#^VAULT_STATE_DIR=.*#VAULT_STATE_DIR=$sim/state#" \
  "$VAULT_SCRIPT" >"$sim/vault-snapshot.sh"
# Every remap must hold. A sed that silently stops matching would leave the
# "simulated" payload pointing at the host's real /usr/bin/kopia and
# /root/.config/kopia, which is the one thing this harness must never do.
grep -Fqx "LOG=$sim/kopia-vault-snapshot.log" "$sim/vault-snapshot.sh" || \
  fail "could not redirect the vault payload log into the fixture"
grep -Fqx "KOPIA=$sim/bin/kopia" "$sim/vault-snapshot.sh" || \
  fail "could not redirect the vault payload kopia binary into the fixture"
grep -Fqx "CFG=$sim/repository.config" "$sim/vault-snapshot.sh" || \
  fail "could not redirect the vault payload repository config into the fixture"
grep -Fqx "VAULT=$sim_vault" "$sim/vault-snapshot.sh" || \
  fail "could not redirect the vault root into the fixture"
grep -Fqx "VAULT_SOURCES=$sim/kopia-vault-sources.tsv" "$sim/vault-snapshot.sh" || \
  fail "could not redirect the vault source roster into the fixture"
grep -Fqx "VAULT_STATE_DIR=$sim/state" "$sim/vault-snapshot.sh" || \
  fail "could not redirect the vault point records into the fixture"
if grep -Eq '/usr/bin/kopia|/root/\.config/kopia|VAULT=/srv/vault|/var/lib/kopia|/srv/homelab/infra/config/kopia-vault-sources\.tsv' \
  "$sim/vault-snapshot.sh"; then
  fail "the simulated vault payload still names a live binary, client config, vault path, state dir or roster"
fi

cat >"$sim/bin/findmnt" <<'EOF'
#!/usr/bin/env bash
# Stub for the payload's mount assertions. It answers only for the vault root
# under test and for /, and exits 9 on anything else, so a payload that checks a
# different path than it snapshots fails the harness.
set -uo pipefail
mode="${VAULT_FIXTURE_MODE:?}"
vault="${VAULT_FIXTURE_PATH:?}"
root_source=/dev/nvme0n1p2
mount_probe=0
target=
prev=
for arg in "$@"; do
  case "$prev" in
    -M)
      if [[ "$arg" != "$vault" ]]; then
        echo "findmnt stub: -M on unexpected path ${arg}" >&2
        exit 9
      fi
      mount_probe=1
      ;;
    -T) target="$arg" ;;
  esac
  prev="$arg"
done
if (( mount_probe )); then
  case "$mode" in
    unmounted) exit 1 ;;
    *) exit 0 ;;
  esac
fi
case "$target" in
  /)
    printf '%s\n' "$root_source"
    ;;
  "$vault")
    case "$mode" in
      # A mount at the right path reading the root filesystem or some other one.
      wrongtarget) printf '/ %s ext4 <none>\n' "$root_source" ;;
      wrongfstype) printf '%s /dev/sdc1 ext4 ProBox\n' "$vault" ;;
      # Right path AND right fstype, but the device that carries / - a bind mount
      # of / or a wrong-but-valid fstab entry pointing at the root filesystem.
      rootbind) printf '%s %s btrfs ProBox\n' "$vault" "$root_source" ;;
      # A different, healthy Btrfs volume mounted at the right path. Only the
      # label distinguishes it from the vault.
      wronglabel) printf '%s /dev/sdc1 btrfs OtherDisk\n' "$vault" ;;
      *) printf '%s /dev/sdb1 btrfs ProBox\n' "$vault" ;;
    esac
    ;;
  *)
    echo "findmnt stub: -T on unexpected path ${target:-none}" >&2
    exit 9
    ;;
esac
EOF
cat >"$sim/bin/kopia" <<'EOF'
#!/usr/bin/env bash
# VAULT_FIXTURE_LOCK_LOG simulates the log's filesystem turning read-only mid-run:
# the stub is the last thing that runs before the payload's EXIT trap writes.
# VAULT_FIXTURE_SLOW holds the snapshot open so the stop case can signal a run.
if [[ -n "${VAULT_FIXTURE_LOCK_LOG:-}" ]]; then
  chmod 0400 "$VAULT_FIXTURE_LOCK_LOG" 2>/dev/null || true
fi
if [[ -n "${VAULT_FIXTURE_SLOW:-}" ]]; then
  printf 'started\n' >"${VAULT_FIXTURE_STARTED:?}"
  # Hold the snapshot open until the test releases it (bounded, so a broken case
  # cannot hang the suite).
  for _ in $(seq 1 100); do
    [[ -e "${VAULT_FIXTURE_STOP:-/nonexistent}" ]] && break
    sleep 0.1
  done
fi
printf '%s\n' "$*" >>"$VAULT_KOPIA_CALLS"
exit 0
EOF
chmod +x "$sim/bin/findmnt" "$sim/bin/kopia"

# The fixture roster carries two sources: `photos` (one path) and `triage` (two
# paths, one recovery point), which is the multi-path shape the live roster uses.
write_roster() { # [<extra row>]
  {
    printf '# fixture roster\n'
    printf 'photos\t%s\t192\n' "$sim_vault/photos"
    printf 'triage\t%s\t192\n' "$sim_vault/triage/projects"
    printf 'triage\t%s\t192\n' "$sim_vault/triage/media"
    [[ -n "${1:-}" ]] && printf '%s\n' "$1"
    return 0
  } >"$sim/kopia-vault-sources.tsv"
}

prepare_vault_tree() { # <mode>
  rm -rf "$sim_vault"
  mkdir -p "$sim_vault"
  case "$1" in
    empty) : ;;
    partial) mkdir -p "$sim_vault/photos" ;;
    nosource) mkdir -p "$sim_vault/photos" "$sim_vault/private/photos" ;;
    emptysource)
      mkdir -p "$sim_vault/photos" "$sim_vault/private/photos"
      mkdir -p "$sim_vault/triage/projects" "$sim_vault/triage/media"
      ;;
    *)
      mkdir -p "$sim_vault/photos" "$sim_vault/private/photos"
      mkdir -p "$sim_vault/triage/projects" "$sim_vault/triage/media"
      : >"$sim_vault/triage/projects/a.txt"
      : >"$sim_vault/triage/media/b.txt"
      : >"$sim_vault/photos/c.jpg"
      ;;
  esac
}

rm -rf "$sim/state"
mkdir -p "$sim/state"
write_roster

run_vault_payload() { # <mode> [<unit>]; sets VAULT_RC and always returns 0
  prepare_vault_tree "$1"
  local unit="${2:-photos}"
  rm -f "$sim/state/last-vault-snapshot."*
  : >"$sim/kopia-calls"
  : >"$sim/kopia-vault-snapshot.log"
  : >"$sim/stderr"
  set +e
  # shellcheck disable=SC2086
  VAULT_FIXTURE_MODE="$1" \
    VAULT_FIXTURE_PATH="$sim_vault" \
    VAULT_KOPIA_CALLS="$sim/kopia-calls" \
    PATH="$sim/bin:$PATH" \
    bash "$sim/vault-snapshot.sh" $unit 2>"$sim/stderr"
  VAULT_RC=$?
  set -e
}

vault_log="$sim/kopia-vault-snapshot.log"

# Refusals: non-zero exit, no snapshot at all, the expected reason in stderr, and
# a closed log entry that does not claim success.
assert_refused() { # <mode> <stderr fragment> <description> [<unit>]
  run_vault_payload "$1" "${4:-photos}"
  local rc="$VAULT_RC"
  [[ "$rc" -ne 0 ]] || fail "$3 must fail the vault snapshot (rc=$rc)"
  [[ ! -s "$sim/kopia-calls" ]] || \
    fail "$3 must not create a snapshot: $(cat "$sim/kopia-calls")"
  grep -Fq "$2" "$sim/stderr" || fail "$3 must say '${2}': $(cat "$sim/stderr")"
  grep -Fq '=== start' "$vault_log" || fail "$3 must still open the log with '=== start'"
  [[ ! -e "$sim/state/last-vault-snapshot.photos" ]] || \
    fail "$3 must not record a completed point for the freshness watchdog"
  grep -Eq '^=== EXIT=[1-9][0-9]* at ' "$vault_log" || \
    fail "$3 must record a non-zero '=== EXIT=' line: $(cat "$vault_log")"
}

# (a) Not a mount point: the directory on the root filesystem.
assert_refused unmounted 'is not a mount point' 'an unmounted vault'
# (b) A mount at the right path but not the vault mount.
assert_refused wrongtarget "not the $sim_vault mount" 'a vault on the wrong mount target'
# (c) The right path, the wrong filesystem (the executed counter-example: a bind
# mount of / or a wrong-but-valid fstab entry).
assert_refused wrongfstype 'not btrfs' 'a vault on the wrong filesystem type'
# (d) The right path AND btrfs, but carried by the root filesystem's own device -
# a btrfs bind/subvolume of /. Only the source-device check catches this one.
assert_refused rootbind 'root filesystem device' 'a vault bind-mounted from the root filesystem'
# A different, healthy Btrfs volume at the right path: only the label catches it,
# which is why the identity assertion is positive rather than "not the root disk".
assert_refused wronglabel "carries filesystem label 'OtherDisk'" 'a different btrfs volume mounted at /srv/vault'
# (e) Mounted, correct filesystem, but an empty directory.
assert_refused empty 'vault tree is empty' 'a mounted but empty vault'
# (f) Mounted, correct, but only a stale partial tree (the pre-mount Docker shape).
assert_refused partial 'vault tree is unexpected' 'a vault missing an expected member'
# (g) Mounted and correct, but this unit's own path is gone: the vault-level tree
# guard cannot see it, and without the per-source check the run would record an
# empty recovery point for that source and call it success.
assert_refused nosource 'vault source is missing' 'a unit whose source path is missing' triage
# (h) A source that exists but carries no entries is the same silent success.
assert_refused emptysource 'vault source is empty' 'a unit whose source path is empty'

# (i) Unknown unit / missing unit: fail before snapshotting rather than fall back
# to "snapshot everything", which is what the retired whole-vault script did.
run_vault_payload mounted nosuchunit
[[ "$VAULT_RC" -ne 0 ]] || fail "an unknown unit must fail (rc=$VAULT_RC)"
grep -Fq "belongs to unit 'nosuchunit'" "$sim/stderr" || \
  fail "an unknown unit must say the roster has no such source: $(cat "$sim/stderr")"
[[ ! -s "$sim/kopia-calls" ]] || fail "an unknown unit must not snapshot: $(cat "$sim/kopia-calls")"

: >"$sim/stderr"
: >"$sim/kopia-calls"
set +e
VAULT_FIXTURE_MODE=mounted VAULT_FIXTURE_PATH="$sim_vault" \
  VAULT_KOPIA_CALLS="$sim/kopia-calls" PATH="$sim/bin:$PATH" \
  bash "$sim/vault-snapshot.sh" 2>"$sim/stderr"
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a payload run with no unit argument must fail (rc=$rc)"
grep -Fq 'usage: kopia-vault-snapshot.sh <unit>' "$sim/stderr" || \
  fail "a payload run with no unit argument must print its usage: $(cat "$sim/stderr")"
[[ ! -s "$sim/kopia-calls" ]] || fail "a run with no unit argument must not snapshot"

# (j) A roster row that would read outside the vault is refused: the payload must
# never snapshot a tree this repository does not own.
write_roster "photos	/etc	192"
run_vault_payload mounted photos
[[ "$VAULT_RC" -ne 0 ]] || fail "a roster path outside the vault must fail (rc=$VAULT_RC)"
grep -Fq 'is outside' "$sim/stderr" || \
  fail "a roster path outside the vault must say so: $(cat "$sim/stderr")"
[[ ! -s "$sim/kopia-calls" ]] || fail "a roster path outside the vault must not snapshot"
write_roster

# (k) Positive control: a properly mounted btrfs vault with the unit's source
# present still snapshots exactly once, and only that source.
run_vault_payload mounted photos
vault_rc="$VAULT_RC"
[[ "$vault_rc" -eq 0 ]] || \
  fail "a properly mounted vault source must let the snapshot run (rc=$vault_rc): $(cat "$sim/stderr")"
grep -Fq "snapshot create $sim_vault/photos" "$sim/kopia-calls" || \
  fail "the run must snapshot its own source: $(cat "$sim/kopia-calls")"
[[ "$(grep -c 'snapshot create' "$sim/kopia-calls" || true)" -eq 1 ]] || \
  fail "the run must create exactly one snapshot: $(cat "$sim/kopia-calls")"
if grep -Fq "$sim_vault/triage" "$sim/kopia-calls"; then
  fail "the photos unit must not snapshot another unit's source: $(cat "$sim/kopia-calls")"
fi
grep -Fq "=== unit photos sources=$sim_vault/photos" "$vault_log" || \
  fail "the run must record the unit it resolved: $(cat "$vault_log")"
grep -Fq "=== vault mount $sim_vault" "$vault_log" || \
  fail "the run must record the verified mount in the log: $(cat "$vault_log")"
grep -Fq "=== vault tree $sim_vault" "$vault_log" || \
  fail "the run must record the verified tree in the log: $(cat "$vault_log")"
grep -Fq "=== vault source $sim_vault/photos" "$vault_log" || \
  fail "the run must record the verified source in the log: $(cat "$vault_log")"
grep -Eq '^=== EXIT=0 ' "$vault_log" || \
  fail "the run must record '=== EXIT=0': $(cat "$vault_log")"
grep -Eq '^=== done unit=photos duration_s=[0-9]+ ' "$vault_log" || \
  fail "the run must record its own wall-clock duration: $(cat "$vault_log")"

# The completed snapshot must leave the per-unit record the watchdog reads.
state="$sim/state/last-vault-snapshot.photos"
[[ -s "$state" ]] || \
  fail "a completed snapshot must record the point the watchdog reads"
grep -Eq '^epoch=[0-9]+$' "$state" || \
  fail "the point record must carry the epoch the watchdog reads: $(cat "$state")"
grep -Fqx 'unit=photos' "$state" || \
  fail "the point record must name its unit: $(cat "$state")"
grep -Fqx "source=$sim_vault/photos" "$state" || \
  fail "the point record must name the source it snapshotted: $(cat "$state")"
grep -Eq '^duration_s=[0-9]+$' "$state" || \
  fail "the point record must carry the measured duration: $(cat "$state")"
record_perms="$(stat -c '%a' "$state" 2>/dev/null || stat -f '%Lp' "$state")"
[[ "$record_perms" == '600' ]] || \
  fail "the point record must be mode 0600 (got ${record_perms})"

# Round trip: the watchdog's real reader must accept what the payload wrote, so a
# format change on either side fails here instead of silently disarming the page.
freshness_reader_src="$(sed -n '/^recorded_epoch()/,/^}/p' \
  "$ROOT/hosts/core/systemd/homelab-kopia-freshness")"
[[ -n "$freshness_reader_src" ]] || \
  fail "could not extract recorded_epoch from hosts/core/systemd/homelab-kopia-freshness"
written_epoch="$(sed -n 's/^epoch=//p' "$state" | head -n 1)"
read_epoch="$(
  set -Eeuo pipefail
  eval "$freshness_reader_src"
  recorded_epoch "$state"
)" || fail "the freshness watchdog must accept the record the payload wrote"
[[ "$read_epoch" == "$written_epoch" ]] || \
  fail "the watchdog read epoch=${read_epoch} but the payload wrote epoch=${written_epoch}"

# (l) A unit that owns several paths snapshots them as ONE recovery point.
run_vault_payload mounted triage
[[ "$VAULT_RC" -eq 0 ]] || \
  fail "a multi-path unit must run (rc=$VAULT_RC): $(cat "$sim/stderr")"
grep -Fq "snapshot create $sim_vault/triage/projects $sim_vault/triage/media" "$sim/kopia-calls" || \
  fail "a multi-path unit must snapshot every path in one call: $(cat "$sim/kopia-calls")"
[[ "$(grep -c 'snapshot create' "$sim/kopia-calls" || true)" -eq 1 ]] || \
  fail "a multi-path unit must still create one snapshot: $(cat "$sim/kopia-calls")"
grep -Fqx "source=$sim_vault/triage/projects" "$sim/state/last-vault-snapshot.triage" || \
  fail "the multi-path record must list its first source"
grep -Fqx "source=$sim_vault/triage/media" "$sim/state/last-vault-snapshot.triage" || \
  fail "the multi-path record must list its second source"

# (m) The closing line is evidence about the run, not the result: if the log turns
# unwritable after a successful snapshot, the run must not report a failure it did
# not have (that would be a false page). The opening write is still unguarded, so
# a log that is unusable from the outset aborts before any snapshot.
prepare_vault_tree mounted
: >"$sim/kopia-calls"
: >"$vault_log"
chmod 0600 "$vault_log"
set +e
VAULT_FIXTURE_MODE=mounted \
  VAULT_FIXTURE_PATH="$sim_vault" \
  VAULT_KOPIA_CALLS="$sim/kopia-calls" \
  VAULT_FIXTURE_LOCK_LOG="$vault_log" \
  PATH="$sim/bin:$PATH" \
  bash "$sim/vault-snapshot.sh" photos 2>"$sim/stderr"
vault_rc=$?
set -e
chmod 0600 "$vault_log" 2>/dev/null || true
[[ "$vault_rc" -eq 0 ]] || \
  fail "an unwritable log after a successful snapshot must not report failure (rc=$vault_rc)"
[[ "$(grep -c 'snapshot create' "$sim/kopia-calls" || true)" -eq 1 ]] || \
  fail "the locked-log run must still have created its snapshot: $(cat "$sim/kopia-calls")"
if grep -Fq '=== EXIT=1' "$vault_log"; then
  fail "an unwritable log turned a successful snapshot into a reported failure: $(cat "$vault_log")"
fi

# A log that is unusable from the outset still aborts before the snapshot.
sed -e "s#^LOG=.*#LOG=$sim/unwritable-dir/log#" "$sim/vault-snapshot.sh" >"$sim/unopenable.sh"
: >"$sim/kopia-calls"
set +e
VAULT_FIXTURE_MODE=mounted \
  VAULT_FIXTURE_PATH="$sim_vault" \
  VAULT_KOPIA_CALLS="$sim/kopia-calls" \
  PATH="$sim/bin:$PATH" \
  bash "$sim/unopenable.sh" photos 2>"$sim/stderr"
vault_rc=$?
set -e
[[ "$vault_rc" -ne 0 ]] || \
  fail "a vault payload that cannot open its log must fail before snapshotting (rc=$vault_rc)"
[[ ! -s "$sim/kopia-calls" ]] || \
  fail "an unopenable log must abort before any snapshot: $(cat "$sim/kopia-calls")"

# (n) A stopped run must not leave a success line behind. systemd stops the unit
# with SIGTERM, and the payload converts that to exit 143 so the log records the
# interruption; an untrapped kill used to close the log with a stale `=== EXIT=0`,
# which reads as a completed vault point.
prepare_vault_tree mounted
: >"$sim/kopia-calls"
: >"$vault_log"
: >"$sim/kopia-started"
rm -f "$sim/kopia-stop"
set +e
VAULT_FIXTURE_MODE=mounted \
  VAULT_FIXTURE_PATH="$sim_vault" \
  VAULT_KOPIA_CALLS="$sim/kopia-calls" \
  VAULT_FIXTURE_SLOW=1 \
  VAULT_FIXTURE_STARTED="$sim/kopia-started" \
  VAULT_FIXTURE_STOP="$sim/kopia-stop" \
  PATH="$sim/bin:$PATH" \
  bash "$sim/vault-snapshot.sh" photos 2>"$sim/stderr" &
vault_pid=$!
set -e
for _ in $(seq 1 100); do
  [[ -s "$sim/kopia-started" ]] && break
  sleep 0.1
done
if [[ ! -s "$sim/kopia-started" ]]; then
  kill -KILL "$vault_pid" 2>/dev/null || true
  wait "$vault_pid" 2>/dev/null || true
  fail "the slow snapshot stub never started; cannot exercise the stop path"
fi
kill -TERM "$vault_pid" 2>/dev/null || true
: >"$sim/kopia-stop"
set +e
wait "$vault_pid"
vault_rc=$?
set -e
[[ "$vault_rc" -eq 143 ]] || \
  fail "a stopped vault run must exit 143 so the unit fails and pages (got $vault_rc)"
grep -Fq '=== EXIT=143' "$vault_log" || \
  fail "a stopped run must record its interruption: $(cat "$vault_log")"
if grep -Fq '=== EXIT=0' "$vault_log"; then
  fail "a stopped run must not record a success line: $(cat "$vault_log")"
fi

echo "Scheduled Kopia unit tests passed."
