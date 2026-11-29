#!/bin/bash
# Kopia snapshot of ONE Core vault source. Runs as root.
# Identity comes from the dedicated Core client config.
#
# Usage: kopia-vault-snapshot.sh <unit>
#
# The vault used to be snapshotted as one 14 TiB run. Measured runs took 13-22 h
# and two of them died the same way after 16-22 h:
#   error checkpointing: error saving checkpoint snapshot: error putting manifest: EOF
# so a single dropped connection to the Nexus repository server threw away the
# whole night and the newest complete vault point sat at 2026-10-21 for 12 days.
# One unit per source makes a failure cost minutes to hours instead of the whole
# vault, and a retry resumes real progress. The source list is
# config/kopia-vault-sources.tsv, shared with hosts/core/systemd/homelab-kopia-freshness
# so a source cannot be scheduled here and unwatched there.
#
# /srv/vault is a multi-disk USB Btrfs filesystem carried with `nofail` in
# /etc/fstab, and the vault timers are Persistent=true: a run missed while Core
# was down fires at the next boot, inside the enclosure's 30-45 s staggered
# spin-up window. kopia-vault-snapshot@.service holds the run until srv-vault.mount
# is active (RequiresMountsFor=/srv/vault), and this script re-asserts the mount
# and the tree before it snapshots. Without that check `snapshot create
# /srv/vault/...` would record the empty root-filesystem directory as a recovery
# point and feed it to retention pruning - the failure
# KGBos/homelab-infra:docs/runbooks/vault-mount-resilience.md section 4.2 forbids (#554).
set -euo pipefail

LOG=/var/log/kopia-vault-snapshot.log
KOPIA=/usr/bin/kopia
CFG=/root/.config/kopia/repository.config
VAULT=/srv/vault
# The vault's identity: Btrfs, matched by label (LABEL=ProBox), never by device
# letter.
VAULT_FSTYPE=btrfs
VAULT_LABEL=ProBox
# Top-level members that the vault always carries: the family photo tree
# (`photos`, measured on the host 2026-10-05) and the Immich upload root under
# `private/` (/srv/vault/private/photos). Together they separate a real vault
# from an empty mount point or from the stale mock directories a pre-mount Docker
# start leaves behind (`/srv/vault/photos/media` only).
VAULT_MEMBERS=(photos private)
# Source roster: `<unit>\t<path>\t<window_hours>`, shared with the freshness
# watchdog. It ships in the same checkout this payload runs from.
VAULT_SOURCES=/srv/homelab/infra/config/kopia-vault-sources.tsv
# Directory holding one durable record per unit. homelab-kopia-freshness reads
# <VAULT_STATE_DIR>/last-vault-snapshot.<unit> and pages when it stops advancing;
# that watchdog is the alert path for these jobs, not the units' failure handler,
# because a job cancelled while waiting for the mount never fails (see
# kopia-vault-snapshot@.service).
VAULT_STATE_DIR=/var/lib/kopia

UNIT="${1:-}"
SOURCES=()
WINDOW_HOURS=
START_EPOCH="$(date +%s)"

# ISO 8601 timestamp for the log: GNU date on Core, BSD date on the offline
# suites' hosts, so the real script can be exercised end to end in tests.
iso_now() { date -Is 2>/dev/null || date -u '+%Y-%m-%dT%H:%M:%S%z'; }

die() {
  printf 'ERROR: %s\n' "$*" >&2
  printf '=== ERROR: %s at %s\n' "$*" "$(iso_now)" >>"$LOG"
  exit 1
}

# Device identity for comparison: findmnt reports a Btrfs subvolume as
# `/dev/sdb1[/subvol]`, and fstab may name the device by a /dev/disk/by-*/ link
# that resolves to the same node, so compare the resolved device, not the string.
canonical_source() {
  local src="${1%%[*}"
  if [[ -z "$src" ]]; then
    printf '%s\n' "$1"
    return 0
  fi
  readlink -f "$src" 2>/dev/null || printf '%s\n' "$src"
}

