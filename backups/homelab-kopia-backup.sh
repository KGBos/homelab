#!/usr/bin/env bash
# Create one paired Immich media/PostgreSQL recovery point in Kopia.
# The media source is derived from the effective deployed immich-server mount at
# /data, refused unless it matches the documented source in
# apps/immich/compose.yaml, and verified to sit on the real /srv/vault mount;
# see resolve_media_dir/assert_vault_mount/media_source_preflight.
set -Eeuo pipefail
umask 077

readonly ENV_FILE=/srv/homelab/secrets/kopia/kopia.env
readonly KOPIA_BIN=/usr/bin/kopia
readonly CONFIG_PATH=/var/lib/kopia/repository.config
# Kopia writes CLI logs under $HOME by default, which is unavailable under the
# unit's ProtectHome=true sandbox; keep them inside the writable cache
# directory so every invocation does not log a read-only write error (#493).
readonly KOPIA_LOG_DIR=/var/cache/kopia/logs
export KOPIA_LOG_DIR
readonly LOCK=/run/homelab-backup.lock
# IMMICH_MEDIA_PATH is the container-side upload root; EXPECTED_MEDIA_DIR is the
# host bind source documented by apps/immich/compose.yaml. The host source the
# deployed container actually uses is resolved at runtime (MEDIA_DIR) and must
# match EXPECTED_MEDIA_DIR after path normalization.
readonly IMMICH_MEDIA_PATH=/data
readonly EXPECTED_MEDIA_DIR=/srv/vault/private/photos
readonly STAGING_ROOT=/var/lib/kopia/immich
readonly DUMP_PATH=${STAGING_ROOT}/immich-postgres.dump
readonly DUMP_HASH_PATH=${STAGING_ROOT}/SHA256SUMS
readonly PAIRING_PATH=${STAGING_ROOT}/PAIRING.txt
readonly IMMICH_SERVER_CONTAINER=immich-server
readonly IMMICH_DATABASE_CONTAINER=immich-postgres
# Bounded post-resume health wait; overridable for the offline suites (#489).
readonly IMMICH_HEALTH_TIMEOUT_SECONDS="${IMMICH_HEALTH_TIMEOUT_SECONDS:-180}"
readonly IMMICH_HEALTH_POLL_SECONDS="${IMMICH_HEALTH_POLL_SECONDS:-5}"
# Destructive-expiry gates (#518). The retention policy lives only in the Kopia
# repository (nothing in this repo runs `policy set`), so the keep-latest floor
# is asserted at runtime instead of trusted, and expiry is additionally gated on
# a recent FULL verification rather than the nightly 1% sample.
#
# The full pass is NOT run here (#531). It reads the whole repository - the
# 2026-10-18 run took 97m38s (02:03:38 -> 03:41:16) - and this job holds the
# shared lock /run/homelab-backup.lock for its whole duration, so the nightly
# small-state backup (03:15 at the time) found the lock held, refused with exit
# 75, and the night produced no stamp. homelab-kopia-verify-full.service now
# performs the full pass on its own schedule and writes the durable record at
# FULL_VERIFY_STATE_PATH; this job only READS that record. The gate's semantics
# are unchanged: expiry still requires a recent recorded full verification, and
# when the record is missing or stale this job refuses to expire, logs clearly
# and fails (paging via OnFailure).
#
# The three values are deliberately NOT declared here: they are resolved and
# marked readonly after the env file is sourced (see resolve_expiry_knobs), so a
# KOPIA_* assignment added to the secrets file cannot collide with an early
# readonly declaration and abort the run under `set -e` before a recovery point
# is created. Only an explicit process-environment value is captured now, so the
# unit's reviewed Environment= stays authoritative over the env file (the same
# precedence the expiry toggle uses, #502).
FULL_VERIFY_STATE_PATH_EXPLICIT="${FULL_VERIFY_STATE_PATH:-}"
LAST_PAIR_STATE_PATH_EXPLICIT="${LAST_PAIR_STATE_PATH:-}"
KOPIA_MIN_LATEST_FLOOR_EXPLICIT="${KOPIA_MIN_LATEST_FLOOR:-}"
KOPIA_FULL_VERIFY_MAX_AGE_DAYS_EXPLICIT="${KOPIA_FULL_VERIFY_MAX_AGE_DAYS:-}"
readonly LOG_TAG=homelab-kopia-backup

