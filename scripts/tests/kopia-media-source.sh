#!/usr/bin/env bash
# Offline regression for the paired Immich Kopia media source (#103, #464) and
# for the destructive-expiry gate (#518).
#
# The review-gated backup job must derive its media source from the EFFECTIVE
# deployed bind mount of immich-server at /data, refuse to snapshot anything
# else, and verify that the resolved tree sits on the real /srv/vault mount.
# The failure this guards: a hardcoded path silently snapshots the wrong
# directory, and an unmounted vault with a leftover directory on the root
# filesystem (or an empty tree) would be stored as a "successful" recovery
# point.
#
# The same job's optional expiry is destructive and irreversible, so it must be
# gated on an asserted keep-latest retention floor and on a recent FULL
# verification, never on the nightly 1% sample or on a policy that exists only
# inside the Kopia repository. The failure this guards: corruption in the
# unsampled 99% passes verification, and expiry then permanently deletes the
# older recovery points, leaving the damaged set as the only set.
#
# No root, Docker socket, or live mount is used. The resolution, mount-boundary
# and tree guards are extracted as function bodies and exercised against fake
# docker/findmnt fixtures, the offline pattern used by scripts/tests/backup-fail-closed.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/backups/homelab-kopia-backup.sh"
COMPOSE="$ROOT/apps/immich/compose.yaml"

fail() { echo "$*" >&2; exit 1; }

bash -n "$BACKUP"

# --- repo truth: the documented source is the compose media bind source ------
documented_source="$(awk '
  /^[[:space:]]*- type: bind[[:space:]]*$/ { bind = 1 }
  bind && /^[[:space:]]*source:[[:space:]]+/ { source = $2 }
  bind && /^[[:space:]]*target:[[:space:]]+\/data[[:space:]]*$/ { print source; exit }
' "$COMPOSE")"
[[ -n "$documented_source" ]] || fail "could not read the immich-server /data bind source from $COMPOSE"

grep -Fq "readonly EXPECTED_MEDIA_DIR=${documented_source}" "$BACKUP" || \
  fail "backup job must expect the compose-documented media source ${documented_source}"
grep -Fqx 'readonly IMMICH_MEDIA_PATH=/data' "$BACKUP" || \
  fail "backup job must resolve the container-side media path /data"
if grep -Fq 'MEDIA_DIR=/srv/homelab/appdata/immich/media' "$BACKUP"; then
  fail "backup job still hardcodes the retired pre-cutover SSD media path"
fi

# --- preflight must stay intact (this change must not weaken it) -------------
grep -Fq '[[ "${EUID}" -eq 0 ]] || die "run as root"' "$BACKUP" || fail "root preflight removed"
grep -Fq 'must be root-owned mode 0600' "$BACKUP" || fail "env-file permission preflight removed"
grep -Fq 'KOPIA_SERVER_URL must use HTTPS' "$BACKUP" || fail "HTTPS preflight removed"
grep -Fq 'for command_name in date docker find findmnt flock install jq kopia logger sha256sum stat; do' "$BACKUP" || \
  fail "command-availability preflight removed"
# kopia 0.23.1 rejects --cache-directory on snapshot subcommands (it is only
# valid on `repository connect server` / `server start`); the cache directory
# comes from the client repository config (#483). Ignore full-line comments
# that mention the flag.
kopia_backup_code="$(grep -v '^[[:space:]]*#' "$BACKUP")" || [[ $? -eq 1 ]]
if grep -Fq -- '--cache-directory' <<<"$kopia_backup_code"; then
  fail "backup job must not pass --cache-directory to snapshot subcommands"
fi
# The unit's ProtectHome=true hides $HOME, so kopia's default CLI log path is
# read-only; logs must land in the writable cache directory (#493).
grep -Fq 'KOPIA_LOG_DIR=/var/cache/kopia/logs' "$BACKUP" || \
  fail "backup job must keep kopia CLI logs in the writable cache dir"
# An explicit KOPIA_ENABLE_EXPIRY (the unit's reviewed Environment=) must win
# over the env-file default so scheduled retention cannot be silently disabled
# (#502).
grep -Fq 'KOPIA_ENABLE_EXPIRY_EXPLICIT="${KOPIA_ENABLE_EXPIRY:-}"' "$BACKUP" || \
  fail "backup job must capture an explicit expiry toggle before sourcing the env file"
grep -Fq 'KOPIA_ENABLE_EXPIRY="${KOPIA_ENABLE_EXPIRY_EXPLICIT}"' "$BACKUP" || \
  fail "backup job must re-apply the explicit expiry toggle after sourcing"
