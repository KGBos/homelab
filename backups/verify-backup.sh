#!/usr/bin/env bash
# Validate a backup stamp without modifying live application data.
set -euo pipefail

RESTORE_CONTAINER=""
VERIFY_SCRATCH=""
cleanup() {
  if [[ -n "$RESTORE_CONTAINER" ]]; then
    docker rm -f "$RESTORE_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [[ -n "$VERIFY_SCRATCH" ]]; then
    rm -rf -- "$VERIFY_SCRATCH"
  fi
}
trap cleanup EXIT

for command_name in git pg_restore sha256sum sqlite3 tar; do
  command -v "$command_name" >/dev/null || {
    echo "Missing required command: $command_name" >&2
    exit 1
  }
done

# shellcheck source=../scripts/lib/stamp-contract.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/lib/stamp-contract.sh"

BACKUP_ROOT="${BACKUP_ROOT:-/srv/data/homelab/backups/automated}"
# Stamps written before #725 stay on the old root and remain valid restore
# sources until the new root holds a complete stamp; the auto-selection scans
# both roots.
LEGACY_BACKUP_ROOT="${HL_LEGACY_BACKUP_ROOT:-/srv/homelab/backups/automated}"
INFRA_ROOT="${INFRA_ROOT:-/srv/homelab/infra}"
DEEP_RESTORE=0
if [[ "${1:-}" == "--restore-postgres" ]]; then
  DEEP_RESTORE=1
  shift
fi
STAMP_DIR="${1:-}"
if [[ -z "$STAMP_DIR" ]]; then
  STAMP_DIR="$(stamp_contract_latest_recovery_candidate "$BACKUP_ROOT" "$LEGACY_BACKUP_ROOT")"
fi
[[ -d "$STAMP_DIR" ]] || { echo "Backup stamp not found: $STAMP_DIR" >&2; exit 1; }
# The encrypted secrets archive is a mandatory recovery artifact. Never report a
# degraded stamp (one that lacks it) as verified.
[[ -s "$STAMP_DIR/secrets.tar.age" ]] || {
  echo "Backup stamp is incomplete (missing secrets.tar.age): $STAMP_DIR" >&2
  exit 1
}

echo "Verifying $STAMP_DIR"
(cd "$STAMP_DIR" && sha256sum --check SHA256SUMS)

while IFS= read -r -d '' database; do
  result="$(sqlite3 "$database" 'PRAGMA quick_check;')"
  [[ "$result" == ok ]] || { echo "SQLite check failed: $database" >&2; exit 1; }
done < <(find "$STAMP_DIR" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)

# Required SQLite artifacts (issue #434). homelab-backup.sh records every
# mandatory SQLite database it dumped, and every documented skip, in
# MANIFEST.txt. A stamp whose manifest declares a required artifact that is
# missing, empty, or unreadable must not verify: a passing hash check alone
# does not prove the stamp can restore a deployed app.
#
# An entry whose artifact lives *inside* an appdata archive (Pi-hole keeps its
# consistent database copies in pihole-appdata.tar.gz, issue #437) is recorded
# as `<archive>::<member>` instead of a path relative to the stamp.
is_unsafe_relative_path() { stamp_contract_is_unsafe_relative_path "$1"; }

# Independent artifact expectation (issue #527). MANIFEST.txt and SHA256SUMS are
# written by the same backup run that produced the stamp, so on their own they
# prove only internal consistency: a stamp built wrong passes as long as it
# agrees with itself. backups/required-artifacts.txt is owned by the repository,
# not by the stamp, and names the artifacts every complete stamp must hold
# regardless of which apps are deployed. This check is read-only. The validator
# lives in scripts/lib/stamp-contract.sh so deploy reuse cannot drift from it.
REQUIRED_ARTIFACTS_FILE="${REQUIRED_ARTIFACTS_FILE:-$(dirname "${BASH_SOURCE[0]}")/required-artifacts.txt}"
stamp_contract_has_required_artifacts "$STAMP_DIR" "$REQUIRED_ARTIFACTS_FILE" || exit 1
contract_required="$STAMP_CONTRACT_REQUIRED_COUNT"

