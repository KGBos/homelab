#!/usr/bin/env bash
# Offline regression for #491: paired Immich Kopia freshness must be derived
# from the repository (tagged complete pairs), report stale/incomplete pairs,
# and never mutate the repository.
#
# Offline regression for #654: the vault is snapshotted per source
# (kopia-vault-snapshot@<source>), each source has its own record and timer, and
# the freshness check must page for the source that stopped advancing instead of
# averaging it away into one whole-vault point.
#
# No repository access is used: the pair analysis is extracted and exercised
# against snapshot-listing fixtures, the offline pattern used by
# scripts/tests/kopia-media-source.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/hosts/core/systemd/homelab-kopia-freshness"
SERVICE="$ROOT/hosts/core/systemd/homelab-kopia-freshness.service"
TIMER="$ROOT/hosts/core/systemd/homelab-kopia-freshness.timer"
VAULT_SCRIPT="$ROOT/backups/kopia-vault-snapshot.sh"
VAULT_ROSTER="$ROOT/config/kopia-vault-sources.tsv"
VAULT_TEMPLATE="$ROOT/hosts/core/systemd/kopia-vault-snapshot@.service"

fail() { echo "$*" >&2; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

bash -n "$SCRIPT"
bash -n "$VAULT_SCRIPT"

# --- static: read-only monitor wired to the existing alerting path -----------
grep -Fq 'snapshot list --json' "$SCRIPT" || fail "freshness must list snapshots from the repository"
if grep -Eq 'snapshot (create|verify|expire)|--delete' "$SCRIPT"; then
  fail "freshness check must be read-only"
fi
grep -Fq "stat -c '%u:%a'" "$SCRIPT" || fail "freshness must enforce the root-owned env contract"
grep -Fq 'KOPIA_LOG_DIR=/var/cache/kopia/logs' "$SCRIPT" || \
  fail "freshness must keep kopia CLI logs in the writable cache dir"
grep -Fq 'ExecStart=/srv/homelab/infra/hosts/core/systemd/homelab-kopia-freshness' "$SERVICE" || \
  fail "service must run the freshness script"
grep -Fq 'CacheDirectory=kopia' "$SERVICE" || fail "service must provide the kopia cache directory"
grep -Fq 'Unit=homelab-kopia-freshness.service' "$TIMER" || fail "timer must activate the freshness service"
grep -Fq 'Persistent=true' "$TIMER" || fail "timer must be persistent"
grep -Fq 'HL_KOPIA_MAX_AGE_HOURS:-26' "$SCRIPT" || fail "freshness default interval must be 26h"

# --- inventory/install wiring ------------------------------------------------
grep -Fq 'homelab-kopia-freshness.service' "$ROOT/hosts/core/systemd/README.md" || \
  fail "systemd README must list the freshness unit"
grep -Fq 'homelab-kopia-freshness' "$ROOT/hosts/core/systemd/README.md" || \
  fail "systemd README install commands must install the helper"

# --- pair analysis against fixtures ------------------------------------------
analysis_src="$(sed -n '/^newest_pair_status()/,/^}/p' "$SCRIPT")"
[[ -n "$analysis_src" ]] || fail "could not extract newest_pair_status() from $SCRIPT"

run_analysis() { # <json> <media path> <dump path>
  local json="$1" media="$2" dump="$3"
  (
    set -Eeuo pipefail
    MEDIA_PATH="$media"
    DUMP_PATH="$dump"
    eval "$analysis_src"
    newest_pair_status
  ) <<<"$json"
}

media=/srv/vault/private/photos
dump=/var/lib/kopia/immich

# (a) the newest complete pair wins.
json='[
 {"source":{"path":"/srv/vault/private/photos"},"startTime":"2026-10-17T03:31:56.97553506Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P1"}},
 {"source":{"path":"/var/lib/kopia/immich"},"startTime":"2026-10-17T03:32:42.226692701Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P1"}},
 {"source":{"path":"/srv/vault/private/photos"},"startTime":"2026-10-17T04:31:56Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P2"}},
 {"source":{"path":"/var/lib/kopia/immich"},"startTime":"2026-10-17T04:32:42Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P2"}}
]'
out="$(run_analysis "$json" "$media" "$dump")"
[[ "$out" == "P2 2026-10-17T04:32:42Z 1 1" ]] || fail "newest complete pair must win: $out"

# (b) a newest run missing its dump side is reported as incomplete.
json='[
 {"source":{"path":"/srv/vault/private/photos"},"startTime":"2026-10-17T03:31:56Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P1"}},
 {"source":{"path":"/var/lib/kopia/immich"},"startTime":"2026-10-17T03:32:42Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P1"}},
 {"source":{"path":"/srv/vault/private/photos"},"startTime":"2026-10-17T05:00:00Z","tags":{"tag:backup":"immich-kopia","tag:pair":"P2"}}
]'
out="$(run_analysis "$json" "$media" "$dump")"
[[ "$out" == "P2 2026-10-17T05:00:00Z 1 0" ]] || fail "missing dump side must be reported: $out"

# (c) legacy untagged snapshots of the same tree are ignored.
json='[
 {"source":{"path":"/srv/vault/private/photos"},"startTime":"2026-10-17T05:00:00Z"}
]'
out="$(run_analysis "$json" "$media" "$dump")"
[[ "$out" == "none" ]] || fail "untagged snapshots must be ignored: $out"

# (d) an empty listing reports no pair.
out="$(run_analysis '[]' "$media" "$dump")"
[[ "$out" == "none" ]] || fail "empty listing must report none: $out"

# ============================================================================
# Per-source vault coverage (#654)
#
# The vault used to be one 14 TiB snapshot. A single dropped connection to the
# repository server discarded a whole night, and the shared record could not say
# WHICH tree had stopped advancing. Coverage now comes from one roster
# (config/kopia-vault-sources.tsv) read by both the payload and this watchdog:
#   - one unit per source, one timer per unit, one record per unit;
#   - a source whose path is missing or empty pages even when its last record is
#     fresh, because the next run would otherwise record a successful empty point;
#   - one source failing never hides another: every unit is evaluated and logged.
# ============================================================================
grep -Fq 'kopia-vault-sources.tsv' "$SCRIPT" || \
  fail "freshness must read the shared vault source roster"
grep -Fq 'kopia-vault-sources.tsv' "$VAULT_SCRIPT" || \
  fail "the payload must read the same vault source roster"
grep -Fq 'HL_KOPIA_VAULT_MAX_AGE_HOURS:-192' "$SCRIPT" || \
  fail "the vault threshold must default to 8 days (one weekly interval plus slack)"
grep -Fq 'homelab-vault backup stale' "$SCRIPT" || \
  fail "a vault failure must page with its own title, not the paired-Immich one"
grep -Fq 'kopia-vault-snapshot@${unit}.service -n 50' "$SCRIPT" || \
  fail "a vault page must point at the failing source's journal"
# The paired-Immich alert is an existing contract: text must not drift.
grep -Fq 'Paired Immich Kopia freshness failed: ${reason}. Check journalctl -u homelab-kopia-backup.service -n 50' "$SCRIPT" || \
  fail "the paired-Immich page text must stay unchanged"

# The old single record and its single unit must be gone: leaving either behind
# would let a removed source keep the check green.
if grep -Eq '^VAULT_STATE_PATH=|kopia-vault-weekly' "$SCRIPT"; then
  fail "freshness must not read the retired whole-vault record or unit"
fi

