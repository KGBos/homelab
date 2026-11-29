#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

fixture="$(mktemp -d)"
cleanup() { rm -rf "$fixture"; }
trap cleanup EXIT

stamp="$fixture/backups/20260829-050000"
mkdir -p "$stamp/homebox" "$stamp/mealie" "$fixture/mealie-pack" "$fixture/bin"
touch "$stamp/secrets.tar.age"
sqlite3 "$stamp/homebox/homebox.db" \
  'CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO items(name) VALUES ("fixture");'
sqlite3 "$stamp/mealie/mealie.db" \
  'CREATE TABLE recipes (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO recipes(name) VALUES ("fixture");'
printf 'fixture asset\n' >"$fixture/mealie-pack/recipe-image.txt"
tar -czf "$stamp/mealie-appdata.tar.gz" -C "$fixture/mealie-pack" .

cat >"$fixture/bin/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-n" ]]; then shift; fi
exec "$@"
EOF

cat >"$fixture/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${FAKE_DOCKER_LOG:?}"
case "${1:-}" in
  image)
    exit 0
    ;;
  run)
    exit 0
    ;;
  exec)
    case "${*: -1}" in
      'SELECT 1') exit 0 ;;
      'SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname NOT IN ('"'"'pg_catalog'"'"','"'"'information_schema'"'"')') printf '1\n' ;;
    esac
    exit 0
    ;;
  rm)
    exit 0
    ;;
  *)
    echo "unexpected fake docker command: $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$fixture/bin"/*

{
  printf '#!/usr/bin/env bash\nREAL_SQLITE3=%q\n' "$(command -v sqlite3)"
  cat <<'EOF'
if [[ "${2:-}" == .backup* ]]; then
  target="${2#.backup }"
  target="${target#\'}"
  target="${target%\'}"
  if [[ "$1" == "$target" ]]; then
    echo "sqlite3 .backup would overwrite source: $1" >&2
    exit 1
  fi
fi
exec "$REAL_SQLITE3" "$@"
EOF
} >"$fixture/bin/sqlite3"
chmod +x "$fixture/bin/sqlite3"

out="$(
  PATH="$fixture/bin:$PATH" \
    HL_BACKUP_ROOT="$fixture/backups" \
    "$ROOT/scripts/backup" restore-test homebox 2>&1
)"
grep -Fq 'SQLite restore passed: homebox/homebox.db' <<<"$out"
grep -Fq 'Restore test passed: homebox' <<<"$out"

out="$(
  PATH="$fixture/bin:$PATH" \
    HL_BACKUP_ROOT="$fixture/backups" \
    "$ROOT/scripts/backup" restore-test mealie 2>&1
)"
grep -Fq 'SQLite restore passed: mealie/mealie.db' <<<"$out"
grep -Fq 'Restore test passed: mealie' <<<"$out"

# BACKUP_ROOT is accepted when HL_BACKUP_ROOT is unset (same default chain as
# verify-backup.sh, with HL_BACKUP_ROOT taking precedence).
out="$(
  PATH="$fixture/bin:$PATH" \
    env -u HL_BACKUP_ROOT \
    BACKUP_ROOT="$fixture/backups" \
    "$ROOT/scripts/backup" restore-test homebox 2>&1
)"
grep -Fq 'SQLite restore passed: homebox/homebox.db' <<<"$out"
grep -Fq 'Restore test passed: homebox' <<<"$out"

mkdir -p "$fixture/servarr-pack/radarr"
sqlite3 "$fixture/servarr-pack/radarr/radarr.db" \
  'CREATE TABLE movies (id INTEGER PRIMARY KEY, title TEXT); INSERT INTO movies(title) VALUES ("fixture");'
tar -czf "$stamp/servarr-apps.tar.gz" -C "$fixture/servarr-pack" radarr
chmod 0600 "$stamp/servarr-apps.tar.gz"
out="$(
  PATH="$fixture/bin:$PATH" \
    HL_BACKUP_ROOT="$fixture/backups" \
    "$ROOT/scripts/backup" restore-test servarr 2>&1
)"
grep -Fq 'SQLite restore passed: radarr/radarr.db' <<<"$out"
grep -Fq 'Restore test passed: servarr' <<<"$out"
if grep -E 'SQLite restore (passed|failed): /' <<<"$out"; then
  echo 'servarr restore-test logged an absolute path' >&2
  exit 1
fi

# --- Servarr archive with excluded content must fail the drill closed -------
# Issue #450: the excluded-content guard must actually fire on Linux (GNU tar).
# The violating member is listed first and followed by enough filler members
# that GNU tar still has listing bytes left to write when a short-circuiting
# reader exits; pre-fix (`tar -tzf ... | grep -Eq ...` under `set -o pipefail`)
# tar dies on SIGPIPE and the guard silently never fires.
dirty_stamp="$fixture/backups/20260829-040000"
dirty_root="$fixture/servarr-dirty"
dirty_fill="$fixture/servarr-dirty-fill/data"
mkdir -p "$dirty_stamp" "$dirty_root/radarr/logs" "$dirty_fill"
touch "$dirty_stamp/secrets.tar.age"
printf 'log\n' >"$dirty_root/radarr/logs/app.log"
for i in $(seq 1 3000); do printf 'filler\n' >"$dirty_fill/member-$i.torrent"; done
tar -cf "$fixture/servarr-dirty.tar" -C "$dirty_root" radarr/logs/app.log
tar -rf "$fixture/servarr-dirty.tar" -C "$dirty_fill" .
gzip -c "$fixture/servarr-dirty.tar" >"$dirty_stamp/servarr-apps.tar.gz"
rm -f "$fixture/servarr-dirty.tar"
chmod 0600 "$dirty_stamp/servarr-apps.tar.gz"
set +e
dirty_out="$(
  PATH="$fixture/bin:$PATH" \
    HL_BACKUP_ROOT="$fixture/backups" \
    "$ROOT/scripts/backup" restore-test servarr "$dirty_stamp" 2>&1
)"
dirty_code=$?
set -e
[[ "$dirty_code" -ne 0 ]] || {
  echo 'servarr restore-test accepted an archive holding excluded logs' >&2
  echo "$dirty_out" >&2
  exit 1
}
grep -Fq 'Servarr archive contains excluded logs/cache/bulk media' <<<"$dirty_out" || {
  echo 'servarr restore-test did not report the excluded archive content' >&2
  echo "$dirty_out" >&2
  exit 1
}

printf 'fixture-postgres-dump\n' >"$stamp/paperless-postgres.dump"
printf 'postgres:18-alpine\n' >"$stamp/paperless-postgres.dump.image"
docker_log="$fixture/docker.log"
out="$(
  PATH="$fixture/bin:$PATH" \
    FAKE_DOCKER_LOG="$docker_log" \
    HL_BACKUP_ROOT="$fixture/backups" \
    "$ROOT/scripts/backup" restore-test paperless 2>&1
)"
grep -Fq 'PostgreSQL restore passed: paperless-postgres.dump' <<<"$out"
grep -Fq 'Restore test passed: paperless' <<<"$out"
grep -Fq -- '--network none' "$docker_log"
grep -Fq 'pg_restore' "$docker_log"
if grep -Eq -- '(/srv/homelab/appdata|--mount|-v )' "$docker_log"; then
  echo 'restore test unexpectedly mounted live state' >&2
  exit 1
fi

# Comprehensive Servarr allowlist fixture: databases + essential configs,
# excluding logs/cache/bulk media. Verifies that isolated restore retains
# API/config identity and that all required members survive SQLite checks.
servarr_complete_stamp="$fixture/backups/20260829-070000"
mkdir -p "$servarr_complete_stamp"
touch "$servarr_complete_stamp/secrets.tar.age"
mkdir -p "$fixture/servarr-full/radarr" "$fixture/servarr-full/sonarr" "$fixture/servarr-full/prowlarr" \
  "$fixture/servarr-full/jellyfin/data" "$fixture/servarr-full/jellyfin/config" \
  "$fixture/servarr-full/seerr/db" "$fixture/servarr-full/bazarr/db" "$fixture/servarr-full/bazarr/config" \
  "$fixture/servarr-full/scraparr" "$fixture/servarr-full/recyclarr" "$fixture/servarr-full/maintainerr"
for app in radarr sonarr prowlarr; do
  sqlite3 "$fixture/servarr-full/$app/$app.db" \
    'CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t(v) VALUES ("ok");'
  printf '<Config><ApiKey>fixture-%s-key</ApiKey><Port>7878</Port></Config>\n' "$app" >"$fixture/servarr-full/$app/config.xml"
done
sqlite3 "$fixture/servarr-full/jellyfin/data/jellyfin.db" \
  'CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t(id) VALUES (1);'
printf '<System><ServerName>fixture</ServerName></System>\n' >"$fixture/servarr-full/jellyfin/config/system.xml"
sqlite3 "$fixture/servarr-full/seerr/db/db.sqlite3" \
  'CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t(id) VALUES (1);'
printf '{"main":{"apiKey":"fixture-seerr-key","applicationUrl":"https://example"},"jellyfin":{"ip":"jellyfin"}}' >"$fixture/servarr-full/seerr/settings.json"
sqlite3 "$fixture/servarr-full/bazarr/db/bazarr.db" \
  'CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t(id) VALUES (1);'
printf 'sonarr:\n  ip: sonarr\nradarr:\n  ip: radarr\n' >"$fixture/servarr-full/bazarr/config/config.yaml"
sqlite3 "$fixture/servarr-full/maintainerr/maintainerr.sqlite" \
  'CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t(id) VALUES (1);'
printf 'scraparr:\n  logLevel: info\n' >"$fixture/servarr-full/scraparr/config.yaml"
printf 'radarr:\n  api_key: fixture\n' >"$fixture/servarr-full/recyclarr/recyclarr.yml"
mkdir -p "$fixture/servarr-full/radarr/logs" "$fixture/servarr-full/jellyfin/metadata" "$fixture/servarr-full/jellyfin/cache"
printf 'log\n' >"$fixture/servarr-full/radarr/logs/app.log"
printf 'cache\n' >"$fixture/servarr-full/jellyfin/cache/foo"
mkdir -p "$fixture/servarr-full/jellyfin/data/data/SQLiteBackups"
printf 'backup\n' >"$fixture/servarr-full/jellyfin/data/data/SQLiteBackups/backup.db"
tar -czf "$servarr_complete_stamp/servarr-apps.tar.gz" -C "$fixture/servarr-full" \
  --exclude='radarr/logs/**' --exclude='jellyfin/metadata/**' --exclude='jellyfin/cache/**' \
  --exclude='jellyfin/data/data/SQLiteBackups/**' \
  radarr/radarr.db radarr/config.xml \
  sonarr/sonarr.db sonarr/config.xml \
  prowlarr/prowlarr.db prowlarr/config.xml \
  jellyfin/data/jellyfin.db jellyfin/config/system.xml \
  seerr/db/db.sqlite3 seerr/settings.json \
  bazarr/db/bazarr.db bazarr/config/config.yaml \
  maintainerr/maintainerr.sqlite \
  scraparr/config.yaml \
  recyclarr/recyclarr.yml
chmod 0600 "$servarr_complete_stamp/servarr-apps.tar.gz"
printf 'dummy\n' >"$servarr_complete_stamp/dummy.txt"
( cd "$servarr_complete_stamp" && find . -type f ! -name SHA256SUMS -exec sha256sum {} \; | sed 's#  ./#  #' | sort > SHA256SUMS )
git --git-dir="$ROOT/.git" bundle create "$servarr_complete_stamp/homelab-infra.bundle" --all >/dev/null 2>&1 || touch "$servarr_complete_stamp/homelab-infra.bundle"
members="$(tar -tzf "$servarr_complete_stamp/servarr-apps.tar.gz" | sort)"
for required in \
  "radarr/radarr.db" "radarr/config.xml" \
  "sonarr/sonarr.db" "sonarr/config.xml" \
  "prowlarr/prowlarr.db" "prowlarr/config.xml" \
  "jellyfin/data/jellyfin.db" "jellyfin/config/system.xml" \
  "seerr/db/db.sqlite3" "seerr/settings.json" \
  "bazarr/db/bazarr.db" "bazarr/config/config.yaml" \
  "maintainerr/maintainerr.sqlite" \
  "scraparr/config.yaml" \
  "recyclarr/recyclarr.yml"; do
  grep -Fqx "$required" <<<"$members" || {
    echo "Missing required Servarr member in fixture archive: $required" >&2
    echo "Members: $members" >&2
    exit 1
  }
done
if grep -Eq '(/logs/|/cache/|metadata/|SQLiteBackups)' <<<"$members"; then
  echo "Fixture archive contains excluded bulk/cache/logs" >&2
  exit 1
fi
out="$(
  PATH="$fixture/bin:$PATH" \
    HL_BACKUP_ROOT="$fixture/backups" \
    "$ROOT/backups/restore-test.sh" servarr "$servarr_complete_stamp" 2>&1
)"
grep -Fq 'SQLite restore passed: radarr/radarr.db' <<<"$out"
grep -Fq 'SQLite restore passed: sonarr/sonarr.db' <<<"$out"
grep -Fq 'Restore test passed: servarr' <<<"$out"
chmod 0600 "$servarr_complete_stamp/servarr-apps.tar.gz"
perms="$(stat -c %a "$servarr_complete_stamp/servarr-apps.tar.gz" 2>/dev/null || stat -f %A "$servarr_complete_stamp/servarr-apps.tar.gz")"
perms="${perms##* }"
[[ "$perms" == "600" || "$perms" == "0600" ]] || { echo "fixture perms wrong: $perms" >&2; exit 1; }
tmp_vf="$(mktemp -d)"
tar -xzf "$servarr_complete_stamp/servarr-apps.tar.gz" -C "$tmp_vf"
while IFS= read -r -d '' db; do
  result="$(sqlite3 "$db" 'PRAGMA quick_check;')"
  [[ "$result" == ok ]] || { echo "SQLite quick_check failed: $db" >&2; exit 1; }
done < <(find "$tmp_vf" -type f \( -name '*.db' -o -name '*.sqlite' \) -print0)
while IFS= read -r -d '' cfg; do
  python3 -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$cfg" || { echo "invalid xml $cfg" >&2; exit 1; }
done < <(find "$tmp_vf" -type f -name 'config.xml' -print0)
while IFS= read -r -d '' cfg; do
  python3 -c 'import sys, json; json.load(open(sys.argv[1]))' "$cfg" || { echo "invalid json $cfg" >&2; exit 1; }
done < <(find "$tmp_vf" -type f -name 'settings.json' -print0)
rm -rf "$tmp_vf"
rm -rf "$servarr_complete_stamp"
rm -rf "$fixture/servarr-full"

set +e
out="$(PATH="$fixture/bin:$PATH" HL_BACKUP_ROOT="$fixture/backups" \
  "$ROOT/scripts/backup" restore-test unsupported 2>&1)"
code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'unsupported restore-test app: unsupported' <<<"$out"

# Latest-stamp selection: a newer matching stamp must be preferred over an older
# one that actually holds the DB, because the run picks the newest stamp.
newer_stamp="$fixture/backups/20260829-060000"
mkdir -p "$newer_stamp"
touch "$newer_stamp/secrets.tar.age"
set +e
out="$(PATH="$fixture/bin:$PATH" HL_BACKUP_ROOT="$fixture/backups" \
  "$ROOT/scripts/backup" restore-test homebox 2>&1)"
code=$?
set -e
[[ "$code" -ne 0 ]]
grep -Fq 'Missing SQLite backup for homebox: homebox/homebox.db' <<<"$out"

echo 'Backup restore tests passed.'