# Behavioral: the real capture/re-apply block, exercised against a temp env file.
expiry_block="$(sed -n '/^# An explicit KOPIA_ENABLE_EXPIRY/,/^fi$/p' "$BACKUP")"
[[ -n "$expiry_block" ]] || fail "could not extract the expiry precedence block"
tmp_env="$(mktemp)"
printf 'KOPIA_ENABLE_EXPIRY=0\n' >"$tmp_env"
out="$(KOPIA_ENABLE_EXPIRY=1 ENV_FILE="$tmp_env" bash -c "${expiry_block}; printf %s \"\${KOPIA_ENABLE_EXPIRY}\"")"
[[ "$out" == 1 ]] || fail "an explicit toggle must win over the env-file default (got '${out}')"
out="$(env -u KOPIA_ENABLE_EXPIRY ENV_FILE="$tmp_env" bash -c "${expiry_block}; printf %s \"\${KOPIA_ENABLE_EXPIRY}\"")"
[[ "$out" == 0 ]] || fail "the env-file default must apply without an explicit toggle (got '${out}')"
rm -f "$tmp_env"
# Paired semantics, lock, verification and cleanup must survive the change.
grep -Fq 'flock -n 9' "$BACKUP" || fail "shared lock removed"
grep -Fq 'snapshot verify --verify-files-percent=1 ' "$BACKUP" || fail "paired verification removed"
grep -Fq 'rm -rf -- "${STAGING_ROOT}"' "$BACKUP" || fail "staging cleanup removed"
grep -Fq '"${PAIR_ID}" "${MEDIA_DIR}" "${dump_sha256}"' "$BACKUP" || \
  fail "pairing metadata must record the resolved media source"
# Resume ordering (#485): the application must return as soon as the pair
# exists; verification and expiry must never extend the Immich pause.
grep -Fq 'resume_immich || rc=1' "$BACKUP" || \
  fail "cleanup must resume Immich through resume_immich"
grep -Fq 'resume_immich || die "failed to resume Immich after the pair was created"' "$BACKUP" || \
  fail "the run must resume Immich immediately after creating the pair"
grep -Fq "trap 'exit 143' TERM INT" "$BACKUP" || \
  fail "TERM/INT must exit through cleanup so Immich is always resumed"
grep -Fq 'wait_for_immich_health || die' "$BACKUP" || \
  fail "the run must health-verify Immich after resume"
grep -Fq '|| die "Kopia snapshot verification failed"' "$BACKUP" || \
  fail "verification failures must still fail the run after resume"
resume_call="$(grep -n '^resume_immich ||' "$BACKUP" | head -n 1 | cut -d: -f1)"
health_call="$(grep -n '^wait_for_immich_health ||' "$BACKUP" | head -n 1 | cut -d: -f1)"
created_line="$(grep -n 'log "Created paired Kopia snapshots' "$BACKUP" | head -n 1 | cut -d: -f1)"
verify_line="$(grep -n 'snapshot verify --verify-files-percent=1 ' "$BACKUP" | head -n 1 | cut -d: -f1)"
for line_name in resume_call health_call created_line verify_line; do
  [[ -n "${!line_name}" ]] || fail "could not locate ${line_name} in $BACKUP"
done
(( created_line < resume_call )) || fail "Immich must be resumed after the pair is created"
(( resume_call < health_call )) || fail "health verification must follow the resume"
(( health_call < verify_line )) || fail "health verification must precede repository verification"

# --- the guard must run before the lock, staging, snapshot and stop ----------
guard_call="$(grep -n '^media_source_preflight$' "$BACKUP" | head -n 1 | cut -d: -f1)"
[[ -n "$guard_call" ]] || fail "backup job never calls media_source_preflight"
for later in \
  'exec 9>"${LOCK}"' \
  'install -d -m 0700 "${STAGING_ROOT}"' \
  'docker stop --time 30 "${IMMICH_SERVER_CONTAINER}"' \
  'docker exec "${IMMICH_DATABASE_CONTAINER}" pg_dump -Fc' \
  'snapshot_source "${MEDIA_DIR}"'; do
  later_line="$(grep -nF "$later" "$BACKUP" | head -n 1 | cut -d: -f1)"
  [[ -n "$later_line" ]] || fail "backup job lost required step: $later"
  (( guard_call < later_line )) || fail "media preflight must run before: $later"
done

# --- the mount boundary is checked inside that preflight ---------------------
grep -Fq 'assert_vault_mount "${MEDIA_DIR}"' "$BACKUP" || \
  fail "media preflight must verify the /srv/vault mount boundary"
grep -Fq 'findmnt -M /srv/vault' "$BACKUP" || fail "backup job must probe the /srv/vault mount point"

# --- exercise the extracted guards against fake mount fixtures ---------------
normalize_src="$(sed -n '/^normalize_path()/,/^}/p' "$BACKUP")"
resolve_src="$(sed -n '/^resolve_media_dir()/,/^}/p' "$BACKUP")"
mount_src="$(sed -n '/^assert_vault_mount()/,/^}/p' "$BACKUP")"
tree_src="$(sed -n '/^assert_media_tree()/,/^}/p' "$BACKUP")"
preflight_src="$(sed -n '/^media_source_preflight()/,/^}/p' "$BACKUP")"
for name in normalize_src resolve_src mount_src tree_src preflight_src; do
  [[ -n "${!name}" ]] || fail "could not extract ${name} from $BACKUP"
done

fixture="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '$fixture'" EXIT

fake_bin="$fixture/bin"
mkdir -p "$fake_bin"
log_file="$fixture/actions.log"
: >"$log_file"

# Fake docker: serves the configured mount JSON for `inspect` and records every
# call, so a regression that touched the container before the guard is visible.
cat >"$fake_bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >>"${FAKE_LOG}"
if [[ "${1:-}" == "inspect" ]]; then
  [[ -n "${FAKE_MOUNTS:-}" && -f "${FAKE_MOUNTS}" ]] || exit 1
  cat "${FAKE_MOUNTS}"
  exit 0
fi
exit 0
EOF
chmod +x "$fake_bin/docker"