# --- the roster itself -------------------------------------------------------
[[ -f "$VAULT_ROSTER" ]] || fail "missing vault source roster: config/kopia-vault-sources.tsv"
roster_rows="$(awk -F'\t' '!/^[[:space:]]*#/ && NF { print }' "$VAULT_ROSTER")"
[[ -n "$roster_rows" ]] || fail "the vault source roster declares no sources"
while IFS=$'\t' read -r unit path window; do
  [[ -n "${unit:-}" ]] || continue
  [[ "$unit" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "roster unit '$unit' is not a valid unit name"
  [[ "$path" == /srv/vault/?* ]] || fail "roster path '$path' is not under /srv/vault"
  [[ "$window" =~ ^[0-9]+$ ]] || fail "roster window for '$unit' is not an integer: '$window'"
done <<<"$roster_rows"
# Deliberate exclusions, as PATHS, enforced in BOTH directions from this one list:
# the coverage loop skips them, and the roster is refused if any row names one.
# Two separate lists is how the asymmetry got in - the snapshots exclusion was
# enforced by the coverage loop alone, so a row borrowing an existing unit name and
# pointing it at /srv/vault/snapshots passed the suite (Amy, #669).
#   /srv/vault/snapshots - two reflinked copies of library-clean (2.13 TiB each,
#     0 B exclusive). Owner decision 2026-11-02: not independent data, and
#     snapshotting it again roughly doubles the weekly cost for no extra recovery.
# /srv/vault/triage was excluded here by the owner decision of 2026-11-03 and has
# its own unit since the owner decision of 2026-12-20: files under it changed
# after the pinned `helix-triage-safety` point, so that point alone no longer
# covers it (see config/kopia-vault-sources.tsv).
# The units the roster declares. Used here for the exclusion refusal and below to
# require exactly one timer per unit.
roster_units="$(awk -F'\t' '!/^[[:space:]]*#/ && NF { print $1 }' "$VAULT_ROSTER" | sort -u)"
VAULT_EXCLUDED_PATHS="/srv/vault/snapshots"
is_excluded_path() {  # 0 when the path is, or is under, an excluded tree
  local candidate="$1" excluded
  for excluded in $VAULT_EXCLUDED_PATHS; do
    [[ "$candidate" == "$excluded" || "$candidate" == "$excluded"/* ]] && return 0
  done
  return 1
}
# The exclusion is checked BEFORE the exact-pair assertion below, deliberately: a row
# pointing at an excluded tree then fails with the reason that matters, instead of a
# generic "rows do not match" that sends the next reader hunting the wrong thing.
# (A guard placed after a broader one never fires, which is its own silent failure.)
while IFS=$'\t' read -r unit path _window; do
  case "$unit" in ''|'#'*) continue ;; esac
  if is_excluded_path "$path"; then
    fail "roster unit '$unit' points at excluded source '$path' - that tree is excluded by decision, see VAULT_EXCLUDED_PATHS in this file"
  fi
done <<<"$roster_rows"
# The roster is an exact SET of unit -> path PAIRS. A count floor cannot fail while
# the roster stays above it, and a set of bare unit names cannot fail when a name is
# re-pointed at a different path: `backups` -> /srv/vault/unreviewed-extra passed
# (Amy, #669). Both were assertions that could not fail for the case they existed to
# catch. Pinning the pairs makes any removal, addition or re-pointing fail here.
EXPECTED_VAULT_ROWS="
backups:/srv/vault/backups
derived:/srv/vault/derived
library-clean:/srv/vault/library-clean
personal:/srv/vault/personal
photos:/srv/vault/photos
private:/srv/vault/private
state:/srv/vault/.state
triage:/srv/vault/triage"
actual_rows="$(awk -F'\t' '!/^[[:space:]]*#/ && NF { print $1 ":" $2 }' "$VAULT_ROSTER" | sort)"
expected_rows="$(printf '%s\n' "$EXPECTED_VAULT_ROWS" | sed '/^$/d' | sort)"
if [[ "$actual_rows" != "$expected_rows" ]]; then
  fail "roster rows do not match the vault's sources: expected [$(printf '%s' "$expected_rows" | tr '\n' ' ')], found [$(printf '%s' "$actual_rows" | tr '\n' ' ')]"
fi
# Every subvolume must be covered by a roster row that names it or a parent of it,
# so a new subvolume cannot go unsnapshotted without this test saying so.
for expected in /srv/vault/photos /srv/vault/triage/projects /srv/vault/backups \
                /srv/vault/snapshots /srv/vault/library-clean /srv/vault/private; do
  is_excluded_path "$expected" && continue
  if ! awk -F'\t' -v needle="$expected" '!/^[[:space:]]*#/ && NF { if ($2 == needle || index(needle, $2 "/") == 1) found = 1 } END { exit(found ? 0 : 1) }' "$VAULT_ROSTER"; then
    fail "no roster row covers vault subvolume '$expected'"
  fi
done
# The same exclusion read the other way: NO roster row may name an excluded tree,
# whatever unit name it borrows. Without this, the exact-set check above passes a
# row that re-points a known unit at an excluded path.
while IFS=$'\t' read -r unit path _window; do
  case "$unit" in ''|'#'*) continue ;; esac
  if is_excluded_path "$path"; then
    fail "roster unit '$unit' points at excluded source '$path' - that tree is excluded by decision, see VAULT_EXCLUDED_PATHS in this file"
  fi
done <<<"$roster_rows"
# One conflict rule for windows: the payload refuses two different windows for one
# unit, so the roster must not carry them either.
if awk -F'\t' '!/^[[:space:]]*#/ && NF { if (($1 in w) && w[$1] != $3) bad = 1; w[$1] = $3 } END { exit(bad ? 0 : 1) }' "$VAULT_ROSTER"; then
  fail "the roster gives one unit conflicting windows"
fi

# --- one timer per roster unit, wired to the template service ----------------
[[ -f "$VAULT_TEMPLATE" ]] || fail "missing unit file: kopia-vault-snapshot@.service"
grep -Fq 'ExecStart=/srv/homelab/infra/backups/kopia-vault-snapshot.sh %i' "$VAULT_TEMPLATE" || \
  fail "the template must ExecStart the tracked payload with its source as %i"
grep -Fqx 'RequiresMountsFor=/srv/vault' "$VAULT_TEMPLATE" || \
  fail "kopia-vault-snapshot@.service must RequireMountsFor=/srv/vault"
after_deps=" $(sed -n 's/^After=//p' "$VAULT_TEMPLATE" | tr '\n' ' ') "
[[ "$after_deps" == *" srv-vault.mount "* ]] || \
  fail "kopia-vault-snapshot@.service must order After=srv-vault.mount"
[[ "$after_deps" == *" network-online.target "* ]] || \
  fail "kopia-vault-snapshot@.service must keep After=network-online.target"
grep -Fqx 'Wants=network-online.target' "$VAULT_TEMPLATE" || \
  fail "kopia-vault-snapshot@.service must keep Wants=network-online.target"
grep -Fqx 'OnFailure=homelab-backup-onfailure@%n.service' "$VAULT_TEMPLATE" || \
  fail "the template must page through the failure-handler with its own unit name"
# Requirement: one failing source must not block the rest. A Requires=/BindsTo=
# between sources would reinstate the monolithic chain this change removes.
if grep -Eq '^(Requires|BindsTo|PartOf)=.*kopia-vault-snapshot@' "$VAULT_TEMPLATE"; then
  fail "snapshot sources must not require each other"
fi
unit_section="$(sed -n '/^\[Unit\]/,/^\[/p' "$VAULT_TEMPLATE")"
service_section="$(sed -n '/^\[Service\]/,/^\[/p' "$VAULT_TEMPLATE")"
grep -Fqx 'TimeoutStartSec=infinity' <<<"$service_section" || \
  fail "the template must not abort a legitimate full pass (TimeoutStartSec=infinity)"
vault_job_timeout="$(sed -n 's/^JobTimeoutSec=//p' <<<"$unit_section" | head -n 1)"
[[ -n "$vault_job_timeout" ]] || \
  fail "kopia-vault-snapshot@.service must declare JobTimeoutSec= in [Unit] (systemd ignores it in [Service])"
if grep -Eq '^JobTimeoutSec=' <<<"$service_section"; then
  fail "JobTimeoutSec= is a systemd.unit(5) setting; in [Service] systemd ignores it"
fi
case "$vault_job_timeout" in
  *h) vault_job_seconds=$(( ${vault_job_timeout%h} * 3600 )) ;;
  *min) vault_job_seconds=$(( ${vault_job_timeout%min} * 60 )) ;;
  *s) vault_job_seconds="${vault_job_timeout%s}" ;;
  *) fail "kopia-vault-snapshot@.service has an unparseable JobTimeoutSec: ${vault_job_timeout}" ;;
esac
(( vault_job_seconds >= 21600 )) || \
  fail "JobTimeoutSec=${vault_job_timeout} could abort a plausible multi-hour per-source pass; it must be at least 6h"
(( vault_job_seconds <= 172800 )) || \
  fail "JobTimeoutSec=${vault_job_timeout} blocks that source's later runs for too long; it must be at most 48h"
# triage's full pass outlasts the template limit, so it carries its own.
grep -Fqx 'JobTimeoutSec=96h' "$ROOT/hosts/core/systemd/kopia-vault-snapshot@triage.service.d/timeout.conf" || \
  fail "the triage drop-in must raise JobTimeoutSec to 96h"
# A cancelled job does not page, so the unit and the roster must say so.
grep -Eq 'NOT the alert path|does not page' <<<"$(grep -E '^#' <<<"$unit_section")" || \
  fail "the [Unit] comment must state that a timed-out job does not page"
grep -Eq 'JobTimeoutSec.*does not page' "$ROOT/hosts/core/systemd/README.md" || \
  fail "hosts/core/systemd/README.md must state that JobTimeoutSec= does not page"

for unit in $roster_units; do
  timer_file="$ROOT/hosts/core/systemd/kopia-vault-${unit}.timer"
  [[ -f "$timer_file" ]] || fail "missing unit file for roster source '$unit': hosts/core/systemd/kopia-vault-${unit}.timer"
  timer_section="$(sed -n '/^\[Timer\]/,/^\[/p' "$timer_file")"
  grep -Fqx "Unit=kopia-vault-snapshot@${unit}.service" <<<"$timer_section" || \
    fail "kopia-vault-${unit}.timer must set Unit=kopia-vault-snapshot@${unit}.service inside [Timer]"
  grep -Eq '^OnCalendar=' <<<"$timer_section" || \
    fail "kopia-vault-${unit}.timer must schedule on a calendar"
  grep -Fqx 'Persistent=true' <<<"$timer_section" || \
    fail "kopia-vault-${unit}.timer must set Persistent=true (the boot catch-up the mount gate exists for)"
  grep -Fqx 'WantedBy=timers.target' "$timer_file" || \
    fail "kopia-vault-${unit}.timer must be installable"
done
# ...and the other direction: a tracked timer that no roster row drives would run
# a unit whose paths nothing watches.
for timer_file in "$ROOT"/hosts/core/systemd/kopia-vault-*.timer; do
  [[ -e "$timer_file" ]] || continue
  timer_unit="$(basename "$timer_file" .timer)"
  timer_unit="${timer_unit#kopia-vault-}"
  # Template timers (kopia-vault-retry@) are armed by OnFailure=, not rostered.
  case "$timer_unit" in *@*) continue ;; esac
  grep -qxF "$timer_unit" <<<"$roster_units" || \
    fail "hosts/core/systemd/kopia-vault-${timer_unit}.timer has no roster source"
done
# The retired whole-vault unit must be gone from the tracked tree, not merely
# replaced: an installed copy left on a host would keep snapshotting everything.
for retired in kopia-vault-weekly.service kopia-vault-weekly.timer; do
  if git -C "$ROOT" ls-files --error-unmatch "hosts/core/systemd/${retired}" >/dev/null 2>&1; then
    fail "hosts/core/systemd/${retired} must be removed: the vault is per-source now"
  fi
done

# Credential hygiene, the same rule as the sibling units.
for file in "$VAULT_SCRIPT" "$VAULT_TEMPLATE" "$VAULT_ROSTER"; do
  if grep -Fq -- '--password' "$file"; then
    fail "$(basename "$file") must pass Kopia credentials through the environment, not argv"
  fi
  if grep -Eq 'KOPIA_(SERVER_)?PASSWORD=' "$file"; then
    fail "$(basename "$file") must not carry a literal Kopia password"
  fi
done

# --- the payload's mount and tree guards are unchanged (#554) ----------------
grep -Fqx 'set -euo pipefail' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must set -euo pipefail"
grep -Fqx 'VAULT=/srv/vault' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must snapshot under the /srv/vault mount"
grep -Fq 'findmnt -M "$VAULT"' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must assert that /srv/vault is a mount point"
grep -Fq 'findmnt -T "$VAULT" -n -o TARGET,SOURCE,FSTYPE,LABEL' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must resolve the vault mount target, source, fstype and label"
grep -Fq '[[ "$target" == "$VAULT" ]]' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must assert the resolved mount target is the vault"
grep -Fq '[[ "$fstype" == "$VAULT_FSTYPE" ]]' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a vault on the wrong filesystem type"
grep -Fq '[[ "$label" == "$VAULT_LABEL" ]]' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must identify the vault volume by filesystem label"
grep -Fq 'another volume' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a different volume mounted at /srv/vault"
grep -Fq 'findmnt -T / -n -o SOURCE' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must resolve the root filesystem's source device"
grep -Fq 'root filesystem device' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a vault mounted from the root filesystem device"
grep -Fqx 'VAULT_MEMBERS=(photos private)' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must name the vault's expected top-level members"
grep -Fq 'vault tree is empty' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse an empty vault tree"
grep -Fq 'vault tree is unexpected' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must refuse a vault tree missing its expected members"
grep -Fq 'assert_vault_tree' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must run the tree assertion before the snapshot"
grep -Fq 'assert_sources' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must assert the unit's own source paths"
grep -Fq 'load_unit' "$VAULT_SCRIPT" || \
  fail "backups/kopia-vault-snapshot.sh must resolve its unit from the roster"
grep -Fq '=== start' "$VAULT_SCRIPT" || fail "backups/kopia-vault-snapshot.sh must keep the '=== start' log line"
grep -Fq '=== EXIT=' "$VAULT_SCRIPT" || fail "backups/kopia-vault-snapshot.sh must keep the '=== EXIT=' log line"

# The vault fstype and label constants now live only in the snapshot script.
grep -Fqx 'VAULT_FSTYPE=btrfs' "$VAULT_SCRIPT" || \
  fail "VAULT_FSTYPE must stay btrfs in backups/kopia-vault-snapshot.sh"
grep -Fqx 'VAULT_LABEL=ProBox' "$VAULT_SCRIPT" || \
  fail "VAULT_LABEL must stay ProBox in backups/kopia-vault-snapshot.sh"

# --- the freshness side, exercised per source -------------------------------
recorded_src="$(sed -n '/^recorded_epoch()/,/^}/p' "$SCRIPT")"
file_mtime_src="$(sed -n '/^file_mtime()/,/^}/p' "$SCRIPT")"
unit_epoch_src="$(sed -n '/^installed_unit_epoch()/,/^}/p' "$SCRIPT")"
install_anchor_src="$(sed -n '/^install_anchor()/,/^}/p' "$SCRIPT")"
vault_record_path_src="$(sed -n '/^vault_record_path()/,/^}/p' "$SCRIPT")"
vault_timer_name_src="$(sed -n '/^vault_timer_name()/,/^}/p' "$SCRIPT")"
vault_service_name_src="$(sed -n '/^vault_service_name()/,/^}/p' "$SCRIPT")"
vault_roster_src="$(sed -n '/^vault_roster()/,/^}/p' "$SCRIPT")"
vault_units_src="$(sed -n '/^vault_units()/,/^}/p' "$SCRIPT")"
vault_unit_rows_src="$(sed -n '/^vault_unit_rows()/,/^}/p' "$SCRIPT")"
timer_state_src="$(sed -n '/^unit_timer_state()/,/^}/p' "$SCRIPT")"
timer_active_src="$(sed -n '/^unit_timer_active()/,/^}/p' "$SCRIPT")"
running_src="$(sed -n '/^unit_service_running()/,/^}/p' "$SCRIPT")"
started_epoch_src="$(sed -n '/^unit_service_started_epoch()/,/^}/p' "$SCRIPT")"
could_run_src="$(sed -n '/^unit_could_have_run()/,/^}/p' "$SCRIPT")"
sources_present_src="$(sed -n '/^unit_sources_present()/,/^}/p' "$SCRIPT")"
check_unit_src="$(sed -n '/^check_vault_unit()/,/^}/p' "$SCRIPT")"
check_points_src="$(sed -n '/^check_vault_points()/,/^}/p' "$SCRIPT")"
page_src="$(sed -n '/^page_vault()/,/^}/p' "$SCRIPT")"
send_src="$(sed -n '/^send_page()/,/^}/p' "$SCRIPT")"
for name in recorded_src file_mtime_src unit_epoch_src install_anchor_src \
  vault_record_path_src vault_timer_name_src vault_service_name_src vault_roster_src \
  vault_units_src vault_unit_rows_src timer_state_src timer_active_src running_src \
  started_epoch_src could_run_src sources_present_src check_unit_src check_points_src \
  page_src send_src; do
  [[ -n "${!name}" ]] || fail "could not extract ${name} from $SCRIPT"
done

# Checked against the code only: the comment above the function names the rejected
# properties to explain why they are not evidence.
script_code="$(grep -Ev '^[[:space:]]*#' "$SCRIPT")"

# The exemption may not be decided from the timer's trigger history. After an
# upgrade the timer has been firing for weeks under the PREVIOUS payload, so
# LastTriggerUSec is already set when only the .service is replaced - which is
# exactly how the watchdog paged during the #555 rollout instead of staying quiet
# (Core, 2026-10-20: "ERROR: weekly vault freshness failed: no completed weekly
# vault snapshot on record", one day after the timer's last pre-upgrade firing).
# Trigger history describes the old payload; it cannot be evidence about this one.
if grep -Fq 'LastTriggerUSec' <<<"$script_code"; then
  fail "the vault exemption must not read the timer's trigger history: after an upgrade it describes the previous payload"
fi
# A start since boot is not attributable to a payload delivered mid-boot either.
if grep -Fq 'ExecMainStartTimestampMonotonic' <<<"$script_code"; then
  fail "a start since boot is not attributable to this payload: the delivery happens mid-boot"
fi
# The anchor must be the record writer, which arrives by `git pull` and runs in
# place. Anchoring on the unit's mtime reads a pull-delivered payload upgrade as
# "the unit has not changed", so the last run under the OLD payload counts as this
# one's and the deploy window pages again.
grep -Fq 'VAULT_PAYLOAD_PATH' <<<"$script_code" || \
  fail "the exemption anchor must be the record-writing payload, not the unit file"
grep -Fq 'backups/kopia-vault-snapshot.sh' "$SCRIPT" || \
  fail "the anchor must default to the payload that writes the record"
# ...and both defaults must be DERIVED from this helper's own checkout, because a
# second hardcoded copy of that root can drift. The service already encodes the
# root in its ExecStart, so the two must agree.
grep -Fq '${SELF_DIR}/../../..' "$SCRIPT" || \
  fail "the payload default must be derived from the helper's own location, not a hardcoded root"
if grep -Eq '^VAULT_(PAYLOAD|SOURCES)_PATH=.*/srv/homelab/infra' "$SCRIPT"; then
  fail "the payload and roster defaults must not hardcode the checkout root"
fi
service_script="$(sed -n 's/^ExecStart=//p' "$SERVICE" | head -n 1 | cut -d' ' -f1)"
[[ "${service_script}" == */hosts/core/systemd/homelab-kopia-freshness ]] || \
  fail "the service must run the installed helper from <root>/hosts/core/systemd/ (ExecStart=${service_script})"
repo_root_from_helper="$(cd -- "$ROOT/hosts/core/systemd/../../.." && pwd -P)"
[[ "${repo_root_from_helper}" == "$(cd -- "$ROOT" && pwd -P)" ]] || \
  fail "the helper's ../../.. derivation must resolve to the checkout root (${repo_root_from_helper} vs $ROOT)"
[[ -f "$ROOT/backups/kopia-vault-snapshot.sh" ]] || \
  fail "the record writer must exist at <root>/backups/kopia-vault-snapshot.sh"
[[ -f "$VAULT_ROSTER" ]] || fail "the roster must exist at <root>/config/kopia-vault-sources.tsv"

vault_tmp="$tmp/vault-freshness"
mkdir -p "$vault_tmp/bin" "$vault_tmp/state"
roster_tmp="$vault_tmp/roster.tsv"
stub_dir="$vault_tmp/stub"

# Minimal systemctl, keyed by unit: each answer comes from a file named after the
# unit, so a case states only what it is about and several units can disagree in
# one run - which is what proves one source cannot mask another.
cat >"$vault_tmp/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
dir="${VAULT_FIXTURE_STUB_DIR:?}"
sub=
prop=
unit=
while (( $# )); do
  case "$1" in
    show|is-enabled|is-active) sub="$1"; shift ;;
    -p) prop="$2"; shift 2 ;;
    --value) shift ;;
    --timestamp=*)
      # Only the unix spelling is accepted; anything else fails like a systemd that
      # predates the option, which is the degradation case.
      [[ "$1" == '--timestamp=unix' ]] || { printf 'systemctl: unknown option\n' >&2; exit 1; }
      shift ;;
    *.service|*.timer) unit="$1"; shift ;;
    *) shift ;;
  esac
done
answer() { # <key> <default>
  local key="$1" default="$2" file
  file="${dir}/${keyunit}.${key}"
  if [[ -r "$file" ]]; then
    cat "$file"
  else
    printf '%s\n' "$default"
  fi
}
# Fixture answers are keyed by SOURCE, not by full unit name, so a case reads as
# the source it is about.
case "$unit" in
  kopia-vault-snapshot@*.service) keyunit="${unit#kopia-vault-snapshot@}"; keyunit="${keyunit%.service}" ;;
  kopia-vault-*.timer) keyunit="${unit#kopia-vault-}"; keyunit="${keyunit%.timer}" ;;
  *) keyunit="$unit" ;;
