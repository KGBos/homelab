#!/usr/bin/env bash
# Scheduled Kopia snapshots for core (runs as root).
# Identity: Dedicated Core client config is separate from the interactive backup server config.
# Sources: /srv/homelab/appdata, newest stamp recovery set, /root/.config/porkbun.env
set -euo pipefail

KOPIA=/usr/bin/kopia
CFG=/root/.config/kopia/repository.config
BACKUP_ROOT="${HL_BACKUP_ROOT:-/srv/data/homelab/backups/automated}"
# Stamps written before #725 stay on the old root and remain valid recovery sets
# until the new root holds a complete stamp; this job stages the newest from
# either root (#731 review, finding 4).
LEGACY_BACKUP_ROOT="${HL_LEGACY_BACKUP_ROOT:-/srv/homelab/backups/automated}"
STAGING=/srv/homelab/backups/kopia-core-latest
MAX_AGE_HOURS="${HL_BACKUP_MAX_AGE_HOURS:-26}"

log() {
  printf '[%s] %s\n' "$(date -Iseconds)" "$*"
  logger -t kopia-core-snapshot -- "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

is_stamp_name() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ ]]; }

LATEST="$(
  for root in "$BACKUP_ROOT" "$LEGACY_BACKUP_ROOT"; do
    [[ -n "$root" && -d "$root" ]] || continue
    find "$root" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; 2>/dev/null \
      | while IFS= read -r name; do
          is_stamp_name "$name" || continue
          printf '%s\t%s\n' "$name" "${root}/${name}"
        done
  done | sort | tail -1 | cut -f2-
)"

if [[ -z "$LATEST" ]]; then
  die "no automated backup stamp is available under $BACKUP_ROOT or $LEGACY_BACKUP_ROOT"
fi
STAMP_NAME="$(basename "$LATEST")"

# Do not fall back to an older stamp if the newest run is incomplete. The
# freshness monitor uses the same 26-hour default and pages on stale stamps.
[[ -s "$LATEST/secrets.tar.age" ]] || die "newest backup stamp is incomplete (missing secrets.tar.age): $LATEST"
[[ -s "$LATEST/homelab-infra.bundle" ]] || die "newest backup stamp is incomplete (missing homelab-infra.bundle): $LATEST"
[[ -d "$LATEST/host-config" ]] || die "newest backup stamp is incomplete (missing host-config directory): $LATEST"
[[ -s "$LATEST/host-config/tailscale-serve.json" ]] || \
  die "newest backup stamp is incomplete (missing host-config/tailscale-serve.json): $LATEST"
[[ -s "$LATEST/MANIFEST.txt" ]] || die "newest backup stamp is incomplete (missing MANIFEST.txt): $LATEST"
[[ -s "$LATEST/SHA256SUMS" ]] || die "newest backup stamp is incomplete (missing SHA256SUMS): $LATEST"
if [[ -e "$LATEST/deployment-metadata.tar.gz" ]]; then
  [[ -f "$LATEST/deployment-metadata.tar.gz" ]] || \
    die "newest backup stamp has an invalid deployment-metadata.tar.gz: $LATEST"
fi

[[ "$MAX_AGE_HOURS" =~ ^[1-9][0-9]*$ ]] || die "HL_BACKUP_MAX_AGE_HOURS must be a positive integer"
if [[ "$(uname -s)" == Darwin ]]; then
  cutoff="$(date -v-"${MAX_AGE_HOURS}"H +%Y%m%d-%H%M%S)" || \
    die "could not calculate backup freshness cutoff"
else
  cutoff="$(date -d "${MAX_AGE_HOURS} hours ago" +%Y%m%d-%H%M%S)" || \
    die "could not calculate backup freshness cutoff"
fi
[[ "$STAMP_NAME" > "$cutoff" ]] || \
  die "newest backup stamp $STAMP_NAME is older than ${MAX_AGE_HOURS}h"

for expected in immich-postgres.dump paperless-postgres.dump open-webui.db beszel-data.db \
  vaultwarden/db.sqlite3; do
  [[ -s "$LATEST/$expected" ]] || die "newest backup stamp is missing expected database dump $expected: $LATEST"
done