verify_archive_sqlite_member() {
  local archive="$1" member="$2" target extracted result
  [[ -s "$STAMP_DIR/$archive" ]] || {
    echo "Backup stamp is missing a required artifact declared in MANIFEST.txt: $archive (which holds $member)" >&2
    return 1
  }
  if [[ -z "$VERIFY_SCRATCH" ]]; then
    VERIFY_SCRATCH="$(mktemp -d)"
  fi
  target="$VERIFY_SCRATCH/$archive"
  rm -rf -- "$target"
  mkdir -p -- "$target"
  tar -xzf "$STAMP_DIR/$archive" -C "$target" -- "$member" 2>/dev/null || {
    echo "Backup archive $archive does not hold the required artifact: $member" >&2
    return 1
  }
  extracted="$target/$member"
  [[ -s "$extracted" ]] || {
    echo "Backup archive $archive holds an empty or unreadable required artifact: $member" >&2
    return 1
  }
  result="$(sqlite3 "$extracted" 'PRAGMA quick_check;')"
  [[ "$result" == ok ]] || {
    echo "SQLite check failed: $archive::$member" >&2
    return 1
  }
}

if [[ -f "$STAMP_DIR/MANIFEST.txt" ]]; then
  while IFS='|' read -r manifest_label relative; do
    if [[ -z "$manifest_label" || -z "$relative" ]]; then
      echo "Malformed required-artifact manifest entry: ${manifest_label:-<empty>}" >&2
      exit 1
    fi
    case "$relative" in
      *::*)
        archive="${relative%%::*}"
        member="${relative#*::}"
        if is_unsafe_relative_path "$archive" || is_unsafe_relative_path "$member"; then
          echo "Unsafe required-artifact path in MANIFEST.txt: $relative" >&2
          exit 1
        fi
        verify_archive_sqlite_member "$archive" "$member" || exit 1
        continue
        ;;
    esac
    if is_unsafe_relative_path "$relative"; then
      echo "Unsafe required-artifact path in MANIFEST.txt: $relative" >&2
      exit 1
    fi
    artifact="$STAMP_DIR/$relative"
    [[ -s "$artifact" ]] || {
      echo "Backup stamp is missing a required artifact declared in MANIFEST.txt: $relative" >&2
      exit 1
    }
    result="$(sqlite3 "$artifact" 'PRAGMA quick_check;')"
    [[ "$result" == ok ]] || { echo "SQLite check failed: $relative" >&2; exit 1; }
  done < <(sed -n -e 's/^sqlite_required=//p' -e 's/^sqlite_optional=//p' "$STAMP_DIR/MANIFEST.txt")
fi

# Deployed-app artifact pairing: a stamp that archived an app's remaining files
# must also hold that app's mandatory SQLite database. This catches omission
# even in a stamp whose manifest predates the required-artifact contract, and it
# names Vaultwarden and Uptime Kuma explicitly.
require_artifact_pair() {
  local marker="$1" artifact="$2" label="$3"
  [[ -e "$STAMP_DIR/$marker" ]] || return 0
  [[ -s "$STAMP_DIR/$artifact" ]] || {
    echo "Backup stamp has $marker but is missing the $label database: $artifact" >&2
    exit 1
  }
}
require_artifact_pair vaultwarden-files.tar.gz vaultwarden/db.sqlite3 Vaultwarden
require_artifact_pair uptime-kuma-files.tar.gz uptime-kuma/kuma.db 'Uptime Kuma'
require_artifact_pair homebox-files.tar.gz homebox/homebox.db Homebox
require_artifact_pair mealie-appdata.tar.gz mealie/mealie.db Mealie
require_artifact_pair speedtest-tracker-appdata.tar.gz speedtest-tracker/database.sqlite 'Speedtest Tracker'
if [[ -d "$STAMP_DIR/actual-budget" ]]; then
  [[ -s "$STAMP_DIR/actual-budget/server-files/account.sqlite" ]] || {
    echo 'Backup stamp has actual-budget/ but is missing the Actual Budget database: actual-budget/server-files/account.sqlite' >&2
    exit 1
  }
