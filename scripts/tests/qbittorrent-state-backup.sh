#!/usr/bin/env bash
# Regression (issue #191 / #228): the qBittorrent pre-deploy snapshot must
# archive the real state tree — not a retirement-era symlink member — and must
# fail closed instead of recording an empty recovery point that lets the
# stateful pre-deploy gate report success.
#
# Live hotio layout is config/qBittorrent.conf + data/BT_backup/*.torrent.
# A stamp that only contains the legacy qBittorrent/ tree must fail closed.
#
# /srv/homelab/appdata/qbittorrent was a symlink to servarr/qbittorrent, so
# `tar -C /srv/homelab/appdata qbittorrent` produced a 119-byte archive holding
# only the symlink: no live config, no data/BT_backup/*.torrent.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/backups/homelab-backup.sh"

fixture="$(mktemp -d)"
cleanup() { rm -rf "$fixture"; }
trap cleanup EXIT

bash -n "$BACKUP"

# Exercise the real function bodies without the script's root/docker preflight,
# retargeting the hardcoded Core appdata root at the fixture (same approach as
# scripts/tests/backup-fail-closed.sh).
safe_tar_src="$(sed -n '/^safe_tar()/,/^}/p' "$BACKUP")"
snapshot_src="$(sed -n '/^snapshot_qbittorrent()/,/^}/p' "$BACKUP")"
[[ -n "$safe_tar_src" && -n "$snapshot_src" ]]
snapshot_src="${snapshot_src//\/srv\/homelab\/appdata/$fixture/appdata}"

# The fix itself: resolve the alias before archiving, and inspect the artifact.
grep -Fq "local source=$fixture/appdata/qbittorrent" <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer snapshots the qbittorrent appdata path' >&2; exit 1; }
grep -Fq 'pwd -P' <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer resolves an aliased appdata path' >&2; exit 1; }
grep -Fq 'data/BT_backup' <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer verifies data/BT_backup members' >&2; exit 1; }
grep -Fq 'config/qBittorrent.conf' <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer requires live hotio config/qBittorrent.conf' >&2; exit 1; }
grep -Fq 'no usable state' <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer fails closed on an empty recovery point' >&2; exit 1; }
grep -Fq 'expected' <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer guards the resolved directory basename' >&2; exit 1; }
grep -Fq 'missing appdata directory' <<<"$snapshot_src" || {
  echo 'snapshot_qbittorrent no longer fails closed on a missing appdata path' >&2; exit 1; }
if grep -Fq 'SKIP qBittorrent' <<<"$snapshot_src"; then
  echo 'snapshot_qbittorrent silently skips instead of failing closed' >&2; exit 1
fi

