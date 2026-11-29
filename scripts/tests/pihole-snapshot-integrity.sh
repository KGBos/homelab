#!/usr/bin/env bash
# Regression (issue #437): Pi-hole's DNS/gravity state is SQLite written
# continuously by FTL (pihole-FTL.db in WAL mode, gravity.db during a gravity
# rebuild), so neither the pre-deploy hook nor the nightly snapshot_pihole()
# may archive the live tree with a plain `tar` — that can capture a half-applied
# WAL and restore torn or stale data.
#
# Both paths must:
#   * capture every top-level *.db with SQLite's online backup API (`.backup`)
#     under a shared busy timeout, so a live writer is waited out instead of
#     failing the run with "database is locked";
#   * accept a copy only when it is non-empty and passes `PRAGMA quick_check`;
#   * archive the copies at their usual relative paths, excluding raw *.db files
#     and every *-wal/-shm/-journal sidecar at any depth;
#   * require gravity.db and pihole-FTL.db (a populated tree without either is
#     not a recovery point) and fail closed — non-zero exit, no archive, no
#     checksum, no OK — on a missing sqlite3, a failed/locked `.backup`, a
#     corrupt or empty copy, or a backup volume too small for the staged copies.
#   * never stop or restart the container, so DNS keeps answering.
#
# The fixture holds a committed transaction in the live -wal (autocheckpoint
# off, writer connection kept open) — the exact state a raw tar gets wrong — and
# can hold an exclusive lock on gravity.db for a measured window to prove the
# busy timeout is what saves the run.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$ROOT/apps/pihole/operations/backup"
BACKUP="$ROOT/backups/homelab-backup.sh"
VERIFY="$ROOT/backups/verify-backup.sh"
BASH_BIN="$(command -v bash)"
BASE_PATH="$PATH"

fixture="$(mktemp -d)"
WRITER_PID=""
LOCK_PID=""
RELEASER_PID=""

# fd 9 is the write end of whichever fifo keeps a sqlite3 fixture connection
# open (the FTL writer, or the exclusive-lock holder).
release_connections() {
  local pid
  exec 9>&-
  for pid in "$RELEASER_PID" "$LOCK_PID" "$WRITER_PID"; do
    [[ -n "$pid" ]] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  RELEASER_PID=""
  LOCK_PID=""
  WRITER_PID=""
}

cleanup() {
  release_connections
  chmod -R u+rwX "$fixture" 2>/dev/null || true
  rm -rf "$fixture"
}
trap cleanup EXIT

# verify-backup.sh now also enforces the repository's independent contract
# artifacts (issue #527); materialize them so these fixtures exercise the
# Pi-hole checks rather than failing the contract check for the wrong reason.
# shellcheck source=../lib/stamp-contract.sh
source "$ROOT/scripts/lib/stamp-contract.sh"
command -v git >/dev/null || { echo "ERROR: missing git binary" >&2; exit 1; }
STAMP_CONTRACT_REPO="$(stamp_contract_build_bundle "$fixture")"

fail() {
  printf 'pihole-snapshot-integrity: %s\n' "$*" >&2
  exit 1
}

bash -n "$HOOK"
bash -n "$BACKUP"
bash -n "$VERIFY"
for tool in sqlite3 rsync du df sha256sum; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is required to run this suite"
done

APPDATA="$fixture/appdata"
LIVE="$APPDATA/pihole"
HOOK_BACKUPS="$fixture/backups/pihole"

# --- static contract -------------------------------------------------------
# The defect: raw tar of the live tree. Neither path may keep it.
if grep -Fq -- '-C /srv/homelab/appdata pihole' "$HOOK"; then
  fail 'the pre-deploy hook still raw-tars the live appdata tree'
fi
if grep -Fq -- '-C /srv/homelab/appdata pihole' "$BACKUP"; then
  fail 'homelab-backup.sh still raw-tars the live appdata tree'
fi
# DNS availability: the snapshot must never stop or restart the container. The
# hook's own prose says "neither stopped nor restarted", so read executable
# lines only.
hook_code="$(grep -v '^[[:space:]]*#' "$HOOK")"
if grep -Eq '(^|[^[:alnum:]_])(docker|systemctl)[^[:alnum:]_]' <<<"$hook_code"; then
  fail 'the pre-deploy hook stops or restarts the Pi-hole container'
fi
grep -Fq 'is required for a consistent appdata snapshot' "$HOOK" || \
  fail 'the pre-deploy hook does not fail closed on a missing sqlite3'
grep -Fq '.backup' "$HOOK" || fail 'the pre-deploy hook does not use SQLite .backup'
grep -Fq 'PRAGMA quick_check' "$HOOK" || fail 'the pre-deploy hook does not check its dumps'
grep -Fq -- '--exclude=*-wal' "$HOOK" || \
  fail 'the pre-deploy hook does not exclude SQLite sidecars at every depth'
grep -Fq 'df -Pk' "$HOOK" || fail 'the pre-deploy hook has no free-space preflight'
grep -Fq 'REQUIRED_DATABASES="gravity.db pihole-FTL.db"' "$HOOK" || \
  fail 'the pre-deploy hook no longer declares gravity.db + pihole-FTL.db as required'
if [[ "$hook_code" != *'test -s "$copy"'* ]]; then
  fail 'the pre-deploy hook does not refuse an empty SQLite copy'
fi
# Both paths must use the same named busy timeout (requirements: "equivalent
# guarantees in BOTH"), and it must be a real wait, not a token value.
hook_timeout="$(sed -n 's/^BUSY_TIMEOUT_MS="\${SQLITE_BUSY_TIMEOUT_MS:-\([0-9]*\)}"$/\1/p' "$HOOK")"
backup_timeout="$(sed -n 's/^readonly SQLITE_BUSY_TIMEOUT_MS="\${SQLITE_BUSY_TIMEOUT_MS:-\([0-9]*\)}"$/\1/p' "$BACKUP")"
dump_timeout="$(sed -n 's/.*local timeout="\${SQLITE_BUSY_TIMEOUT_MS:-\([0-9]*\)}".*/\1/p' "$BACKUP")"
[[ -n "$hook_timeout" && -n "$backup_timeout" && -n "$dump_timeout" ]] || \
  fail 'the SQLITE_BUSY_TIMEOUT_MS default is missing from one of the two paths'