SERVER_STOPPED_BY_US=0
# Staging ownership: the shared staging root may only be removed by the run
# that owns it. A concurrent invocation that refuses the shared lock must never
# delete the active run's staged dump; ownership is claimed only after the lock
# is acquired (see the flock below).
STAGING_OWNED_BY_US=0
# Resolved from the deployed container by resolve_media_dir before any write.
MEDIA_DIR=

log() {
  logger -t "${LOG_TAG}" -- "${*}"
  printf '[%s] %s\n' "$(date -Iseconds)" "${*}"
}

die() {
  log "ERROR: ${*}"
  exit 1
}

# Compare mount paths in their normalized form: Docker may report a bind source
# with a trailing slash, and a single trailing slash must not read as a
# divergence. `/` stays `/`.
normalize_path() {
  local path="$1"
  while [[ "${path}" != / && "${path}" == */ ]]; do
    path="${path%/}"
  done
  printf '%s\n' "${path}"
}

# Resolve the one canonical media source from the EFFECTIVE deployed container
# instead of a hardcoded path: ask immich-server which host directory it binds at
# the container-side media path (IMMICH_MEDIA_PATH). A missing container, a
# missing or duplicated mount at that path, a non-bind mount, or a host source
# that diverges from the documented source (EXPECTED_MEDIA_DIR) is fatal, so a
# stale or wrong path can never be snapshotted as a recovery point.
# `docker inspect` reads the configured mount spec, so this also works while the
# container is stopped; the running check for both containers stays in place
# before the dump.
resolve_media_dir() {
  local mounts_json count mount_type mount_source
  local selector='[.[] | select(.Destination == $dest)]'

  if ! mounts_json="$(docker inspect --format '{{json .Mounts}}' "${IMMICH_SERVER_CONTAINER}" 2>/dev/null)"; then
    die "cannot inspect ${IMMICH_SERVER_CONTAINER} to resolve the Immich media mount"
  fi

  if ! count="$(jq --arg dest "${IMMICH_MEDIA_PATH}" "${selector} | length" \
    <<<"${mounts_json}" 2>/dev/null)"; then
    die "cannot parse the ${IMMICH_SERVER_CONTAINER} mount list"
  fi
  [[ "${count}" == 1 ]] || \
    die "expected exactly one mount at ${IMMICH_MEDIA_PATH} on ${IMMICH_SERVER_CONTAINER}, found ${count:-0}"

  mount_type="$(jq -r --arg dest "${IMMICH_MEDIA_PATH}" "${selector}[0].Type // empty" \
    <<<"${mounts_json}")"
  [[ "${mount_type}" == bind ]] || \
    die "${IMMICH_MEDIA_PATH} on ${IMMICH_SERVER_CONTAINER} is not a bind mount (type=${mount_type:-unknown}); refusing"

  mount_source="$(jq -r --arg dest "${IMMICH_MEDIA_PATH}" "${selector}[0].Source // empty" \
    <<<"${mounts_json}")"
  [[ -n "${mount_source}" ]] || \
    die "${IMMICH_SERVER_CONTAINER} reports no host source for ${IMMICH_MEDIA_PATH}"

  MEDIA_DIR="$(normalize_path "${mount_source}")"
  [[ "${MEDIA_DIR}" == "$(normalize_path "${EXPECTED_MEDIA_DIR}")" ]] || \
    die "Immich media source ${MEDIA_DIR} diverges from the documented source ${EXPECTED_MEDIA_DIR}; refusing to snapshot an unverified directory"

  log "Resolved Immich media source from ${IMMICH_SERVER_CONTAINER}${IMMICH_MEDIA_PATH}: ${MEDIA_DIR}"
}