# Fake findmnt: serves the mount views controlled by FAKE_FINDMNT_MODE so the
# mount-boundary guard is exercised without a real /srv/vault mount.
#   ok           - /srv/vault is a mount point; the media target resolves to it
#   unmounted    - /srv/vault is not a mount point (the -M probe fails)
#   other-mount  - the boundary exists but the media target resolves elsewhere
#   unresolvable - the media target's filesystem cannot be resolved
cat >"$fake_bin/findmnt" <<'EOF'
#!/usr/bin/env bash
mode="${FAKE_FINDMNT_MODE:-ok}"
case "${1:-}" in
  -M)
    if [[ "$mode" == "unmounted" ]]; then exit 1; fi
    exit 0
    ;;
  -T)
    case "$mode" in
      ok) printf '%s %s %s\n' "/srv/vault" "/dev/fake-array" "btrfs" ;;
      other-mount) printf '%s %s %s\n' "/" "/dev/fake-root" "ext4" ;;
      unresolvable) exit 1 ;;
      unmounted) printf '%s %s %s\n' "/" "/dev/fake-root" "ext4" ;;
    esac
    ;;
esac
exit 0
EOF
chmod +x "$fake_bin/findmnt"

mounts_json() { # <host source> [destination]
  printf '[{"Type":"bind","Source":"%s","Destination":"%s","Mode":"","RW":true,"Propagation":"rprivate"},{"Type":"bind","Source":"/etc/localtime","Destination":"/etc/localtime","Mode":"ro","RW":false,"Propagation":"rprivate"}]\n' \
    "$1" "${2:-/data}"
}