[[ "$hook_timeout" == "$backup_timeout" && "$backup_timeout" == "$dump_timeout" ]] || \
  fail "the two paths disagree on the busy timeout (hook=$hook_timeout, backup=$backup_timeout, dump_sqlite=$dump_timeout)"
(( backup_timeout >= 5000 )) || \
  fail "the busy timeout default ($backup_timeout ms) is below the measured gravity-rebuild ceiling"
grep -Fq '".timeout $timeout" ".backup' "$BACKUP" || \
  fail 'dump_sqlite no longer applies the busy timeout to .backup'
# Assert the executable line, not the header comment that documents it.
grep -Fq '".timeout $BUSY_TIMEOUT_MS" ".backup' <<<"$hook_code" || \
  fail 'the pre-deploy hook no longer applies the busy timeout to .backup'
# Artifact names stay the docs contract's names and layout.
grep -Fq 'pihole-appdata.tar.gz' "$BACKUP" || \
  fail 'homelab-backup.sh no longer writes pihole-appdata.tar.gz'
grep -Fq 'pihole_snapshot_appdata "$source" "$DEST/pihole-appdata.tar.gz"' "$BACKUP" || \
  fail 'snapshot_pihole no longer fills $DEST/pihole-appdata.tar.gz'
# Verification must be able to see the databases that live inside the archive.
grep -Fq '::' "$VERIFY" || fail 'verify-backup.sh cannot check archive-embedded members'
grep -Fq 'pihole-appdata.tar.gz' "$VERIFY" || \
  fail 'verify-backup.sh does not pair the Pi-hole archive with its mandatory databases'

# Hazard guard for the Linux-only trap fixed above: piping a tar member listing
# into a short-circuiting reader lets GNU tar die on SIGPIPE ("tar: stdout:
# write error"), and `set -o pipefail` then turns a match into a failed pipeline
# (a false "missing member", or a detection that silently never fires). bsdtar
# tolerates it, so this regresses only on Linux. Every listing must be captured
# into a variable first.
for script in "$0" "$HOOK" "$BACKUP" "$VERIFY"; do
  while IFS= read -r tar_line; do
    case "$tar_line" in
      *'| grep'*|*'|grep'*) fail "tar listing piped into grep in $script: $tar_line" ;;
    esac
  done < <(grep -n 'tar -t' "$script" 2>/dev/null)
done

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# A Pi-hole FTL database in WAL mode with one checkpointed row. start_ftl_writer
# replaces it with a live connection for the WAL-consistency cases.
seed_ftl_db() {
  sqlite3 "$LIVE/pihole-FTL.db" \
    'PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE queries(domain TEXT); INSERT INTO queries VALUES("checkpointed.example");' >/dev/null
}

build_live_tree() {
  rm -rf "$APPDATA"
  mkdir -p "$LIVE/dnsmasq.d" "$LIVE/migration_backup" "$LIVE/listsCache"
  printf 'blockingmode = "NULL"\n' >"$LIVE/pihole.toml"
  printf 'fixture-version\n' >"$LIVE/versions"
  printf 'address=/fixture.example/0.0.0.0\n' >"$LIVE/dnsmasq.d/fixture.conf"
  printf 'legacy migration note\n' >"$LIVE/migration_backup/legacy.txt"
  # Nested, non-live SQLite with a stale sidecar next to it: the database stays
  # in the archive as an ordinary file, its sidecar must never be archived.
  sqlite3 "$LIVE/migration_backup/old.db" 'CREATE TABLE t(x); INSERT INTO t VALUES(1);'
  printf 'stale wal for a nested copy\n' >"$LIVE/migration_backup/old.db-wal"
  printf 'stale shm for a nested copy\n' >"$LIVE/migration_backup/old.db-shm"
  sqlite3 "$LIVE/gravity.db" 'CREATE TABLE gravity(domain TEXT); INSERT INTO gravity VALUES("ads.example");'
  sqlite3 "$LIVE/gravity_old.db" 'CREATE TABLE gravity(domain TEXT); INSERT INTO gravity VALUES("old.example");'
  seed_ftl_db
}

start_ftl_writer() {
  local db="$LIVE/pihole-FTL.db" fifo="$fixture/ftl.fifo" i=0
  # FTL holds pihole-FTL.db open in WAL mode and writes continuously. Leave one
  # checkpointed row in the main file and one committed row that lives only in
  # the -wal while the snapshot runs.
  rm -f "$db" "$db-wal" "$db-shm" "$fifo"
  sqlite3 "$db" 'PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE queries(domain TEXT);' >/dev/null
  sqlite3 "$db" 'INSERT INTO queries VALUES("checkpointed.example");' >/dev/null
  mkfifo "$fifo"
  sqlite3 "$db" <"$fifo" >/dev/null 2>"$fixture/ftl-writer.log" &
  WRITER_PID=$!
  # Keep the fifo's write end in this shell: no helper process, so nothing can
  # linger and hold the suite's output pipes open.
  exec 9>"$fifo"
  printf '.timeout 15000\nPRAGMA wal_autocheckpoint=0;\nINSERT INTO queries VALUES("wal-only.example");\n' >&9
  while (( i < 150 )); do
    if [[ "$(sqlite3 "$db" 'SELECT count(*) FROM queries;' 2>/dev/null || true)" == 2 ]]; then
      break
    fi
    sleep 0.1
    i=$((i + 1))
  done
  if [[ "$(sqlite3 "$db" 'SELECT count(*) FROM queries;' 2>/dev/null || true)" != 2 ]]; then
    cat "$fixture/ftl-writer.log" >&2 || true
    fail 'the fixture writer never committed its WAL row'
  fi
  [[ -s "$db-wal" ]] || fail 'fixture has no WAL frames'
  assert_wal_row_is_not_in_main_file
}