# Mount-boundary and filesystem-identity check. `findmnt -M` proves /srv/vault
# is a real mount point, and the resolved media directory must then resolve via
# `findmnt -T` to that same mount. Without this, a lookalike directory left on
# Core's root filesystem (for example a pre-mount leftover of the photos tree)
# would satisfy the path and tree checks and be snapshotted as a "successful"
# recovery point. Runs inside the media preflight, before the repository read,
# the shared lock, any staging write, and any Immich stop.
assert_vault_mount() {
  local dir="$1" mount_info target source fstype
  findmnt -M /srv/vault >/dev/null 2>&1 || \
    die "/srv/vault is not a mount point; refusing to snapshot a media tree on the root filesystem"
  mount_info="$(findmnt -T "${dir}" -n -o TARGET,SOURCE,FSTYPE)" || \
    die "cannot resolve the filesystem containing ${dir}"
  read -r target source fstype <<<"${mount_info}"
  [[ "${target}" == /srv/vault ]] || \
    die "${dir} resides on ${target:-an unknown mount}, not on the /srv/vault mount; refusing"
  log "Immich media mount verified: ${dir} on ${target} (source=${source:-unknown} fstype=${fstype:-unknown})"
}

# Empty/unexpected-tree rule, kept explicit so a detached or wrong tree can
# never be snapshotted as a "successful" recovery point:
#   1. the resolved source must be a directory;
#   2. it must not be empty (zero top-level entries); and
#   3. it must contain at least one Immich upload root (`upload/` or `library/`)
#      as a directory.
# Immich creates `upload/` and `library/` once the library is in use, so a root
# with neither is an unmounted vault, an empty placeholder, or simply the wrong
# directory. Only one of the two is required - a live library may legitimately
# lack the other - but zero entries or no recognized root fails closed.
assert_media_tree() {
  local dir="$1" entries
  [[ -d "${dir}" ]] || die "resolved Immich media source is not a directory: ${dir}"
  entries="$(find "${dir}" -mindepth 1 -maxdepth 1 | wc -l)" || \
    die "cannot read the Immich media tree: ${dir}"
  (( entries > 0 )) || die "Immich media tree is empty: ${dir} has no entries"
  if [[ ! -d "${dir}/upload" && ! -d "${dir}/library" ]]; then
    die "Immich media tree is unexpected: ${dir} has neither upload/ nor library/"
  fi
  log "Immich media tree looks like an Immich library: ${dir}"
}

# Ordered media preflight. Runs before the repository read, the shared lock, any
# staging write, and any Immich stop, so a mismatch can never leave a partial or
# wrong-source recovery point behind.
media_source_preflight() {
  resolve_media_dir
  assert_vault_mount "${MEDIA_DIR}"
  assert_media_tree "${MEDIA_DIR}"
}

# Resume the Immich writer and clear the stopped flag. Idempotent: the run calls
# it as soon as the paired snapshots exist so repository verification and
# expiry cannot extend the application pause (#485), and the EXIT cleanup calls
# it again as the safety net for failures before that point. A failed resume is
# always fatal so the unit (and its OnFailure alert) never reports a completed
# recovery point while Immich stayed down.
resume_immich() {
  (( SERVER_STOPPED_BY_US )) || return 0
  if docker start "${IMMICH_SERVER_CONTAINER}" >/dev/null 2>&1; then
    SERVER_STOPPED_BY_US=0
    log "Immich server resumed"
  else
    log "ERROR: failed to resume ${IMMICH_SERVER_CONTAINER}"
    return 1
  fi
}

# Wait for the resumed writer to actually recover. Immich's container
# healthcheck hits the application, so `healthy` means the API is back rather
# than just the container starting. The wait is bounded so a failed recovery
# fails the unit (and pages via OnFailure) instead of hanging the schedule
# (#489).
wait_for_immich_health() {
  local deadline status
  deadline=$(( $(date +%s) + IMMICH_HEALTH_TIMEOUT_SECONDS ))
  while :; do
    status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
      "${IMMICH_SERVER_CONTAINER}" 2>/dev/null || printf 'unknown')"
    if [[ "${status}" == healthy ]]; then
      log "Immich health verified after resume"
      return 0
    fi
    if (( $(date +%s) >= deadline )); then
      log "ERROR: Immich did not report healthy within ${IMMICH_HEALTH_TIMEOUT_SECONDS}s (last status: ${status})"
      return 1
    fi
    sleep "${IMMICH_HEALTH_POLL_SECONDS}"
  done
}

