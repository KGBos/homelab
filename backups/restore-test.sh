#!/usr/bin/env bash
# Restore one app's durable backup into disposable, isolated test state.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BACKUP_ROOT="${HL_BACKUP_ROOT:-${BACKUP_ROOT:-/srv/data/homelab/backups/automated}}"
# Stamps written before #725 stay on the old root and remain valid restore
# sources until the new root holds a complete stamp; the auto-selection scans
# both roots.
LEGACY_BACKUP_ROOT="${HL_LEGACY_BACKUP_ROOT:-/srv/homelab/backups/automated}"
APP="${1:-}"
STAMP_DIR="${2:-}"
EXTRACT_ROOT=""
RESTORE_ROOT=""
RESTORE_CONTAINER=""

usage() {
  echo 'Usage: backups/restore-test.sh <app> [stamp-directory]' >&2
  echo 'Supported durable-state apps: actual-budget, ai-routing, beszel, dograh,' >&2
  echo '  home-assistant, homebox, mealie, immich, open-webui, paperless,' >&2
  echo '  servarr, speedtest-tracker, uptime-kuma, vaultwarden' >&2
}

cleanup() {
  if [[ -n "$RESTORE_CONTAINER" ]]; then
    docker rm -f "$RESTORE_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [[ -n "$EXTRACT_ROOT" ]]; then
    rm -rf -- "$EXTRACT_ROOT"
  fi
  if [[ -n "$RESTORE_ROOT" ]]; then
    rm -rf -- "$RESTORE_ROOT"
  fi
}
trap cleanup EXIT

[[ -n "$APP" ]] || { usage; exit 2; }

if [[ -z "$STAMP_DIR" ]]; then
  # shellcheck source=../scripts/lib/stamp-contract.sh
  source "$ROOT/scripts/lib/stamp-contract.sh"
  STAMP_DIR="$(stamp_contract_latest_recovery_candidate "$BACKUP_ROOT" "$LEGACY_BACKUP_ROOT")"
fi
[[ -d "$STAMP_DIR" ]] || { echo "Backup stamp not found: ${STAMP_DIR:-$BACKUP_ROOT}" >&2; exit 1; }