# Runs the extracted preflight in a subprocess and, only when it passes, records
# the downstream actions the real script performs after it (asserted statically
# above to be snapshot + stop). The fake docker log therefore proves that a
# refused preflight never reached a snapshot or a stop.
run_guard() { # <mounts file> <expected source>
  local mounts_file="$1" expected="$2"
  (
    set -Eeuo pipefail
    export PATH="$fake_bin:$PATH"
    export FAKE_LOG="$log_file"
    export FAKE_MOUNTS="$mounts_file"
    export FAKE_FINDMNT_MODE="${FAKE_FINDMNT_MODE:-ok}"
    IMMICH_SERVER_CONTAINER=immich-server
    IMMICH_MEDIA_PATH=/data
    EXPECTED_MEDIA_DIR="$expected"
    MEDIA_DIR=
    log() { printf '[fixture] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$normalize_src"
    eval "$resolve_src"
    eval "$mount_src"
    eval "$tree_src"
    eval "$preflight_src"
    media_source_preflight
    printf 'kopia snapshot create %s\n' "$MEDIA_DIR" >>"$FAKE_LOG"
    printf 'docker stop %s\n' "$IMMICH_SERVER_CONTAINER" >>"$FAKE_LOG"
    printf 'RESOLVED=%s\n' "$MEDIA_DIR"
  )
}

assert_no_actions() { # <rc> <output> <label>
  local rc="$1" out="$2" label="$3"
  [[ "$rc" -ne 0 ]] || { fail "$label must fail closed: $out"; }
  if grep -Fq 'snapshot create' "$log_file"; then
    fail "$label reached a Kopia snapshot before failing"
  fi
  if grep -Fq 'docker stop' "$log_file"; then
    fail "$label stopped Immich before failing"
  fi
}

run_case() { # <mounts file|-> <expected> [findmnt mode] -> sets rc/out
  local mounts_file="$1" expected="$2" mode="${3:-ok}" mounts_arg
  if [[ "$mounts_file" == - ]]; then mounts_arg=""; else mounts_arg="$mounts_file"; fi
  : >"$log_file"
  set +e
  out="$(FAKE_FINDMNT_MODE="$mode" run_guard "$mounts_arg" "$expected" 2>&1)"
  rc=$?
  set -e
}

# (a) matching bind mount on the real vault: the resolved source is
# snapshotted, then Immich stops.
media="$fixture/media"
mkdir -p "$media/upload" "$media/library"
mounts_json "$media" >"$fixture/mounts-ok.json"
run_case "$fixture/mounts-ok.json" "$media"
[[ "$rc" -eq 0 ]] || fail "matching mount must pass: $out"
grep -Fq "RESOLVED=$media" <<<"$out" || fail "matching mount must resolve to $media: $out"
grep -Fq "Immich media mount verified: $media on /srv/vault" <<<"$out" || \
  fail "happy path must record the verified mount boundary: $out"
grep -Fqx "kopia snapshot create $media" "$log_file" || fail "happy path must snapshot the resolved source"
grep -Fqx "docker stop immich-server" "$log_file" || fail "happy path must stop Immich after the preflight"

# (b) trailing slash on the reported source is normalized, not a mismatch.
mounts_json "${media}/" >"$fixture/mounts-slash.json"
run_case "$fixture/mounts-slash.json" "$media"
[[ "$rc" -eq 0 ]] || fail "a trailing slash on the bind source must not read as divergence: $out"
grep -Fq "RESOLVED=$media" <<<"$out" || fail "normalized source must drop the trailing slash: $out"

# (c) only one documented upload root present is accepted (documented rule).
media_library_only="$fixture/library-only"
mkdir -p "$media_library_only/library"
mounts_json "$media_library_only" >"$fixture/mounts-library.json"
run_case "$fixture/mounts-library.json" "$media_library_only"
[[ "$rc" -eq 0 ]] || fail "a tree with library/ but no upload/ must pass: $out"

# (d) changed bind mount: the source diverges from repo truth -> fail closed.
mounts_json /srv/homelab/appdata/immich/media >"$fixture/mounts-diverged.json"
run_case "$fixture/mounts-diverged.json" "$documented_source"
assert_no_actions "$rc" "$out" "diverged bind source"
grep -Fq "diverges from the documented source ${documented_source}" <<<"$out" || \
  fail "diverged source must name the documented source: $out"

# (e) container missing / not inspectable -> fail closed.
run_case - "$media"
assert_no_actions "$rc" "$out" "missing container"
grep -Fq "cannot inspect immich-server" <<<"$out" || fail "missing container must be reported: $out"

# (f) the /data mount is absent -> fail closed.
mounts_json /srv/vault/private/photos /etc/hosts >"$fixture/mounts-nodata.json"
run_case "$fixture/mounts-nodata.json" "$documented_source"
assert_no_actions "$rc" "$out" "missing /data mount"
grep -Fq "expected exactly one mount at /data on immich-server, found 0" <<<"$out" || \
  fail "missing /data mount must be reported: $out"

# (g) the /data path is mounted more than once -> ambiguous, fail closed.
printf '[{"Type":"bind","Source":"%s","Destination":"/data","Mode":""},{"Type":"bind","Source":"/srv/homelab/appdata/immich/media","Destination":"/data","Mode":""}]\n' \
  "$media" >"$fixture/mounts-duplicate.json"
run_case "$fixture/mounts-duplicate.json" "$media"
assert_no_actions "$rc" "$out" "duplicate /data mounts"
grep -Fq "found 2" <<<"$out" || fail "duplicate /data mounts must be reported: $out"

# (h) a named volume at /data is not a bind mount -> fail closed.
printf '[{"Type":"volume","Name":"immich_media","Source":"/var/lib/docker/volumes/immich_media/_data","Destination":"/data","Mode":""}]\n' \
  >"$fixture/mounts-volume.json"
run_case "$fixture/mounts-volume.json" "$media"
assert_no_actions "$rc" "$out" "volume-backed /data"
grep -Fq "not a bind mount" <<<"$out" || fail "volume-backed /data must be reported: $out"

# (i) empty media tree -> fail closed.
media_empty="$fixture/empty"
mkdir -p "$media_empty"
mounts_json "$media_empty" >"$fixture/mounts-empty.json"
run_case "$fixture/mounts-empty.json" "$media_empty"
assert_no_actions "$rc" "$out" "empty media tree"
grep -Fq "media tree is empty" <<<"$out" || fail "empty media tree must be reported: $out"

# (j) wrong tree: entries exist but no Immich upload root -> fail closed.
media_unexpected="$fixture/unexpected"
mkdir -p "$media_unexpected/some-other-directory"
mounts_json "$media_unexpected" >"$fixture/mounts-unexpected.json"
run_case "$fixture/mounts-unexpected.json" "$media_unexpected"
assert_no_actions "$rc" "$out" "unexpected media tree"
grep -Fq "neither upload/ nor library/" <<<"$out" || fail "unexpected media tree must be reported: $out"

# (k) resolved source missing on disk (unmounted vault path) -> fail closed.
media_missing="$fixture/not-mounted/media"
mounts_json "$media_missing" >"$fixture/mounts-missing.json"
run_case "$fixture/mounts-missing.json" "$media_missing"
assert_no_actions "$rc" "$out" "missing media directory"
grep -Fq "is not a directory" <<<"$out" || fail "missing media directory must be reported: $out"

# (l) an unmounted /srv/vault with a pre-existing lookalike media directory that
# satisfies the path and tree checks must still fail closed: this is the
# wrong-filesystem "successful" recovery point the mount guard exists to stop.
run_case "$fixture/mounts-ok.json" "$media" unmounted
assert_no_actions "$rc" "$out" "unmounted vault with a lookalike tree"
grep -Fq "/srv/vault is not a mount point" <<<"$out" || \
  fail "unmounted vault must be reported: $out"

# (m) the vault boundary is mounted, but the media directory resolves to a
# different filesystem (for example the root mount) -> fail closed.
run_case "$fixture/mounts-ok.json" "$media" other-mount
assert_no_actions "$rc" "$out" "media directory on a foreign filesystem"
grep -Fq "not on the /srv/vault mount" <<<"$out" || \
  fail "foreign filesystem must be reported: $out"

# (n) the media directory's filesystem cannot be resolved at all -> fail closed.
run_case "$fixture/mounts-ok.json" "$media" unresolvable
assert_no_actions "$rc" "$out" "unresolvable media filesystem"
grep -Fq "cannot resolve the filesystem containing" <<<"$out" || \
  fail "unresolvable filesystem must be reported: $out"


# ============================================================================
# Destructive-expiry gate (#518). Expiry permanently deletes older recovery
# points, so it must never rest on the nightly 1% sample or on a retention
# policy that exists only inside the Kopia repository. The real gate functions
# and the real expiry block are extracted and exercised with a stub `kopia`.
# ============================================================================

# --- static: the gate is present, overridable and validated -----------------
grep -Fq ': "${FULL_VERIFY_STATE_PATH:=/var/lib/kopia/last-full-verify}"' "$BACKUP" || \
  fail "the durable full-verification record must default under /var/lib/kopia"
grep -Fq ': "${LAST_PAIR_STATE_PATH:=/var/lib/kopia/last-pair}"' "$BACKUP" || \
  fail "the newest-pair pointer must default under /var/lib/kopia"
grep -Fq ': "${KOPIA_MIN_LATEST_FLOOR:=7}"' "$BACKUP" || \
  fail "the retention floor minimum must default to 7 and stay overridable"
grep -Fq ': "${KOPIA_FULL_VERIFY_MAX_AGE_DAYS:=7}"' "$BACKUP" || \
  fail "the full-verification max age must default to 7 days and stay overridable"
grep -Fq 'readonly FULL_VERIFY_STATE_PATH LAST_PAIR_STATE_PATH KOPIA_MIN_LATEST_FLOOR KOPIA_FULL_VERIFY_MAX_AGE_DAYS' "$BACKUP" || \
  fail "the resolved knobs must be frozen after the env file is sourced"
grep -Fq 'KOPIA_MIN_LATEST_FLOOR must be a positive integer' "$BACKUP" || \
  fail "the retention floor minimum must be validated"
grep -Fq 'KOPIA_FULL_VERIFY_MAX_AGE_DAYS must be a positive integer' "$BACKUP" || \
  fail "the full-verification max age must be validated"
# #531: the full pass is no longer performed by the nightly job - it holds the
# shared backup lock for its whole duration and a ~98 min pass skipped a night.
# The nightly job must be structurally unable to run it, while still gating
# expiry on the record the separate verify unit writes.
if grep -Fq 'verify-files-percent=100' "$BACKUP"; then
  fail "the nightly job must not run the full (100%) verification inline (#531)"
fi
for helper in run_full_verification record_full_verification; do
  if grep -Eq "^${helper}\(\)" "$BACKUP"; then
    fail "the nightly job must not define ${helper} (#531)"
  fi
done
grep -Fq 'require_recent_full_verification' "$BACKUP" || \
  fail "the nightly job must still gate expiry on the recorded full verification"
grep -Fq 'record_pair_pointer' "$BACKUP" || \
  fail "the nightly job must record the newest pair for the verify unit"
grep -Fq 'pairing_record "sampled_verify=sampled:1%"' "$BACKUP" || \
  fail "the pairing artifact must record the sampled coverage"

# --- static: the ordering inside the expiry block is floor -> full -> expire -
gate_block="$(sed -n '/^if \[\[ "${KOPIA_ENABLE_EXPIRY:-0}" == 1 \]\]; then$/,/^fi$/p' "$BACKUP")"
[[ -n "$gate_block" ]] || fail "could not extract the expiry gate block"
for step in assert_retention_floor require_recent_full_verification 'snapshot expire --delete'; do
  grep -Fq "$step" <<<"$gate_block" || fail "the expiry block must run: $step"
done
gate_floor_line="$(grep -n '^  assert_retention_floor$' <<<"$gate_block" | cut -d: -f1)"
gate_full_line="$(grep -n '^  require_recent_full_verification$' <<<"$gate_block" | cut -d: -f1)"
gate_expire_line="$(grep -n 'snapshot expire --delete' <<<"$gate_block" | cut -d: -f1)"
(( gate_floor_line < gate_full_line )) || \
  fail "the retention floor must be asserted before the full verification"
(( gate_full_line < gate_expire_line )) || \
  fail "the full verification must gate the expiry call"
# The sampled verification still precedes the destructive expiry.
global_expire="$(grep -n 'snapshot expire --delete' "$BACKUP" | head -n 1 | cut -d: -f1)"
(( verify_line < global_expire )) || fail "verification must still precede expiry"

# --- behavioral: exercise the real gate functions and expiry block ----------
gate_pairing_src="$(sed -n '/^pairing_record()/,/^}/p' "$BACKUP")"
gate_iso_src="$(sed -n '/^iso_from_epoch()/,/^}/p' "$BACKUP")"
gate_policy_src="$(sed -n '/^policy_keep_latest()/,/^}/p' "$BACKUP")"
gate_floor_src="$(sed -n '/^assert_retention_floor()/,/^}/p' "$BACKUP")"
gate_lastfull_src="$(sed -n '/^last_full_verify_epoch()/,/^}/p' "$BACKUP")"
gate_require_src="$(sed -n '/^require_recent_full_verification()/,/^}/p' "$BACKUP")"
gate_base_pairing_block="$(sed -n '/^pairing_record "sampled_verify=sampled:1%"$/,/^esac$/p' "$BACKUP")"
for name in gate_pairing_src gate_iso_src gate_policy_src gate_floor_src \
  gate_lastfull_src gate_require_src gate_base_pairing_block; do
  [[ -n "${!name}" ]] || fail "could not extract ${name} from $BACKUP"
done

gate="$fixture/gate"
mkdir -p "$gate/bin"
gate_log="$gate/actions.log"
gate_state="$gate/last-full-verify"
gate_pairing="$gate/PAIRING.txt"

# Stub kopia: records every call, serves a configurable effective policy per
# source, and lets the suite choose the expire exit code. The nightly job must
# not invoke `snapshot verify` at all any more (#531), so any such call is
# recorded here and asserted absent below.
cat >"$gate/bin/kopia" <<'EOF'
#!/usr/bin/env bash
printf 'kopia %s\n' "$*" >>"${GATE_LOG}"
case " $* " in
  *" policy show "*)
    case "${!#}" in
      *photos) printf '%s\n' "${GATE_POLICY_MEDIA:-}" ;;
      *immich*) printf '%s\n' "${GATE_POLICY_STAGING:-}" ;;
      *) printf '%s\n' "${GATE_POLICY_JSON:-}" ;;
    esac
    exit "${GATE_POLICY_RC:-0}"
    ;;
  *" snapshot verify "*) exit "${GATE_VERIFY_RC:-0}" ;;
  *" snapshot expire "*) exit "${GATE_EXPIRE_RC:-0}" ;;