# Append one key to the pairing artifact. PAIRING.txt is created before the
# snapshots and travels inside the dump snapshot, so it is the durable record a
# restore reads; the verification lines appended after the pair exists are the
# run's own record of what coverage was actually applied.
pairing_record() {
  printf '%s\n' "$*" >>"${PAIRING_PATH}" || \
    die "cannot write the pairing artifact: ${PAIRING_PATH}"
}

# Epoch seconds from an epoch value, as ISO 8601, for logs and the pairing
# artifact (GNU date on Core; BSD date on the offline suites' hosts).
iso_from_epoch() { # <epoch>
  date -u -d "@$1" -Iseconds 2>/dev/null || \
    date -u -r "$1" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || \
    printf '%s' "$1"
}

# Extract the keep-latest floor from `kopia policy show --json`. kopia 0.23.1
# emits the EFFECTIVE policy as a flat object, so `.retention.keepLatest` is the
# value expiry will actually use (it already merges the global, host, user and
# path levels). Only that top-level shape is accepted: a nested or otherwise
# unexpected document yields nothing, and the caller refuses to expire rather
# than reading a `defined` value that can differ from the effective one.
policy_keep_latest() { # <json>
  jq -r 'if (.retention.keepLatest? | type) == "number" then .retention.keepLatest else empty end' \
    <<<"$1" 2>/dev/null
}

# Refuse a destructive expiry unless the effective retention policy asserts a
# keep-latest floor of at least KOPIA_MIN_LATEST_FLOOR for BOTH paired sources.
# The retention policy is stored only in the Kopia repository, so an absent or
# lowered floor is exactly the unasserted assumption this guard exists to catch:
# deleting recovery points without knowing the floor is worse than not deleting.
# The new pair is already written by this point, so failing here is safe - it
# fails the unit (and pages through OnFailure) without deleting anything.
assert_retention_floor() {
  local source json floor
  for source in "${MEDIA_DIR}" "${STAGING_ROOT}"; do
    json="$("${KOPIA_BIN}" --config-file="${CONFIG_PATH}" \
      policy show --json "${source}")" || \
      die "cannot read the effective Kopia retention policy for ${source}"
    if ! floor="$(policy_keep_latest "${json}")"; then
      die "cannot parse the effective Kopia retention policy for ${source}"
    fi
    [[ -n "${floor}" ]] || \
      die "Kopia retention policy for ${source} defines no keep-latest floor; refusing to expire (require >= ${KOPIA_MIN_LATEST_FLOOR})"
    [[ "${floor}" =~ ^[0-9]+$ ]] || \
      die "Kopia retention policy for ${source} reports a non-numeric keep-latest floor '${floor}'; refusing to expire"
    (( floor >= KOPIA_MIN_LATEST_FLOOR )) || \
      die "Kopia retention keep-latest floor for ${source} is ${floor}, below the required minimum ${KOPIA_MIN_LATEST_FLOOR}; refusing to expire"
    log "Kopia retention floor asserted for ${source}: keep-latest=${floor} (minimum ${KOPIA_MIN_LATEST_FLOOR})"
  done
}

# Epoch seconds of the last recorded successful FULL verification, or nothing
# when no valid record exists. The durable record is key=value, written by
# backups/homelab-kopia-verify-full.sh; only a well-formed `epoch=<integer>` line
# counts, so a truncated, empty or hand-edited record can never be read as a
# fresh verification.
last_full_verify_epoch() {
  local raw
  [[ -r "${FULL_VERIFY_STATE_PATH}" ]] || return 0
  raw="$(awk -F= '/^epoch=/{print $2; exit}' "${FULL_VERIFY_STATE_PATH}" 2>/dev/null || true)"
  [[ "${raw}" =~ ^[0-9]+$ ]] || return 0
  printf '%s\n' "${raw}"
}