# Hold an exclusive lock on gravity.db for <seconds> (empty = until released).
# A rollback-journal database blocks readers while the lock is held, so a
# `.backup` with no busy timeout fails immediately and one with a timeout waits.
hold_gravity_lock() {
  local hold="${1:-}" fifo="$fixture/lock.fifo"
  rm -f "$fifo"
  mkfifo "$fifo"
  sqlite3 "$LIVE/gravity.db" <"$fifo" >/dev/null 2>"$fixture/lock.log" &
  LOCK_PID=$!
  exec 9>"$fifo"
  printf 'BEGIN EXCLUSIVE;\n' >&9
  sleep 0.3 # let the transaction take the exclusive lock
  if [[ -n "$hold" ]]; then
    ( sleep "$hold"; printf 'COMMIT;\n' >&9 ) 2>/dev/null &
    RELEASER_PID=$!
  fi
}

# The WAL-resident row must be missing from the main database file alone: this is
# the live state a raw tar cannot capture consistently, and it must still hold
# after a snapshot has run (nothing checkpointed or stopped the live database).
assert_wal_row_is_not_in_main_file() {
  local copy="$fixture/main-only.db"
  rm -f "$copy" "$copy-wal" "$copy-shm"
  cp "$LIVE/pihole-FTL.db" "$copy"
  [[ "$(sqlite3 "$copy" 'SELECT count(*) FROM queries;')" == 1 ]] || \
    fail 'the fixture WAL row was checkpointed into the main file'
  [[ -s "$LIVE/pihole-FTL.db-wal" ]] || fail 'the live WAL sidecar is gone'
}

# Both mandatory databases and no sidecar member: enough to prove a snapshot
# produced a usable recovery point without asserting the WAL fixture rows.
assert_required_members() {
  local archive="$1" label="$2" member members
  [[ -s "$archive" ]] || fail "$label: no archive at $archive"
  members="$(tar -tzf "$archive")" || fail "$label: archive is unreadable"
  for member in pihole/gravity.db pihole/pihole-FTL.db; do
    grep -Fqx "$member" <<<"$members" || fail "$label: archive is missing $member"
  done
  if grep -Eq '(^|/)[^/]+-(wal|shm|journal)$' <<<"$members"; then
    fail "$label: archive holds raw SQLite sidecars"
  fi
}

# Offline isolated restore smoke test of one produced archive.
assert_artifact() {
  local archive="$1" label="$2" restore expected db members sidecar_files
  [[ -f "$archive" ]] || fail "$label: no archive at $archive"
  # Read the member listing once, then match with herestrings: piping a verbose
  # `tar -tzf` into an early-exiting `grep -q` makes GNU tar die on SIGPIPE
  # ("tar: stdout: write error"), and under `set -o pipefail` that turns a match
  # into a failed pipeline, so an archive that has every expected member is
  # reported as missing one. bsdtar tolerates the EPIPE, which is why this only
  # shows up on Linux.
  members="$(tar -tzf "$archive")" || fail "$label: archive is unreadable"
  for expected in \
    pihole/gravity.db \
    pihole/gravity_old.db \
    pihole/pihole-FTL.db \
    pihole/pihole.toml \
    pihole/versions \
    pihole/dnsmasq.d/fixture.conf \
    pihole/migration_backup/legacy.txt \
    pihole/migration_backup/old.db; do
    grep -Fqx "$expected" <<<"$members" || \
      fail "$label: archive is missing $expected"
  done
  if grep -Eq '(^|/)[^/]+-(wal|shm|journal)$' <<<"$members"; then
    fail "$label: archive holds raw SQLite sidecars"
  fi
  restore="$(mktemp -d "$fixture/restore.XXXXXX")"
  tar -xzf "$archive" -C "$restore"
  [[ -f "$restore/pihole/pihole.toml" ]] || fail "$label: restored tree lacks pihole.toml"
  [[ -f "$restore/pihole/dnsmasq.d/fixture.conf" ]] || \
    fail "$label: restored tree lacks dnsmasq.d/fixture.conf"
  sidecar_files="$(find "$restore" -name '*-wal' -print -o -name '*-shm' -print)"
  [[ -z "$sidecar_files" ]] || fail "$label: restored tree holds database sidecars"
  for db in gravity.db gravity_old.db pihole-FTL.db migration_backup/old.db; do
    [[ "$(sqlite3 "$restore/pihole/$db" 'PRAGMA integrity_check;')" == ok ]] || \
      fail "$label: restored $db failed integrity_check"
  done
  [[ "$(sqlite3 "$restore/pihole/gravity.db" 'SELECT count(*) FROM gravity;')" == 1 ]] || \
    fail "$label: restored gravity.db lost its rows"
  [[ "$(sqlite3 "$restore/pihole/pihole-FTL.db" 'SELECT count(*) FROM queries;')" == 2 ]] || \
    fail "$label: restored pihole-FTL.db is missing rows committed into the live WAL"
  [[ "$(sqlite3 "$restore/pihole/pihole-FTL.db" \
        'SELECT count(*) FROM queries WHERE domain="wal-only.example";')" == 1 ]] || \
    fail "$label: restored pihole-FTL.db is missing the WAL-resident row"
  rm -rf "$restore"
}

# A `df` shim on PATH pins the free-space preflight without touching the host.
make_df_shim() {
  local dir="$1" avail_kib="$2"
  mkdir -p "$dir"
  cat >"$dir/df" <<EOF
#!/usr/bin/env bash
printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on' \
  "fixture 1 1 $avail_kib 1% /"
EOF
  chmod +x "$dir/df"
}

# --- the pre-deploy hook, run without root or the live host ---------------
mkdir -p "$fixture/bin"
hook_copy="$fixture/bin/hook-backup"
sed -e "s#^SOURCE=.*#SOURCE=$LIVE#" -e "s#^BACKUP_ROOT=.*#BACKUP_ROOT=$HOOK_BACKUPS#" "$HOOK" >"$hook_copy"
chmod +x "$hook_copy"