sqlite_sources=()
postgres_dump=""
case "$APP" in
  actual-budget)
    while IFS= read -r -d '' source; do sqlite_sources+=("$source"); done < <(
      find "$STAMP_DIR/actual-budget" -type f \( -name '*.db' -o -name '*.sqlite' \) -print0 2>/dev/null
    )
    ;;
  beszel) sqlite_sources=("$STAMP_DIR/beszel-data.db") ;;
  home-assistant) sqlite_sources=("$STAMP_DIR/home-assistant-v2.db") ;;
  homebox) sqlite_sources=("$STAMP_DIR/homebox/homebox.db") ;;
  mealie)
    [[ -s "$STAMP_DIR/mealie-appdata.tar.gz" ]] || {
      echo "Missing Mealie appdata backup: mealie-appdata.tar.gz" >&2
      exit 1
    }
    sqlite_sources=("$STAMP_DIR/mealie/mealie.db")
    ;;
  open-webui) sqlite_sources=("$STAMP_DIR/open-webui.db") ;;
  speedtest-tracker) sqlite_sources=("$STAMP_DIR/speedtest-tracker/database.sqlite") ;;
  uptime-kuma) sqlite_sources=("$STAMP_DIR/uptime-kuma/kuma.db") ;;
  vaultwarden) sqlite_sources=("$STAMP_DIR/vaultwarden/db.sqlite3") ;;
  servarr)
    EXTRACT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hl-restore-extract.XXXXXX")"
    while IFS= read -r entry; do
      case "$entry" in
        /*|../*|*/../*|..)
          echo "Unsafe path in Servarr backup archive: $entry" >&2
          exit 1
          ;;
      esac
    done < <(tar -tzf "$STAMP_DIR/servarr-apps.tar.gz")
    # servarr-apps.tar.gz is credential-bearing (Arr ApiKey, Seerr settings).
    # Stamp policy still requires every .tar.gz at 0600; this path checks the
    # Servarr archive specifically because restore-test may run on a partial
    # fixture that only contains that file.
    perms="$(stat -c %a "$STAMP_DIR/servarr-apps.tar.gz" 2>/dev/null || stat -f %A "$STAMP_DIR/servarr-apps.tar.gz")"
    # Normalize to last 3 digits for BSD stat.
    perms="${perms##* }"
    [[ "$perms" == "600" || "$perms" == "0600" ]] || {
      echo "Servarr archive has unsafe permissions: $perms (expected 0600)" >&2
      exit 1
    }
    # Capture the member listing before matching. `tar -tzf ... | grep -q ...`
    # lets GNU tar die on SIGPIPE ("tar: stdout: write error") the moment grep
    # exits at its first match; under `set -o pipefail` that turns a match into
    # a failed pipeline, so this guard would silently never fire on Linux.
    # bsdtar (macOS) tolerates the EPIPE, which is why it looked fine locally.
    servarr_listing="$(tar -tzf "$STAMP_DIR/servarr-apps.tar.gz")" || {
      echo "Servarr archive is unreadable: servarr-apps.tar.gz" >&2
      exit 1
    }
    if grep -Eq '(/logs/|/cache/|/Backups/|/MediaCover/|metadata/|SQLiteBackups|\\.corrupt)' <<<"$servarr_listing"; then
      echo "Servarr archive contains excluded logs/cache/bulk media" >&2
      exit 1
    fi
    tar -xzf "$STAMP_DIR/servarr-apps.tar.gz" -C "$EXTRACT_ROOT"
    while IFS= read -r -d '' source; do sqlite_sources+=("$source"); done < <(
      find "$EXTRACT_ROOT" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0
    )
    # Isolated restore must retain API/config identity when present: validate
    # that companion configs, if archived, are syntactically intact. These are
    # optional per host but must be valid when present.
    while IFS= read -r -d '' cfg; do
      case "$cfg" in
        *.xml)
          python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$cfg" 2>/dev/null || {
            echo "Invalid XML in Servarr archive: ${cfg#"$EXTRACT_ROOT"/}" >&2
            exit 1
          }
          ;;
        *.json)
          python3 -c 'import sys, json; json.load(open(sys.argv[1]))' "$cfg" 2>/dev/null || {
            echo "Invalid JSON in Servarr archive: ${cfg#"$EXTRACT_ROOT"/}" >&2
            exit 1
          }
          ;;
        *.yaml|*.yml)
          [[ -s "$cfg" ]] || {
            echo "Empty YAML in Servarr archive: ${cfg#"$EXTRACT_ROOT"/}" >&2
            exit 1
          }
          ;;
      esac
    done < <(find "$EXTRACT_ROOT" -type f \( -name 'config.xml' -o -name 'settings.json' -o -name 'config.yaml' -o -name 'config.ini' -o -name 'recyclarr.yml' -o -name 'recyclarr.yaml' -o -name 'recyclarr.json' -o -name 'system.xml' -o -name 'encoding.xml' -o -name 'migrations.xml' \) -print0 2>/dev/null)
    ;;
  ai-routing) postgres_dump="$STAMP_DIR/litellm-postgres.dump" ;;
  dograh) postgres_dump="$STAMP_DIR/dograh-postgres.dump" ;;
  immich) postgres_dump="$STAMP_DIR/immich-postgres.dump" ;;
  paperless) postgres_dump="$STAMP_DIR/paperless-postgres.dump" ;;
  *)
    echo "unsupported restore-test app: $APP" >&2
    exit 2
    ;;
esac

if ((${#sqlite_sources[@]} > 0)); then
  [[ -z "$postgres_dump" ]] || { echo "internal restore-test mapping error: $APP" >&2; exit 1; }
  RESTORE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/hl-restore-test.XXXXXX")"
  for source in "${sqlite_sources[@]}"; do
    if [[ -n "$EXTRACT_ROOT" && "$source" == "$EXTRACT_ROOT"/* ]]; then
      relative="${source#"$EXTRACT_ROOT"/}"
    else
      relative="${source#"$STAMP_DIR"/}"
    fi
    [[ -f "$source" ]] || { echo "Missing SQLite backup for $APP: $relative" >&2; exit 1; }
    case "$relative" in
      /*|../*|*/../*|..)
        echo "Unsafe SQLite restore path: $relative" >&2
        exit 1
        ;;
    esac
    target="$RESTORE_ROOT/$relative"
    [[ "$source" != "$target" ]] || {
      echo "internal restore-test error: restore target matches source for $relative" >&2
      exit 1
    }
    mkdir -p "$(dirname "$target")"
    : >"$target"
    chmod 0600 "$target"
    sqlite3 "$source" ".backup '$target'"
    [[ "$(sqlite3 "$target" 'PRAGMA integrity_check;')" == ok ]] || {
      echo "SQLite restore failed: $relative" >&2
      exit 1
    }
    echo "SQLite restore passed: $relative"
  done
elif [[ -n "$postgres_dump" ]]; then
  [[ -s "$postgres_dump" ]] || { echo "Missing PostgreSQL backup for $APP: $(basename "$postgres_dump")" >&2; exit 1; }
  image_file="${postgres_dump}.image"
  [[ -s "$image_file" ]] || { echo "Missing PostgreSQL image metadata for $APP: $(basename "$image_file")" >&2; exit 1; }
  image="$(head -n 1 "$image_file")"
  [[ -n "$image" && "$image" != *[[:space:]]* ]] || { echo "Invalid PostgreSQL image metadata for $APP" >&2; exit 1; }
  RESTORE_CONTAINER="hl-restore-test-${APP}-${$}-${RANDOM}"
  docker image inspect "$image" >/dev/null
  docker run --detach --rm --pull=never --network none \
    --name "$RESTORE_CONTAINER" --tmpfs /var/lib/postgresql \
    --env POSTGRES_HOST_AUTH_METHOD=trust "$image" >/dev/null
  for attempt in {1..60}; do
    if docker exec "$RESTORE_CONTAINER" pg_isready -U postgres >/dev/null 2>&1; then break; fi
    sleep 1
  done
  docker exec "$RESTORE_CONTAINER" pg_isready -U postgres >/dev/null
  for attempt in {1..30}; do
    if docker exec "$RESTORE_CONTAINER" createdb -U postgres restore_check >/dev/null 2>&1; then break; fi
    sleep 1
  done
  docker exec "$RESTORE_CONTAINER" psql -U postgres -d restore_check -c 'SELECT 1' >/dev/null
  docker exec -i "$RESTORE_CONTAINER" pg_restore -U postgres -d restore_check \
    --exit-on-error --no-owner --no-privileges <"$postgres_dump"
  docker rm -f "$RESTORE_CONTAINER" >/dev/null
  RESTORE_CONTAINER=""
  echo "PostgreSQL restore passed: $(basename "$postgres_dump")"
else
  echo "No database backup found for $APP in $(basename "$STAMP_DIR")" >&2
  exit 1
fi

echo "Restore test passed: $APP"