# Persist the newest pair the run just created, so the decoupled full-verification
# unit can verify the right snapshots without re-deriving the pair from the
# repository. PAIRING.txt cannot carry this across runs - it is snapshotted into
# the dump snapshot before this point and its live copy is deleted with the
# staging area - so this adjacent durable pointer is what
# backups/homelab-kopia-verify-full.sh reads. Written to a temp file and renamed
# so an interrupted run cannot leave a partial pointer naming a half-written pair.
record_pair_pointer() {
  local tmp
  tmp="${LAST_PAIR_STATE_PATH}.$$"
  {
    printf 'pair_id=%s\n' "${PAIR_ID}"
    printf 'media_snapshot=%s\n' "${media_snapshot_id}"
    printf 'dump_snapshot=%s\n' "${dump_snapshot_id}"
    printf 'at=%s\n' "$(date -Iseconds)"
  } >"${tmp}" || die "cannot write the newest-pair pointer: ${tmp}"
  chmod 0600 "${tmp}"
  mv -f -- "${tmp}" "${LAST_PAIR_STATE_PATH}" || \
    die "cannot persist the newest-pair pointer: ${LAST_PAIR_STATE_PATH}"
  log "Recorded newest pair ${PAIR_ID} for the full-verification unit"
}

# Expiry permanently deletes older recovery points, so it must never rest on the
# 1% nightly sample. Require a full verification no older than
# KOPIA_FULL_VERIFY_MAX_AGE_DAYS to be on record. The pass itself is performed by
# homelab-kopia-verify-full.service (#531) - not here, because a full pass reads
# the whole repository (~98 min measured 2026-10-18) and holding the shared
# backup lock that long is what skipped a night. The semantics are unchanged from
# #518: when the record is missing or stale this refuses to expire and fails. The
# durable evidence of the refusal is the journal line and the OnFailure page; the
# `full_verify=` line below is written into the live staging PAIRING.txt, which
# cleanup() deletes with the staging area, so it is a run-local record, not proof.
require_recent_full_verification() {
  local now recorded age_seconds max_age_seconds
  now="$(date +%s)"
  max_age_seconds=$(( KOPIA_FULL_VERIFY_MAX_AGE_DAYS * 86400 ))
  recorded="$(last_full_verify_epoch)"
  if [[ -z "${recorded}" ]]; then
    pairing_record "full_verify=missing at=$(date -Iseconds)"
    die "no recorded full Kopia verification in ${FULL_VERIFY_STATE_PATH}; refusing to expire (homelab-kopia-verify-full.timer must record one)"
  fi
  age_seconds=$(( now - recorded ))
  if (( age_seconds >= 0 && age_seconds <= max_age_seconds )); then
    log "Recent full Kopia verification on record (${age_seconds}s old, limit ${KOPIA_FULL_VERIFY_MAX_AGE_DAYS}d); not re-verifying"
    pairing_record "full_verify=full:100% source=recorded at=$(iso_from_epoch "${recorded}")"
    return 0
  fi
  pairing_record "full_verify=stale age_seconds=${age_seconds} at=$(date -Iseconds)"
  die "recorded full Kopia verification is stale (${age_seconds}s old, limit ${KOPIA_FULL_VERIFY_MAX_AGE_DAYS}d); refusing to expire (homelab-kopia-verify-full.timer must record one)"
}

cleanup() {
  local rc=$?
  trap - EXIT

  resume_immich || rc=1

  # The dump is already encrypted in Kopia; do not leave a second durable
  # plaintext copy on Core after the run. Only the lock-owning run may remove
  # the shared staging area - a run that refused the lock must leave the
  # active run's staged files untouched.
  if (( STAGING_OWNED_BY_US )); then
    rm -rf -- "${STAGING_ROOT}"
  fi
  exit "${rc}"
}
trap cleanup EXIT
# TERM/INT (manual interrupt, systemd stop or TimeoutStartSec) must exit
# through cleanup so an interrupted run always resumes Immich (#489).
trap 'exit 143' TERM INT