# Fail closed unless /srv/vault is a mount point, resolves back to that same
# mount, is the filesystem and the volume declared above, and is not the
# root filesystem itself. The path check alone is not enough: `mount --bind /
# /srv/vault`, a wrong-but-valid UUID in fstab, or a wrong `-o subvol=` all land
# AT the right path while reading the wrong filesystem. The label is the positive
# identity (matched by label, never by device
# letter); "not the root device" alone would accept any other Btrfs disk.
assert_vault_mount() {
  local mount_info target source fstype label root_source
  findmnt -M "$VAULT" >/dev/null 2>&1 || \
    die "$VAULT is not a mount point; refusing to snapshot an unmounted vault on the root filesystem"
  mount_info="$(findmnt -T "$VAULT" -n -o TARGET,SOURCE,FSTYPE,LABEL)" || \
    die "cannot resolve the filesystem containing $VAULT"
  read -r target source fstype label <<<"$mount_info" || \
    die "cannot parse the filesystem details for $VAULT"
  [[ "$target" == "$VAULT" ]] || \
    die "$VAULT resolves to ${target:-an unknown mount}, not the $VAULT mount; refusing to snapshot a root-filesystem directory"
  [[ "$fstype" == "$VAULT_FSTYPE" ]] || \
    die "$VAULT is on ${fstype:-an unknown filesystem}, not $VAULT_FSTYPE; refusing"
  [[ "$label" == "$VAULT_LABEL" ]] || \
    die "$VAULT carries filesystem label '${label:-<none>}', not '$VAULT_LABEL'; refusing to snapshot another volume"
  root_source="$(findmnt -T / -n -o SOURCE)" && [[ -n "$root_source" ]] || \
    die "cannot resolve the root filesystem source device"
  [[ "$(canonical_source "$source")" != "$(canonical_source "$root_source")" ]] || \
    die "$VAULT is mounted from the root filesystem device $root_source; refusing to snapshot the root filesystem"
  printf '=== vault mount %s source=%s fstype=%s label=%s at %s\n' \
    "$target" "${source:-unknown}" "$fstype" "$label" "$(iso_now)" >>"$LOG"
}

# A mounted-but-wrong tree is the other half of the same failure: an empty
# directory left by a failed mount, or the stale `photos/media` a pre-mount Docker
# start creates, is mountable, passes every mount check above, and would still be
# recorded as a recovery point. Mirrors assert_media_tree in
# backups/homelab-kopia-backup.sh: fail rather than infer.
assert_vault_tree() {
  local entries member
  [[ -d "$VAULT" ]] || die "$VAULT is not a directory"
  entries="$(find "$VAULT" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" || \
    die "cannot read the vault tree: $VAULT"
  (( entries > 0 )) || die "vault tree is empty: $VAULT has no entries; refusing"
  for member in "${VAULT_MEMBERS[@]}"; do
    [[ -d "$VAULT/$member" ]] || \
      die "vault tree is unexpected: $VAULT/$member is not a directory; refusing"
  done
  printf '=== vault tree %s entries=%s members=%s at %s\n' \
    "$VAULT" "$entries" "${VAULT_MEMBERS[*]}" "$(iso_now)" >>"$LOG"
}

