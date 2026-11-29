#!/usr/bin/env bash
# Offline regression: an incomplete tree left in automated/ by a run that died
# before its EXIT trap (systemd timeout, OOM, SIGKILL) must be quarantined and
# bounded. Neither the complete-stamp count cap nor the failure-path prune sees
# it, so before this change repeated interruptions accumulated full-size orphans
# under automated/ that no prune could ever remove (2026-11-12 incident).
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/backups/homelab-backup.sh"

fixture="$(mktemp -d)"
cleanup_fixture() { rm -rf "$fixture"; }
trap cleanup_fixture EXIT

bash -n "$BACKUP"

is_stamp_name_src="$(sed -n '/^is_stamp_name()/,/^}/p' "$BACKUP")"
is_complete_stamp_dir_src="$(sed -n '/^is_complete_stamp_dir()/,/^}/p' "$BACKUP")"
prune_quarantined_src="$(sed -n '/^prune_quarantined_stamps()/,/^}/p' "$BACKUP")"
quarantine_src="$(sed -n '/^quarantine_incomplete_stamps()/,/^}/p' "$BACKUP")"
[[ -n "$is_stamp_name_src" && -n "$is_complete_stamp_dir_src" &&
  -n "$prune_quarantined_src" ]] || {
  echo 'a helper function changed shape; cannot extract the fixture bodies' >&2
  exit 1
}
[[ -n "$quarantine_src" ]] || {
  echo 'homelab-backup.sh has no start-of-run incomplete-stamp sweep' >&2
  exit 1
}
# The sweep body can be perfect and still never run: assert the call site, so
# deleting it fails here instead of leaving every suite green.
grep -Eqx 'quarantine_incomplete_stamps' "$BACKUP" || {
  echo 'homelab-backup.sh defines the incomplete-stamp sweep but never calls it' >&2
  exit 1
}

# Run the real function bodies against a fixture root, without the script's
# root/docker/env preflight. Configuration and helpers it reads are defined
# exactly as homelab-backup.sh defines them.
run_quarantine() {
  local root="$1"
  (
    set -Eeuo pipefail
    BACKUP_ROOT="$root/automated"
    FAILED_ROOT="$BACKUP_ROOT/failed"
    STAMP="${STAMP:-20261112-120000}"
    BACKUP_MAX_FAILED_STAMPS="${BACKUP_MAX_FAILED_STAMPS:-3}"
    mkdir -p "$BACKUP_ROOT" "$FAILED_ROOT"
    log() { printf '[backup-fragment] %s\n' "$*"; }
    eval "$is_stamp_name_src"
    eval "$is_complete_stamp_dir_src"
    eval "$prune_quarantined_src"
    eval "$quarantine_src"
    quarantine_incomplete_stamps
  )
}

complete_stamp() {
  mkdir -p "$1"
  printf 'age fixture\n' >"$1/secrets.tar.age"
  printf 'checksum fixture\n' >"$1/SHA256SUMS"
}

incomplete_stamp() {
  mkdir -p "$1"
  # What an interrupted run leaves: artifacts, no final checksum pass.
  printf 'partial\n' >"$1/secrets.tar.age"
}

# (a) Incomplete trees move out of automated/; complete stamps stay.
root="$fixture/mixed"
for stamp in 20261110-010000 20261110-020000 20261110-030000 \
  20261110-040000 20261110-050000 20261110-060000; do
  incomplete_stamp "$root/automated/$stamp"
done
complete_stamp "$root/automated/20261111-070000"
run_quarantine "$root" >/dev/null

for stamp in 20261110-010000 20261110-020000 20261110-030000 \
  20261110-040000 20261110-050000 20261110-060000; do
  [[ ! -d "$root/automated/$stamp" ]] || {
    echo "incomplete stamp $stamp stayed in automated/" >&2
    exit 1
  }
done
[[ -d "$root/automated/20261111-070000" ]] || {
  echo 'complete stamp was moved out of automated/' >&2
  exit 1
}
[[ -f "$root/automated/20261111-070000/SHA256SUMS" ]] || {
  echo 'complete stamp lost its checksum file' >&2
  exit 1
}
# The quarantine keeps the newest BACKUP_MAX_FAILED_STAMPS trees, so six
# orphans must not become six retained 4.5 GB trees.
remaining="$(find "$root/automated/failed" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
[[ "$remaining" == '3' ]] || {
  echo "failed/ holds $remaining trees, expected the 3 newest" >&2
  exit 1
}
for stamp in 20261110-040000 20261110-050000 20261110-060000; do
  [[ -d "$root/automated/failed/$stamp" ]] || {
    echo "newest quarantined stamp $stamp was not kept" >&2
    exit 1
  }
done
echo 'ok - interrupted-run trees are quarantined and bounded'

# (b) The stamp this run is about to write is not its own orphan.
root="$fixture/current"
STAMP=20261112-120000 incomplete_stamp "$root/automated/20261112-120000"
STAMP=20261112-120000 run_quarantine "$root" >/dev/null
[[ -d "$root/automated/20261112-120000" ]] || {
  echo 'the current run quarantined its own stamp tree' >&2
  exit 1
}
echo 'ok - the current stamp tree is never quarantined'

# (c) Existing quarantine still bounds failed/ when orphan names are older than
# retained ones: the cap is counted across everything in failed/.
root="$fixture/cap"
for stamp in 20261101-010000 20261101-020000 20261101-030000; do
  mkdir -p "$root/automated/failed/$stamp"
done
for stamp in 20261102-010000 20261102-020000; do
  incomplete_stamp "$root/automated/$stamp"
done
run_quarantine "$root" >/dev/null
remaining="$(find "$root/automated/failed" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
[[ "$remaining" == '3' ]] || {
  echo "failed/ holds $remaining trees after a mixed burst, expected 3" >&2
  exit 1
}
[[ -d "$root/automated/failed/20261102-020000" ]] || {
  echo 'newest quarantined stamp was pruned before an older one' >&2
  exit 1
}
echo 'ok - the quarantine cap spans existing and newly orphaned trees'

echo 'Backup retention tests passed.'