[[ "${EUID}" -eq 0 ]] || die "run as root"
[[ -r "${ENV_FILE}" ]] || die "missing readable environment file: ${ENV_FILE}"
[[ "$(stat -c '%u:%a' "${ENV_FILE}")" == 0:600 ]] || \
  die "Kopia environment file must be root-owned mode 0600: ${ENV_FILE}"

# An explicit KOPIA_ENABLE_EXPIRY (for example the unit's reviewed
# Environment=KOPIA_ENABLE_EXPIRY=1) is authoritative over the env-file default,
# so the scheduled retention path cannot be silently disabled by a stale file
# value (#502). Manual runs keep the file default unless the operator exports
# the toggle.
KOPIA_ENABLE_EXPIRY_EXPLICIT="${KOPIA_ENABLE_EXPIRY:-}"
set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a
if [[ -n "${KOPIA_ENABLE_EXPIRY_EXPLICIT}" ]]; then
  KOPIA_ENABLE_EXPIRY="${KOPIA_ENABLE_EXPIRY_EXPLICIT}"
fi

: "${KOPIA_SERVER_URL:?KOPIA_SERVER_URL must be set in ${ENV_FILE}}"
: "${KOPIA_USER:?KOPIA_USER must be set in ${ENV_FILE}}"
: "${KOPIA_PASSWORD:?KOPIA_PASSWORD must be set in ${ENV_FILE}}"
KOPIA_DB_USER="${KOPIA_DB_USER:-postgres}"
KOPIA_DB_NAME="${KOPIA_DB_NAME:-immich}"

# Resolve the destructive-expiry knobs now that the env file has been sourced.
# Precedence matches the expiry toggle above (#502): an explicit process
# environment value (the unit's reviewed Environment=) wins over the env-file
# default, and the built-in default applies when neither is set. The values are
# then frozen and validated, so a typo cannot silently weaken a safety gate.
resolve_expiry_knobs() {
  : "${FULL_VERIFY_STATE_PATH:=/var/lib/kopia/last-full-verify}"
  : "${LAST_PAIR_STATE_PATH:=/var/lib/kopia/last-pair}"
  : "${KOPIA_MIN_LATEST_FLOOR:=7}"
  : "${KOPIA_FULL_VERIFY_MAX_AGE_DAYS:=7}"
  if [[ -n "${FULL_VERIFY_STATE_PATH_EXPLICIT}" ]]; then
    FULL_VERIFY_STATE_PATH="${FULL_VERIFY_STATE_PATH_EXPLICIT}"
  fi
  if [[ -n "${LAST_PAIR_STATE_PATH_EXPLICIT}" ]]; then
    LAST_PAIR_STATE_PATH="${LAST_PAIR_STATE_PATH_EXPLICIT}"
  fi
  if [[ -n "${KOPIA_MIN_LATEST_FLOOR_EXPLICIT}" ]]; then
    KOPIA_MIN_LATEST_FLOOR="${KOPIA_MIN_LATEST_FLOOR_EXPLICIT}"
  fi
  if [[ -n "${KOPIA_FULL_VERIFY_MAX_AGE_DAYS_EXPLICIT}" ]]; then
    KOPIA_FULL_VERIFY_MAX_AGE_DAYS="${KOPIA_FULL_VERIFY_MAX_AGE_DAYS_EXPLICIT}"
  fi
  readonly FULL_VERIFY_STATE_PATH LAST_PAIR_STATE_PATH KOPIA_MIN_LATEST_FLOOR KOPIA_FULL_VERIFY_MAX_AGE_DAYS
}
resolve_expiry_knobs

[[ "${KOPIA_MIN_LATEST_FLOOR}" =~ ^[0-9]+$ ]] && (( KOPIA_MIN_LATEST_FLOOR >= 1 )) || \
  die "KOPIA_MIN_LATEST_FLOOR must be a positive integer (got '${KOPIA_MIN_LATEST_FLOOR}')"