cat >"$fixture/bin/sudo" <<'EOF'
#!/usr/bin/env bash
# Stand-in for `sudo -n` on an offline host: run the command directly.
set -euo pipefail
[[ "${1:-}" == '-n' ]] && shift
exec "$@"
EOF
chmod +x "$fixture/bin/sudo"

HOOK_OUT=""
HOOK_CODE=0
HOOK_SECONDS=0
run_hook() {
  local path_override="$1"; shift
  set +e
  HOOK_SECONDS=$SECONDS
  HOOK_OUT="$(env "$@" PATH="$path_override" "$BASH_BIN" "$hook_copy" 2>&1)"
  HOOK_CODE=$?
  HOOK_SECONDS=$(( SECONDS - HOOK_SECONDS ))
  set -e
}

hook_artifacts() { find "$HOOK_BACKUPS" -mindepth 1 -maxdepth 1 -print | sort; }

assert_no_hook_artifact() {
  local label="$1" found
  found="$(hook_artifacts)"
  [[ -z "$found" ]] || {
    printf '%s\n' "$found" >&2
    fail "$label: a failed hook run left artifacts in $HOOK_BACKUPS"
  }
}

# First install: no appdata at all must stay a success with the original message.
mkdir -p "$APPDATA"
run_hook "$fixture/bin:$BASE_PATH"
[[ "$HOOK_CODE" -eq 0 ]] || { printf '%s\n' "$HOOK_OUT" >&2; fail 'empty appdata must not fail the deploy'; }
grep -Fq 'pihole: no appdata yet; nothing to back up' <<<"$HOOK_OUT" || \
  fail 'empty appdata no longer reports the original message'
if [[ -d "$HOOK_BACKUPS" ]]; then
  assert_no_hook_artifact 'empty appdata'
fi