esac
case "$sub" in
  is-enabled)
    answer enabled "enabled"
    exit 0
    ;;
  is-active)
    case "$unit" in
      *.timer) answer timer_active "active" ;;
      *) answer service_active "inactive" ;;
    esac
    exit 0
    ;;
esac
case "$prop" in
  ExecMainStartTimestamp)
    if [[ "$(answer start_unsupported "${VAULT_FIXTURE_START_UNSUPPORTED:-0}")" == 1 ]]; then
      printf 'systemctl: unrecognized option --timestamp=unix\n' >&2
      exit 1
    fi
    value="$(answer started "${VAULT_FIXTURE_STARTED_AT:-n/a}")"
    if [[ "$value" =~ ^[0-9]+$ ]]; then
      printf '@%s\n' "$value"
    else
      printf 'n/a\n'
    fi ;;
  FragmentPath)
    value="$(answer fragment '')"
    [[ -n "$value" ]] || exit 1
    printf '%s\n' "$value" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$vault_tmp/bin/systemctl"

# Every fixture answer lives in a per-unit file, so a case states only what it is
# about:
#   <unit>.enabled           is-enabled answer for kopia-vault-<unit>.timer
#   <unit>.timer_active      is-active answer for that timer
#   <unit>.service_active    is-active answer for kopia-vault-snapshot@<unit>
#   <unit>.started           ExecMainStartTimestamp epoch, or n/a
#   <unit>.start_unsupported 1 = systemd rejects --timestamp=unix
#   <unit>.fragment          FragmentPath answer (fallback anchor only)
stub_answers() { # <key> <default> [<unit>=<value> ...]
  local key="$1" default="$2" pair unit value
  shift 2
  for unit in photos triage; do
    printf '%s\n' "$default" >"$stub_dir/${unit}.${key}"
  done
  for pair in "$@"; do
    unit="${pair%%=*}"
    value="${pair#*=}"
    printf '%s\n' "$value" >"$stub_dir/${unit}.${key}"
  done
}