fi
# Pi-hole's recovery point is one appdata archive whose databases live inside
# it. A stamp that archived the tree must hold both mandatory members, and must
# not hold raw SQLite write sidecars: a -wal/-shm member means the archive was
# captured from a live database instead of SQLite's online backup (issue #437).
# The manifest check above additionally verifies the members' contents.
if [[ -e "$STAMP_DIR/pihole-appdata.tar.gz" ]]; then
  pihole_members="$(tar -tzf "$STAMP_DIR/pihole-appdata.tar.gz")" || {
    echo 'Pi-hole appdata archive is unreadable: pihole-appdata.tar.gz' >&2
    exit 1
  }
  for member in pihole/gravity.db pihole/pihole-FTL.db; do
    grep -Fqx "$member" <<<"$pihole_members" || {
      echo "Backup stamp has pihole-appdata.tar.gz but is missing its required database: $member" >&2
      exit 1
    }
  done
  if grep -Eq '(^|/)[^/]+-(wal|shm|journal)$' <<<"$pihole_members"; then
    echo 'Pi-hole appdata archive holds raw SQLite sidecars; the snapshot bypassed the consistent-capture rule' >&2
    exit 1
  fi
fi

for dump in "$STAMP_DIR"/*-postgres.dump; do
  [[ -e "$dump" ]] || continue
  pg_restore --list "$dump" >/dev/null
done

restore_postgres_dump() {
  local dump="$1" image_file="${1}.image"
  local container="hl-restore-check-${$}-${RANDOM}"
  [[ -s "$image_file" ]] || { echo "Missing image metadata: $image_file" >&2; return 1; }
  local image
  image="$(<"$image_file")"
  RESTORE_CONTAINER="$container"

  docker image inspect "$image" >/dev/null
  # Postgres 18+ official images refuse a direct mount on
  # /var/lib/postgresql/data; mount the parent so major-version subdirs work
  # and older images still get a writable data directory underneath.
  docker run --detach --rm --pull=never --network none \
    --name "$container" --tmpfs /var/lib/postgresql \
    --env POSTGRES_HOST_AUTH_METHOD=trust "$image" >/dev/null
  local attempt
  for attempt in {1..60}; do
    if docker exec "$container" pg_isready -U postgres >/dev/null 2>&1; then break; fi
    sleep 1
  done
  docker exec "$container" pg_isready -U postgres >/dev/null
  # The official image briefly exposes its bootstrap server, stops it, then
  # starts the final server. Retry database creation across that handoff.
  for attempt in {1..30}; do
    if docker exec "$container" createdb -U postgres restore_check >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  docker exec "$container" psql -U postgres -d restore_check -c 'SELECT 1' >/dev/null
  docker exec -i "$container" pg_restore -U postgres -d restore_check \
    --exit-on-error --no-owner --no-privileges <"$dump"
  docker rm -f "$container" >/dev/null
  RESTORE_CONTAINER=""
  echo "Deep restore passed: $(basename "$dump")"
}

if (( DEEP_RESTORE )); then
  command -v docker >/dev/null || { echo "docker is required for deep restore" >&2; exit 1; }
  for dump in "$STAMP_DIR"/*-postgres.dump; do
    [[ -e "$dump" ]] || continue
    restore_postgres_dump "$dump"
  done
fi

for archive in "$STAMP_DIR"/*.tar.gz; do
  [[ -e "$archive" ]] || continue
  tar -tzf "$archive" >/dev/null
  # Stamp-wide policy: every .tar.gz is mode 0600. homelab-backup.sh chmods
  # each archive as it is written and then `find "$DEST" -type f -exec chmod
  # 0600 {} +`. Appdata tarballs (Servarr, qBittorrent, Vaultwarden, Pi-hole,
  # Home Assistant, and the rest) routinely contain API keys, tokens, or
  # session cookies, so this check is not limited to a named "credential"
  # subset.
  perms="$(stat -c %a "$archive" 2>/dev/null || stat -f %A "$archive")"
  perms="${perms##* }"
  if [[ "$perms" != "600" && "$perms" != "0600" ]]; then
    echo "Archive has unsafe permissions: $(basename "$archive") $perms (expected 0600)" >&2
    exit 1
  fi
done

if [[ -f "$STAMP_DIR/servarr-apps.tar.gz" ]]; then
  # Read the listing once: piping it into `grep -q` makes GNU tar exit on
  # SIGPIPE, and `set -o pipefail` would then let an excluded-content match slip
  # through undetected (issue #437 follow-up; bsdtar hides it on macOS).
  servarr_members="$(tar -tzf "$STAMP_DIR/servarr-apps.tar.gz")" || {
    echo 'Servarr archive is unreadable: servarr-apps.tar.gz' >&2
    exit 1
  }
  if grep -Eq '(/logs/|/cache/|/Backups/|/MediaCover/|metadata/|SQLiteBackups|\\.corrupt)' <<<"$servarr_members"; then
    echo "Servarr archive contains excluded logs/cache/bulk media" >&2
    exit 1
  fi
  # SQLite integrity is already checked via the generic *.db scan above,
  # but also validate that companion configs, when present, are intact.
  tmp_extract="$(mktemp -d)"
  tar -xzf "$STAMP_DIR/servarr-apps.tar.gz" -C "$tmp_extract"
  while IFS= read -r -d '' cfg; do
    python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$cfg" 2>/dev/null || {
      echo "Servarr archive contains invalid config.xml: ${cfg#"$tmp_extract"/}" >&2
      rm -rf "$tmp_extract"
      exit 1
    }
  done < <(find "$tmp_extract" -type f -name 'config.xml' -print0 2>/dev/null)
  while IFS= read -r -d '' cfg; do
    python3 -c 'import sys, json; json.load(open(sys.argv[1]))' "$cfg" 2>/dev/null || {
      echo "Servarr archive contains invalid settings.json: ${cfg#"$tmp_extract"/}" >&2
      rm -rf "$tmp_extract"
      exit 1
    }
  done < <(find "$tmp_extract" -type f -name 'settings.json' -print0 2>/dev/null)
  rm -rf "$tmp_extract"
fi

if [[ -e "$STAMP_DIR/decypharr-state.tar.age" || -e "$STAMP_DIR/decypharr-state.manifest" ]]; then
  [[ -s "$STAMP_DIR/decypharr-state.tar.age" ]] || {
    echo 'Decypharr encrypted state archive is missing or empty' >&2
    exit 1
  }
  [[ -s "$STAMP_DIR/decypharr-state.manifest" ]] || {
    echo 'Decypharr state manifest is missing or empty' >&2
    exit 1
  }
  grep -Fqx 'config.json' "$STAMP_DIR/decypharr-state.manifest" || {
    echo 'Decypharr state manifest does not contain config.json' >&2
    exit 1
  }
  if grep -Eq '^(cache|downloads)(/|$)' "$STAMP_DIR/decypharr-state.manifest"; then
    echo 'Decypharr state manifest contains excluded cache or bulk-download data' >&2
    exit 1
  fi
fi

if [[ -f "$STAMP_DIR/homelab-infra.bundle" ]]; then
  git --git-dir="$INFRA_ROOT/.git" bundle verify "$STAMP_DIR/homelab-infra.bundle" >/dev/null
fi

if [[ -f "$STAMP_DIR/secrets.tar.age" ]]; then
  echo "Encrypted secrets archive present; decrypt-test it on the recovery device."
fi
echo "Backup verification passed."
echo "  Internal consistency: SHA256SUMS match, SQLite quick_check ok, archives readable."
echo "  Contract coverage: every artifact required by $(basename "$REQUIRED_ARTIFACTS_FILE") is present (${contract_required} checked)."
echo "  This is a structural check of the stamp; it is not restore evidence. Restore proof belongs in backups/DRILLS.md."