shopt -s nullglob
files=("$LATEST"/*.dump "$LATEST"/*.db)
# Per-app SQLite copies live one level down (vaultwarden/db.sqlite3,
# uptime-kuma/kuma.db, actual-budget/...). Without them the off-site set holds
# only a live, possibly torn copy of those databases in the appdata snapshot.
while IFS= read -r -d '' file; do
  files+=("$file")
done < <(find "$LATEST" -mindepth 2 -type f ! -path "$LATEST/host-config/*" \
  \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.dump' \) -print0 | sort -z)
if (( ${#files[@]} == 0 )); then
  die "newest backup stamp contains no database dumps: $LATEST"
fi

checksum_lists_file() {
  local wanted="$1" line
  while IFS= read -r line; do
    [[ "${line:0:64}" =~ ^[[:xdigit:]]{64}$ ]] || continue
    [[ "${line:64:2}" == "  " && "${line:66}" == "$wanted" ]] && return 0
  done < "$LATEST/SHA256SUMS"
  return 1
}

for file in "${files[@]}"; do
  relative_path="${file#"$LATEST"/}"
  checksum_lists_file "$relative_path" || \
    die "newest backup stamp checksum manifest omits database dump $relative_path: $LATEST"
done

recovery_files=("$LATEST/secrets.tar.age" "$LATEST/homelab-infra.bundle" "$LATEST/MANIFEST.txt")
if [[ -e "$LATEST/deployment-metadata.tar.gz" ]]; then
  recovery_files+=("$LATEST/deployment-metadata.tar.gz")
fi
while IFS= read -r -d '' file; do
  recovery_files+=("$file")
done < <(find "$LATEST/host-config" -type f -print0)

for file in "${recovery_files[@]}"; do
  relative_path="${file#"$LATEST"/}"
  checksum_lists_file "$relative_path" || \
    die "newest backup stamp checksum manifest omits recovery file $relative_path: $LATEST"
done

(cd "$LATEST" && sha256sum --check --strict --status SHA256SUMS) || \
  die "newest backup stamp failed SHA256SUMS verification: $LATEST"

# Use a Core-specific directory because kopia-immich-hourly.sh owns the
# separate kopia-latest directory. Build the exact stamp set beside STAGING,
# verify it, then replace the previous tree so failures cannot mix generations.
STAGING_PARENT="$(dirname "$STAGING")"
mkdir -p "$STAGING_PARENT"
STAGING_TMP=""
STAGING_OLD=""
cleanup_staging() {
  if [[ -n "$STAGING_TMP" && -d "$STAGING_TMP" ]]; then
    rm -rf -- "$STAGING_TMP"
  fi
  if [[ -n "$STAGING_OLD" && -e "$STAGING_OLD" && ! -e "$STAGING" ]]; then
    mv -- "$STAGING_OLD" "$STAGING"
  fi
}
trap cleanup_staging EXIT

STAGING_TMP="$(mktemp -d "$STAGING_PARENT/.kopia-core-latest.XXXXXX")" || \
  die "could not create temporary staging directory under $STAGING_PARENT"
for file in "${files[@]}"; do
  relative_path="${file#"$LATEST"/}"
  mkdir -p "$STAGING_TMP/$(dirname "$relative_path")"
  cp -a "$file" "$STAGING_TMP/$relative_path"
done
cp -a "$LATEST/secrets.tar.age" "$LATEST/homelab-infra.bundle" \
  "$LATEST/MANIFEST.txt" "$LATEST/SHA256SUMS" "$STAGING_TMP"/
cp -a "$LATEST/host-config" "$STAGING_TMP/"
if [[ -e "$LATEST/deployment-metadata.tar.gz" ]]; then
  cp -a "$LATEST/deployment-metadata.tar.gz" "$STAGING_TMP/"
fi
(cd "$STAGING_TMP" && sha256sum --check --strict --ignore-missing --status SHA256SUMS) || \
  die "staged recovery set failed SHA256SUMS verification: $LATEST"

if [[ -e "$STAGING" || -L "$STAGING" ]]; then
  STAGING_OLD="$STAGING.old.$$"
  [[ ! -e "$STAGING_OLD" && ! -L "$STAGING_OLD" ]] || \
    die "temporary old staging path already exists: $STAGING_OLD"
  mv -- "$STAGING" "$STAGING_OLD" || die "could not move old staging directory aside: $STAGING"
fi
mv -- "$STAGING_TMP" "$STAGING" || die "could not install verified staging directory: $STAGING"
STAGING_TMP=""
if [[ -n "$STAGING_OLD" ]]; then
  rm -rf -- "$STAGING_OLD" || die "could not remove replaced staging directory: $STAGING_OLD"
  STAGING_OLD=""
fi
log "Staging full recovery set from $STAMP_NAME"

$KOPIA --config-file="$CFG" snapshot create /srv/homelab/appdata
$KOPIA --config-file="$CFG" snapshot create "$STAGING"
$KOPIA --config-file="$CFG" snapshot create /root/.config/porkbun.env