write_check_roster() { # <photos path> <triage path> <window>
  {
    printf '# fixture roster\n'
    printf 'photos\t%s\t%s\n' "$1" "$3"
    printf 'triage\t%s\t%s\n' "$2" "$3"
  } >"$roster_tmp"
}

record() { # <epoch> <unit>
  printf 'epoch=%s\nat=fixture\nunit=%s\nwindow_hours=192\nsource=/srv/vault/%s\n' "$1" "$2" "$2"
}

run_vault_check() { # <photos state file> [<triage state file>]
  (
    set -Eeuo pipefail
    export VAULT_FIXTURE_STUB_DIR="$stub_dir"
    export VAULT_FIXTURE_STARTED_AT="${VAULT_FIXTURE_STARTED_AT:-n/a}"
    export VAULT_FIXTURE_START_UNSUPPORTED="${VAULT_FIXTURE_START_UNSUPPORTED:-0}"
    export VAULT_FIXTURE_UNIT_FILE="${VAULT_FIXTURE_UNIT_FILE:-}"
    VAULT_STATE_DIR="$vault_tmp/state"
    VAULT_SOURCES_PATH="$roster_tmp"
    VAULT_ROOT="$vault_tmp/trees"
    VAULT_MAX_AGE_HOURS=192
    VAULT_RECORD_PREFIX=last-vault-snapshot
    VAULT_PAYLOAD_PATH="${VAULT_FIXTURE_PAYLOAD:-$vault_tmp/payload}"
    LOG_TAG=homelab-kopia-freshness
    rm -f "$vault_tmp/state/"last-vault-snapshot.*
    [[ -n "${1:-}" ]] && cp "$1" "$vault_tmp/state/last-vault-snapshot.photos"
    [[ -n "${2:-}" ]] && cp "$2" "$vault_tmp/state/last-vault-snapshot.triage"
    PATH="$vault_tmp/bin:$PATH"
    export PATH
    paged=
    logged=
    log() { logged="${logged}|$*"; }
    page_vault() { paged="${paged}|unit=$1 reason=$2"; return 1; }
    eval "$recorded_src"
    eval "$file_mtime_src"
    eval "$unit_epoch_src"
    eval "$install_anchor_src"
    eval "$vault_record_path_src"
    eval "$vault_timer_name_src"
    eval "$vault_service_name_src"
    eval "$vault_roster_src"
    eval "$vault_units_src"
    eval "$vault_unit_rows_src"
    eval "$timer_state_src"
    eval "$timer_active_src"
    eval "$running_src"
    eval "$started_epoch_src"
    eval "$could_run_src"
    eval "$sources_present_src"
    eval "$check_unit_src"
    eval "$check_points_src"
    set +e
    check_vault_points
    rc=$?
    set -e
    printf 'rc=%s paged=[%s] logged=[%s]\n' "$rc" "$paged" "${logged}"
  )
}

mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

now="$(date +%s)"
mkdir -p "$stub_dir" "$vault_tmp/trees/photos" "$vault_tmp/trees/triage"
printf 'x\n' >"$vault_tmp/trees/photos/keep"
printf 'x\n' >"$vault_tmp/trees/triage/keep"
write_check_roster "$vault_tmp/trees/photos" "$vault_tmp/trees/triage" 192

# The record writer that is on the host now, and the unit that was installed long
# ago: this is the state every pull-delivered upgrade starts from.
touch "$vault_tmp/payload"
touch -t 202601010000 "$vault_tmp/old-payload"
touch "$vault_tmp/new-unit.service"
touch -t 202601010000 "$vault_tmp/old-unit.service"
payload_epoch="$(mtime_of "$vault_tmp/payload")"
old_payload_epoch="$(mtime_of "$vault_tmp/old-payload")"
# "After the payload landed" and "before" are derived from that mtime, so neither
# case depends on how fast the suite runs.
after_payload=$(( payload_epoch + 60 ))
before_payload=$(( payload_epoch - 86400 ))
# Strictly older than the expired payload, so clause 1 cannot fire and only the age
# anchor can decide.
before_old_payload=$(( old_payload_epoch - 86400 ))