appdata="$fixture/appdata"
run_snapshot() {
  local root="$1"
  (
    set -Eeuo pipefail
    DEST="$root/stamp"
    mkdir -p "$DEST"
    log() { printf '[qbittorrent-snapshot] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$safe_tar_src"
    eval "$snapshot_src"
    snapshot_qbittorrent
  )
}

# Live hotio layout: config plus optional data/BT_backup metainfo/resume.
# Fixture bytes are never a real passkey.
populate_state() {
  local state="$1"
  mkdir -p "$state/config" "$state/data/BT_backup"
  printf '[BitTorrent]\nSession\\Port=6881\n' >"$state/config/qBittorrent.conf"
  printf 'fixture-torrent-metainfo\n' >"$state/data/BT_backup/fixture.torrent"
  printf 'fixture-resume\n' >"$state/data/BT_backup/fixture.fastresume"
}

# Legacy-only layout that used to satisfy the old check falsely.
populate_legacy_only() {
  local state="$1"
  mkdir -p "$state/qBittorrent/BT_backup"
  printf '[BitTorrent]\nSession\\Port=6881\n' >"$state/qBittorrent/qBittorrent.conf"
  printf 'fixture-torrent-metainfo\n' >"$state/qBittorrent/BT_backup/fixture.torrent"
  printf 'fixture-resume\n' >"$state/qBittorrent/BT_backup/fixture.fastresume"
}

reset_appdata() { rm -rf "$appdata"; }

# A top-level symlink member is the defect (a ~119-byte GNU-tar artifact); it
# must never be the archive. The verbose listing is read once and matched with
# a herestring: a `tar -tvzf` listing piped into `grep -q` lets GNU tar die on
# SIGPIPE ("tar: stdout: write error") as soon as grep exits at its first match,
# and `set -o pipefail` then turns that match into a failed pipeline, so the
# detection silently never fires on Linux. bsdtar (macOS) tolerates the EPIPE,
# which hides it locally.
assert_no_symlink_member() {
  local archive="$1" listing
  listing="$(tar -tvzf "$archive")" || {
    echo "cannot read archive listing: $archive" >&2
    return 1
  }
  if grep -Eq '^l' <<<"$listing"; then
    echo 'aliased snapshot archived a symlink member instead of real state' >&2
    tar -tvzf "$archive" >&2 || true
    return 1
  fi
  return 0
}

# --- (a) real hotio directory: stamp holds live config + data/BT_backup ------
reset_appdata
populate_state "$appdata/qbittorrent"
set +e
real_out="$(run_snapshot "$fixture/real" 2>&1)"
real_code=$?
set -e
[[ "$real_code" -eq 0 ]] || { echo "$real_out" >&2; echo 'real qbittorrent state failed to snapshot' >&2; exit 1; }
real_stamp="$fixture/real/stamp/qbittorrent-state.tar.gz"
[[ -f "$real_stamp" ]] || { echo "missing snapshot $real_stamp" >&2; exit 1; }
members="$(tar -tzf "$real_stamp")"
grep -Fqx 'qbittorrent/config/qBittorrent.conf' <<<"$members" || {
  echo "real snapshot is missing live config: $members" >&2; exit 1; }
grep -Fqx 'qbittorrent/data/BT_backup/fixture.torrent' <<<"$members" || {
  echo "real snapshot is missing data/BT_backup metainfo: $members" >&2; exit 1; }
grep -Fq 'OK qBittorrent configuration snapshot' <<<"$real_out" || {
  echo 'real snapshot did not log success' >&2; exit 1; }

# --- (a2) live config with zero torrents: still succeeds (rotation emptied) --
reset_appdata
mkdir -p "$appdata/qbittorrent/config" "$appdata/qbittorrent/data/BT_backup"
printf '[BitTorrent]\nSession\\Port=6881\n' >"$appdata/qbittorrent/config/qBittorrent.conf"
set +e
empty_torrents_out="$(run_snapshot "$fixture/empty-torrents" 2>&1)"
empty_torrents_code=$?
set -e
[[ "$empty_torrents_code" -eq 0 ]] || {
  echo "$empty_torrents_out" >&2
  echo 'live config with zero torrents should succeed' >&2
  exit 1
}

# --- (b) aliased appdata: the real tree is archived, not a symlink member ---
# This is today's Core layout: appdata/qbittorrent -> servarr/qbittorrent.
reset_appdata
mkdir -p "$appdata/servarr"
populate_state "$appdata/servarr/qbittorrent"
ln -s servarr/qbittorrent "$appdata/qbittorrent"
set +e
alias_out="$(run_snapshot "$fixture/alias" 2>&1)"
alias_code=$?
set -e
[[ "$alias_code" -eq 0 ]] || { echo "$alias_out" >&2; echo 'aliased qbittorrent state failed to snapshot' >&2; exit 1; }
alias_stamp="$fixture/alias/stamp/qbittorrent-state.tar.gz"
[[ -f "$alias_stamp" ]] || { echo "missing snapshot $alias_stamp" >&2; exit 1; }
alias_members="$(tar -tzf "$alias_stamp")"
grep -Fqx 'qbittorrent/config/qBittorrent.conf' <<<"$alias_members" || {
  echo "aliased snapshot is missing live config: $alias_members" >&2; exit 1; }
grep -Fqx 'qbittorrent/data/BT_backup/fixture.torrent' <<<"$alias_members" || {
  echo "aliased snapshot is missing data/BT_backup metainfo: $alias_members" >&2; exit 1; }
grep -Fq 'is an alias' <<<"$alias_out" || {
  echo 'aliased appdata was not reported as an alias' >&2; echo "$alias_out" >&2; exit 1; }
# The size floor below is a sanity check only — the defective property is the
# single symlink member, and the exact byte count depends on the tar
# implementation.
if ! assert_no_symlink_member "$alias_stamp"; then
  exit 1
fi
alias_bytes="$(wc -c <"$alias_stamp")"
(( alias_bytes > 119 )) || { echo "aliased snapshot is only ${alias_bytes} bytes" >&2; exit 1; }

# --- (b2) symlink-member archive: the guard must catch it (issue #450) ------
# An archive whose only real member is a top-level symlink is exactly what
# `tar -C appdata qbittorrent` produced while appdata was a symlink (the
# 119-byte artifact). The symlink is listed first, followed by enough filler
# members that GNU tar still has listing bytes left to write when a
# short-circuiting reader exits; pre-fix (`tar -tvzf | grep -Eq '^l'` under
# `set -o pipefail`) tar dies on SIGPIPE and the guard never fires on Linux.
bad_root="$fixture/symlink-member"
bad_fill="$fixture/symlink-member-fill"
bad_raw="$fixture/symlink-member.tar"
mkdir -p "$bad_root" "$bad_fill/data"
ln -s servarr/qbittorrent "$bad_root/qbittorrent"
for i in $(seq 1 3000); do
  printf 'fixture member\n' >"$bad_fill/data/member-$i.torrent"
done
tar -cf "$bad_raw" -C "$bad_root" qbittorrent
tar -rf "$bad_raw" -C "$bad_fill" .
gzip -c "$bad_raw" >"$fixture/symlink-member.tar.gz"
set +e
bad_guard_out="$(assert_no_symlink_member "$fixture/symlink-member.tar.gz" 2>&1)"
bad_guard_code=$?
set -e
[[ "$bad_guard_code" -ne 0 ]] || {
  echo 'symlink-member archive passed the symlink guard' >&2; exit 1; }
grep -Fq 'archived a symlink member' <<<"$bad_guard_out" || {
  echo 'symlink-member archive was not reported as a symlink member' >&2
  echo "$bad_guard_out" >&2; exit 1; }

# --- (c) empty/trivial source: fail closed ---------------------------------
reset_appdata
mkdir -p "$appdata/qbittorrent"
set +e
stub_out="$(run_snapshot "$fixture/empty" 2>&1)"
stub_code=$?
set -e
[[ "$stub_code" -ne 0 ]] || { echo 'empty qbittorrent appdata produced a success stamp' >&2; exit 1; }
grep -Fq 'holds no usable state' <<<"$stub_out"

# --- (d) directory without qBittorrent state: fail closed ------------------
reset_appdata
mkdir -p "$appdata/qbittorrent/other"
printf 'not qbittorrent state\n' >"$appdata/qbittorrent/other/file.txt"
set +e
foreign_out="$(run_snapshot "$fixture/foreign" 2>&1)"
foreign_code=$?
set -e
[[ "$foreign_code" -ne 0 ]] || { echo 'non-qBittorrent tree produced a success stamp' >&2; exit 1; }
grep -Fq 'holds no usable state' <<<"$foreign_out"

# --- (d2) legacy-only layout: fail closed (must not satisfy on stale paths) -
reset_appdata
populate_legacy_only "$appdata/qbittorrent"
set +e
legacy_out="$(run_snapshot "$fixture/legacy" 2>&1)"
legacy_code=$?
set -e
[[ "$legacy_code" -ne 0 ]] || { echo 'legacy-only qbittorrent tree produced a success stamp' >&2; exit 1; }
grep -Fq 'holds no usable state' <<<"$legacy_out"

# --- (e) absent and dangling appdata: fail closed, never a silent skip ------
# The app always has durable state by design, so no path may exit 0 without a
# qbittorrent-state.tar.gz (that would let the pre-deploy gate pass with no
# recovery point).
reset_appdata
set +e
missing_out="$(run_snapshot "$fixture/missing" 2>&1)"
missing_code=$?
set -e
[[ "$missing_code" -ne 0 ]] || { echo 'missing qbittorrent appdata exited 0' >&2; exit 1; }
grep -Fq 'missing appdata directory' <<<"$missing_out"
[[ ! -e "$fixture/missing/stamp/qbittorrent-state.tar.gz" ]]

reset_appdata
mkdir -p "$appdata"
ln -s servarr/qbittorrent "$appdata/qbittorrent"   # dangling: target never created
set +e
dangling_out="$(run_snapshot "$fixture/dangling" 2>&1)"
dangling_code=$?
set -e
[[ "$dangling_code" -ne 0 ]] || { echo 'dangling qbittorrent appdata exited 0' >&2; exit 1; }
grep -Fq 'missing appdata directory' <<<"$dangling_out"

# --- (f) alias to a differently named directory: fail closed ---------------
# The archive prefix must stay `qbittorrent/…`; a rename-style alias would
# otherwise produce members no documented restore can place.
reset_appdata
mkdir -p "$appdata/servarr"
populate_state "$appdata/servarr/qbittorrent-legacy"
ln -s servarr/qbittorrent-legacy "$appdata/qbittorrent"
set +e
renamed_out="$(run_snapshot "$fixture/renamed" 2>&1)"
renamed_code=$?
set -e
[[ "$renamed_code" -ne 0 ]] || { echo 'renamed alias target produced a success stamp' >&2; exit 1; }
grep -Fq "basename 'qbittorrent-legacy', expected 'qbittorrent'" <<<"$renamed_out"
[[ ! -e "$fixture/renamed/stamp/qbittorrent-state.tar.gz" ]]

# --- (g) safe_tar rc semantics are unchanged -------------------------------
# rc=1 is a non-fatal warning and stays success; rc>=2 must still propagate so a
# hard tar failure fails the snapshot (and quarantines the stamp).
set +e
(
  set -Eeuo pipefail
  tar() { return 1; }
  eval "$safe_tar_src"
  safe_tar -czf /dev/null .
)
warning_rc=$?
(
  set -Eeuo pipefail
  tar() { return 2; }
  eval "$safe_tar_src"
  safe_tar -czf /dev/null .
)
fatal_rc=$?
set -e
[[ "$warning_rc" -eq 0 ]] || { echo "safe_tar rc=1 no longer succeeds (rc=$warning_rc)" >&2; exit 1; }
[[ "$fatal_rc" -eq 2 ]] || { echo "safe_tar rc=2 no longer propagates (rc=$fatal_rc)" >&2; exit 1; }

echo 'qBittorrent state backup tests passed.'