esac
exit 0
EOF
chmod +x "$gate/bin/kopia"

policy_ok='{"retention":{"keepLatest":10,"keepHourly":48,"keepDaily":30,"keepWeekly":12,"keepMonthly":24,"keepAnnual":3}}'
policy_none='{"retention":{"keepHourly":48,"keepDaily":30}}'
policy_low='{"retention":{"keepLatest":3,"keepDaily":30}}'
# A nested document that lists a permissive `defined` before a strict `effective`
# must not be read as a floor: the gate accepts only the flat effective shape.
policy_nested='{"defined":{"retention":{"keepLatest":10}},"effective":{"retention":{"keepLatest":3}}}'

seed_state() { # <recent|stale|bare|garbage|absent>
  rm -f "$gate_state"
  case "$1" in
    recent)
      printf 'epoch=%s\nat=%s\nmode=full:100%%\nsource=recorded\npair_id=earlier-pair\n' \
        "$(date +%s)" "$(date -Iseconds)" >"$gate_state"
      ;;
    stale) printf 'epoch=%s\nmode=full:100%%\nsource=recorded\n' "$(( $(date +%s) - 30 * 86400 ))" >"$gate_state" ;;
    bare) printf '1700000000\n' >"$gate_state" ;;
    garbage) printf 'not-a-timestamp\n' >"$gate_state" ;;
  esac
}

