#!/usr/bin/env bash
# Back up Core's small, irreplaceable state to local stamps on Core.
# Off-host replication is retired (see KGBos/homelab-infra:docs/architecture/decisions/0006); it runs only on explicit
# opt-in. Immich media is backed up via Kopia to off-host storage.
#
# Retention contract: the retention inputs are validated as plain decimal
# positive integers (no leading zero, at most 9 digits) and canonicalised; every
# age prune is floored at BACKUP_MIN_STAMPS complete stamps; a hard count ceiling
# BACKUP_MAX_STAMPS bounds complete stamps in automated/ (and BACKUP_MAX_FAILED_STAMPS
# bounds failed/) even when they are all inside the age window; and a prune whose
# cutoff is not older than the current stamp refuses rather than deletes.
set -Eeuo pipefail

readonly ENV_FILE="${BACKUP_ENV_FILE:-/srv/homelab/secrets/backup/backup.env}"
readonly LOG_TAG=homelab-backup
readonly LOCK=/run/homelab-backup.lock
# New stamps are written to /srv/data (#725 decision 1), off the boot SSD.
# One variable: rolling back is reverting this default, and HL_BACKUP_ROOT
# overrides it for tests and for an operator rollback without a code change.
readonly BACKUP_ROOT="${HL_BACKUP_ROOT:-/srv/data/homelab/backups/automated}"
# Stamps written before that move stay where they are and are pruned by age
# there (no floor, so the set drains); nothing is copied or deleted wholesale.
readonly LEGACY_BACKUP_ROOT="${HL_LEGACY_BACKUP_ROOT:-/srv/homelab/backups/automated}"
readonly INFRA_ROOT=/srv/homelab/infra
MINIO_PAUSED_BY_US=0

