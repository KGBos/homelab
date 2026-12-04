# Nexus maintenance adapter

`maintenance-adapter.py` is a manually invoked, user-context adapter for the
shared host-maintenance result contract. It needs no resident patch agent or
scheduled task. Run it from the clean, committed homelab checkout on Nexus as
Leon:

```sh
umask 077
private_dir=$(mktemp -d)
python3 hosts/nexus/maintenance/maintenance-adapter.py check > "$private_dir/check.json"
run_id=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["run_id"])' < "$private_dir/check.json")
python3 hosts/nexus/maintenance/maintenance-adapter.py plan --run-id "$run_id" > "$private_dir/plan.json"
# Review the plan and record the check and plan on Core.
# On Core, run authorize-apply and begin-apply for nexus and this run ID.
# Transfer the original begin-apply output into this private directory with mode 0600.
digest=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["plan_digest"])' < "$private_dir/plan.json")
python3 hosts/nexus/maintenance/maintenance-adapter.py apply \
  "$private_dir/plan.json" --approve-plan "$digest" --authorization "$private_dir/begun.json"
```

The adapter rejects non-macOS execution, any user other than `leon`, a dirty
maintenance policy, and any Tailscale node whose hostname or hashed node ID
does not match the Nexus identity pinned in `config/host-maintenance.json`. The
plan is persisted mode 0600 in the private host-maintenance state directory and
bound to the committed policy revision and canonical SHA-256 digest. Apply
requires the operator to pass that exact reviewed digest; it compares the
external plan file with the persisted plan, records a mode-0600 approval receipt,
and re-reads inventory before applying. One exact formula or cask runs per
command in Leon's context. A host-local lock rejects overlapping runs. The same
run ID reconnects to saved per-package progress; completed items are not
repeated, while interrupted or failed items are re-inventoried before a safe
retry. A mutating resume needs the original consumed Core authorization. Keep
partial results local and record only the final apply on Core. Apply replay
returns the saved result. Use Core's verify phase for later service checks.
To close a saved failed apply without retrying packages, use the same apply
command with `--close-failed` and record the returned failure on Core.

Before accepting an apply and again before each package, the adapter requires at
least 5 GiB free on `/`, no `/var/run/homelab/maintenance-denied` marker, and
15 minutes without keyboard/mouse input as reported by macOS `IOHIDSystem`,
and no macOS update staged for restart (`InstallAtLogout` in
`/Library/Updates/index.plist`).
Unknown gate state fails closed as `DEFERRED_IN_USE`. The 5 GiB floor is a
conservative local preflight; it does not predict each package's actual space
needs. After apply, the adapter verifies Tailscale reachability to `core` and
the Core share `Vault` (`//core/Vault` or the full MagicDNS name) mounted as
`smbfs` at `/Volumes/Vault`. The check id stays `helix-smb`. Set `NEXUS_HELIX_SMB_MOUNT` when that share uses another
local mount path; the override does not change the required SMB source/share.
The verifier also opens and reads one directory entry (without printing names)
so a stale mount-table row alone cannot pass the check. The adapter requires a
clean Git worktree before any check, plan, or apply command.

A cask is additionally gated per item. Before upgrading a cask the adapter
resolves the app bundles Homebrew installs and skips that single item while the
app is running with a window on screen; an app merely running in the background
is still upgraded, and a cask that is not running is always eligible. The
visible-window census comes from a compiled CoreGraphics helper
(`window_count.swift`), not System Events: System Events needs Accessibility that
a headless or scheduled run does not inherit, and it reports zero windows while
the display is asleep, which would misread a sleeping screen as "nothing is
open". When the census is unavailable a running app fails closed and the item is
skipped. A skipped cask leaves the run at `UPDATE_AVAILABLE` with a `CASK_IN_USE`
finding, so a deliberate hold is never reported as `HEALTHY`.

Homebrew inventory disables auto-update for each command and records the
installed formula/cask tap as `source`. Only the `homebrew/core` and
`homebrew/cask` taps listed in policy may enter a plan; entries with missing or
unapproved provenance are omitted and counted in a sanitized warning. Result
owners come from the host policy. macOS update discovery records
`Apple:softwareupdate` and remains plan-only. Apply invokes Homebrew with the
source-qualified target from the plan (for example,
`homebrew/core/yt-dlp`), so a duplicate package name in another tap cannot
redirect an approved update. The source is rechecked against current policy
before the command is run.

Casks whose cask declares `auto_updates` (or `version :latest`) keep their own
updater and are excluded from plans, with the count reported as
`CASK_SELF_UPDATING_EXCLUDED`. Version `:latest` casks cannot be version-
compared, so including them would reinstall on every run. This is plan scope,
not an eligibility gate.

`softwareupdate -l` is used only for discovery. When macOS reports update
details, the plan contains a `macos-updates` report item with `review-plan-only`;
apply records it as skipped. Apply results and partial-failure results conform
to the shared result schema and record package-level progress. This adapter has
no `softwareupdate --install`,
major-upgrade, wake, reboot, remote-shell, or automatic scheduling path.

The adapter emits one JSON result matching
[`config/host-maintenance-result.schema.json`](../../../config/host-maintenance-result.schema.json).
The Core controller integration/collection path is separate; this adapter does
not claim that its output has been uploaded or accepted by Core.

## Storage watcher adapter

`storage-watch-adapter.py` covers the `storage-dropout-watch` artifact only; one
run never mixes it with Homebrew. Same user, identity pin, gates, lock and Core
authorization. Run it from a clean checkout of `master` with `origin/master`
fetched, with [uv](https://docs.astral.sh/uv/) installed:

```sh
umask 077
private_dir=$(mktemp -d)
A=hosts/nexus/maintenance/storage-watch-adapter.py
python3 $A check > "$private_dir/check.json"
run_id=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["run_id"])' < "$private_dir/check.json")
python3 $A plan --run-id "$run_id" > "$private_dir/plan.json"
# Review; record check and plan on Core; run authorize-apply and begin-apply
# there; copy the begin-apply output here as begun.json with mode 0600.
digest=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["plan_digest"])' < "$private_dir/plan.json")
python3 $A apply "$private_dir/plan.json" --approve-plan "$digest" --authorization "$private_dir/begun.json" > "$private_dir/apply.json"
# Record apply.json on Core, then:
python3 $A verify --run-id "$run_id" > "$private_dir/observation.json"
# Core: host-maintenance-controller verify --host nexus --run-id <id> --observation-file observation.json
```

It needs an existing LaunchAgent (the webhook URL is read from it and never
printed) and `webhook.secret` in the watcher state directory. A failed apply
restores the previous LaunchAgent and program; `ROLLBACK_FAILED` means check the
watcher by hand using the [host README](../README.md#roll-back). Interrupting an apply
restores the previous watcher; running apply again with the same files repeats
the install. If the process was killed outright, or interrupted again during
that restore, check
`launchctl print gui/$(id -u)/com.leon.storage-dropout-watch` and, if the job is
not loaded, `launchctl bootstrap gui/$(id -u)
~/Library/LaunchAgents/com.leon.storage-dropout-watch.plist`. The checks do not
prove the new interpreter can read every external volume; look at `latest.json`
and `launchd.err.log` after the first install.
