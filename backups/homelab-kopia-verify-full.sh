#!/usr/bin/env bash
# Run the FULL Kopia repository verification of the newest paired Immich
# recovery point, on its own schedule, outside the nightly backup job's lock.
#
# #531: homelab-kopia-backup.service used to self-schedule this pass. A full pass
# reads the whole repository - the 2026-10-18 run took 97m38s (02:03:38 ->
# 03:41:16, Result=success; 34,588 files / 16.6 GB of 60,439 objects) - and the
# nightly job holds the shared lock /run/homelab-backup.lock for its entire
# duration. The nightly small-state backup fired at 03:15, found the lock held,
# refused with exit 75, and the night produced no stamp, so the freshness check
# paged. Decoupling the pass into this unit keeps the nightly job short and
# guarantees it never holds the lock for the verification's duration.
#
# The durable record this writes (FULL_VERIFY_STATE_PATH) is the same key=value
# file the nightly job's expiry gate reads, so the gate is unchanged: expiry
# still requires a recent recorded full verification, and a missing or stale
# record still refuses to expire.
#
# This unit never touches Immich and never takes the shared backup lock: it reads
# the newest pair from the pointer homelab-kopia-backup.sh writes, reads the
# repository, and writes its own record.
set -Eeuo pipefail
umask 077

readonly ENV_FILE=/srv/homelab/secrets/kopia/kopia.env
readonly KOPIA_BIN=/usr/bin/kopia
readonly CONFIG_PATH=/var/lib/kopia/repository.config
# Kopia writes CLI logs under $HOME by default, which is unavailable under the
# unit's ProtectHome=true sandbox; keep them inside the writable cache directory
# (#493), exactly as the nightly job does.
readonly KOPIA_LOG_DIR=/var/cache/kopia/logs
export KOPIA_LOG_DIR
readonly LOG_TAG=homelab-kopia-verify-full
# Both paths are resolved after the env file is sourced (see resolve_verify_knobs)
# so an operator's KOPIA_* assignment in the secrets file cannot collide with an
# early readonly declaration and abort the run under `set -e`. Only an explicit
# process-environment value is captured now, so the unit's reviewed Environment=
# stays authoritative over the env file (the same precedence the nightly job
# uses, #502).
LAST_PAIR_STATE_PATH_EXPLICIT="${LAST_PAIR_STATE_PATH:-}"
FULL_VERIFY_STATE_PATH_EXPLICIT="${FULL_VERIFY_STATE_PATH:-}"

log() {
  logger -t "${LOG_TAG}" -- "${*}"
  printf '[%s] %s\n' "$(date -Iseconds)" "${*}"
}

die() {
  log "ERROR: ${*}"
  exit 1
}

# One key from the key=value newest-pair pointer. Everything after the first `=`
# is the value, so a snapshot id containing `=` survives intact; only a line that
# starts with the exact key is matched. Pure shell (no pipeline) so `pipefail`
# cannot turn a short read into a spurious failure.
pair_field() { # <key>
  local line
  while IFS= read -r line; do
    case "${line}" in
      "$1="*) printf '%s\n' "${line#"$1="}"; return 0 ;;
    esac
  done <"${LAST_PAIR_STATE_PATH}"
  return 0
}