# (a) every source fresh: pass, and both sources are logged.
record "$(( now - 3600 ))" photos >"$vault_tmp/fresh-photos"
record "$(( now - 7200 ))" triage >"$vault_tmp/fresh-triage"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=0* ]] || fail "fresh points for every source must pass: $out"
[[ "$out" == *'paged=[]'* ]] || fail "fresh points must not page: $out"
grep -Fq 'OK vault freshness unit=photos' <<<"$out" || fail "a fresh source must be logged: $out"
grep -Fq 'OK vault freshness unit=triage' <<<"$out" || fail "every source must be logged: $out"

# (b) one source stale pages for THAT source, and the fresh one still logs OK -
# the whole point of splitting: one dead source is named, not averaged away.
record "$(( now - 9 * 86400 ))" triage >"$vault_tmp/stale-triage"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/stale-triage")"
[[ "$out" == rc=1* ]] || fail "a stale source must fail the check: $out"
grep -Fq 'unit=triage reason=newest point is older than 192h' <<<"$out" || \
  fail "the stale page must name the stale source and its window: $out"
grep -Fq 'OK vault freshness unit=photos' <<<"$out" || \
  fail "a stale source must not hide the fresh one: $out"

# (c) 7 days is still inside the weekly-plus-slack window.
record "$(( now - 7 * 86400 ))" triage >"$vault_tmp/seven-days"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/seven-days")"
[[ "$out" == rc=0* ]] || fail "a 7-day-old point must still pass: $out"

# (d) DEPLOY WINDOW: a payload just pulled in, no record, no run of it yet -> no
# page. The check activates before the payload has ever executed on the host;
# paging hourly through that window is the alert fatigue this watchdog exists to
# prevent.
out="$(run_vault_check "" "")"
[[ "$out" == rc=0* ]] || fail "an unprimed deploy must not page: $out"
[[ "$out" == *'paged=[]'* ]] || fail "an unprimed deploy must not page: $out"
grep -Fq 'vault exemption anchor unit=photos: payload ' <<<"$out" || \
  fail "the exemption must log that it anchored on the payload: $out"

# (d1) PULL-ONLY UPGRADE (regression for the #555 rollout, and for anchoring on the
# unit): the unit was installed months ago and its mtime has NOT moved, the new
# record writer arrived by `git pull` minutes ago, and the last run happened under
# the OLD payload, which never wrote a record. A unit-mtime anchor sees a start
# after the install and pages; the payload mtime says that run predates this
# payload. Core paged here on 2026-10-20 and must not.
out="$(VAULT_FIXTURE_UNIT_FILE="$vault_tmp/old-unit.service" \
  VAULT_FIXTURE_STARTED_AT="$before_payload" run_vault_check "" "")"
[[ "$out" == rc=0* ]] || fail "a pull-delivered upgrade must not page: $out"
[[ "$out" == *'paged=[]'* ]] || fail "a pull-delivered upgrade must not page: $out"

# (d1b) the same state with no start at all is still the deploy window.
out="$(VAULT_FIXTURE_UNIT_FILE="$vault_tmp/old-unit.service" run_vault_check "" "")"
[[ "$out" == *'paged=[]'* ]] || fail "a pulled payload that never ran must not page: $out"

# (d2) a run attributable to THIS payload with no record -> page, so the exemption
# is not blanket even though the payload is minutes old.
out="$(VAULT_FIXTURE_UNIT_FILE="$vault_tmp/old-unit.service" \
  VAULT_FIXTURE_STARTED_AT="$after_payload" run_vault_check "" "")"
[[ "$out" == rc=1* ]] || fail "a post-payload run with no record must page: $out"
grep -Fq 'no completed snapshot on record' <<<"$out" || \
  fail "a post-payload run with no record must say so: $out"
grep -Fq 'unit=photos' <<<"$out" || fail "the missing-record page must name the source: $out"

# (d3) a run that is LIVE is not a failure: the check is hourly and the run takes
# hours, so a missing or stale record while the service is active/activating is
# logged and skipped.
stub_answers service_active inactive photos=activating triage=active
out="$(VAULT_FIXTURE_UNIT_FILE="$vault_tmp/old-unit.service" \
  VAULT_FIXTURE_STARTED_AT="$after_payload" run_vault_check "" "")"
[[ "$out" == rc=0* ]] || fail "an in-progress run with no record yet must not page: $out"
[[ "$out" == *'paged=[]'* ]] || fail "an in-progress run must not page: $out"
grep -Fq 'is running' <<<"$out" || fail "an in-progress run must be logged as running: $out"

out="$(VAULT_FIXTURE_STARTED_AT="$after_payload" run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/stale-triage")"
[[ "$out" == rc=0* ]] || fail "a stale record during a live run must not page: $out"
[[ "$out" == *'paged=[]'* ]] || fail "a stale record during a live run must not page: $out"
grep -Fq 'is stale but kopia-vault-snapshot@triage.service is running' <<<"$out" || \
  fail "the stale-during-run log must say which source is running: $out"
stub_answers service_active inactive

# (e) the exemption expires: the payload landed longer ago than the threshold and
# nothing has run under it.
out="$(VAULT_FIXTURE_PAYLOAD="$vault_tmp/old-payload" run_vault_check "" "")"
[[ "$out" == rc=1* ]] || fail "an installed-but-never-run payload must page once it is older than the threshold: $out"
out="$(VAULT_FIXTURE_PAYLOAD="$vault_tmp/old-payload" \
  VAULT_FIXTURE_STARTED_AT="$before_old_payload" run_vault_check "" "")"
[[ "$out" == rc=1* ]] || fail "an expired exemption must page even with a start that predates the payload: $out"
grep -Fq 'vault exemption anchor unit=photos: payload ' <<<"$out" || \
  fail "the age-anchor case must be decided on the payload anchor: $out"

# (f) disabled / masked / masked-runtime timers page immediately, regardless of
# age and even with a fresh record: that source cannot produce another point, and
# reinstalling units (which re-arms the age fallback) must not silence this.
for state in disabled masked masked-runtime; do
  stub_answers enabled enabled photos="$state"
  out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
  [[ "$out" == rc=1* ]] || fail "a ${state} timer must page even with a fresh record: $out"
  grep -Fq "kopia-vault-photos.timer is ${state}" <<<"$out" || \
    fail "the ${state}-timer page must name the source's timer and state: $out"
  grep -Fq 'OK vault freshness unit=triage' <<<"$out" || \
    fail "a ${state} timer on one source must not hide the other source: $out"
done
stub_answers enabled enabled

# (f2) enabled-runtime can still fire and must stay quiet.
stub_answers enabled enabled photos=enabled-runtime
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=0* ]] || fail "an enabled-runtime timer can still fire and must not page: $out"
stub_answers enabled enabled

# (g) a source with no installed timer at all pages once the payload has had its
# chance: coverage lost by an uninstalled unit is exactly what this check exists to
# catch.
printf 'not-found\n' >"$stub_dir/photos.enabled"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "a source with no installed timer must page: $out"
grep -Fq 'no installed timer for this source' <<<"$out" || \
  fail "the missing-timer page must say the timer is missing: $out"
# ...but a source that has never run under a young payload is the deploy window,
# not a coverage loss: the roster can arrive by `git pull` before the unit is
# installed.
out="$(run_vault_check "" "")"
[[ "$out" == rc=0* ]] || fail "an uninstalled source during the deploy window must not page: $out"
grep -Fq 'not yet installed' <<<"$out" || \
  fail "the deploy-window case must log that the timer is not installed yet: $out"
printf 'enabled\n' >"$stub_dir/photos.enabled"

# (h) an enabled timer that is stopped pages immediately with a fresh record, and
# stays quiet during the initial unprimed deploy window.
stub_answers timer_active active triage=inactive
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "an inactive timer must page even with a fresh record: $out"
grep -Fq 'kopia-vault-triage.timer is inactive' <<<"$out" || \
  fail "the inactive-timer page must name the source's timer: $out"
out="$(run_vault_check "" "")"
[[ "$out" == *'paged=[]'* ]] || fail "an inactive timer during the initial deploy must not page: $out"
grep -Fq 'not yet primed: kopia-vault-triage.timer is inactive' <<<"$out" || \
  fail "the unprimed case must log the timer state: $out"
stub_answers timer_active active triage=failed
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "a failed timer must page: $out"
grep -Fq 'kopia-vault-triage.timer is failed' <<<"$out" || \
  fail "the failed-timer page must name the state: $out"
stub_answers timer_active active

# (h2) transitional states must not page on timer activity.
for trans in activating deactivating; do
  stub_answers timer_active active photos="$trans"
  out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
  [[ "$out" == rc=0* ]] || fail "a ${trans} timer must not page: $out"
done
stub_answers timer_active active