run_gate() { # <media policy> <staging policy> <state> <expiry toggle>
  local pmedia="$1" pstaging="$2" state="$3" toggle="$4"
  seed_state "$state"
  : >"$gate_log"
  printf 'pair_id=fixture\n' >"$gate_pairing"
  (
    set -Eeuo pipefail
    export PATH="$gate/bin:$PATH"
    export GATE_LOG="$gate_log" GATE_POLICY_RC=0
    export GATE_POLICY_MEDIA="$pmedia" GATE_POLICY_STAGING="$pstaging"
    KOPIA_BIN=kopia
    CONFIG_PATH="$gate/repository.config"
    : >"$CONFIG_PATH"
    FULL_VERIFY_STATE_PATH="$gate_state"
    KOPIA_MIN_LATEST_FLOOR=7
    KOPIA_FULL_VERIFY_MAX_AGE_DAYS=7
    KOPIA_ENABLE_EXPIRY="$toggle"
    MEDIA_DIR=/srv/vault/private/photos
    STAGING_ROOT=/var/lib/kopia/immich
    PAIRING_PATH="$gate_pairing"
    PAIR_ID=fixture-pair
    media_snapshot_id=mediasnap
    dump_snapshot_id=dumpsnap
    log() { printf '[gate] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$gate_pairing_src"
    eval "$gate_iso_src"
    eval "$gate_policy_src"
    eval "$gate_floor_src"
    eval "$gate_lastfull_src"
    eval "$gate_require_src"
    eval "$gate_block"
  )
}

gate_case() { # forwards to run_gate; sets rc/out
  set +e
  out="$(run_gate "$@" 2>&1)"
  rc=$?
  set -e
}

assert_no_expire() { # <label>
  if grep -Fq 'snapshot expire' "$gate_log"; then
    fail "$1 reached a destructive expiry"
  fi
}

# A nightly run must never invoke `snapshot verify` itself (#531): the full pass
# lives in homelab-kopia-verify-full.service.
assert_no_inline_verify() { # <label>
  if grep -Fq 'snapshot verify' "$gate_log"; then
    fail "$1 ran a verification inside the nightly job (#531)"
  fi
}

# (1) expiry enabled, no recorded full verification -> expiry is REFUSED. The
# nightly job no longer runs the pass itself (#531): it fails, leaving retention
# stalled until the separate verify unit records one.
gate_case "$policy_ok" "$policy_ok" absent 1
[[ "$rc" -ne 0 ]] || fail "expiry with no recorded full verification must fail closed: $out"
assert_no_expire "a missing full-verification record"
assert_no_inline_verify "a missing full-verification record"
[[ -e "$gate_state" ]] && fail "the nightly job must not write the full-verification record"
grep -Fq 'full_verify=missing' "$gate_pairing" || \
  fail "the missing-record refusal must be recorded in the pairing artifact"
grep -Fq 'refusing to expire' <<<"$out" || \
  fail "the missing-record refusal must say it refuses to expire: $out"

# (2) a stale recorded verification -> also refused, and the pass is not run here.
gate_case "$policy_ok" "$policy_ok" stale 1
[[ "$rc" -ne 0 ]] || fail "expiry with a stale record must fail closed: $out"
assert_no_expire "a stale full-verification record"
assert_no_inline_verify "a stale full-verification record"
grep -Fq 'full_verify=stale' "$gate_pairing" || \
  fail "the stale refusal must be recorded in the pairing artifact"
grep -Fq 'refusing to expire' <<<"$out" || \
  fail "the stale refusal must say it refuses to expire: $out"

# (3) a recent recorded full verification -> expiry runs, no verification is run
# in the nightly job, and the durable record is left as the record of the pass it
# reuses.
gate_case "$policy_ok" "$policy_ok" recent 1
[[ "$rc" -eq 0 ]] || fail "expiry with a recent record must succeed: $out"
assert_no_inline_verify "a recent full-verification record"
grep -Fq 'snapshot expire --delete' "$gate_log" || \
  fail "expiry must still run with a recent full verification"
grep -Fq 'full_verify=full:100% source=recorded at=' "$gate_pairing" || \
  fail "the live pairing copy must record the reused verification and its timestamp"
grep -Fqx 'source=recorded' "$gate_state" || \
  fail "a reused verification must not rewrite the durable record"
grep -Fqx 'pair_id=earlier-pair' "$gate_state" || \
  fail "the durable record must still name the pair the pass actually covered"
gate_expire_at="$(grep -n 'snapshot expire --delete' "$gate_log" | cut -d: -f1)"
[[ -n "$gate_expire_at" ]] || fail "a legitimate expiry must reach the expire call"

# (4) an unreadable/garbage record is treated as absent, not as fresh.
gate_case "$policy_ok" "$policy_ok" garbage 1
[[ "$rc" -ne 0 ]] || fail "expiry with a garbage record must fail closed: $out"
assert_no_expire "a garbage record"

# (4b) the durable record is parsed strictly: a bare integer without the epoch=
# key is not a verification, so a hand-written number cannot forge a fresh pass.
gate_case "$policy_ok" "$policy_ok" bare 1
[[ "$rc" -ne 0 ]] || fail "expiry with a bare-integer record must fail closed: $out"
assert_no_expire "a bare-integer record"

# (5) the retention floor is absent -> expiry is refused and nothing is deleted.
gate_case "$policy_none" "$policy_none" recent 1
[[ "$rc" -ne 0 ]] || fail "a missing retention floor must fail closed: $out"
assert_no_expire "a missing retention floor"
grep -Fq 'defines no keep-latest floor' <<<"$out" || \
  fail "the refusal must name the missing floor: $out"

# (7) the retention floor is below the minimum -> refused and nothing deleted.
gate_case "$policy_low" "$policy_low" recent 1
[[ "$rc" -ne 0 ]] || fail "a sub-minimum retention floor must fail closed: $out"
assert_no_expire "a sub-minimum retention floor"
grep -Fq 'below the required minimum 7' <<<"$out" || \
  fail "the refusal must name the observed floor and the minimum: $out"

# (8) BOTH sources are checked: an acceptable media floor with a bad staging
# floor must still refuse, so the guard cannot pass on one source alone.
gate_case "$policy_ok" "$policy_low" recent 1
[[ "$rc" -ne 0 ]] || fail "a bad staging floor must fail closed even when media is fine: $out"
assert_no_expire "a bad staging retention floor"
grep -Fq 'keep-latest floor for /var/lib/kopia/immich is 3' <<<"$out" || \
  fail "the staging source floor must be the one reported: $out"

# (8b) an unexpected policy shape fails closed. A nested document that lists a
# permissive `defined` before a strict `effective` must not be read as a floor:
# only the flat effective shape kopia 0.23.1 emits is accepted, so a schema
# change refuses to expire instead of guessing which value applies.
gate_case "$policy_nested" "$policy_nested" recent 1
[[ "$rc" -ne 0 ]] || fail "a nested policy shape must fail closed: $out"
assert_no_expire "a nested policy shape"
grep -Fq 'defines no keep-latest floor' <<<"$out" || \
  fail "a nested shape must be reported as no floor: $out"

# (9) the guards are not inert: a satisfied floor plus a recent full
# verification still lets expiry run.
gate_case "$policy_ok" "$policy_ok" recent 1
[[ "$rc" -eq 0 ]] || fail "a legitimate expiry must not be blocked: $out"
grep -Fq 'snapshot expire --delete' "$gate_log" || fail "a legitimate expiry must run"
grep -Fq 'keep-latest=10' <<<"$out" || fail "the asserted floor must be logged: $out"

# (9b) the extractor itself: only a top-level numeric keepLatest counts.
assert_keep_latest() { # <json> <expected>
  local got
  got="$(
    set -Eeuo pipefail
    log() { :; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$gate_policy_src"
    policy_keep_latest "$1" || true
  )"
  [[ "$got" == "$2" ]] || fail "policy_keep_latest('$1') must be '$2' (got '$got')"
}
assert_keep_latest "$policy_ok" 10
assert_keep_latest "$policy_low" 3
assert_keep_latest "$policy_none" ''
assert_keep_latest "$policy_nested" ''
assert_keep_latest '{"retention":{"keepLatest":"10"}}' ''
assert_keep_latest '{"retention":[]}' ''
assert_keep_latest '{}' ''
assert_keep_latest 'not json' ''

# (10) expiry disabled -> no policy read, no verification, no expiry.
gate_case "$policy_low" "$policy_low" recent 0
[[ "$rc" -eq 0 ]] || fail "a disabled expiry must succeed: $out"
if grep -Fq 'policy show' "$gate_log"; then fail "disabled expiry must not read the policy"; fi
assert_no_inline_verify "a disabled expiry"
assert_no_expire "a disabled expiry"
grep -Fq 'expire_disabled_at=' "$gate_pairing" || \
  fail "a disabled expiry must still be recorded in the pairing artifact"

# (11) the base pairing artifact states the coverage contract, and the
# full-verification gate line appears only when expiry is enabled.
run_base_pairing() { # <expiry toggle>
  printf 'pair_id=fixture\n' >"$gate_pairing"
  (
    set -Eeuo pipefail
    PAIRING_PATH="$gate_pairing"
    KOPIA_ENABLE_EXPIRY="$1"
    KOPIA_FULL_VERIFY_MAX_AGE_DAYS=7
    log() { :; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$gate_pairing_src"
    eval "$gate_base_pairing_block"
  )
}
run_base_pairing 1 || fail "the base pairing block must run with expiry enabled"
grep -Fq 'sampled_verify=sampled:1%' "$gate_pairing" || \
  fail "the pairing artifact must state the sampled coverage"
grep -Fq 'full_verify_gate=full:100% max_age_days=7' "$gate_pairing" || \
  fail "the pairing artifact must state the full-verification gate when expiry is enabled"
run_base_pairing 0 || fail "the base pairing block must run with expiry disabled"
if grep -Fq 'full_verify_gate' "$gate_pairing"; then
  fail "a disabled expiry must not claim a full-verification gate"
fi

# (12) the expiry knobs must NOT be readonly before the env file is sourced: an
# operator adding a KOPIA_* knob to the secrets file must not abort the run under
# `set -e` before any recovery point is created. This exercises the real
# pre-source declarations and the real resolver.
knob_pre_src="$(sed -n '/^FULL_VERIFY_STATE_PATH_EXPLICIT=/,/^KOPIA_FULL_VERIFY_MAX_AGE_DAYS_EXPLICIT=/p' "$BACKUP")"
knob_resolve_src="$(sed -n '/^resolve_expiry_knobs()/,/^}/p' "$BACKUP")"
[[ -n "$knob_pre_src" ]] || fail "could not extract the expiry-knob pre-source block"
[[ -n "$knob_resolve_src" ]] || fail "could not extract resolve_expiry_knobs"
env_source_line="$(grep -n '^source "${ENV_FILE}"$' "$BACKUP" | head -n 1 | cut -d: -f1)"
[[ -n "$env_source_line" ]] || fail "could not locate the env-file source line"
for knob in FULL_VERIFY_STATE_PATH LAST_PAIR_STATE_PATH KOPIA_MIN_LATEST_FLOOR KOPIA_FULL_VERIFY_MAX_AGE_DAYS; do
  readonly_line="$(grep -nE '^[[:space:]]*readonly' "$BACKUP" | grep -F "$knob" | head -n 1 | cut -d: -f1 || true)"
  if [[ -n "$readonly_line" ]] && (( readonly_line < env_source_line )); then
    fail "${knob} must not be declared readonly before the env file is sourced"
  fi
done

knob_env_file="$gate/knobs.env"
run_knobs() { # <env file> [VAR=value...]
  local envfile="$1"; shift
  env -u KOPIA_MIN_LATEST_FLOOR -u KOPIA_FULL_VERIFY_MAX_AGE_DAYS -u FULL_VERIFY_STATE_PATH \
    -u LAST_PAIR_STATE_PATH \
    "$@" ENV_FILE="$envfile" PRE_SRC="$knob_pre_src" RESOLVE_SRC="$knob_resolve_src" \
    bash -c '
      set -Eeuo pipefail
      eval "$PRE_SRC"
      set -a
      source "$ENV_FILE"
      set +a
      eval "$RESOLVE_SRC"
      resolve_expiry_knobs
      frozen=yes
      if ( KOPIA_MIN_LATEST_FLOOR=1 ) 2>/dev/null; then frozen=no; fi
      printf "%s|%s|%s|%s\n" "$FULL_VERIFY_STATE_PATH" "$KOPIA_MIN_LATEST_FLOOR" \
        "$KOPIA_FULL_VERIFY_MAX_AGE_DAYS" "$frozen"
    '
}

: >"$knob_env_file"
out="$(run_knobs "$knob_env_file")" || fail "resolving the knobs with an empty env file must not abort: $out"
[[ "$out" == '/var/lib/kopia/last-full-verify|7|7|yes' ]] || \
  fail "the built-in defaults must apply and be frozen (got '$out')"

printf 'KOPIA_MIN_LATEST_FLOOR=9\nKOPIA_FULL_VERIFY_MAX_AGE_DAYS=14\n' >"$knob_env_file"
out="$(run_knobs "$knob_env_file")" || \
  fail "a secrets-file knob must not abort the run before a recovery point exists: $out"
[[ "$out" == '/var/lib/kopia/last-full-verify|9|14|yes' ]] || \
  fail "an env-file knob must apply (got '$out')"

out="$(run_knobs "$knob_env_file" KOPIA_MIN_LATEST_FLOOR=5)" || \
  fail "an explicit knob must not abort the run: $out"
[[ "$out" == '/var/lib/kopia/last-full-verify|5|14|yes' ]] || \
  fail "an explicit process-environment knob must win over the env file (got '$out')"

printf 'FULL_VERIFY_STATE_PATH=/var/lib/kopia/other\n' >"$knob_env_file"
out="$(run_knobs "$knob_env_file")" || fail "an env-file state path must not abort the run: $out"
[[ "$out" == '/var/lib/kopia/other|7|7|yes' ]] || \
  fail "an env-file state path must apply (got '$out')"

echo "Immich Kopia media source fail-closed tests passed."