# A populated tree with no database at all: fail closed, no artifact.
build_live_tree
rm -f "$LIVE"/*.db
run_hook "$fixture/bin:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a tree without any *.db produced a success snapshot'
grep -Fq 'no *.db under' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for a tree without databases'
}
assert_no_hook_artifact 'no-database tree'

# Required set (#437): pihole-FTL.db without gravity.db is not a recovery point.
build_live_tree
rm -f "$LIVE/gravity.db"
run_hook "$fixture/bin:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a tree without gravity.db produced a success snapshot'
grep -Fq 'required database gravity.db is missing' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for an absent required database'
}
assert_no_hook_artifact 'missing gravity.db'
build_live_tree
rm -f "$LIVE/pihole-FTL.db"
run_hook "$fixture/bin:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a tree without pihole-FTL.db produced a success snapshot'
grep -Fq 'required database pihole-FTL.db is missing' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for an absent pihole-FTL.db'
}
assert_no_hook_artifact 'missing pihole-FTL.db'

# Live tree, FTL holding a committed WAL transaction: consistent capture.
build_live_tree
start_ftl_writer
run_hook "$fixture/bin:$BASE_PATH"
hook_live_out="$HOOK_OUT"
hook_live_code="$HOOK_CODE"
[[ "$hook_live_code" -eq 0 ]] || {
  printf '%s\n' "$hook_live_out" >&2
  fail 'the pre-deploy hook failed on a live appdata tree'
}
assert_wal_row_is_not_in_main_file
release_connections
hook_archive="$(find "$HOOK_BACKUPS" -maxdepth 1 -name '*-pihole-appdata.tar.gz' -print)"
[[ -n "$hook_archive" && -f "$hook_archive" ]] || fail 'the pre-deploy hook wrote no archive'
[[ -f "$hook_archive.sha256" ]] || fail 'the pre-deploy hook wrote no checksum'
[[ "$(sha256_of "$hook_archive")" == "$(awk '{print $1}' "$hook_archive.sha256")" ]] || \
  fail 'the pre-deploy checksum does not match its archive'
[[ -z "$(find "$HOOK_BACKUPS" -maxdepth 1 -name '.stage-*' -print)" ]] || \
  fail 'the pre-deploy hook left its staging tree behind'
assert_artifact "$hook_archive" 'pre-deploy hook'

# --- the busy timeout is what saves the run (issue #437 review M5) --------
# A writer holds gravity.db exclusively for 3 s. With a timeout above the hold
# the snapshot must wait and succeed; with a timeout below it the snapshot must
# fail closed instead of publishing a partial recovery point.
build_live_tree
hold_gravity_lock 3
run_hook "$fixture/bin:$BASE_PATH" SQLITE_BUSY_TIMEOUT_MS=15000
hook_locked_code="$HOOK_CODE"
hook_locked_out="$HOOK_OUT"
hook_locked_seconds="$HOOK_SECONDS"
release_connections
[[ "$hook_locked_code" -eq 0 ]] || {
  printf '%s\n' "$hook_locked_out" >&2
  fail 'the hook failed while a writer held the database, with a timeout above the hold'
}
(( hook_locked_seconds >= 2 )) || \
  fail "the hook did not wait for the locked writer (${hook_locked_seconds}s)"
assert_required_members \
  "$(find "$HOOK_BACKUPS" -maxdepth 1 -name '*-pihole-appdata.tar.gz' -print | head -1)" \
  'pre-deploy hook under lock'
rm -rf "$HOOK_BACKUPS"

build_live_tree
hold_gravity_lock
run_hook "$fixture/bin:$BASE_PATH" SQLITE_BUSY_TIMEOUT_MS=50
hook_short_code="$HOOK_CODE"
hook_short_out="$HOOK_OUT"
release_connections
[[ "$hook_short_code" -ne 0 ]] || fail 'the hook succeeded with a busy timeout below the lock hold'
grep -Fq 'database is locked' <<<"$hook_short_out" || {
  printf '%s\n' "$hook_short_out" >&2
  fail 'the hook failure was not a database-lock failure'
}
grep -Fq 'SQLite online backup failed' <<<"$hook_short_out" || {
  printf '%s\n' "$hook_short_out" >&2
  fail 'missing fail-closed message for a locked database'
}
assert_no_hook_artifact 'locked database'

# sqlite3 absent: fail closed before anything is published. Only the tools the
# hook needs before it reaches the sqlite3 check exist on this PATH.
mkdir -p "$fixture/bin-min"
for tool in bash ls date rm install tar rsync sha256sum chmod tee mv cat grep sed tr find sort awk du df; do
  found="$(command -v "$tool" 2>/dev/null || true)"
  [[ -n "$found" ]] || continue
  ln -sf "$found" "$fixture/bin-min/$tool"
done
cp "$fixture/bin/sudo" "$fixture/bin-min/sudo"
chmod +x "$fixture/bin-min/sudo"
rm -rf "$HOOK_BACKUPS"
build_live_tree
run_hook "$fixture/bin-min"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a missing sqlite3 produced a success snapshot'
grep -Fq 'sqlite3 is required for a consistent appdata snapshot' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for a missing sqlite3'
}
if [[ -d "$HOOK_BACKUPS" ]]; then
  assert_no_hook_artifact 'missing sqlite3'
fi

# `.backup` fails: fail closed, no archive and no checksum.
mkdir -p "$fixture/bin-badbackup"
cp "$fixture/bin/sudo" "$fixture/bin-badbackup/sudo"
cat >"$fixture/bin-badbackup/sqlite3" <<'EOF'
#!/usr/bin/env bash
# Simulated `.backup` failure (busy or unreadable source, missing extension, …).
exit 1
EOF
chmod +x "$fixture/bin-badbackup"/*
run_hook "$fixture/bin-badbackup:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a failed SQLite backup produced a success snapshot'
grep -Fq 'SQLite online backup failed' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for a failed SQLite backup'
}
assert_no_hook_artifact 'failed SQLite backup'

# A `.backup` that "succeeds" but leaves a zero-byte copy must not pass: an empty
# SQLite file reports `quick_check` ok, so only the emptiness check catches it.
mkdir -p "$fixture/bin-emptycopy"
cp "$fixture/bin/sudo" "$fixture/bin-emptycopy/sudo"
cat >"$fixture/bin-emptycopy/sqlite3" <<'EOF'
#!/usr/bin/env bash
# Create the destination file without writing a database into it.
set -euo pipefail
target=""
for arg in "$@"; do
  case "$arg" in
    ".backup "*) target="${arg#.backup }" ;;
  esac
done
[[ -n "$target" ]] || exit 1
: >"$(printf '%s' "$target" | tr -d "'")"
exit 0
EOF
chmod +x "$fixture/bin-emptycopy"/*
run_hook "$fixture/bin-emptycopy:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a zero-byte SQLite copy produced a success snapshot'
grep -Fq 'is empty; refusing a zero-byte recovery point' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for a zero-byte SQLite copy'
}
assert_no_hook_artifact 'zero-byte SQLite copy'

# Integrity check reports corruption: fail closed, no archive.
mkdir -p "$fixture/bin-corrupt"
cp "$fixture/bin/sudo" "$fixture/bin-corrupt/sudo"
cat >"$fixture/bin-corrupt/sqlite3" <<'EOF'
#!/usr/bin/env bash
# Write a plausible-looking but corrupt copy, then report it as corrupt.
set -euo pipefail
target=""
for arg in "$@"; do
  case "$arg" in
    ".backup "*) target="${arg#.backup }" ;;
  esac
done
if [[ -n "$target" ]]; then
  target="$(printf '%s' "$target" | tr -d "'")"
  printf 'not a sqlite database\n' >"$target"
  exit 0
fi
printf '*** in database main ***\nCorruption detected\nnot ok\n'
exit 0
EOF
chmod +x "$fixture/bin-corrupt"/*
run_hook "$fixture/bin-corrupt:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'a corrupt SQLite copy produced a success snapshot'
grep -Fq 'SQLite integrity check failed' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for a corrupt SQLite copy'
}
assert_no_hook_artifact 'corrupt SQLite copy'

# Free-space preflight: a volume that cannot hold the staged copies plus the
# archive must fail before anything is written, at the boundary.
build_live_tree
rm -rf "$HOOK_BACKUPS"
tree_kib="$(du -sk "$LIVE" | awk '{print $1}')"
margin_kib="${PIHOLE_FREE_SPACE_MARGIN_KIB:-262144}"
make_df_shim "$fixture/bin-tight" "$(( 2 * tree_kib + margin_kib - 1 ))"
cp "$fixture/bin/sudo" "$fixture/bin-tight/sudo"
chmod +x "$fixture/bin-tight/sudo"
run_hook "$fixture/bin-tight:$BASE_PATH"
[[ "$HOOK_CODE" -ne 0 ]] || fail 'the hook snapshotted with too little free space'
grep -Fq 'not enough free space' <<<"$HOOK_OUT" || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'missing fail-closed message for too little free space'
}
assert_no_hook_artifact 'too little free space'
# ... and exactly enough free space still passes.
make_df_shim "$fixture/bin-exact" "$(( 2 * tree_kib + margin_kib ))"
cp "$fixture/bin/sudo" "$fixture/bin-exact/sudo"
chmod +x "$fixture/bin-exact/sudo"
run_hook "$fixture/bin-exact:$BASE_PATH"
[[ "$HOOK_CODE" -eq 0 ]] || {
  printf '%s\n' "$HOOK_OUT" >&2
  fail 'the hook refused a volume with exactly the required free space'
}
[[ -n "$(find "$HOOK_BACKUPS" -maxdepth 1 -name '*-pihole-appdata.tar.gz' -print)" ]] || \
  fail 'the hook produced no archive with enough free space'
rm -rf "$HOOK_BACKUPS"

# --- the nightly snapshot_pihole(), exercised without root ----------------
# The function bodies are extracted and retargeted at the fixture, the same way
# the qbittorrent/9router suites do it, so the real logic runs on this host.
safe_tar_src="$(sed -n '/^safe_tar()/,/^}/p' "$BACKUP")"
dump_sqlite_src="$(sed -n '/^dump_sqlite()/,/^}/p' "$BACKUP")"
state_src="$(sed -n '/^app_deployment_state()/,/^}/p' "$BACKUP")"
helper_src="$(sed -n '/^pihole_snapshot_appdata()/,/^}/p' "$BACKUP")"
snapshot_src="$(sed -n '/^snapshot_pihole()/,/^}/p' "$BACKUP")"
for src in "$safe_tar_src" "$dump_sqlite_src" "$state_src" "$helper_src" "$snapshot_src"; do
  [[ -n "$src" ]] || fail 'could not extract a homelab-backup.sh function body'
done
snapshot_src="${snapshot_src//\/srv\/homelab\/appdata/$APPDATA}"

NIGHTLY_OUT=""
NIGHTLY_CODE=0
NIGHTLY_SECONDS=0
run_nightly() {
  local dest="$1" path_override="${2:-$BASE_PATH}" container_rc="${3:-1}" busy_ms="${4:-}"
  set +e
  NIGHTLY_SECONDS=$SECONDS
  NIGHTLY_OUT="$(
    set -Eeuo pipefail
    exec 2>&1 # keep sqlite3's own diagnostics in the captured output
    PATH="$path_override"
    export PATH
    if [[ -n "$busy_ms" ]]; then export SQLITE_BUSY_TIMEOUT_MS="$busy_ms"; fi
    DEST="$dest"
    mkdir -p "$DEST"
    MANIFEST="$DEST/MANIFEST.txt"
    : >"$MANIFEST"
    # shellcheck disable=SC2034 # read by the eval'd app_deployment_state()
    APP_DEPLOYMENT_STATE=""
    log() { printf '[pihole-nightly] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    manifest() { printf '%s\n' "$*" >>"$MANIFEST"; }
    has_compose_container() { return "$container_rc"; }
    eval "$safe_tar_src"
    eval "$dump_sqlite_src"
    eval "$state_src"
    eval "$helper_src"
    eval "$snapshot_src"
    snapshot_pihole
  )"
  NIGHTLY_CODE=$?
  NIGHTLY_SECONDS=$(( SECONDS - NIGHTLY_SECONDS ))
  set -e
}

# Missing appdata tree with no container: the documented first-install skip.
rm -rf "$APPDATA"
nightly_dest="$fixture/nightly/stamp-skip"
run_nightly "$nightly_dest"
[[ "$NIGHTLY_CODE" -eq 0 ]] || { printf '%s\n' "$NIGHTLY_OUT" >&2; fail 'missing Pi-hole appdata must stay a first-install skip'; }
grep -Fq 'not deployed yet (first install)' <<<"$NIGHTLY_OUT" || fail 'missing appdata no longer logs the skip'
grep -Fqx 'sqlite_skipped=pihole|not_deployed' "$nightly_dest/MANIFEST.txt" || \
  fail 'the first-install skip is not recorded in the manifest'

# Missing appdata tree for a *deployed* app is a broken recovery point.
nightly_dest="$fixture/nightly/stamp-deployed"
run_nightly "$nightly_dest" "$BASE_PATH" 0
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'a deployed Pi-hole with no appdata tree still recorded a stamp'
grep -Fq 'appdata tree' <<<"$NIGHTLY_OUT" || {
  printf '%s\n' "$NIGHTLY_OUT" >&2
  fail 'missing fail-closed message for a missing appdata tree'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'a missing tree kept an archive'

# Required set: a populated tree without gravity.db / pihole-FTL.db fails.
build_live_tree
rm -f "$LIVE/gravity.db"
nightly_dest="$fixture/nightly/stamp-nogravity"
run_nightly "$nightly_dest"
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'snapshot_pihole accepted a tree without gravity.db'
grep -Fq 'required database gravity.db is missing' <<<"$NIGHTLY_OUT" || {
  printf '%s\n' "$NIGHTLY_OUT" >&2
  fail 'snapshot_pihole has no fail-closed message for an absent gravity.db'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'a gravity.db-less stamp kept an archive'
build_live_tree
rm -f "$LIVE/pihole-FTL.db"
nightly_dest="$fixture/nightly/stamp-noftl"
run_nightly "$nightly_dest"
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'snapshot_pihole accepted a tree without pihole-FTL.db'
grep -Fq 'required database pihole-FTL.db is missing' <<<"$NIGHTLY_OUT" || {
  printf '%s\n' "$NIGHTLY_OUT" >&2
  fail 'snapshot_pihole has no fail-closed message for an absent pihole-FTL.db'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'an FTL-db-less stamp kept an archive'

# Live tree, FTL holding a committed WAL transaction: consistent nightly stamp.
build_live_tree
start_ftl_writer
nightly_dest="$fixture/nightly/stamp-live"
run_nightly "$nightly_dest"
nightly_live_out="$NIGHTLY_OUT"
nightly_live_code="$NIGHTLY_CODE"
[[ "$nightly_live_code" -eq 0 ]] || {
  printf '%s\n' "$nightly_live_out" >&2
  fail 'snapshot_pihole failed on a live appdata tree'
}
assert_wal_row_is_not_in_main_file
release_connections
assert_artifact "$nightly_dest/pihole-appdata.tar.gz" 'nightly snapshot'
[[ -z "$(find "$nightly_dest" -maxdepth 1 -name '.pihole-stage' -print)" ]] || \
  fail 'snapshot_pihole left its staging tree in the stamp'
grep -Fq 'OK Pi-hole appdata snapshot' <<<"$nightly_live_out" || \
  fail 'snapshot_pihole no longer logs success'
# The manifest must describe the archive-embedded recovery point for verify-backup.
grep -Fqx 'sqlite_required=pihole/gravity.db|pihole-appdata.tar.gz::pihole/gravity.db' \
  "$nightly_dest/MANIFEST.txt" || fail 'missing the archive-embedded gravity.db manifest entry'
grep -Fqx 'sqlite_required=pihole/pihole-FTL.db|pihole-appdata.tar.gz::pihole/pihole-FTL.db' \
  "$nightly_dest/MANIFEST.txt" || fail 'missing the archive-embedded pihole-FTL.db manifest entry'
grep -Fqx 'sqlite_optional=pihole/gravity_old.db|pihole-appdata.tar.gz::pihole/gravity_old.db' \
  "$nightly_dest/MANIFEST.txt" || fail 'gravity_old.db is no longer recorded as an optional capture'

# Busy timeout: the nightly path must wait out the same lock and fail closed when
# its timeout is below the hold (same guarantee as the pre-deploy hook).
build_live_tree
hold_gravity_lock 3
nightly_dest="$fixture/nightly/stamp-locked"
run_nightly "$nightly_dest" "$BASE_PATH" 1 15000
nightly_locked_code="$NIGHTLY_CODE"
nightly_locked_out="$NIGHTLY_OUT"
nightly_locked_seconds="$NIGHTLY_SECONDS"
release_connections
[[ "$nightly_locked_code" -eq 0 ]] || {
  printf '%s\n' "$nightly_locked_out" >&2
  fail 'snapshot_pihole failed while a writer held the database, with a timeout above the hold'
}
(( nightly_locked_seconds >= 2 )) || \
  fail "snapshot_pihole did not wait for the locked writer (${nightly_locked_seconds}s)"
assert_required_members "$nightly_dest/pihole-appdata.tar.gz" 'nightly snapshot under lock'

build_live_tree
hold_gravity_lock
nightly_dest="$fixture/nightly/stamp-locked-short"
run_nightly "$nightly_dest" "$BASE_PATH" 1 50
nightly_short_code="$NIGHTLY_CODE"
nightly_short_out="$NIGHTLY_OUT"
release_connections
[[ "$nightly_short_code" -ne 0 ]] || fail 'snapshot_pihole succeeded with a busy timeout below the lock hold'
grep -Fq 'database is locked' <<<"$nightly_short_out" || {
  printf '%s\n' "$nightly_short_out" >&2
  fail 'the nightly failure was not a database-lock failure'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'a locked database kept an archive'

# Free-space preflight on the nightly path.
build_live_tree
tree_kib="$(du -sk "$LIVE" | awk '{print $1}')"
make_df_shim "$fixture/bin-tight-nightly" "$(( 2 * tree_kib + margin_kib - 1 ))"
nightly_dest="$fixture/nightly/stamp-tight"
run_nightly "$nightly_dest" "$fixture/bin-tight-nightly:$BASE_PATH"
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'snapshot_pihole snapshotted with too little free space'
grep -Fq 'not enough free space' <<<"$NIGHTLY_OUT" || {
  printf '%s\n' "$NIGHTLY_OUT" >&2
  fail 'snapshot_pihole has no fail-closed message for too little free space'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'too little free space kept an archive'

# Corrupt copy: dump_sqlite's integrity check must die, leaving no archive.
build_live_tree
nightly_dest="$fixture/nightly/stamp-corrupt"
run_nightly "$nightly_dest" "$fixture/bin-corrupt:$BASE_PATH"
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'snapshot_pihole accepted a corrupt SQLite copy'
grep -Fq 'SQLite check failed' <<<"$NIGHTLY_OUT" || {
  printf '%s\n' "$NIGHTLY_OUT" >&2
  fail 'snapshot_pihole did not fail closed on a corrupt SQLite copy'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'a corrupt copy kept an archive'

# Zero-byte copy: an empty SQLite file passes quick_check, so only the emptiness
# assertion catches it.
nightly_dest="$fixture/nightly/stamp-empty"
run_nightly "$nightly_dest" "$fixture/bin-emptycopy:$BASE_PATH"
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'snapshot_pihole accepted a zero-byte SQLite copy'
grep -Fq 'SQLite copy is empty' <<<"$NIGHTLY_OUT" || {
  printf '%s\n' "$NIGHTLY_OUT" >&2
  fail 'snapshot_pihole did not fail closed on a zero-byte copy'
}
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'a zero-byte copy kept an archive'

# Failed `.backup`: no archive, non-zero.
nightly_dest="$fixture/nightly/stamp-badbackup"
run_nightly "$nightly_dest" "$fixture/bin-badbackup:$BASE_PATH"
[[ "$NIGHTLY_CODE" -ne 0 ]] || fail 'snapshot_pihole accepted a failed SQLite backup'
[[ ! -e "$nightly_dest/pihole-appdata.tar.gz" ]] || fail 'a failed backup kept an archive'

# --- verify-backup.sh can see the archive-embedded databases --------------
stub_bin="$fixture/bin-verify"
mkdir -p "$stub_bin"
cat >"$stub_bin/pg_restore" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$stub_bin"/*
verify_root="$fixture/verify"
mkdir -p "$verify_root"
verify_src="$fixture/verify-src"

make_verify_stamp() { # <dir> <manifest lines...>
  local dir="$1"
  shift
  mkdir -p "$dir"
  stamp_contract_materialize "$ROOT" "$fixture" "$dir"
  printf 'stamp=fixture\n' >"$dir/MANIFEST.txt"
  local line
  for line in "$@"; do
    printf '%s\n' "$line" >>"$dir/MANIFEST.txt"
  done
}
seal_verify_stamp() {
  local dir="$1"
  ( cd "$dir" && find . -type f ! -name SHA256SUMS -exec sha256sum {} \; |
      sed 's#  \./#  #' | sort >SHA256SUMS )
}
archive_pihole() { # <stamp dir> <ok|missing-ftl|corrupt|empty|sidecar>
  local dir="$1" spec="$2"
  rm -rf "$verify_src"
  mkdir -p "$verify_src/pihole"
  sqlite3 "$verify_src/pihole/gravity.db" 'CREATE TABLE g(x); INSERT INTO g VALUES(1);'
  sqlite3 "$verify_src/pihole/pihole-FTL.db" 'CREATE TABLE q(x); INSERT INTO q VALUES(1);'
  printf 'blockingmode = "NULL"\n' >"$verify_src/pihole/pihole.toml"
  case "$spec" in
    ok) : ;;
    missing-ftl) rm -f "$verify_src/pihole/pihole-FTL.db" ;;
    corrupt) printf 'not a sqlite database\n' >"$verify_src/pihole/pihole-FTL.db" ;;
    empty) : >"$verify_src/pihole/pihole-FTL.db" ;;
    sidecar) printf 'stale wal\n' >"$verify_src/pihole/pihole-FTL.db-wal" ;;
  esac
  tar -czf "$dir/pihole-appdata.tar.gz" -C "$verify_src" pihole
  chmod 0600 "$dir/pihole-appdata.tar.gz"
}
run_verify() {
  PATH="$stub_bin:$BASE_PATH" INFRA_ROOT="$STAMP_CONTRACT_REPO" \
    BACKUP_ROOT="$verify_root" "$VERIFY" "$1" 2>&1
}
required_lines=(
  'sqlite_required=pihole/gravity.db|pihole-appdata.tar.gz::pihole/gravity.db'
  'sqlite_required=pihole/pihole-FTL.db|pihole-appdata.tar.gz::pihole/pihole-FTL.db'
)

# (a) archive-embedded required databases, healthy archive -> verifies
stamp_ok="$verify_root/20261014-010000"
make_verify_stamp "$stamp_ok" "${required_lines[@]}"
archive_pihole "$stamp_ok" ok
seal_verify_stamp "$stamp_ok"
set +e
out="$(run_verify "$stamp_ok")"
code=$?
set -e
[[ "$code" -eq 0 ]] || { printf '%s\n' "$out" >&2; fail 'verify-backup rejected a healthy archive-embedded stamp'; }
grep -Fq 'Backup verification passed.' <<<"$out" || fail 'verify-backup did not report a pass'

# (b) declared member missing from the archive
stamp_missing="$verify_root/20261014-020000"
make_verify_stamp "$stamp_missing" "${required_lines[@]}"
archive_pihole "$stamp_missing" missing-ftl
seal_verify_stamp "$stamp_missing"
set +e
out="$(run_verify "$stamp_missing")"
code=$?
set -e
[[ "$code" -ne 0 ]] || fail 'verify-backup accepted an archive missing a required member'
grep -Fq 'does not hold the required artifact: pihole/pihole-FTL.db' <<<"$out" || {
  printf '%s\n' "$out" >&2
  fail 'missing message for an absent archive member'
}

# (c) declared member present but corrupt
stamp_corrupt="$verify_root/20261014-030000"
make_verify_stamp "$stamp_corrupt" "${required_lines[@]}"
archive_pihole "$stamp_corrupt" corrupt
seal_verify_stamp "$stamp_corrupt"
set +e
out="$(run_verify "$stamp_corrupt")"
code=$?
set -e
[[ "$code" -ne 0 ]] || fail 'verify-backup accepted a corrupt archive member'
grep -Fq 'SQLite check failed: pihole-appdata.tar.gz::pihole/pihole-FTL.db' <<<"$out" || {
  printf '%s\n' "$out" >&2
  fail 'missing message for a corrupt archive member'
}

# (d) declared member present but empty
stamp_empty="$verify_root/20261014-040000"
make_verify_stamp "$stamp_empty" "${required_lines[@]}"
archive_pihole "$stamp_empty" empty
seal_verify_stamp "$stamp_empty"
set +e
out="$(run_verify "$stamp_empty")"
code=$?
set -e
[[ "$code" -ne 0 ]] || fail 'verify-backup accepted an empty archive member'
grep -Fq 'holds an empty or unreadable required artifact' <<<"$out" || {
  printf '%s\n' "$out" >&2
  fail 'missing message for an empty archive member'
}

# (e) raw SQLite sidecars inside the archive (a snapshot that bypassed the rule)
stamp_sidecar="$verify_root/20261014-050000"
make_verify_stamp "$stamp_sidecar" "${required_lines[@]}"
archive_pihole "$stamp_sidecar" sidecar
seal_verify_stamp "$stamp_sidecar"
set +e
out="$(run_verify "$stamp_sidecar")"
code=$?
set -e
[[ "$code" -ne 0 ]] || fail 'verify-backup accepted an archive with raw SQLite sidecars'
grep -Fq 'holds raw SQLite sidecars' <<<"$out" || {
  printf '%s\n' "$out" >&2
  fail 'missing message for archived sidecars'
}

# (f) legacy stamp without manifest entries must still hold both databases
stamp_legacy="$verify_root/20261014-060000"
make_verify_stamp "$stamp_legacy"
archive_pihole "$stamp_legacy" missing-ftl
seal_verify_stamp "$stamp_legacy"
set +e
out="$(run_verify "$stamp_legacy")"
code=$?
set -e
[[ "$code" -ne 0 ]] || fail 'verify-backup accepted an archive without pihole-FTL.db'
grep -Fq 'has pihole-appdata.tar.gz but is missing its required database: pihole/pihole-FTL.db' <<<"$out" || {
  printf '%s\n' "$out" >&2
  fail 'missing pairing message for the Pi-hole archive'
}

# (g) a documented first-install skip is not an omission
stamp_skip="$verify_root/20261014-070000"
make_verify_stamp "$stamp_skip" 'sqlite_skipped=pihole|not_deployed'
seal_verify_stamp "$stamp_skip"
set +e
out="$(run_verify "$stamp_skip")"
code=$?
set -e
[[ "$code" -eq 0 ]] || { printf '%s\n' "$out" >&2; fail 'a documented Pi-hole skip failed verification'; }

# (h) an archive-embedded reference may not escape the stamp
stamp_escape="$verify_root/20261014-080000"
make_verify_stamp "$stamp_escape" 'sqlite_required=pihole/gravity.db|pihole-appdata.tar.gz::../outside.db'
archive_pihole "$stamp_escape" ok
seal_verify_stamp "$stamp_escape"
set +e
out="$(run_verify "$stamp_escape")"
code=$?
set -e
[[ "$code" -ne 0 ]] || fail 'verify-backup accepted a traversing archive-member reference'
grep -Fq 'Unsafe required-artifact path in MANIFEST.txt' <<<"$out" || {
  printf '%s\n' "$out" >&2
  fail 'missing message for a traversing archive-member reference'
}

echo 'Pi-hole SQLite-consistent snapshot tests passed.'