[[ "${KOPIA_FULL_VERIFY_MAX_AGE_DAYS}" =~ ^[0-9]+$ ]] && (( KOPIA_FULL_VERIFY_MAX_AGE_DAYS >= 1 )) || \
  die "KOPIA_FULL_VERIFY_MAX_AGE_DAYS must be a positive integer (got '${KOPIA_FULL_VERIFY_MAX_AGE_DAYS}')"

[[ "${KOPIA_SERVER_URL}" == https://* ]] || \
  die "KOPIA_SERVER_URL must use HTTPS; do not expose the loopback HTTP listener"
[[ "${KOPIA_SERVER_URL}" != *'@'* ]] || \
  die "KOPIA_SERVER_URL must not contain credentials"

for command_name in date docker find findmnt flock install jq kopia logger sha256sum stat; do
  command -v "${command_name}" >/dev/null || die "missing required command: ${command_name}"
done
[[ -x "${KOPIA_BIN}" ]] || die "missing required command: ${KOPIA_BIN}"
[[ -s "${CONFIG_PATH}" ]] || \
  die "Kopia repository is not connected: missing ${CONFIG_PATH}"

# Resolve and validate the media source from the deployed container before the
# repository read, the shared lock, staging writes, or any Immich stop.
media_source_preflight

# Repository reachability/authentication is checked before touching Immich.
# `repository status` is a direct-repository command and is unsupported when
# the client is connected through a Kopia repository API server. A snapshot
# listing is a supported server-side read and also succeeds when Core has no
# Immich snapshots yet. The client config carries the cache directory (set at
# enrollment with `repository connect server --cache-directory`, resolving to
# the unit's CacheDirectory=kopia); kopia 0.23.1 rejects `--cache-directory`
# on snapshot commands (#483).
"${KOPIA_BIN}" --config-file="${CONFIG_PATH}" \
  snapshot list --json --max-results=1 >/dev/null || die "Kopia repository read failed"

exec 9>"${LOCK}"
flock -n 9 || die "another Core backup run is active; refusing an unpaired point"
# The shared lock is held from here on. The staging area now belongs to this
# run, and only now may the EXIT cleanup remove it.
STAGING_OWNED_BY_US=1

for container in "${IMMICH_SERVER_CONTAINER}" "${IMMICH_DATABASE_CONTAINER}"; do
  [[ "$(docker inspect --format '{{.State.Running}}' "${container}" 2>/dev/null)" == true ]] || \
    die "required Immich container is not running: ${container}"
done

install -d -m 0700 "${STAGING_ROOT}"
rm -f -- "${DUMP_PATH}" "${DUMP_HASH_PATH}" "${PAIRING_PATH}"
PAIR_ID="$(date -u +%Y%m%dT%H%M%SZ)"

# Stop the known Immich writer and verify the stopped state before dumping the
# database. Mark it before the stop call so cleanup also resumes it if the stop
# command reports a timeout after changing the container state.
SERVER_STOPPED_BY_US=1
docker stop --time 30 "${IMMICH_SERVER_CONTAINER}" >/dev/null || \
  die "failed to stop Immich writer"
[[ "$(docker inspect --format '{{.State.Running}}' "${IMMICH_SERVER_CONTAINER}")" == false ]] || \
  die "Immich writer did not stop; refusing an inconsistent recovery point"

log "Dumping Immich PostgreSQL before media snapshot pair=${PAIR_ID}"
docker exec "${IMMICH_DATABASE_CONTAINER}" pg_dump -Fc -U "${KOPIA_DB_USER}" \
  -d "${KOPIA_DB_NAME}" >"${DUMP_PATH}" || die "Immich PostgreSQL dump failed"
[[ -s "${DUMP_PATH}" ]] || die "Immich PostgreSQL dump is empty"
sha256sum "${DUMP_PATH}" >"${DUMP_HASH_PATH}"
dump_sha256="$(awk '{print $1}' "${DUMP_HASH_PATH}")"
printf 'pair_id=%s\nsource=%s\ndump_sha256=%s\ncreated=%s\n' \
  "${PAIR_ID}" "${MEDIA_DIR}" "${dump_sha256}" "$(date -Iseconds)" >"${PAIRING_PATH}"
# Record the verification coverage this run applies, so the artifact that travels
# inside the dump snapshot never lets downstream evidence cite "verified" without
# its strength. PAIRING.txt is written before the snapshots, so only the coverage
# CONTRACT is durable here: the observed pass lines appended later are on the
# live copy, which cleanup() deletes with the staging area. The durable proof of
# an actual full pass is the key=value record at FULL_VERIFY_STATE_PATH.
pairing_record "sampled_verify=sampled:1%"
case "${KOPIA_ENABLE_EXPIRY:-0}" in
  1) pairing_record "full_verify_gate=full:100% max_age_days=${KOPIA_FULL_VERIFY_MAX_AGE_DAYS}" ;;
esac

snapshot_source() {
  local source="$1" description="$2" output snapshot_id
  output="$("$KOPIA_BIN" --config-file="${CONFIG_PATH}" \
    snapshot create --json --fail-fast \
    --description="${description}" --tags=backup:immich-kopia --tags=pair:"${PAIR_ID}" \
    "${source}")" || die "Kopia snapshot failed for ${source}"
  snapshot_id="$(jq -r '.id // empty' <<<"${output}")"
  [[ -n "${snapshot_id}" ]] || die "Kopia did not return a snapshot id for ${source}"
  printf '%s\n' "${snapshot_id}"
}

media_snapshot_id="$(snapshot_source "${MEDIA_DIR}" "Immich media pair ${PAIR_ID}")"
dump_snapshot_id="$(snapshot_source "${STAGING_ROOT}" "Immich PostgreSQL pair ${PAIR_ID}")"
log "Created paired Kopia snapshots media=${media_snapshot_id} dump=${dump_snapshot_id}"
# Record the newest pair for the decoupled full-verification unit (#531) while
# both ids are in hand, before Immich is resumed.
record_pair_pointer

# Resume Immich as soon as the pair exists: `snapshot verify` and expiry read
# repository state and must not keep the application paused (#485). The bounded
# health wait proves the writer actually recovered (#489).
resume_immich || die "failed to resume Immich after the pair was created"
wait_for_immich_health || die "Immich did not report healthy after the pair was created"

# Verify stored contents before any optional expiry; Immich is already resumed
# above. A full application restore remains a separate monthly/quarterly drill
# required by IMMICH-RECOVERY.md. This sampled pass is a smoke check only: 1% of
# files cannot justify a destructive expiry, which is gated separately below
# (#518), and its real coverage is recorded so "verified" is never ambiguous.
"${KOPIA_BIN}" --config-file="${CONFIG_PATH}" \
  snapshot verify --verify-files-percent=1 "${media_snapshot_id}" "${dump_snapshot_id}" \
  || die "Kopia snapshot verification failed"
pairing_record "sampled_verify_passed_at=$(date -Iseconds)"
log "Sampled Kopia verification passed (coverage sampled:1%)"

if [[ "${KOPIA_ENABLE_EXPIRY:-0}" == 1 ]]; then
  # Expiry is destructive and irreversible, so it runs only after the retention
  # floor is asserted and a recent full verification is on record (#518).
  assert_retention_floor
  require_recent_full_verification
  log "Applying configured Kopia expiry after an asserted retention floor and a recent full verification"
  "${KOPIA_BIN}" --config-file="${CONFIG_PATH}" \
    snapshot expire --delete "${MEDIA_DIR}" "${STAGING_ROOT}" || \
    die "Kopia snapshot expiry failed"
  pairing_record "expire_applied_at=$(date -Iseconds)"
else
  log "Kopia expiry is disabled; set KOPIA_ENABLE_EXPIRY=1 only after retention review"
  pairing_record "expire_disabled_at=$(date -Iseconds)"
fi

log "Core Immich Kopia recovery point completed pair=${PAIR_ID}"