log() { logger -t "$LOG_TAG" -- "$*"; printf '[%s] %s\n' "$(date -Iseconds)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

[[ "$EUID" -eq 0 ]] || die "run as root"
[[ -r "$ENV_FILE" ]] || die "missing readable environment file: $ENV_FILE"
# shellcheck source=/dev/null
source "$ENV_FILE"

# Retention inputs and the stamp floor come from backup.env. Validate and
# canonicalise them here, before any destructive prune path is reachable: an
# operator typo (0, empty, "3d", or a leading-zero "08") would otherwise resolve
# a prune cutoff of "now or later", or break the floor arithmetic so the floor
# never fires, and delete every stamp. A bad value must fail the run, not delete
# data.
require_positive_int() { # <varname> <value>
  local varname="$1" value="$2"
  # Require a plain decimal integer with no leading zero. This rejects 0, 00,
  # 08, 09, "", signs and words. Leading zeros matter: `(( 08 ))` is an octal
  # parse error in bash, so a value the floor comparison cannot parse must never
  # get past validation.
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || \
    die "$varname must be a positive decimal integer with no leading zero (got '$value')"
  # Bound the magnitude so no later arithmetic can overflow a signed 64-bit
  # integer and wrap to a positive value.
  (( ${#value} <= 9 )) || \
    die "$varname must be at most 9 digits (got '$value')"
  # Write back the canonical base-10 form so the arithmetic can never disagree
  # with the validation.
  printf -v "$varname" '%s' "$((10#$value))"
}

LOCAL_RETENTION_DAYS="${LOCAL_RETENTION_DAYS:-3}"
REMOTE_RETENTION_DAYS="${REMOTE_RETENTION_DAYS:-7}"
REMOTE_BUDGET_MIB="${REMOTE_BUDGET_MIB:-2048}"
# Minimum number of complete stamps an age prune must leave behind. One
# documented floor for both prunes and the remote budget loop; a prune refuses
# to drop below it.
BACKUP_MIN_STAMPS="${BACKUP_MIN_STAMPS:-3}"
# Hard ceiling on complete local stamps, independent of age. A failed deploy
# loop can otherwise create dozens of full stamps inside one retention window
# (2026-10-21: 37 stamps / 68 GiB in under an hour).
BACKUP_MAX_STAMPS="${BACKUP_MAX_STAMPS:-7}"
BACKUP_MAX_FAILED_STAMPS="${BACKUP_MAX_FAILED_STAMPS:-3}"
# Free space the target must still have free, on top of room for one more stamp
# the size of the largest complete one there (#725). 2 GiB covers the small
# non-stamp writes a full disk would otherwise break.
BACKUP_FREE_SPACE_MARGIN_MIB="${BACKUP_FREE_SPACE_MARGIN_MIB:-2048}"
# Free space the target must have when no complete stamp exists to measure
# (first run on a new root). 5 GiB is conservative against the 4.7 GiB stamps
# measured on Core on 2026-11-16; the 2 GiB margin is added on top (#730
# follow-up 5).
BACKUP_FIRST_STAMP_MIB="${BACKUP_FIRST_STAMP_MIB:-5120}"
require_positive_int LOCAL_RETENTION_DAYS "$LOCAL_RETENTION_DAYS"
require_positive_int REMOTE_RETENTION_DAYS "$REMOTE_RETENTION_DAYS"
require_positive_int REMOTE_BUDGET_MIB "$REMOTE_BUDGET_MIB"
require_positive_int BACKUP_MIN_STAMPS "$BACKUP_MIN_STAMPS"
require_positive_int BACKUP_MAX_STAMPS "$BACKUP_MAX_STAMPS"
require_positive_int BACKUP_MAX_FAILED_STAMPS "$BACKUP_MAX_FAILED_STAMPS"
require_positive_int BACKUP_FREE_SPACE_MARGIN_MIB "$BACKUP_FREE_SPACE_MARGIN_MIB"
require_positive_int BACKUP_FIRST_STAMP_MIB "$BACKUP_FIRST_STAMP_MIB"
(( 10#$BACKUP_MAX_STAMPS >= 10#$BACKUP_MIN_STAMPS )) || die "BACKUP_MAX_STAMPS ($BACKUP_MAX_STAMPS) must be >= BACKUP_MIN_STAMPS ($BACKUP_MIN_STAMPS)"
# Prefer AGE_RECIPIENTS (space- or comma-separated public age1… keys).
# AGE_RECIPIENT remains as a single-recipient fallback.
AGE_RECIPIENTS="${AGE_RECIPIENTS:-}"
AGE_RECIPIENT="${AGE_RECIPIENT:-}"
REQUIRE_REMOTE="${REQUIRE_REMOTE:-0}"
# Off-host replication is retired (KGBos/homelab-infra:docs/architecture/decisions/0006). It stays off unless a run
# explicitly opts in; remote settings are required only when it is enabled.
REPLICATE_REMOTE="${REPLICATE_REMOTE:-0}"
[[ "$REPLICATE_REMOTE" == 0 || "$REPLICATE_REMOTE" == 1 ]] || \
  die "REPLICATE_REMOTE must be 0 or 1"

# SQLite `.backup` busy timeout in milliseconds (issue #437). FTL writes
# pihole-FTL.db in WAL mode continuously and a gravity rebuild holds the
# database for seconds, so a zero-timeout `.backup` fails with "database is
# locked" instead of waiting: measured against a live writer, 24 of 60 attempts
# failed without a timeout, a 2.5 s lock resolved after 2008 ms with one, and a
# gravity rebuild ceiling was 5290 ms. 30 s covers both with margin. Overridable
# so tests can use small values.
readonly SQLITE_BUSY_TIMEOUT_MS="${SQLITE_BUSY_TIMEOUT_MS:-30000}"
# Transient space the Pi-hole snapshot needs beyond the archive it writes: the
# staged consistent copies are uncompressed, so it requires about twice the
# appdata tree plus this margin, and refuses to start when the volume cannot
# hold that (issue #437).
readonly PIHOLE_FREE_SPACE_MARGIN_KIB="${PIHOLE_FREE_SPACE_MARGIN_KIB:-262144}"

if [[ "$REPLICATE_REMOTE" == 1 ]]; then
  : "${SSH_IDENTITY:?set SSH_IDENTITY in backup.env for off-host replication}"
  : "${REMOTE_USER:?set REMOTE_USER in backup.env for off-host replication}"
  : "${REMOTE_HOST:?set REMOTE_HOST in backup.env for off-host replication}"
  : "${REMOTE_PATH:?set REMOTE_PATH in backup.env for off-host replication}"
  SSH_OPTS=(-i "$SSH_IDENTITY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=30)
  REMOTE="${REMOTE_USER}@${REMOTE_HOST}"
fi

for command_name in docker flock git mountpoint rsync sha256sum sqlite3 ssh tailscale tar; do
  command -v "$command_name" >/dev/null || die "missing required command: $command_name"
done

exec 9>"$LOCK"
# Exit 75 (EX_TEMPFAIL), not 0: callers such as the pre-deploy backup hook
# must be able to tell "backup intentionally skipped" from "another run is
# holding the lock and no fresh recovery point exists".
flock -n 9 || { log "another backup run is in progress; refusing overlapping run"; exit 75; }

is_stamp_name() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ ]]; }
# A complete stamp holds the mandatory recovery artifacts — a non-empty encrypted
# secrets archive and SHA256SUMS — the same notion verify-backup.sh uses to select
# a stamp that can restore. Only complete stamps count toward BACKUP_MIN_STAMPS; an
# incomplete (quarantined) tree carries no recovery material.
is_complete_stamp_dir() { [[ -s "$1/secrets.tar.age" && -s "$1/SHA256SUMS" ]]; }

# Free-space guard (#725). A run that fills the target filesystem damages
# everything else on it — Docker, SQLite, homelab-git-pull's reconcile marker —
# and that damage outlives the backup. Refuse before the first artifact is
# written: the target must have free the size of the largest complete stamp
# already on it, plus BACKUP_FREE_SPACE_MARGIN_MIB. Nothing is created on failure.
backup_largest_complete_stamp_kib() {
  local dir size largest=0
  for dir in "$BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    is_stamp_name "$(basename "$dir")" || continue
    is_complete_stamp_dir "$dir" || continue
    size="$(du -sk "$dir" | awk '{print $1}')" || return 1
    [[ "$size" =~ ^[0-9]+$ ]] || return 1
    (( size > largest )) && largest="$size"
  done
  printf '%s\n' "$largest"
}

backup_space_preflight() {
  local largest_kib free_kib need_kib probe
  largest_kib="$(backup_largest_complete_stamp_kib)" || \
    die "free-space guard: could not size the complete stamps under $BACKUP_ROOT; refusing to write"
  # With no complete stamp there is nothing to measure; a first run must still
  # leave room for one real stamp, not just the margin (#730 follow-up 5).
  local floor_kib measured_kib
  floor_kib=$(( 10#$BACKUP_FIRST_STAMP_MIB * 1024 ))
  measured_kib="$largest_kib"
  (( largest_kib > floor_kib )) || largest_kib="$floor_kib"
  need_kib=$(( largest_kib + 10#$BACKUP_FREE_SPACE_MARGIN_MIB * 1024 ))
  if (( measured_kib < floor_kib )); then
    log "free-space guard: no complete stamp to measure; using the ${BACKUP_FIRST_STAMP_MIB} MiB first-stamp floor"
  fi
  # The target may not exist yet (first run), so measure its nearest existing
  # parent rather than creating the tree first.
  probe="$BACKUP_ROOT"
  while [[ ! -d "$probe" ]]; do
    probe="$(dirname "$probe")"
  done
  free_kib="$(df -Pk "$probe" 2>/dev/null | awk 'NR==2 {print $4}')" || \
    die "free-space guard: could not read free space for $probe; refusing to write"
  [[ "$free_kib" =~ ^[0-9]+$ ]] || \
    die "free-space guard: unreadable free-space value '$free_kib' for $probe; refusing to write"
  if (( free_kib < need_kib )); then
    die "free-space guard: $probe has ${free_kib} KiB free; a ${largest_kib} KiB stamp plus ${BACKUP_FREE_SPACE_MARGIN_MIB} MiB margin needs ${need_kib} KiB. No stamp was created."
  fi
  log "free-space guard passed: ${free_kib} KiB free, ${need_kib} KiB needed under $probe"
}

# The stamp root is a separate filesystem. Refuse when it is not mounted, before
# anything is created: with srv-data.mount absent, install -d would build the
# tree on the boot SSD and a full stamp would land there (see the unit's
# RequiresMountsFor, and the vault's equivalent guard in #554).
require_backup_mount() {
  [[ "$BACKUP_ROOT" == /srv/data/* ]] || return 0
  if ! mountpoint -q /srv/data; then
    die "refusing to write under $BACKUP_ROOT: /srv/data is not a mount point (srv-data.mount absent). No stamp was created."
  fi
}

require_backup_mount
backup_space_preflight

STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="${BACKUP_ROOT}/${STAMP}"
FAILED_ROOT="${BACKUP_ROOT}/failed"
MANIFEST="${DEST}/MANIFEST.txt"
install -d -m 0750 "$BACKUP_ROOT" "$FAILED_ROOT" "$DEST"

prune_quarantined_stamps() {
  local dir name remaining
  local -a failed_stamps=()

  [[ -d "$FAILED_ROOT" ]] || return 0
  for dir in "$FAILED_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    failed_stamps+=("$dir")
  done
  (( ${#failed_stamps[@]} > 0 )) || return 0

  mapfile -t failed_stamps < <(
    for dir in "${failed_stamps[@]}"; do
      printf '%s\t%s\n' "$(basename "$dir")" "$dir"
    done | sort | cut -f2-
  )

  remaining="${#failed_stamps[@]}"
  for dir in "${failed_stamps[@]}"; do
    (( remaining <= 10#$BACKUP_MAX_FAILED_STAMPS )) && break
    name="$(basename "$dir")"
    [[ "$name" == "$STAMP" ]] && continue
    rm -rf -- "$dir"
    log "pruned quarantined stamp $name from failed/ (count cap BACKUP_MAX_FAILED_STAMPS=${BACKUP_MAX_FAILED_STAMPS})"
    remaining=$((remaining - 1))
  done
}

# A run that is killed before its EXIT trap (systemd timeout, OOM, SIGKILL,
# power loss) leaves its partial tree directly under automated/, not under
# failed/. The complete-stamp count cap ignores it because it has no SHA256SUMS,
# the age prune only reaches it once it is older than LOCAL_RETENTION_DAYS, and
# cleanup() never ran to quarantine it. A failure loop therefore accumulated
# full-size orphans faster than retention could remove them (2026-11-12: six
# trees, ~11 GiB, in hours, on a full boot SSD). The lock guarantees no other
# run owns these trees, so the next run quarantines every incomplete one before
# it starts writing; failed/ already has its own hard cap. Complete stamps and
# the current stamp are left alone.
quarantine_incomplete_stamps() {
  local dir name
  [[ -d "$BACKUP_ROOT" ]] || return 0
  for dir in "$BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    [[ "$dir" != "$FAILED_ROOT" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    [[ "$name" == "$STAMP" ]] && continue
    is_complete_stamp_dir "$dir" && continue
    rm -rf -- "${FAILED_ROOT:?}/${name}"
    if ! mv -- "$dir" "${FAILED_ROOT}/${name}"; then
      log "ERROR could not quarantine incomplete stamp $name; leaving it in $BACKUP_ROOT"
      continue
    fi
    log "quarantined incomplete stamp $name left in automated/ by an interrupted run"
  done
  prune_quarantined_stamps
}

cleanup() {
  local rc=$?
  if (( MINIO_PAUSED_BY_US )); then
    docker unpause dograh-minio >/dev/null || true
  fi
  if (( rc != 0 )); then
    log "backup failed for stamp=$STAMP"
    # Keep a finished local stamp (secrets + SHA256SUMS) in automated/ when
    # remote replicate or the budget gate fails — "local copy retained".
    # Quarantine only incomplete trees so restore cannot pick them.
    if [[ -d "$DEST" ]] && ! is_complete_stamp_dir "$DEST"; then
      rm -rf -- "${FAILED_ROOT:?}/${STAMP}"
      mv "$DEST" "${FAILED_ROOT}/${STAMP}"
      log "quarantined incomplete stamp=$STAMP under $FAILED_ROOT"
    fi
    prune_quarantined_stamps
  fi
}
trap cleanup EXIT

# Bound what previous interrupted runs left behind before adding another stamp.
quarantine_incomplete_stamps

manifest() { printf '%s\n' "$*" >>"$MANIFEST"; }
manifest "stamp=$STAMP"
manifest "host=$(hostname -f)"
manifest "backup_root=$BACKUP_ROOT"
manifest "started=$(date -Iseconds)"
manifest "remote_policy=small-state-only"
manifest "remote_budget_mib=$REMOTE_BUDGET_MIB"
manifest "remote_replication_requested=$REPLICATE_REMOTE"

has_compose_container() {
  local project="$1" service="$2" ids count
  if ! ids="$(docker ps -aq \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=${service}")"; then
    log "ERROR Docker inventory unavailable for ${project}/${service}"
    return 2
  fi
  count="$(( $(wc -w <<<"$ids") ))"
  case "$count" in
    0) return 1 ;;
    1) return 0 ;;
    *)
      log "ERROR expected at most one ${project}/${service} container, found $count"
      return 2
      ;;
  esac
}

has_running_compose_container() {
  local project="$1" service="$2" ids count
  if ! ids="$(docker ps -q \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=${service}")"; then
    log "ERROR Docker inventory unavailable for ${project}/${service}"
    return 2
  fi
  count="$(( $(wc -w <<<"$ids") ))"
  case "$count" in
    0) return 1 ;;
    1) return 0 ;;
    *)
      log "ERROR expected at most one running ${project}/${service} container, found $count"
      return 2
      ;;
  esac
}

compose_container() {
  local project="$1" service="$2" ids
  ids="$(docker ps -q \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=${service}")"
  [[ "$(wc -w <<<"$ids")" -eq 1 ]] || die "expected one running ${project}/${service} container"
  printf '%s\n' "$ids"
}

dump_postgres() {
  local project="$1" service="$2" user="$3" database="$4" output="$5"
  local container
  container="$(compose_container "$project" "$service")"
  docker exec "$container" pg_dump -Fc -U "$user" -d "$database" >"$output"
  docker inspect -f '{{.Config.Image}}' "$container" >"${output}.image"
  chmod 0600 "$output"
  chmod 0600 "${output}.image"
  log "OK PostgreSQL ${project}/${service}"
}

# Copy one SQLite database with SQLite's online backup command and prove the
# copy is readable. The caller decides whether the artifact is mandatory, but
# this helper never treats a missing source as success: that silent skip is
# exactly how a stamp recorded "success" while a deployed app's only recovery
# material was absent (issue #434).
#
# The copy is only accepted when it is non-empty *and* readable: a `.backup`
# that fails on a locked or corrupt source leaves a zero-byte file behind
# (measured: `Error: database is locked`, rc=1, 0-byte output), and an empty
# SQLite file passes `PRAGMA quick_check` with "ok", so the exit status alone
# would not catch a swallowed failure. `.timeout` makes the backup wait out a
# writer instead of failing the whole stamp with "database is locked".
dump_sqlite() {
  local source="$1" output="$2" label="$3"
  local timeout="${SQLITE_BUSY_TIMEOUT_MS:-30000}"
  [[ -f "$source" ]] || die "SQLite source missing for $label: $source"
  install -d -m 0700 "$(dirname "$output")"
  # Fail closed with NO partial artifact: a failed or corrupt dump must not
  # leave an empty or unchecked copy behind for a later restore to trust.
  if ! sqlite3 "$source" ".timeout $timeout" ".backup '$output'"; then
    rm -f "$output"
    die "SQLite backup failed for $label: $source"
  fi
  [[ -s "$output" ]] || { rm -f "$output"; die "SQLite copy is empty for $label: $output"; }
  sqlite3 "$output" 'PRAGMA quick_check;' | grep -qx ok || { rm -f "$output"; die "SQLite check failed: $label"; }
  chmod 0600 "$output"
  log "OK SQLite $label"
}

# --- SQLite artifact policy (issue #434) -------------------------------------
#
# Every SQLite-backed app declares its mandatory database. Whether an absent
# database is a documented first-install skip or a failed recovery point is
# decided by deployment state, never by directory existence alone. The same
# state decides whether a deployed app's appdata tree may be missing at all.
# Set by app_deployment_state():
#
#   deployed  - a matching Compose container exists (running *or* stopped)
#   persisted - no container, but the appdata path still exists on disk
#   absent    - no container and no appdata path: the app was never installed
#
# An artifact that exists is always dumped and integrity-checked. Deployment
# state is therefore only consulted once something is already missing, so a run
# that dumps healthy databases never depends on Docker inventory. An inventory
# failure (rc=2) always fails closed.
APP_DEPLOYMENT_STATE=""

app_deployment_state() {
  local project="$1" service="$2" appdata="$3" rc
  if has_compose_container "$project" "$service"; then
    APP_DEPLOYMENT_STATE=deployed
  else
    rc=$?
    [[ "$rc" -eq 1 ]] || die "could not safely determine ${project}/${service} deployment state"
    if [[ -e "$appdata" || -L "$appdata" ]]; then
      # A removed container does not prove the app was never installed: Docker
      # may have left the bind-mounted appdata tree behind. Persisted state is
      # recovery material (same rule as dump_paperclip_postgres).
      APP_DEPLOYMENT_STATE=persisted
    else
      APP_DEPLOYMENT_STATE=absent
    fi
  fi
}

# Dump a mandatory SQLite artifact for a Compose app, or refuse to record
# success. Args: <compose project> <compose service> <appdata dir> <path under
# appdata> <output file> <label>. The relative path is recorded in the manifest
# so verification can re-check the artifact.
dump_required_sqlite() {
  local project="$1" service="$2" appdata="$3" relative="$4" output="$5" label="$6"
  local source="$appdata/$relative"
  if [[ -e "$source" ]]; then
    dump_sqlite "$source" "$output" "$label"
    manifest "sqlite_required=$label|${output#"$DEST"/}"
    return 0
  fi
  app_deployment_state "$project" "$service" "$appdata"
  if [[ "$APP_DEPLOYMENT_STATE" == absent ]]; then
    # True first install: the pre-deploy hook runs before `pull`/`up`, so
    # neither a container nor appdata exists yet. Record the reason.
    log "SKIP $label: ${project} not deployed yet (first install)"
    manifest "sqlite_skipped=$label|not_deployed"
    return 0
  fi
  die "$label: mandatory SQLite database missing at $source (deployment state: ${APP_DEPLOYMENT_STATE}); refusing a stamp without it"
}

# Dump an optional SQLite artifact: archived and integrity-checked when present,
# otherwise recorded as an explicit documented absence instead of a silent
# skip. Used only for state the app can run and be restored without (Home
# Assistant's recorder history), never for recovery material.
dump_optional_sqlite() {
  local appdata="$1" relative="$2" output="$3" label="$4"
  local source="$appdata/$relative"
  if [[ ! -e "$source" ]]; then
    log "SKIP $label: optional artifact absent ($source)"
    manifest "sqlite_skipped=$label|optional_absent"
    return 0
  fi
  dump_sqlite "$source" "$output" "$label"
  manifest "sqlite_optional=$label|${output#"$DEST"/}"
}

safe_tar() {
  local rc=0
  tar "$@" || rc=$?
  # In GNU tar, exit code 1 indicates non-fatal warnings (e.g. file changed as we read it).
  # Exit code 2 or higher indicates a fatal archive error.
  if (( rc > 1 )); then
    return "$rc"
  fi
  return 0
}

snapshot_actual_budget() {
  local appdata=/srv/homelab/appdata/actual-budget
  local target="$DEST/actual-budget"
  local required=server-files/account.sqlite
  local relative
  # server-files/account.sqlite holds the server's users and budget index;
  # without it a rebuilt container cannot serve the archived budgets. It is
  # therefore mandatory once the app is deployed or its appdata persists, and
  # every budget file the app keeps alongside it must dump cleanly too.
  dump_required_sqlite actual-budget actual_server "$appdata" "$required" \
    "$target/$required" "actual-budget/$required"
  [[ -d "$appdata" ]] || return 0
  install -d -m 0700 "$target"
  rsync -a --exclude='*.sqlite' --exclude='*.sqlite-shm' --exclude='*.sqlite-wal' \
    "$appdata/" "$target/"
  while IFS= read -r -d '' database; do
    relative="${database#"$appdata"/}"
    if [[ "$relative" == "$required" ]]; then continue; fi
    dump_sqlite "$database" "$target/$relative" "actual-budget/$relative"
    manifest "sqlite_required=actual-budget/$relative|actual-budget/$relative"
  done < <(find "$appdata" -type f -name '*.sqlite' -print0)
}

snapshot_uptime_kuma() {
  local appdata=/srv/homelab/appdata/uptime-kuma
  # kuma.db holds every monitor, status page, and notification: it is the app's
  # only durable state, so a deployed or persisted Uptime Kuma must have it.
  # Only a true first install skips (issue #434).
  dump_required_sqlite uptime-kuma uptime-kuma "$appdata" kuma.db \
    "$DEST/uptime-kuma/kuma.db" uptime-kuma
  [[ -d "$appdata" ]] || return 0
  safe_tar --exclude='./kuma.db' --exclude='./kuma.db-shm' --exclude='./kuma.db-wal' \
    -czf "$DEST/uptime-kuma-files.tar.gz" -C "$appdata" .
  chmod 0600 "$DEST/uptime-kuma-files.tar.gz"
}

snapshot_vaultwarden() {
  local appdata=/srv/homelab/appdata/vaultwarden
  # db.sqlite3 *is* the vault. A directory-only check let the pre-deploy gate
  # pass with no vault database at all (issue #434); a deployed or persisted
  # Vaultwarden now fails the stamp instead.
  dump_required_sqlite vaultwarden vaultwarden "$appdata" db.sqlite3 \
    "$DEST/vaultwarden/db.sqlite3" vaultwarden
  [[ -d "$appdata" ]] || return 0
  safe_tar --exclude='./db.sqlite3' --exclude='./db.sqlite3-shm' --exclude='./db.sqlite3-wal' \
    -czf "$DEST/vaultwarden-files.tar.gz" -C "$appdata" .
  chmod 0600 "$DEST/vaultwarden-files.tar.gz"
}

snapshot_paperless() {
  local source=/srv/homelab/appdata/paperless
  [[ -d "$source" ]] || { log "SKIP Paperless: missing $source"; return 0; }
  # Documents and app state; PostgreSQL is dumped separately via pg_dump.
  safe_tar --exclude='./postgres' --exclude='./redis' \
    -czf "$DEST/paperless-files.tar.gz" -C "$source" .
  chmod 0600 "$DEST/paperless-files.tar.gz"
  log "OK Paperless files snapshot"
}

snapshot_paperclip() {
  local source=/srv/homelab/appdata/paperclip
  [[ -d "$source" ]] || { log "SKIP Paperclip: missing $source"; return 0; }
  safe_tar --exclude='./postgres' \
    -czf "$DEST/paperclip-files.tar.gz" -C "$source" .
  chmod 0600 "$DEST/paperclip-files.tar.gz"
  log "OK Paperclip files snapshot"
}

# Skip only when no paperclip/db container exists at all (including stopped).
# A deployed-but-stopped db must fail closed so the dump is not silently dropped.
dump_paperclip_postgres() {
  local postgres_data=/srv/homelab/appdata/paperclip/postgres

  if has_compose_container paperclip db; then
    if has_running_compose_container paperclip db; then
      dump_postgres paperclip db paperclip paperclip "$DEST/paperclip-postgres.dump"
    else
      rc=$?
      [[ "$rc" -eq 1 ]] || die "could not safely determine Paperclip PostgreSQL running state"
      die "Paperclip PostgreSQL container exists but is not running"
    fi
  else
    rc=$?
    [[ "$rc" -eq 1 ]] || die "could not safely determine Paperclip PostgreSQL deployment state"
    # A removed container does not prove the app was never deployed: Docker
    # may have left its bind-mounted database directory behind. Treat any
    # remaining path as potentially valuable state and require recovery before
    # allowing a successful pre-deploy backup to skip the database dump.
    if grep -Eq '^paperclip\|' "${REPO_DIR:-/srv/homelab/infra}/config/retired-apps.txt" 2>/dev/null; then
      log "SKIP Paperclip PostgreSQL: retired (state preserved at $postgres_data)"
      return 0
    fi
    if [[ -e "$postgres_data" || -L "$postgres_data" ]]; then
      die "Paperclip PostgreSQL data remains but no database container exists: $postgres_data"
    fi
    log "SKIP Paperclip PostgreSQL: not deployed yet"
  fi
}

snapshot_home_assistant() {
  local appdata=/srv/homelab/appdata/home-assistant
  # Home Assistant is restorable from configuration.yaml plus the .storage
  # registry without its recorder history, and the recorder integration can be
  # disabled or not yet initialized, so this database is optional. It is still
  # dumped and integrity-checked whenever present, and its absence is recorded
  # explicitly in the manifest rather than silently skipped (issue #434).
  dump_optional_sqlite "$appdata" home-assistant_v2.db \
    "$DEST/home-assistant-v2.db" home-assistant
  if [[ ! -d "$appdata" ]]; then
    # The config tree is the required recovery material, so only a true first
    # install may skip the archive; a deployed or persisted Home Assistant
    # without it fails the stamp.
    app_deployment_state home-assistant homeassistant "$appdata"
    if [[ "$APP_DEPLOYMENT_STATE" == absent ]]; then
      log "SKIP Home Assistant snapshot: not deployed yet (first install)"
      manifest "sqlite_skipped=home-assistant|not_deployed"
      return 0
    fi
    die "Home Assistant snapshot: missing appdata directory $appdata (deployment state: ${APP_DEPLOYMENT_STATE}); refusing a stamp without its recovery point"
  fi
  safe_tar --exclude='./home-assistant_v2.db' --exclude='./home-assistant_v2.db-shm' --exclude='./home-assistant_v2.db-wal' \
    --exclude='./tts' --exclude='./image' \
    -czf "$DEST/home-assistant-config.tar.gz" -C "$appdata" .
  chmod 0600 "$DEST/home-assistant-config.tar.gz"
  log "OK Home Assistant snapshot"
}

snapshot_homebox() {
  local appdata=/srv/homelab/appdata/homebox
  # homebox.db is the inventory itself, so a deployed or persisted Homebox must
  # have it; only a true first install skips (issue #434).
  dump_required_sqlite homebox homebox "$appdata" homebox.db \
    "$DEST/homebox/homebox.db" homebox
  [[ -d "$appdata" ]] || return 0
  safe_tar --exclude='./homebox.db' --exclude='./homebox.db-shm' --exclude='./homebox.db-wal' \
    -czf "$DEST/homebox-files.tar.gz" -C "$appdata" .
  chmod 0600 "$DEST/homebox-files.tar.gz"
}

snapshot_mealie() {
  local appdata=/srv/homelab/appdata/mealie
  # mealie.db holds recipes, users, and settings, so a deployed or persisted
  # Mealie must have it; only a true first install skips (issue #434).
  dump_required_sqlite mealie mealie "$appdata" mealie.db \
    "$DEST/mealie/mealie.db" mealie
  [[ -d "$appdata" ]] || return 0
  safe_tar --exclude='./mealie.db' --exclude='./mealie.db-shm' --exclude='./mealie.db-wal' \
    -czf "$DEST/mealie-appdata.tar.gz" -C "$appdata" .
  chmod 0600 "$DEST/mealie-appdata.tar.gz"
  log "OK Mealie appdata snapshot"
}

snapshot_homebox_companion() {
  local source=/srv/homelab/appdata/homebox-companion
  [[ -d "$source" ]] || { log "SKIP Homebox Companion: missing $source"; return 0; }
  safe_tar -czf "$DEST/homebox-companion.tar.gz" -C /srv/homelab/appdata homebox-companion
  chmod 0600 "$DEST/homebox-companion.tar.gz"
}

snapshot_speedtest_tracker() {
  # SQLite-backed (database.sqlite under /config); dump the database for a
  # consistent copy and archive the remaining app files alongside it. The
  # database is the app's only durable state, so a deployed or persisted
  # Speedtest Tracker must have it; only a true first install skips (#434).
  local appdata=/srv/homelab/appdata/speedtest-tracker
  dump_required_sqlite speedtest-tracker speedtest-tracker "$appdata" database.sqlite \
    "$DEST/speedtest-tracker/database.sqlite" speedtest-tracker
  [[ -d "$appdata" ]] || return 0
  safe_tar --exclude='./database.sqlite' --exclude='./database.sqlite-shm' --exclude='./database.sqlite-wal' \
    -czf "$DEST/speedtest-tracker-appdata.tar.gz" -C "$appdata" .
  chmod 0600 "$DEST/speedtest-tracker-appdata.tar.gz"
}

# Pi-hole's DNS and gravity state lives in SQLite databases that FTL writes
# continuously: pihole-FTL.db (WAL mode, query/network history) and gravity.db
# (rewritten on every gravity update), plus gravity_old.db, the previous gravity
# database. A raw tar of the live tree is therefore not crash-consistent: it can
# archive a partly applied -wal next to a main file whose committed pages were
# never checkpointed, which restores torn or stale.
#
# Required recovery point (issue #437): gravity.db and pihole-FTL.db, captured
# as consistent copies inside pihole-appdata.tar.gz. A Pi-hole is not restorable
# without them — blocklists, custom DNS records, and query history live in those
# two files — so they are mandatory whenever the appdata tree exists, exactly
# like every other SQLite app in the artifact policy above, and they are
# recorded in MANIFEST.txt as archive-embedded required artifacts.
# gravity_old.db is captured when present but is not required: FTL rebuilds
# gravity on demand. Any other top-level *.db present is captured too, so no
# live database is dropped silently. Nested *.db files (gravity/config/migration
# backups) are not live — nothing writes them — so they stay in the archive as
# ordinary files, while their -wal/-shm/-journal sidecars are excluded at every
# depth: a sidecar without its database (or the reverse) is never a usable pair.
#
# `.backup` is online-safe, so FTL keeps serving DNS and nothing is stopped or
# restarted.
pihole_snapshot_appdata() {
  local source="$1" output="$2"
  local name archive_name stage copy relative required db_list databases=0 members
  local member_count mode sidecars tree_kib free_kib need_kib margin_kib
  name="${source##*/}"
  archive_name="$(basename "$output")"
  stage="$(dirname "$output")/.$name-stage"
  required="gravity.db pihole-FTL.db"
  margin_kib="${PIHOLE_FREE_SPACE_MARGIN_KIB:-262144}"
  # Every failure below removes the staging tree and any partial archive and
  # then dies, so the stamp is quarantined rather than passing as a recovery
  # point.
  fail() {
    rm -f -- "$output"
    rm -rf -- "$stage"
    die "$@"
  }

  if [[ ! -e "$source" ]]; then
    # Deployment state decides whether a missing tree is a documented first
    # install or a broken recovery point (issue #434 policy).
    app_deployment_state pihole pihole "$source"
    if [[ "$APP_DEPLOYMENT_STATE" == absent ]]; then
      log "SKIP Pi-hole: not deployed yet (first install)"
      manifest "sqlite_skipped=pihole|not_deployed"
      return 0
    fi
    fail "Pi-hole snapshot: appdata tree $source is missing (deployment state: $APP_DEPLOYMENT_STATE); refusing a stamp without its recovery point"
  fi

  # Mandatory databases first: an archive without them is not a recovery point,
  # and building it anyway would burn staging space and gzip time.
  for relative in $required; do
    [[ -e "$source/$relative" ]] || \
      fail "Pi-hole snapshot: required database $relative is missing at $source/$relative; refusing a stamp without it"
  done

  # Free-space preflight (issue #437): the snapshot stages uncompressed
  # consistent copies next to the compressed archive it writes, so it needs
  # about twice the appdata tree plus a margin. Without this, a nearly full
  # volume fails mid-archive and leaves a truncated stamp behind.
  tree_kib="$(du -sk "$source" | awk '{print $1}')" || \
    fail "Pi-hole snapshot: could not size $source for the free-space preflight"
  free_kib="$(df -Pk "$(dirname "$output")" | awk 'NR==2 {print $4}')" || \
    fail "Pi-hole snapshot: could not read free space for $(dirname "$output")"
  [[ "$tree_kib" =~ ^[0-9]+$ && "$free_kib" =~ ^[0-9]+$ ]] || \
    fail "Pi-hole snapshot: unreadable size/free-space value (tree=${tree_kib:-<empty>}, free=${free_kib:-<empty>})"
  need_kib=$(( 2 * tree_kib + margin_kib ))
  (( free_kib >= need_kib )) || \
    fail "Pi-hole snapshot: not enough free space in $(dirname "$output") for the snapshot: need ${need_kib} KiB (staged copies + archive for ${tree_kib} KiB of appdata), have ${free_kib} KiB"

  rm -rf -- "$stage"
  install -d -m 0700 "$stage/$name"
  # Non-database appdata: pihole.toml, dnsmasq.d, TLS material, hosts,
  # listsCache, and the gravity/config/migration backup directories. The
  # anchored `/*.db` exclude drops only the top-level live databases captured
  # below; nested *.db files stay in the archive. Sidecar excludes are
  # deliberately unanchored: a -wal/-shm/-journal file is stale wherever it
  # sits. Staging also means an aliased appdata path archives the real tree
  # rather than a top-level symlink member.
  rsync -a \
    --exclude='/*.db' --exclude='*-wal' --exclude='*-shm' --exclude='*-journal' \
    "$source/" "$stage/$name/"

  # Required databases first, then every other top-level *.db that exists.
  db_list="$required"
  for database in "$source"/*.db; do
    [[ -e "$database" ]] || continue
    relative="${database#"$source"/}"
    case " $db_list " in *" $relative "*) continue ;; esac
    db_list="$db_list $relative"
  done

  for relative in $db_list; do
    copy="$stage/$name/$relative"
    dump_sqlite "$source/$relative" "$copy" "pihole/$relative"
    # dump_sqlite proved the copy non-empty and readable; close it out to one
    # self-contained (rollback-journal) file so the archive can never pair a
    # database member with a sidecar from another point in time.
    mode="$(sqlite3 "$copy" 'PRAGMA quick_check; PRAGMA journal_mode=DELETE;')" || \
      fail "Pi-hole snapshot: could not verify the consistent copy of $relative"
    grep -qx ok <<<"$mode" || fail "Pi-hole snapshot: SQLite integrity check failed for $relative"
    grep -qx delete <<<"$mode" || \
      fail "Pi-hole snapshot: copy of $relative is still in WAL mode; refusing uncheckpointed frames"
    rm -f -- "$copy-wal" "$copy-shm"
    # The databases live inside the appdata archive, so the manifest names the
    # archive and member for verification (see backups/verify-backup.sh).
    if [[ " $required " == *" $relative "* ]]; then
      manifest "sqlite_required=pihole/$relative|$archive_name::$name/$relative"
    else
      manifest "sqlite_optional=pihole/$relative|$archive_name::$name/$relative"
    fi
    databases=$((databases + 1))
  done
  safe_tar -czf "$output" -C "$stage" "$name" || fail "Pi-hole snapshot: archiving $source failed"
  # Inspect the artifact before the stamp is accepted: every captured database
  # present at its usual relative path, and no raw SQLite sidecar member.
  members="$(tar -tzf "$output")" || fail "Pi-hole snapshot: unreadable archive $output"
  for relative in $db_list; do
    grep -Fqx "$name/$relative" <<<"$members" || \
      fail "Pi-hole snapshot: archive $output is missing the consistent copy of $relative"
  done
  sidecars="$(grep -E '(^|/)[^/]+-(wal|shm|journal)$' <<<"$members" || true)"
  [[ -z "$sidecars" ]] || \
    fail "Pi-hole snapshot: archive $output holds raw SQLite sidecars ($sidecars); refusing a torn recovery point"
  rm -rf -- "$stage"
  chmod 0600 "$output"
  member_count="$(grep -c . <<<"$members" || true)"
  log "OK Pi-hole appdata snapshot (databases=$databases, members=$member_count)"
}

snapshot_pihole() {
  local source=/srv/homelab/appdata/pihole
  # First install (no container, no appdata) and every fail-closed decision are
  # made inside pihole_snapshot_appdata.
  pihole_snapshot_appdata "$source" "$DEST/pihole-appdata.tar.gz"
}

snapshot_9router() {
  local source=/srv/homelab/appdata/9router
  local target="$DEST/9router-appdata.tar.gz"
  local resolved name members member_count sqlite_count rc
  # The pre-deploy backup hook runs before `pull`/`up`, so on a first deploy
  # the app (and its appdata) does not exist yet. Without this guard the
  # fail-closed check below would block its own first deploy. Mirror the
  # not-deployed pattern used for Photos PostgreSQL.
  if has_compose_container 9router 9router; then
    :
  else
    rc=$?
    [[ "$rc" -eq 1 ]] || die "could not safely determine 9Router deployment state"
    log "SKIP 9Router appdata snapshot: not deployed yet"
    return 0
  fi
  # 9Router keeps provider credentials, routing aliases, and settings in its
  # appdata SQLite database, so this archive is the only recovery material for
  # a rebuilt app. Once deployed, a missing or dangling appdata path is a
  # failed recovery point, not a skip: fail closed rather than let the
  # pre-deploy gate pass with no 9router-appdata.tar.gz.
  [[ -d "$source" ]] || \
    die "9Router snapshot: missing appdata directory $source; refusing a stamp without its recovery point"
  # An aliased appdata path would archive a top-level symlink member instead of
  # the real tree. Resolve it first (`pwd -P` instead of GNU-only `readlink -f`)
  # so the archive holds the actual state.
  resolved="$(cd "$source" && pwd -P)" || die "9Router snapshot: cannot resolve $source"
  name="$(basename "$resolved")"
  # The documented restore extracts `9router/…` members into
  # /srv/homelab/appdata, so an alias pointing at a differently named directory
  # would archive verifiable state under a prefix no restore path can use.
  [[ "$name" == 9router ]] || \
    die "9Router snapshot: $source resolves to $resolved (basename '$name', expected '9router'); refusing an archive whose members would not match the documented restore"
  if [[ "$resolved" != "$source" ]]; then
    log "9Router appdata $source is an alias; snapshotting $resolved"
  fi
  # Credential-bearing: db/data.sqlite holds provider API keys and aliases.
  safe_tar -czf "$target" -C "$(dirname "$resolved")" "$name"
  chmod 0600 "$target"
  # Fail closed: the pre-deploy gate must block a deploy when the artifact is
  # not a real recovery point. A truncated or symlink-only archive lists one
  # member and no SQLite database; refuse to record it as success.
  members="$(tar -tzf "$target")" || die "9Router snapshot: unreadable archive $target"
  member_count="$(grep -c . <<<"$members" || true)"
  sqlite_count="$(grep -cE '(^|/)db/data\.sqlite$' <<<"$members" || true)"
  if (( member_count < 2 )) || (( sqlite_count == 0 )); then
    die "9Router snapshot $target holds no usable state (members=${member_count}, db/data.sqlite members=${sqlite_count})"
  fi
  log "OK 9Router appdata snapshot (members=${member_count}, db/data.sqlite members=${sqlite_count})"
}


snapshot_openhands() {
  local source=/srv/homelab/appdata/openhands
  local target="$DEST/openhands-config.tar.gz"
  local resolved name members member_count state_count rc
  # The pre-deploy backup hook runs before `pull`/`up`, so on a first deploy
  # the app (and its appdata) does not exist yet. Without this guard the
  # fail-closed check below would block its own first deploy. Mirror the
  # not-deployed pattern used for 9Router/Photos PostgreSQL.
  if has_compose_container openhands openhands; then
    :
  else
    rc=$?
    [[ "$rc" -eq 1 ]] || die "could not safely determine OpenHands deployment state"
    log "SKIP OpenHands appdata snapshot: not deployed yet"
    return 0
  fi
  # /home/openhands/.openhands holds the agent-server settings, the encryption
  # key (agent-canvas/secret-key.txt) that makes the stored model credentials
  # readable, the session API key, conversation history, and the automation
  # SQLite database, so this archive is the only recovery material for a
  # rebuilt app. Once deployed, a missing or dangling appdata path is a failed
  # recovery point, not a skip: fail closed rather than let the pre-deploy gate
  # pass with no openhands-config.tar.gz.
  [[ -d "$source" ]] || \
    die "OpenHands snapshot: missing appdata directory $source; refusing a stamp without its recovery point"
  # An aliased appdata path would archive a top-level symlink member instead of
  # the real tree. Resolve it first (`pwd -P` instead of GNU-only `readlink -f`)
  # so the archive holds the actual state.
  resolved="$(cd "$source" && pwd -P)" || die "OpenHands snapshot: cannot resolve $source"
  name="$(basename "$resolved")"
  # The documented restore extracts `openhands/…` members into
  # /srv/homelab/appdata, so an alias pointing at a differently named directory
  # would archive verifiable state under a prefix no restore path can use.
  [[ "$name" == openhands ]] || \
    die "OpenHands snapshot: $source resolves to $resolved (basename '$name', expected 'openhands'); refusing an archive whose members would not match the documented restore"
  if [[ "$resolved" != "$source" ]]; then
    log "OpenHands appdata $source is an alias; snapshotting $resolved"
  fi
  # Credential-bearing: agent-canvas/secret-key.txt decrypts the stored model
  # credentials and agent-canvas/api-key.txt authenticates the session API.
  safe_tar -czf "$target" -C "$(dirname "$resolved")" "$name"
  chmod 0600 "$target"
  # Fail closed: the pre-deploy gate must block a deploy when the artifact is
  # not a real recovery point. A truncated or symlink-only archive lists one
  # member and no agent state; refuse to record it as success. The image writes
  # its encryption/session keys on first boot and keeps conversations and the
  # automation database beside them, so a healthy appdata tree always carries
  # at least one of these members.
  members="$(tar -tzf "$target")" || die "OpenHands snapshot: unreadable archive $target"
  member_count="$(grep -c . <<<"$members" || true)"
  state_count="$(grep -cE '(^|/)agent-canvas/(secret-key|api-key)\.txt$|(^|/)automation/[^/]+\.db$|(^|/)agent-canvas/conversations/|(^|/)settings\.json$' <<<"$members" || true)"
  if (( member_count < 2 )) || (( state_count == 0 )); then
    die "OpenHands snapshot $target holds no usable state (members=${member_count}, state members=${state_count})"
  fi
  log "OK OpenHands configuration snapshot (members=${member_count}, state members=${state_count})"
}

snapshot_qbittorrent() {
  local source=/srv/homelab/appdata/qbittorrent
  local target="$DEST/qbittorrent-state.tar.gz"
  local resolved name members member_count torrent_count
  # qBittorrent always owns durable state on Core (the preserved
  # private-tracker payload seeds from it), so a missing or dangling appdata
  # path is a failed recovery point, not a skip: fail closed rather than let the
  # pre-deploy gate pass with no qbittorrent-state.tar.gz.
  [[ -d "$source" ]] || \
    die "qBittorrent snapshot: missing appdata directory $source; refusing a stamp without its recovery point"
  # /srv/homelab/appdata/qbittorrent was a retirement-era symlink to
  # servarr/qbittorrent. tar stores a top-level symlink as a symlink member
  # instead of the state it points at, which produced a "successful" snapshot
  # holding no config and no BT_backup. Resolve the source first (`pwd -P`
  # instead of GNU-only `readlink -f`) so the archive holds the real tree.
  resolved="$(cd "$source" && pwd -P)" || die "qBittorrent snapshot: cannot resolve $source"
  name="$(basename "$resolved")"
  # The documented restore extracts `qbittorrent/…` members into
  # /srv/homelab/appdata, so an alias pointing at a differently named directory
  # would archive verifiable state under a prefix no restore path can use.
  [[ "$name" == qbittorrent ]] || \
    die "qBittorrent snapshot: $source resolves to $resolved (basename '$name', expected 'qbittorrent'); refusing an archive whose members would not match the documented restore"
  if [[ "$resolved" != "$source" ]]; then
    log "qBittorrent appdata $source is an alias; snapshotting $resolved"
  fi
  # Live hotio layout: config/qBittorrent.conf + data/BT_backup. Torrent
  # metainfo embeds private-tracker passkeys, so the archive is
  # credential-bearing. Legacy leftover trees (qBittorrent/, .config/) may
  # also be present; they must not alone satisfy the recovery-point check.
  safe_tar -czf "$target" -C "$(dirname "$resolved")" "$name"
  chmod 0600 "$target"
  # Fail closed: the pre-deploy gate must block a deploy when the artifact is
  # not a real recovery point. Require the live hotio config path. Zero
  # torrents is allowed (14-day rotation can empty the client); a
  # symlink-only or legacy-only archive must not pass.
  members="$(tar -tzf "$target")" || die "qBittorrent snapshot: unreadable archive $target"
  member_count="$(grep -c . <<<"$members" || true)"
  torrent_count="$(grep -cE '/data/BT_backup/[^/]+\.torrent$' <<<"$members" || true)"
  if (( member_count < 2 )) || ! grep -qE '(^|/)config/qBittorrent\.conf$' <<<"$members"; then
    die "qBittorrent snapshot $target holds no usable state (members=${member_count}, live config missing, data/BT_backup torrents=${torrent_count})"
  fi
  log "OK qBittorrent configuration snapshot (members=${member_count}, data/BT_backup torrents=${torrent_count})"
}

snapshot_minio() {
  local source=/srv/homelab/appdata/dograh/minio
  local rc=0 state running paused
  if has_compose_container dograh minio; then
    [[ -d "$source" ]] || \
      die "Dograh MinIO snapshot: missing directory $source; refusing a stamp without its recovery point"
    state="$(docker inspect -f '{{.State.Running}} {{.State.Paused}}' dograh-minio)" || \
      die "failed to inspect dograh-minio"
    read -r running paused <<<"$state"
    if [[ "$running" == "true" && "$paused" == "false" ]]; then
      docker pause dograh-minio >/dev/null || die "failed to pause dograh-minio"
      MINIO_PAUSED_BY_US=1
      paused="$(docker inspect -f '{{.State.Paused}}' dograh-minio 2>/dev/null || true)"
      [[ "$paused" == "true" ]] || die "dograh-minio was not paused successfully"
    fi
  else
    rc=$?
    [[ "$rc" -eq 1 ]] || die "could not safely determine Dograh MinIO deployment state"
    log "SKIP Dograh MinIO: not deployed yet"
    return 0
  fi
  safe_tar -czf "$DEST/dograh-minio.tar.gz" -C "$source" . || rc=$?
  if (( MINIO_PAUSED_BY_US )); then
    docker unpause dograh-minio >/dev/null || rc=$?
    MINIO_PAUSED_BY_US=0
  fi
  (( rc == 0 )) || die "Dograh MinIO snapshot failed"
  chmod 0600 "$DEST/dograh-minio.tar.gz"
  log "OK Dograh MinIO snapshot"
}

snapshot_upsnap() {
  local source=/srv/homelab/appdata/upsnap
  local target="$DEST/upsnap-appdata.tar.gz"
  local rc
  if has_compose_container upsnap upsnap; then
    :
  else
    rc=$?
    [[ "$rc" -eq 1 ]] || die "could not safely determine UpSnap deployment state"
    log "SKIP UpSnap appdata snapshot: not deployed yet"
    return 0
  fi
  [[ -d "$source" ]] || \
    die "UpSnap snapshot: missing appdata directory $source; refusing a stamp without its recovery point"
  safe_tar -czf "$target" -C /srv/homelab/appdata upsnap
  chmod 0600 "$target"
  log "OK UpSnap appdata snapshot"
}

snapshot_host_state() {
  local target="$DEST/host-config"
  install -d -m 0700 "$target/systemd"
  local source
  for source in \
    /etc/docker/daemon.json \
    /etc/default/ufw \
    /etc/ufw/user.rules \
    /etc/ufw/user6.rules; do
    if [[ -f "$source" ]]; then
      install -D -m 0600 "$source" "$target$source"
    fi
  done
  # Snapshot every locally installed unit, then report drift in both
  # directions. Derive the list from the host so restores cannot silently omit
  # a newly installed unit.
  # Deriving the list from Git alone would instead omit units that exist only on
  # the host, so capture the host and warn about anything unexplained.
  local unit name git_units="$INFRA_ROOT/hosts/core/systemd"
  while IFS= read -r -d '' unit; do
    name="$(basename "$unit")"
    install -m 0600 "$unit" "$target/systemd/$name"
    [[ -f "$git_units/$name" ]] || \
      log "WARN unit installed on Core but not tracked in Git: $name"
  done < <(find /etc/systemd/system -maxdepth 1 -type f \
    \( -name '*.service' -o -name '*.timer' -o -name '*.mount' \) -print0)
  for unit in "$git_units"/*.{service,timer,mount}; do
    [[ -e "$unit" ]] || continue
    name="$(basename "$unit")"
    [[ -f "/etc/systemd/system/$name" ]] || \
      log "WARN unit tracked in Git but not installed on Core: $name"
  done
  # Drop-ins such as docker.service.d/override.conf are reconstructable host
  # state. The maxdepth-1 unit glob cannot see them, and a basename-only copy
  # would collide on override.conf. Opt-in drop-ins stored as top-level
  # *.conf files (homelab-git-pull.auto-deploy.conf) stay out of this walk.
  local dropin rel
  while IFS= read -r -d '' dropin; do
    rel="${dropin#"$git_units"/}"
    if [[ -f "/etc/systemd/system/$rel" ]]; then
      install -D -m 0600 "/etc/systemd/system/$rel" "$target/systemd/$rel"
    else
      log "WARN unit tracked in Git but not installed on Core: $rel"
    fi
  done < <(find "$git_units" -mindepth 2 -maxdepth 2 -type f -name '*.conf' -print0)
  tailscale serve status --json >"$target/tailscale-serve.json"
  chmod 0600 "$target/tailscale-serve.json"
  # Use an explicit Git directory so systemd's working directory and any
  # inherited discovery configuration cannot redirect repository lookup.
  git --git-dir="$INFRA_ROOT/.git" bundle create "$DEST/homelab-infra.bundle" --all
  chmod 0600 "$DEST/homelab-infra.bundle"
  if [[ -d /srv/homelab/runtime ]]; then
    # Exclude generated virtualenvs. They are rebuilt by the owning app's
    # deploy.sh, and at ~694 MiB the ai-routing venv alone made each stamp
    # ~285 MiB, evicting genuinely irreplaceable state from the remote budget
    # long before REMOTE_RETENTION_DAYS.
    tar -czf "$DEST/deployment-metadata.tar.gz" \
      --exclude='runtime/*/venv' \
      -C /srv/homelab runtime
    chmod 0600 "$DEST/deployment-metadata.tar.gz"
  fi
}

snapshot_secrets() {
  local recipients=() sources=(secrets)
  local raw recipient age_args=()

  raw="${AGE_RECIPIENTS:-}"
  if [[ -z "$raw" && -n "$AGE_RECIPIENT" ]]; then
    raw="$AGE_RECIPIENT"
  fi
  raw="${raw//,/ }"
  # shellcheck disable=SC2206
  recipients=($raw)

  if ((${#recipients[@]} == 0)); then
    die "AGE_RECIPIENTS/AGE_RECIPIENT is required: refusing to write a stamp without the encrypted secrets recovery archive"
  fi

  command -v age >/dev/null || die "age recipients are configured but age is not installed"
  for recipient in "${recipients[@]}"; do
    [[ "$recipient" == age1* ]] || die "invalid age recipient (expected age1…): ${recipient:0:16}…"
    age_args+=(-r "$recipient")
  done

  [[ ! -d /srv/homelab/site ]] || sources+=(site)
  tar -C /srv/homelab --exclude='secrets/backup/age-identity.txt' -cf - "${sources[@]}" \
    | age "${age_args[@]}" -o "$DEST/secrets.tar.age"
  chmod 0600 "$DEST/secrets.tar.age"
  manifest "encrypted_secrets=age recipients=${#recipients[@]}"
  log "OK age-encrypted secret recovery archive (${#recipients[@]} recipients)"
}

log "starting backup stamp=$STAMP"
dump_postgres immich database postgres immich "$DEST/immich-postgres.dump"
if has_running_compose_container ai-routing litellm-db; then
  dump_postgres ai-routing litellm-db litellm litellmdb "$DEST/litellm-postgres.dump"
else
  rc=$?
  [[ "$rc" -eq 1 ]] || die "could not safely determine AI Routing PostgreSQL deployment state"
  log "SKIP AI Routing PostgreSQL: not deployed yet"
fi
if has_running_compose_container dograh postgres; then
  dump_postgres dograh postgres postgres postgres "$DEST/dograh-postgres.dump"
else
  rc=$?
  [[ "$rc" -eq 1 ]] || die "could not safely determine Dograh PostgreSQL deployment state"
  log "SKIP Dograh PostgreSQL: not deployed yet"
fi
if has_running_compose_container photos database; then
  dump_postgres photos database postgres photos "$DEST/photos-postgres.dump"
else
  rc=$?
  [[ "$rc" -eq 1 ]] || die "could not safely determine Photos PostgreSQL deployment state"
  log "SKIP Photos PostgreSQL: not deployed yet"
fi
# Guarded so the pre-deploy backup hook still succeeds before Documenso's first deploy.
if has_running_compose_container documenso db; then
  dump_postgres documenso db documenso documenso "$DEST/documenso-postgres.dump"
else
  rc=$?
  [[ "$rc" -eq 1 ]] || die "could not safely determine Documenso PostgreSQL deployment state"
  log "SKIP Documenso PostgreSQL: not deployed yet"
fi
dump_postgres paperless db paperless paperless "$DEST/paperless-postgres.dump"
dump_paperclip_postgres

# Both databases are the app's only durable state; a deployed or persisted app
# without them fails the stamp (issue #434) instead of silently skipping.
dump_required_sqlite open-webui open-webui /srv/homelab/appdata/open-webui webui.db \
  "$DEST/open-webui.db" open-webui
dump_required_sqlite beszel hub /srv/homelab/appdata/beszel data.db \
  "$DEST/beszel-data.db" beszel
snapshot_actual_budget
snapshot_uptime_kuma
snapshot_vaultwarden
snapshot_paperless
snapshot_paperclip
snapshot_home_assistant
snapshot_homebox
snapshot_mealie
snapshot_homebox_companion
snapshot_speedtest_tracker
snapshot_pihole
snapshot_9router
snapshot_openhands
snapshot_qbittorrent
snapshot_minio

snapshot_upsnap

snapshot_host_state
snapshot_secrets

manifest "immich_media_remote=forbidden"

manifest "finished_local=$(date -Iseconds)"
find "$DEST" -type f ! -name SHA256SUMS -printf '%P\0' \
  | sort -z \
  | while IFS= read -r -d '' file; do
      sha256sum "$DEST/$file" | sed "s#  $DEST/#  #"
    done >"$DEST/SHA256SUMS"
chmod 0600 "$DEST/SHA256SUMS" "$MANIFEST"
find "$DEST" -type f -exec chmod 0600 {} +

stamp_bytes="$(du -sb "$DEST" | awk '{print $1}')"
stamp_mib=$(( (stamp_bytes + 1048575) / 1048576 ))
if [[ "$REPLICATE_REMOTE" == 1 ]]; then
  (( stamp_mib <= 10#$REMOTE_BUDGET_MIB )) || \
    die "stamp is ${stamp_mib} MiB, over remote budget ${REMOTE_BUDGET_MIB} MiB; local copy retained"
  REMOTE_DEST="${REMOTE_PATH}/${STAMP}"
fi

# Stamp directory names are YYYYmmdd-HHMMSS. Prune by that name, not mtime —
# rsync and even a status listing can refresh directory mtimes.
#
# Retention contract: LOCAL_RETENTION_DAYS is validated and canonicalised as a
# plain decimal positive integer at startup; an age prune never deletes below
# BACKUP_MIN_STAMPS complete stamps; BACKUP_MAX_STAMPS is a hard count ceiling
# applied before the age prune, so a deploy-loop burst cannot fill the disk even
# when every stamp is inside the age window; and a cutoff that is not strictly
# older than the current stamp (a misparsed value or a skewed clock) refuses
# rather than deletes.
# Age-prune the pre-move root (#725 decision 1). No floor and no count cap:
# nothing new is written there, so stamps must drain as they age out. Only
# complete or abandoned stamp-name directories are touched, never the root.
prune_legacy_stamps() {
  local cutoff name dir newest_complete="" new_root_has_complete=0
  [[ -n "$LEGACY_BACKUP_ROOT" && -d "$LEGACY_BACKUP_ROOT" ]] || return 0
  [[ "$LEGACY_BACKUP_ROOT" != "$BACKUP_ROOT" ]] || return 0
  cutoff="$(date -d "${LOCAL_RETENTION_DAYS} days ago" +%Y%m%d-%H%M%S)"
  if ! [[ "$cutoff" < "$STAMP" ]]; then
    log "ERROR refusing to prune legacy stamps: retention cutoff $cutoff is not older than current stamp $STAMP"
    return 0
  fi
  # Until the new root holds one complete stamp, the newest complete stamp on
  # the old root is Core's only recovery point. Keep that one; prune the rest.
  for dir in "$BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    is_stamp_name "$(basename "$dir")" || continue
    if is_complete_stamp_dir "$dir"; then
      new_root_has_complete=1
      break
    fi
  done
  for dir in "$LEGACY_BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    is_complete_stamp_dir "$dir" || continue
    if [[ -z "$newest_complete" || "$name" > "$newest_complete" ]]; then
      newest_complete="$name"
    fi
  done
  for dir in "$LEGACY_BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    [[ "$dir" != "$LEGACY_BACKUP_ROOT/failed" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    [[ "$name" < "$cutoff" ]] || continue
    if (( ! new_root_has_complete )) && [[ "$name" == "$newest_complete" ]]; then
      log "retaining newest complete legacy stamp $name until $BACKUP_ROOT holds one complete stamp"
      continue
    fi
    rm -rf -- "$dir"
    log "pruned legacy stamp $name from $LEGACY_BACKUP_ROOT (older than ${LOCAL_RETENTION_DAYS}d)"
  done
  # Quarantined trees on the old root are otherwise unreachable: the new root's
  # failed/ pruner never looks here, so they would stay on the boot SSD forever
  # and escape BACKUP_MAX_FAILED_STAMPS (#731 review, finding 3).
  if [[ -d "$LEGACY_BACKUP_ROOT/failed" ]]; then
    for dir in "$LEGACY_BACKUP_ROOT/failed"/*; do
      [[ -d "$dir" ]] || continue
      name="$(basename "$dir")"
      is_stamp_name "$name" || continue
      is_complete_stamp_dir "$dir" && continue
      [[ "$name" < "$cutoff" ]] || continue
      rm -rf -- "$dir"
      log "pruned legacy quarantined stamp $name from $LEGACY_BACKUP_ROOT/failed (older than ${LOCAL_RETENTION_DAYS}d)"
    done
  fi
}

prune_local_stamps() {
  local cutoff name dir remaining
  local -a complete=()

  # Always bound quarantined failed/ stamps first so failed runs never accumulate.
  prune_quarantined_stamps

  # Hard count ceiling on restorable complete stamps in automated/.
  # It is applied before the age prune and is independent of the age cutoff,
  # so a broken retention value or skewed clock must not disable it. Quarantined
  # trees under failed/ are bounded separately and never evict restorable stamps.
  for dir in "$BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    [[ "$dir" != "$FAILED_ROOT" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    is_complete_stamp_dir "$dir" || continue
    complete+=("$dir")
  done
  mapfile -t complete < <(
    for dir in "${complete[@]}"; do
      printf '%s\t%s\n' "$(basename "$dir")" "$dir"
    done | sort | cut -f2-
  )
  remaining="${#complete[@]}"
  for dir in "${complete[@]}"; do
    (( remaining <= 10#$BACKUP_MAX_STAMPS )) && break
    name="$(basename "$dir")"
    [[ "$name" == "$STAMP" ]] && continue
    rm -rf -- "$dir"
    log "pruned local stamp $name from automated/ (count cap BACKUP_MAX_STAMPS=${BACKUP_MAX_STAMPS})"
    remaining=$((remaining - 1))
  done

  cutoff="$(date -d "${LOCAL_RETENTION_DAYS} days ago" +%Y%m%d-%H%M%S)"
  # Backstop: a cutoff of "now or later" would sort after every stamp and delete
  # them all. Refuse instead of trusting the resolved value.
  if ! [[ "$cutoff" < "$STAMP" ]]; then
    log "ERROR refusing to prune local stamps: retention cutoff $cutoff is not older than current stamp $STAMP (check LOCAL_RETENTION_DAYS and the clock)"
    return 0
  fi
  # Count complete restorable stamps first; the floor preserves recovery material, so
  # an incomplete quarantined tree does not count toward it.
  remaining=0
  for dir in "$BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    [[ "$dir" != "$FAILED_ROOT" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    is_complete_stamp_dir "$dir" || continue
    remaining=$((remaining + 1))
  done
  for dir in "$BACKUP_ROOT"/*; do
    [[ -d "$dir" ]] || continue
    [[ "$dir" != "$FAILED_ROOT" ]] || continue
    name="$(basename "$dir")"
    is_stamp_name "$name" || continue
    [[ "$name" < "$cutoff" ]] || continue
    if is_complete_stamp_dir "$dir"; then
      # `10#` forces base 10: the validated values are canonical decimal, and
      # this keeps the floor correct even if one were ever uncanonicalised.
      if (( remaining <= 10#$BACKUP_MIN_STAMPS )); then
        log "retention floor: keeping complete local stamp $name (BACKUP_MIN_STAMPS=${BACKUP_MIN_STAMPS}); stopping local age prune"
        break
      fi
      remaining=$((remaining - 1))
    fi
    rm -rf -- "$dir"
    log "pruned local stamp $name from automated/ (older than ${LOCAL_RETENTION_DAYS}d)"
  done

}

list_remote_stamps() {
  ssh "${SSH_OPTS[@]}" "$REMOTE" "ls -1 '$REMOTE_PATH' 2>/dev/null || true" \
    | grep -E '^[0-9]{8}-[0-9]{6}$' | sort || true
}

prune_remote_stamps() {
  local cutoff name oldest count kib budget_kib
  local -a stamps=()
  cutoff="$(date -d "${REMOTE_RETENTION_DAYS} days ago" +%Y%m%d-%H%M%S)"
  # Backstop (mirrors prune_local_stamps): a cutoff of "now or later" would sort
  # after every stamp and delete them all. Refuse rather than trust the value.
  if ! [[ "$cutoff" < "$STAMP" ]]; then
    log "ERROR refusing to prune remote stamps: retention cutoff $cutoff is not older than current stamp $STAMP (check REMOTE_RETENTION_DAYS and the clock)"
    return 0
  fi
  # Remote stamps are mirrors of complete local stamps, so the age prune floors
  # on the same BACKUP_MIN_STAMPS as the budget loop below.
  mapfile -t stamps < <(list_remote_stamps)
  count="${#stamps[@]}"
  for name in "${stamps[@]}"; do
    [[ -n "$name" ]] || continue
    [[ "$name" < "$cutoff" ]] || continue
    if (( count <= 10#$BACKUP_MIN_STAMPS )); then
      log "retention floor: keeping remote stamp $name (BACKUP_MIN_STAMPS=${BACKUP_MIN_STAMPS}); stopping remote age prune"
      break
    fi
    ssh "${SSH_OPTS[@]}" "$REMOTE" "rm -rf -- '$REMOTE_PATH/$name'"
    log "pruned remote stamp $name (older than ${REMOTE_RETENTION_DAYS}d)"
    count=$((count - 1))
  done

  budget_kib=$((10#$REMOTE_BUDGET_MIB * 1024))
  while true; do
    kib="$(ssh "${SSH_OPTS[@]}" "$REMOTE" "du -sk '$REMOTE_PATH' 2>/dev/null" | awk '{print $1}')"
    [[ -n "$kib" ]] || kib=0
    (( kib <= budget_kib )) && break
    mapfile -t stamps < <(list_remote_stamps)
    count="${#stamps[@]}"
    if (( count <= 10#$BACKUP_MIN_STAMPS )); then
      log "WARN remote over budget (${kib} KiB > ${budget_kib} KiB) but refusing to drop below BACKUP_MIN_STAMPS=${BACKUP_MIN_STAMPS} (${count} stamp(s) remain)"
      break
    fi
    oldest=""
    for name in "${stamps[@]}"; do
      [[ "$name" == "$STAMP" ]] && continue
      oldest="$name"
      break
    done
    [[ -n "$oldest" ]] || {
      log "WARN remote over budget but the only remaining stamp is the one just uploaded"
      break
    }
    ssh "${SSH_OPTS[@]}" "$REMOTE" "rm -rf -- '$REMOTE_PATH/$oldest'"
    log "pruned remote stamp $oldest (budget)"
  done
}

replicate_remote() {
  # Off-host replication is retired and stays opt-in (#467, Decision 0006).
  # Callers invoke this inside an `elif` condition, where bash suppresses
  # errexit for the whole function body, so every step reports its real status
  # with an explicit `|| return` instead of relying on set -e: a failed
  # transfer must never be followed by later steps and the success branch.
  local pre_count post_count
  mapfile -t _pre < <(list_remote_stamps)
  pre_count="${#_pre[@]}"
  ssh "${SSH_OPTS[@]}" "$REMOTE" "mkdir -p '$REMOTE_DEST'" || return $?
  rsync -az --partial -e "ssh ${SSH_OPTS[*]}" "$DEST/" "$REMOTE:$REMOTE_DEST/" || return $?
  prune_remote_stamps || return $?
  mapfile -t _post < <(list_remote_stamps)
  post_count="${#_post[@]}"
  log "remote_stamp_count=$post_count"
  if (( post_count < 2 && pre_count >= 1 )); then
    log "WARN remote_stamp_count=$post_count after replicate; expected at least 2"
  fi
}

prune_local_stamps
prune_legacy_stamps

if [[ "$REPLICATE_REMOTE" == 0 ]]; then
  log "backup complete: local=$DEST (off-host replication retired)"
elif replicate_remote; then
  log "backup complete: local=$DEST remote=$REMOTE:$REMOTE_DEST"
elif [[ "$REQUIRE_REMOTE" == 1 ]]; then
  die "local backup completed but required remote replication failed: $REMOTE"
else
  log "WARN local backup complete; remote replication unavailable: $REMOTE"
fi