# (i) THE POINT OF THE SPLIT: a source path that is missing or empty pages even
# when its last record is fresh, because the next run would otherwise record a
# successful empty point for that source.
rm -rf "$vault_tmp/trees/triage"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "a missing source path must page even with a fresh record: $out"
grep -Fq "unit=triage reason=source path is missing: $vault_tmp/trees/triage" <<<"$out" || \
  fail "the missing-path page must name the path: $out"
grep -Fq 'OK vault freshness unit=photos' <<<"$out" || \
  fail "a missing source path must not hide the healthy source: $out"

mkdir -p "$vault_tmp/trees/triage"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "an empty source path must page even with a fresh record: $out"
grep -Fq "unit=triage reason=source path is empty: $vault_tmp/trees/triage" <<<"$out" || \
  fail "the empty-path page must name the path: $out"
printf 'x\n' >"$vault_tmp/trees/triage/keep"

# (j) a damaged record is its own reason, not "never ran" - and a live run does not
# excuse it, because the run would not be able to write a readable record over it.
printf 'epoch=not-a-number\n' >"$vault_tmp/malformed"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/malformed")"
[[ "$out" == rc=1* ]] || fail "a damaged record must fail: $out"
grep -Fq 'record is damaged' <<<"$out" || fail "a damaged record must say it is damaged: $out"
grep -Fq 'last-vault-snapshot.triage' <<<"$out" || \
  fail "the damaged page must name the file: $out"
if grep -Fq 'no completed snapshot' <<<"$out"; then
  fail "a damaged record must not be reported as a job that never ran: $out"
fi
stub_answers service_active inactive triage=active
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/malformed")"
[[ "$out" == rc=1* ]] || fail "a damaged record must page even during a live run: $out"
grep -Fq 'record is damaged' <<<"$out" || \
  fail "the live-run suppression must not swallow a damaged record: $out"
stub_answers service_active inactive

# (k) a record dated in the future is refused rather than trusted, live run or not.
record "$(( now + 86400 ))" triage >"$vault_tmp/future"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/future")"
[[ "$out" == rc=1* ]] || fail "a future-dated record must fail: $out"
grep -Fq 'in the future' <<<"$out" || fail "the future-record page must say so: $out"
stub_answers service_active inactive triage=active
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/future")"
[[ "$out" == rc=1* ]] || fail "a future-dated record must page during a live run: $out"
stub_answers service_active inactive

# (l) the roster is coverage: an unreadable, empty or malformed roster pages
# instead of checking nothing and reporting success.
roster_backup="$(cat "$roster_tmp")"
: >"$roster_tmp"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "an empty roster must page: $out"
grep -Fq 'declares no sources' <<<"$out" || fail "the empty-roster page must say so: $out"
rm -f "$roster_tmp"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "an unreadable roster must page: $out"
grep -Fq 'roster is unreadable or invalid' <<<"$out" || \
  fail "the unreadable-roster page must say so: $out"
printf 'photos\t/tmp/elsewhere\t192\n' >"$roster_tmp"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "a roster path outside the vault must page: $out"
# The page names the roster; the per-row reason is logged inside the roster reader
# (which runs in a subshell, so it cannot reach this caller's captured log).
grep -Fq 'roster is unreadable or invalid' <<<"$out" || \
  fail "the out-of-vault row must fail the roster: $out"
printf 'photos\t%s\tnot-a-number\n' "$vault_tmp/trees/photos" >"$roster_tmp"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "a non-numeric window must page: $out"
grep -Fq 'non-numeric window' <<<"$out" || fail "the bad-window page must say so: $out"
printf 'Photos!\t%s\t192\n' "$vault_tmp/trees/photos" >"$roster_tmp"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/fresh-triage")"
[[ "$out" == rc=1* ]] || fail "an invalid unit name must page: $out"
grep -Fq 'invalid unit name' <<<"$out" || fail "the bad-unit page must say so: $out"
printf '%s\n' "$roster_backup" >"$roster_tmp"

# (m) a unit named in a record but absent from the roster is not "extra coverage":
# the roster is the declaration, and a unit without a row is not checked.
record "$(( now - 3600 ))" triage >"$vault_tmp/orphan"
printf 'photos\t%s\t192\n' "$vault_tmp/trees/photos" >"$roster_tmp"
out="$(run_vault_check "$vault_tmp/fresh-photos" "$vault_tmp/orphan")"
[[ "$out" == rc=0* ]] || fail "a unit outside the roster must not be evaluated: $out"
if grep -Fq 'unit=triage' <<<"$out"; then
  fail "a unit outside the roster must not be evaluated: $out"
fi
printf '%s\n' "$roster_backup" >"$roster_tmp"

# (n) a systemd that rejects `--timestamp=unix` leaves the start signal absent.
# That must degrade to the age anchor, not to a page and not to silence: a young
# payload stays quiet, an expired one pages.
out="$(VAULT_FIXTURE_START_UNSUPPORTED=1 \
  VAULT_FIXTURE_STARTED_AT="$after_payload" run_vault_check "" "")"
[[ "$out" == rc=0* ]] || fail "an unsupported --timestamp=unix must leave the young-payload exemption intact: $out"
out="$(VAULT_FIXTURE_START_UNSUPPORTED=1 VAULT_FIXTURE_PAYLOAD="$vault_tmp/old-payload" \
  VAULT_FIXTURE_STARTED_AT="$after_payload" run_vault_check "" "")"
[[ "$out" == rc=1* ]] || fail "an unsupported --timestamp=unix must still page once the payload is expired: $out"

# (o) an unreadable payload path must SAY it fell back to the unit, so a drift is
# visible rather than silent.
out="$(VAULT_FIXTURE_PAYLOAD="$vault_tmp/absent-payload" \
  VAULT_FIXTURE_UNIT_FILE="$vault_tmp/old-unit.service" run_vault_check "" "")"
[[ "$out" == rc=1* ]] || fail "a unit fallback that is expired must page: $out"
grep -Fq 'vault exemption anchor unit=photos: unit fallback' <<<"$out" || \
  fail "an unreadable payload must log the unit fallback: $out"
grep -Fq "payload ${vault_tmp}/absent-payload unreadable" <<<"$out" || \
  fail "the fallback log must name the payload path it could not read: $out"

# (p) neither anchor resolvable and no record: nothing proves the payload is
# unprimed, so this pages instead of assuming the deploy window.
out="$(VAULT_FIXTURE_PAYLOAD="$vault_tmp/absent-payload" run_vault_check "" "")"
[[ "$out" == rc=1* ]] || fail "an unresolvable anchor must page rather than exempt: $out"
grep -Fq 'no completed snapshot on record' <<<"$out" || \
  fail "an unresolvable anchor must page with the missing-record reason: $out"
grep -Fq 'mtime=unresolved' <<<"$out" || \
  fail "an unresolvable anchor must say so in the log: $out"

# (q) a directory at VAULT_PAYLOAD_PATH is not an anchor: its mtime moves whenever
# any entry in it changes. It must be treated as unreadable and fall back.
out="$(VAULT_FIXTURE_PAYLOAD="$vault_tmp" VAULT_FIXTURE_UNIT_FILE="$vault_tmp/old-unit.service" \
  run_vault_check "" "")"
grep -Fq 'vault exemption anchor unit=photos: unit fallback' <<<"$out" || \
  fail "a directory must not be used as the payload anchor: $out"

echo "ok - vault source age, priming, coverage and damage decisions"

# --- neither check may mask the other ---------------------------------------
# Static: both checks are called unconditionally and the unit fails if either did.
grep -Fq 'if check_vault_points; then' "$SCRIPT" || \
  fail "the freshness unit must call check_vault_points"
grep -Fq 'if check_paired_points; then' "$SCRIPT" || \
  fail "the freshness unit must call check_paired_points"
grep -Fq '(( ! storage_ok || ! vault_ok || ! paired_ok ))' "$SCRIPT" || \
  fail "the unit must fail when any of the three checks failed"
vault_call_line="$(grep -n 'if check_vault_points; then' "$SCRIPT" | head -n 1 | cut -d: -f1)"
paired_call_line="$(grep -n 'if check_paired_points; then' "$SCRIPT" | head -n 1 | cut -d: -f1)"
[[ -n "${vault_call_line}" && -n "${paired_call_line}" ]] || \
  fail "cannot locate both check call sites"
(( vault_call_line < paired_call_line )) || \
  fail "the vault check must be evaluated before the paired check (line ${vault_call_line} vs ${paired_call_line})"
echo "ok - both checks are wired and neither short-circuits the other"