# Resolve the unit argument into SOURCES and WINDOW_HOURS from the roster. The
# roster is the single owner of "which paths make up this unit", so a path can be
# added to the watchdog's coverage and to the snapshot in the same edit - and a
# unit that is scheduled but absent from the roster fails here instead of
# snapshotting nothing and calling it success.
load_unit() {
  local unit path window seen=0
  [[ -n "$UNIT" ]] || die "usage: kopia-vault-snapshot.sh <unit> (units: see $VAULT_SOURCES)"
  [[ "$UNIT" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid unit name '$UNIT'"
  [[ -r "$VAULT_SOURCES" ]] || die "missing vault source roster: $VAULT_SOURCES"
  while IFS=$'\t' read -r unit path window; do
    [[ -z "${unit}" || "${unit}" == \#* ]] && continue
    [[ "$unit" == "$UNIT" ]] || continue
    [[ "$path" == "$VAULT"/* ]] || \
      die "roster path for '$UNIT' is outside $VAULT: '$path'"
    [[ "$path" != *..* ]] || die "roster path for '$UNIT' escapes the vault: '$path'"
    [[ "$window" =~ ^[0-9]+$ ]] || \
      die "roster window for '$UNIT' is not an integer: '$window'"
    if [[ -n "$WINDOW_HOURS" && "$window" != "$WINDOW_HOURS" ]]; then
      die "roster gives '$UNIT' conflicting windows: $WINDOW_HOURS and $window"
    fi
    WINDOW_HOURS="$window"
    SOURCES+=("$path")
    seen=1
  done <"$VAULT_SOURCES"
  (( seen )) || die "no source in $VAULT_SOURCES belongs to unit '$UNIT'"
  printf '=== unit %s sources=%s window_h=%s at %s\n' \
    "$UNIT" "${SOURCES[*]}" "$WINDOW_HOURS" "$(iso_now)" >>"$LOG"
}

# Per-source guards. The vault-level tree check above proves the mount holds a
# vault; it does not prove the unit's own path still exists. A source that was
# renamed, emptied or replaced by an empty directory would otherwise produce a
# successful, empty recovery point for that source, which is the silent stop this
# whole split exists to make visible.
assert_sources() {
  local path entries
  for path in "${SOURCES[@]}"; do
    [[ -d "$path" ]] || die "vault source is missing: $path; refusing"
    entries="$(find "$path" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" || \
      die "cannot read the vault source: $path"
    (( entries > 0 )) || die "vault source is empty: $path; refusing"
    printf '=== vault source %s entries=%s at %s\n' \
      "$path" "$entries" "$(iso_now)" >>"$LOG"
  done
}

# Durable record that this source completed, and the only local evidence a
# watchdog can read without repository access. Written to a temp file and renamed
# so an interrupted run cannot leave a partial record that reads as success. A
# failed write fails the run: a point that nothing can observe is a point whose
# absence nobody will notice, which is the failure this whole guard exists for.
record_vault_point() {
  local tmp="${VAULT_STATE_PATH}.$$" state_dir duration path
  state_dir="$(dirname "$VAULT_STATE_PATH")"
  duration=$(( $(date +%s) - START_EPOCH ))
  if [[ ! -d "$state_dir" ]]; then
    install -d -m 0700 "$state_dir" || \
      die "cannot create the vault state directory: $state_dir"
  fi
  {
    printf 'epoch=%s\n' "$(date +%s)"
    printf 'at=%s\n' "$(iso_now)"
    printf 'unit=%s\n' "$UNIT"
    printf 'window_hours=%s\n' "$WINDOW_HOURS"
    printf 'duration_s=%s\n' "$duration"
    for path in "${SOURCES[@]}"; do
      printf 'source=%s\n' "$path"
    done
  } >"$tmp" || die "cannot write the vault point record: $tmp"
  chmod 0600 "$tmp" || die "cannot secure the vault point record: $tmp"
  mv -f -- "$tmp" "$VAULT_STATE_PATH" || \
    die "cannot persist the vault point record: $VAULT_STATE_PATH"
  printf '=== done unit=%s duration_s=%s at %s\n' \
    "$UNIT" "$duration" "$(iso_now)" >>"$LOG" || true
}

# Closing line, so /var/log/kopia-vault-snapshot.log stays parseable as
# `=== start` followed by `=== EXIT=`. The trap covers every path a scheduled run
# takes: a normal exit, `die`, and any command failure (set -e). systemd stopping
# the unit arrives as SIGTERM and an operator interrupt as SIGINT, which are
# trapped explicitly below (converted to exit 143) precisely so this line reports
# the interruption instead of the status left over from the last command - an
# untrapped kill otherwise closes the log with a misleading `=== EXIT=0`. SIGKILL
# cannot be trapped, so only that ends a run without a closing line.
#
# The write is guarded on purpose. The log is evidence about the run, not the
# result: if the filesystem backing it turns read-only mid-run, the snapshot has
# already succeeded or failed on its own merits, and turning that into exit 1
# would page a failure that did not happen. The opening `=== start` write is not
# guarded, so a log that is unwritable from the outset aborts before any snapshot
# is created.
finish() {
  local rc=$?
  trap - EXIT
  echo "=== EXIT=$rc at $(iso_now) unit=${UNIT} duration_s=$(( $(date +%s) - START_EPOCH ))" >>"$LOG" || true
  exit "$rc"
}
trap finish EXIT
trap 'exit 143' TERM INT

VAULT_STATE_PATH="${VAULT_STATE_DIR}/last-vault-snapshot.${UNIT:-unset}"

echo "=== start unit=${UNIT:-unset} at $(iso_now)" >>"$LOG"
load_unit
assert_vault_mount
assert_vault_tree
assert_sources
"$KOPIA" --config-file="$CFG" snapshot create "${SOURCES[@]}" >>"$LOG" 2>&1
record_vault_point
# A completed snapshot clears this source's retry budget (#725 decision 4), so
# the next failure starts again at attempt 1.
rm -f -- "${VAULT_STATE_DIR}/retry.${UNIT}" || true