# Resolve the pair the nightly job recorded. A missing or malformed pointer is
# fatal: verifying nothing (or the wrong pair) and recording a pass would let
# expiry rest on a verification that never covered the current recovery point.
read_newest_pair() {
  local value
  [[ -r "${LAST_PAIR_STATE_PATH}" ]] || \
    die "no newest-pair pointer at ${LAST_PAIR_STATE_PATH}; homelab-kopia-backup.service must record one first"
  PAIR_ID="$(pair_field pair_id)"
  media_snapshot_id="$(pair_field media_snapshot)"
  dump_snapshot_id="$(pair_field dump_snapshot)"
  for value in "${PAIR_ID}" "${media_snapshot_id}" "${dump_snapshot_id}"; do
    [[ -n "${value}" ]] || \
      die "newest-pair pointer ${LAST_PAIR_STATE_PATH} is missing a required key"
    [[ "${value}" != *[[:space:]]* ]] || \
      die "newest-pair pointer ${LAST_PAIR_STATE_PATH} holds a value with whitespace; refusing"
  done
  # PAIR_ID is written as `date -u +%Y%m%dT%H%M%SZ`; anything else is a truncated
  # or hand-edited pointer and must not be verified as if it were a real pair.
  [[ "${PAIR_ID}" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || \
    die "newest-pair pointer names an unexpected pair id '${PAIR_ID}'; refusing"
  log "Verifying newest pair ${PAIR_ID} (media=${media_snapshot_id} dump=${dump_snapshot_id})"
}

# The full pass. Reads the whole repository, so it is materially longer than the
# nightly 1%-sampled verify.
run_full_verification() {
  log "Running full Kopia verification (--verify-files-percent=100) of pair ${PAIR_ID}"
  "${KOPIA_BIN}" --config-file="${CONFIG_PATH}" \
    snapshot verify --verify-files-percent=100 "${media_snapshot_id}" "${dump_snapshot_id}" || \
    die "full Kopia snapshot verification failed for pair ${PAIR_ID}; not recording a pass"
}

# Persist the durable record of a successful FULL verification: the epoch the
# expiry gate reads, plus the mode, the time and the pair it covered. Written to
# a temp file and renamed so an interrupted run cannot leave a partial record
# that reads fresh. The key=value format is shared with the nightly job's reader
# (backups/homelab-kopia-backup.sh); changing one without the other breaks the
# gate, and scripts/tests/kopia-scheduled-units.sh pins that they agree.
record_full_verification() {
  local tmp
  tmp="${FULL_VERIFY_STATE_PATH}.$$"
  {
    printf 'epoch=%s\n' "$(date +%s)"
    printf 'at=%s\n' "$(date -Iseconds)"
    printf 'mode=full:100%%\n'
    printf 'source=this-run\n'
    printf 'pair_id=%s\n' "${PAIR_ID}"
    printf 'media_snapshot=%s\n' "${media_snapshot_id}"
    printf 'dump_snapshot=%s\n' "${dump_snapshot_id}"
  } >"${tmp}" || die "cannot write the full-verification record: ${tmp}"
  chmod 0600 "${tmp}"
  mv -f -- "${tmp}" "${FULL_VERIFY_STATE_PATH}" || \
    die "cannot persist the full-verification record: ${FULL_VERIFY_STATE_PATH}"
  log "Recorded successful full Kopia verification of pair ${PAIR_ID} at $(date -Iseconds)"
}

# Resolve the state paths now that the env file has been sourced. Precedence
# matches the nightly job (#502): an explicit process-environment value (the
# unit's reviewed Environment=) wins over the env-file default, and the built-in
# default applies when neither is set.
resolve_verify_knobs() {
  : "${LAST_PAIR_STATE_PATH:=/var/lib/kopia/last-pair}"
  : "${FULL_VERIFY_STATE_PATH:=/var/lib/kopia/last-full-verify}"
  if [[ -n "${LAST_PAIR_STATE_PATH_EXPLICIT}" ]]; then
    LAST_PAIR_STATE_PATH="${LAST_PAIR_STATE_PATH_EXPLICIT}"
  fi
  if [[ -n "${FULL_VERIFY_STATE_PATH_EXPLICIT}" ]]; then
    FULL_VERIFY_STATE_PATH="${FULL_VERIFY_STATE_PATH_EXPLICIT}"
  fi
  readonly LAST_PAIR_STATE_PATH FULL_VERIFY_STATE_PATH
}

[[ "${EUID}" -eq 0 ]] || die "run as root"
[[ -r "${ENV_FILE}" ]] || die "missing readable environment file: ${ENV_FILE}"
[[ "$(stat -c '%u:%a' "${ENV_FILE}")" == 0:600 ]] || \
  die "Kopia environment file must be root-owned mode 0600: ${ENV_FILE}"

set -a
# shellcheck disable=SC1090
source "${ENV_FILE}"
set +a

: "${KOPIA_SERVER_URL:?KOPIA_SERVER_URL must be set in ${ENV_FILE}}"
: "${KOPIA_USER:?KOPIA_USER must be set in ${ENV_FILE}}"
: "${KOPIA_PASSWORD:?KOPIA_PASSWORD must be set in ${ENV_FILE}}"

resolve_verify_knobs

[[ "${KOPIA_SERVER_URL}" == https://* ]] || \
  die "KOPIA_SERVER_URL must use HTTPS; do not expose the loopback HTTP listener"
[[ "${KOPIA_SERVER_URL}" != *'@'* ]] || \
  die "KOPIA_SERVER_URL must not contain credentials"

for command_name in date kopia logger stat timeout; do
  command -v "${command_name}" >/dev/null || die "missing required command: ${command_name}"
done
[[ -x "${KOPIA_BIN}" ]] || die "missing required command: ${KOPIA_BIN}"
[[ -s "${CONFIG_PATH}" ]] || \
  die "Kopia repository is not connected: missing ${CONFIG_PATH}"

# Repository reachability/authentication before the long read, so an unreachable
# repository fails fast with a clear reason instead of after a partial verify. A
# snapshot listing is a supported server-side read and also succeeds when Core
# has no Immich snapshots yet.
#
# The preflight itself is bounded (#769): kopia's client has no read timeout, so a
# half-open connection here would silently burn the whole unit window before the
# verification even started, and the kill would still leave no record. The full
# pass that follows is bounded by the unit's TimeoutStartSec instead, because a
# legitimate pass takes hours and must not be cut short.
PREFLIGHT_TIMEOUT_SECONDS="${HL_KOPIA_PREFLIGHT_TIMEOUT_SECONDS:-900}"
[[ "${PREFLIGHT_TIMEOUT_SECONDS}" =~ ^[0-9]+$ ]] || PREFLIGHT_TIMEOUT_SECONDS=900
readonly PREFLIGHT_TIMEOUT_SECONDS
preflight_rc=0
timeout --signal=TERM --kill-after=30 "${PREFLIGHT_TIMEOUT_SECONDS}" \
  "${KOPIA_BIN}" --config-file="${CONFIG_PATH}" \
  snapshot list --json --max-results=1 >/dev/null || preflight_rc=$?
case "${preflight_rc}" in
  0) ;;
  124|137) die "Kopia repository read timed out after ${PREFLIGHT_TIMEOUT_SECONDS}s; check Nexus reachability" ;;
  *) die "Kopia repository read failed" ;;
esac

read_newest_pair
run_full_verification
record_full_verification

log "Full Kopia verification unit completed pair=${PAIR_ID}"