# Executed: a stale vault source AND a missing Kopia env file in the same run must
# produce BOTH pages. Moving the vault check earlier without combining the results
# traded one mask for the other: the vault page went out and the paired failure
# produced nothing.
mkdir -p "$tmp/bin"
printf 'NTFY_SERVER=http://localhost\nNTFY_TOPIC=test-topic\n' >"$tmp/ntfy.env"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"$CAPTURE"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/bin/logger"
printf '#!/usr/bin/env bash\nexit 1\n' >"$tmp/bin/kopia"
# util-linux mountpoint is absent on macOS; the fixtures pin one mounted tier.
printf '#!/usr/bin/env bash\nexit 0\n' >"$tmp/bin/mountpoint"
cp "$vault_tmp/bin/systemctl" "$tmp/bin/systemctl"
chmod +x "$tmp/bin/curl" "$tmp/bin/logger" "$tmp/bin/kopia" "$tmp/bin/systemctl" "$tmp/bin/mountpoint"
record "$(( now - 9 * 86400 ))" photos >"$vault_tmp/stale-both"
# Only the Kopia binary path is remapped (there is no /usr/bin/kopia off Core), so
# the paired path reaches its environment-file check exactly as it would on the
# host instead of stopping at the binary. The roster and record directory are set
# through the overrides the script actually reads.
sed "s#^KOPIA_BIN=/usr/bin/kopia#KOPIA_BIN=$tmp/bin/kopia#" "$SCRIPT" >"$vault_tmp/both-freshness"
: >"$vault_tmp/both-request"
rm -rf "$vault_tmp/state"
mkdir -p "$vault_tmp/state"
cp "$vault_tmp/stale-both" "$vault_tmp/state/last-vault-snapshot.photos"
cp "$vault_tmp/stale-both" "$vault_tmp/state/last-vault-snapshot.triage"
set +e
KOPIA_ENV_FILE="$vault_tmp/absent.env" \
  KOPIA_VAULT_SOURCES_PATH="$roster_tmp" \
  KOPIA_VAULT_STATE_DIR="$vault_tmp/state" \
  NTFY_ENV="$tmp/ntfy.env" \
  HL_STORAGE_MOUNTS="/" \
  CAPTURE="$vault_tmp/both-request" \
  VAULT_FIXTURE_STUB_DIR="$stub_dir" \
  PATH="$tmp/bin:$PATH" \
  bash "$vault_tmp/both-freshness" >"$vault_tmp/both.out" 2>&1
both_rc=$?
set -e
[[ "$both_rc" -ne 0 ]] || fail "two failures must still fail the unit"
grep -Fqx 'Title: homelab-vault backup stale' "$vault_tmp/both-request" || \
  fail "a stale vault source must page even when the paired path also fails: $(cat "$vault_tmp/both-request")"
grep -Fqx 'Title: homelab-kopia-backup stale' "$vault_tmp/both-request" || \
  fail "a paired failure must page even when the vault source is also stale: $(cat "$vault_tmp/both-request")"
grep -Fq 'missing Kopia environment file' "$vault_tmp/both-request" || \
  fail "the paired page must carry its own reason: $(cat "$vault_tmp/both-request")"
grep -Fq 'older than 192h' "$vault_tmp/both-request" || \
  fail "the vault page must come from the stale-record branch: $(cat "$vault_tmp/both-request")"
[[ "$(grep -c '^Title: ' "$vault_tmp/both-request")" -eq 2 ]] || \
  fail "exactly two pages must be sent, one per failure: $(cat "$vault_tmp/both-request")"
echo "ok - both failures page in one run (no mask in either direction)"

# A page channel that cannot be configured must not abort the run: both checks have
# to complete and leave both reasons in the journal, instead of one check dying on a
# bare `NTFY_SERVER required` bash error with nothing recorded.
printf 'NTFY_TOPIC=test-topic\n' >"$vault_tmp/malformed-ntfy.env"   # no NTFY_SERVER
: >"$vault_tmp/malformed-request"
set +e
KOPIA_ENV_FILE="$vault_tmp/absent.env" \
  KOPIA_VAULT_SOURCES_PATH="$roster_tmp" \
  KOPIA_VAULT_STATE_DIR="$vault_tmp/state" \
  NTFY_ENV="$vault_tmp/malformed-ntfy.env" \
  HL_STORAGE_MOUNTS="/" \
  CAPTURE="$vault_tmp/malformed-request" \
  VAULT_FIXTURE_STUB_DIR="$stub_dir" \
  PATH="$tmp/bin:$PATH" \
  bash "$vault_tmp/both-freshness" >"$vault_tmp/malformed.out" 2>&1
malformed_rc=$?
set -e
[[ "$malformed_rc" -ne 0 ]] || fail "two failures must still fail the unit without a page channel"
[[ ! -s "$vault_tmp/malformed-request" ]] || \
  fail "a malformed ntfy env must not send a page: $(cat "$vault_tmp/malformed-request")"
grep -Fq 'vault source freshness failed' "$vault_tmp/malformed.out" || \
  fail "the vault reason must still be recorded: $(cat "$vault_tmp/malformed.out")"
grep -Fq 'paired Immich freshness failed' "$vault_tmp/malformed.out" || \
  fail "the paired reason must still be recorded, not aborted away: $(cat "$vault_tmp/malformed.out")"
grep -Fq 'page skipped: ntfy env lacks NTFY_SERVER or NTFY_TOPIC' "$vault_tmp/malformed.out" || \
  fail "the page-skip reason must be logged: $(cat "$vault_tmp/malformed.out")"
if grep -Fq 'NTFY_SERVER required' "$vault_tmp/malformed.out"; then
  fail "a malformed ntfy env must not abort the shell: $(cat "$vault_tmp/malformed.out")"
fi
echo "ok - a malformed ntfy env still records both reasons"

# --- executed: a stale source actually reaches the alert channel --------------
# page_vault -> send_page -> curl, with a stub curl capturing the request. This is
# the proof that the mechanism fails AND pages, not just that a string exists.
alert_tmp="$tmp/vault-alert"
mkdir -p "$alert_tmp/bin"
cat >"$alert_tmp/ntfy.env" <<'EOF'
NTFY_SERVER=http://localhost
NTFY_TOPIC=test-topic
EOF
cat >"$alert_tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$CAPTURE"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$alert_tmp/bin/logger"
cp "$vault_tmp/bin/systemctl" "$alert_tmp/bin/systemctl"
chmod +x "$alert_tmp/bin/curl" "$alert_tmp/bin/logger" "$alert_tmp/bin/systemctl"

record "$(( now - 9 * 86400 ))" photos >"$vault_tmp/stale-photos"
run_alert_check() { # <photos record>
  : >"$alert_tmp/request"
  rm -rf "$alert_tmp/state"
  mkdir -p "$alert_tmp/state"
  cp "$1" "$alert_tmp/state/last-vault-snapshot.photos"
  cp "$1" "$alert_tmp/state/last-vault-snapshot.triage"
  (
    set -Eeuo pipefail
    VAULT_STATE_DIR="$alert_tmp/state"
    VAULT_SOURCES_PATH="$roster_tmp"
    VAULT_ROOT="$vault_tmp/trees"
    VAULT_MAX_AGE_HOURS=192
    VAULT_RECORD_PREFIX=last-vault-snapshot
    VAULT_PAYLOAD_PATH="$vault_tmp/payload"
    LOG_TAG=homelab-kopia-freshness
    NTFY_ENV="$alert_tmp/ntfy.env"
    CAPTURE="$alert_tmp/request"
    VAULT_FIXTURE_STUB_DIR="$stub_dir"
    export CAPTURE PATH VAULT_FIXTURE_STUB_DIR
    PATH="$alert_tmp/bin:$PATH"
    export PATH
    eval "$(sed -n '/^log()/,/^}/p' "$SCRIPT")"
    eval "$send_src"
    eval "$page_src"
    eval "$recorded_src"
    eval "$file_mtime_src"
    eval "$unit_epoch_src"
    eval "$install_anchor_src"
    eval "$vault_record_path_src"
    eval "$vault_timer_name_src"
    eval "$vault_service_name_src"
    eval "$vault_roster_src"
    eval "$vault_units_src"
    eval "$vault_unit_rows_src"
    eval "$timer_state_src"
    eval "$timer_active_src"
    eval "$running_src"
    eval "$started_epoch_src"
    eval "$could_run_src"
    eval "$sources_present_src"
    eval "$check_unit_src"
    eval "$check_points_src"
    check_vault_points
  ) 2>&1
}

set +e
out="$(run_alert_check "$vault_tmp/stale-photos")"
rc=$?
set -e
[[ "$rc" -ne 0 ]] || fail "a stale source must fail the freshness unit (rc=$rc)"
grep -Fqx 'Title: homelab-vault backup stale' "$alert_tmp/request" || \
  fail "the vault page must use its own title: $(cat "$alert_tmp/request")"
grep -Fq 'Vault Kopia source photos freshness failed: newest point is older than 192h' \
  "$alert_tmp/request" || \
  fail "the vault page body must state the failing source and reason: $(cat "$alert_tmp/request")"
grep -Fq 'journalctl -u kopia-vault-snapshot@photos.service -n 50' "$alert_tmp/request" || \
  fail "the vault page must point at that source's journal: $(cat "$alert_tmp/request")"
grep -Fqx 'Priority: urgent' "$alert_tmp/request" || \
  fail "the vault page must be high priority: $(cat "$alert_tmp/request")"
echo "ok - a stale source pages through ntfy with its own unit"

# A fresh point for every source must not send anything.
record "$(( now - 3600 ))" photos >"$vault_tmp/fresh-photos-2"
set +e
run_alert_check "$vault_tmp/fresh-photos-2" >/dev/null 2>&1
rc=$?
set -e
[[ "$rc" -eq 0 ]] || fail "fresh points must pass the freshness unit (rc=$rc)"
[[ ! -s "$alert_tmp/request" ]] || fail "fresh points must not page: $(cat "$alert_tmp/request")"
echo "ok - fresh sources stay silent"

# #769: a repository read that never returns must not leave the hourly check
# `activating` indefinitely. On 2026-11-22 `kopia snapshot list` hung for 1d13h,
# so freshness stopped being reported while the expiry gate was already refusing.
# The helper bounds the read itself and pages with the timeout as the reason; the
# unit carries a TimeoutStartSec backstop for anything the helper cannot kill.
list_snapshots_src="$(sed -n '/^list_snapshots()/,/^}/p' "$SCRIPT")"
[[ -n "$list_snapshots_src" ]] || fail "list_snapshots not found in the freshness script"
grep -Fq 'timeout --signal=TERM --kill-after=30 "${KOPIA_READ_TIMEOUT}"' <<<"$list_snapshots_src" || \
  fail "the repository listing must be bounded by KOPIA_READ_TIMEOUT: $list_snapshots_src"
grep -Fq 'HL_KOPIA_READ_TIMEOUT_SECONDS:-900' "$SCRIPT" || \
  fail "the repository read timeout must default to 15 min"
grep -Eq 'timed out after \$\{KOPIA_READ_TIMEOUT\}s' "$SCRIPT" || \
  fail "a timed-out repository read must page with the timeout as its reason"
freshness_service_section="$(sed -n '/^\[Service\]/,/^\[/p' "$SERVICE")"
grep -Eq '^TimeoutStartSec=[0-9]+(s|min|h)$' <<<"$freshness_service_section" || \
  fail "homelab-kopia-freshness.service must bound the oneshot with a finite TimeoutStartSec (unbounded leaves it activating forever)"
grep -Fqx 'TimeoutStopSec=60s' <<<"$freshness_service_section" || \
  fail "homelab-kopia-freshness.service must bound the stop phase"

# Executed: a listing that never returns is killed, the run fails, and the page
# names the timeout instead of hanging or reporting a generic listing failure.
hang_tmp="$tmp/hang"
mkdir -p "$hang_tmp/bin" "$hang_tmp/state"
cat >"$hang_tmp/ntfy.env" <<'EOF'
NTFY_SERVER=http://localhost
NTFY_TOPIC=test-topic
EOF
cat >"$hang_tmp/kopia.env" <<'EOF'
KOPIA_SERVER_URL=https://kopia.example.test
KOPIA_USER=core
KOPIA_PASSWORD=placeholder-not-a-secret
EOF
chmod 600 "$hang_tmp/kopia.env"
cat >"$hang_tmp/bin/kopia" <<'EOF'
#!/usr/bin/env bash
exec sleep 120
EOF
cat >"$hang_tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"$CAPTURE"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$hang_tmp/bin/logger"
# The env file is owned by the test user, not root, so the unit's ownership guard
# is stubbed for that one probe; every other stat call keeps the real answers.
cat >"$hang_tmp/bin/stat" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-c" && "$2" == "%u:%a" ]]; then printf '0:600\n'; exit 0; fi
for candidate in /usr/bin/stat /bin/stat; do
  if [[ -x "$candidate" ]]; then exec "$candidate" "$@"; fi
done
exit 1
EOF
chmod +x "$hang_tmp/bin/kopia" "$hang_tmp/bin/curl" "$hang_tmp/bin/logger" "$hang_tmp/bin/stat"
sed -e "s#^KOPIA_BIN=/usr/bin/kopia#KOPIA_BIN=$hang_tmp/bin/kopia#" \
  -e "s#^CONFIG_PATH=/var/lib/kopia/repository.config#CONFIG_PATH=$hang_tmp/repository.config#" \
  "$SCRIPT" >"$hang_tmp/hang-freshness"
printf 'fake connected repository\n' >"$hang_tmp/repository.config"
record "$(( now - 3600 ))" photos >"$hang_tmp/fresh-rec"
cp "$hang_tmp/fresh-rec" "$hang_tmp/state/last-vault-snapshot.photos"
cp "$hang_tmp/fresh-rec" "$hang_tmp/state/last-vault-snapshot.triage"
stub_answers service_active inactive
stub_answers enabled enabled
stub_answers timer_active active
: >"$hang_tmp/request"
hang_started="$(date +%s)"
set +e
KOPIA_ENV_FILE="$hang_tmp/kopia.env" \
  KOPIA_VAULT_SOURCES_PATH="$roster_tmp" \
  KOPIA_VAULT_STATE_DIR="$hang_tmp/state" \
  NTFY_ENV="$hang_tmp/ntfy.env" \
  HL_STORAGE_MOUNTS="/" \
  HL_KOPIA_READ_TIMEOUT_SECONDS=2 \
  CAPTURE="$hang_tmp/request" \
  VAULT_FIXTURE_STUB_DIR="$stub_dir" \
  PATH="$hang_tmp/bin:$vault_tmp/bin:$tmp/bin:$PATH" \
  bash "$hang_tmp/hang-freshness" >"$hang_tmp/out" 2>&1
hang_rc=$?
set -e
hang_elapsed=$(( $(date +%s) - hang_started ))
[[ "$hang_rc" -ne 0 ]] || fail "a hung repository read must fail the freshness unit (rc=$hang_rc)"
(( hang_elapsed < 30 )) || \
  fail "a hung repository read must be killed by its own bound, not left running (elapsed=${hang_elapsed}s)"
grep -Fqx 'Title: homelab-kopia-backup stale' "$hang_tmp/request" || \
  fail "a timed-out read must page through the paired alert title: $(cat "$hang_tmp/request" 2>/dev/null)"
grep -Fq 'timed out after 2s' "$hang_tmp/request" || \
  fail "the page must name the timeout, not a generic listing failure: $(cat "$hang_tmp/request" 2>/dev/null)"
echo "ok - a hung repository read times out, fails the unit and pages"

# #697: a storage tier that is only a directory on the root disk must page, a
# mounted tier must stay silent, and two missing tiers must still be one page.
storage_src="$(sed -n '/^check_storage_mounts()/,/^}/p' "$SCRIPT")"
page_storage_src="$(sed -n '/^page_storage()/,/^}/p' "$SCRIPT")"
[[ -n "$page_storage_src" ]] || fail "page_storage not found in the freshness script"
[[ -n "$storage_src" ]] || fail "storage mount check not found in the freshness script"
grep -Fq 'HL_STORAGE_MOUNTS:-/srv/vault /srv/data' "$SCRIPT" || \
  fail "storage mounts default must cover both Core tiers"
storage_tmp="$(mktemp -d)"
mkdir -p "$storage_tmp/tier-a" "$storage_tmp/tier-b" "$storage_tmp/bin"
# `mountpoint` is util-linux; stub it so the test is host-independent and only /
# counts as mounted.
printf '#!/usr/bin/env sh\n[ "$2" = "/" ]\n' >"$storage_tmp/bin/mountpoint"
chmod +x "$storage_tmp/bin/mountpoint"
run_storage_check() { # <mount list>
  (
    set +e
    PATH="$storage_tmp/bin:$PATH"
    STORAGE_MOUNTS="$1"; STORAGE_PAGE_SENT=0
    log() { printf 'LOG %s\n' "$*"; }
    send_page() { printf 'PAGE %s\n' "$2"; }
    eval "$page_storage_src"
    eval "$storage_src"
    check_storage_mounts
    printf 'exit=%s\n' "$?"
  )
}
mounted_out="$(run_storage_check "/")"
grep -Fq 'exit=0' <<<"$mounted_out" || fail "a mounted tier must pass: $mounted_out"
if grep -Fq 'PAGE ' <<<"$mounted_out"; then
  fail "a mounted tier must not page: $mounted_out"
fi
absent_out="$(run_storage_check "/ $storage_tmp/tier-a")"
grep -q '^PAGE ' <<<"$absent_out" || fail "an unmounted tier must page: $absent_out"
grep -Fq "${storage_tmp}/tier-a is not a mount point" <<<"$absent_out" || \
  fail "the page must name the unmounted path: $absent_out"
grep -Fq 'exit=1' <<<"$absent_out" || fail "an unmounted tier must fail the unit: $absent_out"
two_out="$(run_storage_check "$storage_tmp/tier-a $storage_tmp/tier-b")"
[[ "$(grep -c '^PAGE ' <<<"$two_out")" -eq 1 ]] || \
  fail "two missing tiers must still be one page: $two_out"
rm -rf "$storage_tmp"
echo "ok - an unmounted storage tier pages and fails the unit"

echo "Kopia paired freshness tests passed."
