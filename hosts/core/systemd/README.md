# Core units

This file owns the reconstructable unit inventory and install order. Live
enabled/failed state belongs in `systemctl`; unlisted units are
not part of the repository baseline.

## Inventory

| Unit | Purpose | Trigger |
| --- | --- | --- |
| `core-wol.service` / `.timer` | Arm Core Wake-on-LAN and rearm it after boot | One-shot / boot timer |
| `homelab-backup.service` / `.timer` | Create and replicate the small-state stamp | Failure-paged / daily at 07:45 (±10 min) |
| `homelab-backup-freshness.service` / `.timer` | Page stale or missing local stamps (the remote check is dormant while replication is retired) | One-shot / every 6h |
| `homelab-container-alerts.service` / `.timer` | Page ntfy when a container restarts (restart count rises) or the kernel OOM killer or earlyoom kills a process; the first run is a silent baseline | One-shot / every 10 min |
| `homelab-reboot-required.path` | One ntfy notice per boot when an update needs a reboot, through `homelab-backup-onfailure@`; install steps in [`../README.md`](../README.md#updates) | `/run/reboot-required` exists |
| `homelab-backup-onfailure@.service` | Page backup failures with the failed unit name | `OnFailure=...@%n.service` |
| `homelab-kopia-backup.service` / `.timer` | Paired Immich media/database backup with repository retention | One-shot / nightly at 02:00 (±10 min) |
| `homelab-kopia-verify-full.service` / `.timer` | Full (100%) Kopia repository verification of the newest paired Immich point; writes the record the nightly expiry gate reads | One-shot / weekly Sat 03:30 |
| `homelab-kopia-freshness.service` / `.timer` | Page stale, missing or incomplete paired Immich Kopia points, and a weekly vault point that stops advancing | One-shot / hourly |
| `kopia-core-snapshot.service` / `.timer` | Scheduled Core appdata, newest stamp recovery set (dumps, encrypted secrets, Git bundle, host config) and Porkbun env snapshot (restore undrilled) | Failure-paged / every 12h |
| `kopia-vault-snapshot@.service` + `kopia-vault-<source>.timer` (one per source) | Per-source Kopia snapshots of the Core vault (`/srv/vault`), one instance per source in `config/kopia-vault-sources.tsv`, each gated on the vault mount | Failure-paged + hourly per-source freshness watch / one timer per source, staggered 12 h across Sun 05:30–Thu 05:30 (`Persistent=true`) |
| `kopia-vault-retry@.service` / `.timer` (one per source) | Re-run one failed vault snapshot after 30 min, at most three attempts, so a missing device does not wait a week; armed by the snapshot unit's `OnFailure=` | Per failure / one shot at 30 min |
| `homelab-git-pull.service` / `.timer` | Fast-forward a clean Core tree to `origin/master`; with auto-deploy, sends one ntfy message per merge pulled ("Apps changed: none" for docs-only merges). Fails closed and pages ntfy if dirty worktree freezes deployment or root files present; auto-deploy retries are capped at 3 per commit, then page once | One-shot / every 5m (OnFailure paged) |
| `btrfs-scrub-data.timer` | Weekly Btrfs scrub of the `/srv/data` (Glyph) media filesystem | Weekly Sun 02:00 (`Persistent=true`) |
| `btrfs-scrub-vault.timer` | Monthly Btrfs scrub of the `/srv/vault` (ProBox) vault filesystem | Monthly on the 1st at 04:00 (`Persistent=true`) |
| `btrfs-scrub@.service` | Run one scrub, then print its status; fail the unit so the handler pages | `OnFailure=` of itself, started by the two timers |
| `btrfs-scrub-failure@.service` | Page a scrub failure with the volume, the symptom and the command that inspects it | `OnFailure=btrfs-scrub@%i.service` |
| `srv-data.mount` | Native Core Btrfs media filesystem | Host-generated mount |
| `srv-vault.mount` | Native Core Btrfs multi-disk vault filesystem (ProBox) | Host-generated mount |
| `docker.service.d/override.conf` | Order Docker after Core storage mounts | Drop-in for distro `docker.service` |
| `beszel-agent.service` | Send Core metrics to Beszel | Always on |
| `statsd.service` | Agent for the Stats macOS menu-bar app (remote monitoring) | Always on |
| `moonlight-proxy.service` | Loopback TCP relay for the Moonlight web page on Mainframe | Always on |
| `tailscaled-pihole.service` | Second Tailscale node that serves the Pi-hole dashboard | Always on |
| `homelab-kopia-proxy.service` | Loopback TCP relay for the Nexus Kopia Tailscale Service | Always on |

The Restic and Kopia units are distinct, and so are the two Kopia
implementations. `homelab-kopia-backup` is the review-gated implementation and
runs the quiesced nightly pair with repository retention.
`kopia-core-snapshot` remains the scheduled Core small-state snapshot against
the Nexus Kopia repository. `kopia-vault-snapshot@<source>` is the third
schedule: one unit per vault source, enumerated in
[`config/kopia-vault-sources.tsv`](../../../config/kopia-vault-sources.tsv), so a
failure costs one source's walk instead of a whole night and a retry resumes real
progress. That split is the fix for the twelve-day vault gap: the previous single
`kopia-vault-weekly` run over the whole 14 TiB mount took 13-22 h, two runs died
after 16-22 h on a dropped connection to the Nexus repository server
(`error checkpointing: ... EOF: EOF`), and the newest complete vault point sat at
2026-10-21 for twelve days
([#654](https://github.com/KGBos/homelab-infra/issues/654)). One source failing
never stops the others: the instances carry no dependency on each other, and the
only link between the timers is their staggered schedule.

Every instance still carries the vault's own mount gate, because its source paths
only make sense on the vault. `RequiresMountsFor=/srv/vault` plus
`After=srv-vault.mount` hold the run until the mount unit is active, and
[`backups/kopia-vault-snapshot.sh`](../../../backups/kopia-vault-snapshot.sh)
re-asserts before it snapshots: `/srv/vault` is a mount point, it resolves back to
`/srv/vault`, it is Btrfs, it carries the
`LABEL=ProBox` volume identity, it is not the root filesystem's own
device, the tree still carries the `photos/` and `private/` members, and the
unit's own source paths exist and are not empty. A path check alone would not
catch `mount --bind / /srv/vault` or a wrong fstab UUID, which land at the right
path reading the wrong filesystem, and "not the root device" alone would accept
any other Btrfs disk. That matters because the timers are `Persistent=true`: a run
missed while Core was down fires at the next boot, which is the cold-boot window
where the USB enclosure is still spinning up. Without these guards the job would
record the empty root-filesystem directory as a recovery point
([#554](https://github.com/KGBos/homelab-infra/issues/554);
[`vault-mount-resilience.md`](https://github.com/KGBos/homelab-infra/blob/master/docs/runbooks/vault-mount-resilience.md)
section 4.2).

A run that fails pages through `OnFailure=` as any other unit would, naming the
source's own journal. It also arms `kopia-vault-retry@<source>.timer`, which
starts `kopia-vault-retry@<source>.service` 30 minutes later; that service runs
[`backups/kopia-vault-retry.sh`](../../../backups/kopia-vault-retry.sh), which
starts the snapshot unit again and stops after three attempts
(`/var/lib/kopia/retry.<source>`, cleared by the payload after a completed run).
This exists because `RequiresMountsFor=` failing is not retried by systemd at all:
a missing device meant no attempt until the next weekly `OnCalendar` elapse, which
is how `personal` stayed unretried after its 2026-11-10 timeout (#725). The retry
timer deliberately does not carry the mount gate itself - scheduling the next
attempt is its job while the device is absent - and after the third attempt the
freshness check below is the page that a person acts on. The failure modes that
never fail the unit are covered by
`homelab-kopia-freshness`, per source: each payload run writes
`/var/lib/kopia/last-vault-snapshot.<source>` after a completed snapshot, and the
hourly check pages when that source's record is missing, damaged, dated in the
future, or older than the window its roster row declares (`window_hours`, default
8 days - one weekly interval plus a day of slack). It also pages when the source's
own timer is `disabled`, `masked`, `masked-runtime` or `not-found`, when an
enabled timer is stopped (`inactive` or `failed`), and when one of the source's
paths is missing or empty - that last case even with a fresh record, because the
next run would otherwise record a successful empty point for that source. That
per-source coverage is the point of the split: one source silently stopping used
to be invisible behind a whole-vault record that still advanced.

Until a source has run once there is no record for it, so the check logs
`not yet primed` for that source and stays quiet rather than paging hourly
through the deploy window - see the priming step below, which is still worth
doing because it puts fresh points on the host and exercises the guards against
the real vault. That exemption is decided from the mtime of the record writer
(`backups/kopia-vault-snapshot.sh`, which arrives by `git pull` and runs in
place, so the unit's mtime does not move when it changes) and from a run of that
source that started after it landed - never from the timer's trigger history:
after an upgrade the timer has been firing for weeks under the previous payload,
so its `LastTriggerUSec` says nothing about the payload that was just pulled in.
A live run also suppresses that source's page, because this check is hourly and a
source's first pass can take hours.

`TimeoutStartSec=infinity` keeps a legitimate first pass from being aborted.
`JobTimeoutSec=18h` in `[Unit]` does not page: systemd cancels a timed-out job
without failing the unit or entering `failed`, so `OnFailure=` does not fire for
it, and the per-source freshness window is what makes the resulting silence
visible. Each source's timer is staggered 12 h from its neighbours so the normal
schedule does not run two multi-hour walks over the same USB volume at once on a
memory-starved host; that staggering is a resource schedule, not a dependency,
and a missed week catches up per source. The payload scripts live in
[`backups/`](../../../backups). Failures from the scheduled units page via
`homelab-backup-onfailure@<failed-unit>.service` instances, with a unit-specific
alert and journal path. The template's `%i` argument identifies the failed
source even when several instances share the same handler.

`homelab-kopia-verify-full` is deliberately separate from the nightly job
([#531](https://github.com/KGBos/homelab-infra/issues/531)). A full
(`--verify-files-percent=100`) repository verification reads the whole
repository — the 2026-10-18 run took 97m38s — and the nightly job holds the
shared lock `/run/homelab-backup.lock` for its whole duration, so running the
pass inline made the nightly job hold that lock long enough to refuse the
small-state backup (exit 75, no stamp, pages). The verify unit runs weekly on
its own timer, never takes the shared lock and never touches Immich; it writes
the durable `epoch=`-keyed record at `/var/lib/kopia/last-full-verify` that the
nightly expiry gate reads. The gate is unchanged: expiry still requires a recent
recorded full verification, and a missing or stale record still refuses to
expire. The unit's own bound is 8h: the earlier 4h bound was exceeded by a real
run on 2026-11-21, and a killed run writes no record, so a too-tight bound stalls
expiry for a week ([#769](https://github.com/KGBos/homelab-infra/issues/769)).
Its repository reachability preflight is bounded on its own (15 min) because
kopia's client has no read timeout, and a hung preflight would otherwise consume
the whole unit window before the verification started.

`homelab-kopia-freshness` bounds its own repository read (15 min default) and
its unit carries `TimeoutStartSec=30min` plus `TimeoutStopSec=60s`. Without a
bound, a half-open connection to the repository server left the hourly oneshot
`activating` for 1d13h on 2026-11-22, so freshness stopped being reported at all
([#769](https://github.com/KGBos/homelab-infra/issues/769)).

Enrollment, repository health, retention, and restore acceptance remain owned by
[backups/IMMICH-RECOVERY.md](../../../backups/IMMICH-RECOVERY.md).
Do not treat the retained Restic artifact, or a snapshot that no one has
restored, as proof of current media recovery.

`srv-data.mount` and `srv-vault.mount` are host-generated from `/etc/fstab`.
To ensure container workloads with bind mounts into persistent storage (such as
`photos-server` mounting `/srv/vault/photos/media`) do not race on cold
boot before multi-disk USB spin-up completes, `hosts/core/systemd/docker.service.d/override.conf`
orders `docker.service` with `After=srv-data.mount srv-vault.mount` and
`Wants=srv-data.mount srv-vault.mount`. `Wants=` is a soft dependency so that a storage
timeout does not prevent independent Core services (such as Pi-hole DNS or gateways) from
starting. Container-level fail-closed protection for Vault-dependent workloads is
enforced separately via `create_host_path: false` in `compose.yaml` (preventing silent
root-filesystem directory generation and container launch when unmounted) and mount
assertions in preflight. Do not recreate retired Helix SMB units.
The Servarr stack retired on 2026-09-21 (decision 0007); its
`homelab-servarr*` units are gone from the repository. A live host keeps them
until `scripts/retire servarr --apply` disables them and records tombstone evidence.

The executable `homelab-git-pull`, the backup
freshness helpers, and the Kopia payload scripts in `backups/` run in place from the worktree and need
execute permissions. Unit-file changes require installation plus
`systemctl daemon-reload`.

Two credentials are outside the encrypted app secret archive:
`/etc/beszel-agent/{key,token}`. See
[secrets-inventory.md](https://github.com/KGBos/homelab-infra/blob/master/platform/secrets-inventory.md).

## Job heartbeats

Backups and watchdogs on Core and liteflix-server end with one `ExecStartPost=`
curl to an Uptime Kuma push monitor; Kuma pages through ntfy when the pings stop
(windows are in `apps/uptime-kuma/scripts/seed-monitors.sh`). The push URL holds
a token, so it lives in `/etc/kuma-push/<unit>.curlrc` (root, mode `0600`).
After `scripts/seed-kuma`, write the Core files without printing the tokens, then
install the changed units and `systemctl daemon-reload`:

```bash
sudo install -d -m 0700 /etc/kuma-push
for u in homelab-backup homelab-kopia-backup kopia-core-snapshot liteflix-kopia-backup; do
  sudo sqlite3 /srv/homelab/appdata/uptime-kuma/kuma.db "SELECT 'url = \"http://127.0.0.1:3002/api/push/' || push_token || '\"' FROM monitor WHERE name = 'Core $u'" |
    sudo sh -c "umask 077; cat > /etc/kuma-push/$u.curlrc"
done
```

For liteflix-server, run from a machine that reaches both hosts:

```bash
T=$(ssh core '. /srv/homelab/site/site.env && echo "$HL_TAILNET_DNS"')
ssh liteflix-server 'sudo install -d -m 0700 /etc/kuma-push'
for u in dumb-state-backup playback-watchdog torbox-429-watchdog container-health-watchdog; do
  ssh core "sudo sqlite3 /srv/homelab/appdata/uptime-kuma/kuma.db \"SELECT 'url = \\\"https://uptime-kuma.$T/api/push/' || push_token || '\\\"' FROM monitor WHERE name = 'liteflix-server $u'\"" |
    ssh liteflix-server "sudo sh -c 'umask 077; cat > /etc/kuma-push/$u.curlrc'"
done
```

A new monitor shows Down until its first ping. If the job's last run was good,
send that first ping by hand: `sudo curl -fsS -o /dev/null -K /etc/kuma-push/<unit>.curlrc`.

## Btrfs scrub monitoring

Two timers run `btrfs-scrub@<instance>.service` against the two Btrfs
filesystems Core keeps data on: `/srv/data` (Glyph) weekly on Sundays at 02:00
and `/srv/vault` (ProBox) monthly on the 1st at 04:00, both `Persistent=true`
so a run missed while Core is down fires at the next boot. The service is
`Type=oneshot` and runs `btrfs scrub start -B`, so a scrub that finds checksum
or I/O errors exits non-zero, fails the unit, and fires
`btrfs-scrub-failure@%i.service`. That handler runs the notifier with the
volume, the failure class and the message; the notifier appends
`/var/log/smartd_alerts.log`, logs at `daemon.crit`, broadcasts with `wall`,
and pushes to the ntfy topic in
`/srv/homelab/secrets/uptime-kuma/ntfy.env`.

`/usr/local/bin/smartd-notify.sh` is shared: `/etc/smartd.conf` also calls it
as smartd's `-M exec` handler, so SMART temperature and sector events reach the
same log, journal, terminal and push channel. It is tracked at
[`scripts/smartd-notify.sh`](../../../scripts/smartd-notify.sh) and installed as
a root-owned copy rather than run from the worktree, because smartd and the
unit both invoke it as root.

The handler's `Environment=` values must stay quoted. Written unquoted,
`SMARTD_MESSAGE=CRITICAL: ...` parsed as `SMARTD_MESSAGE=CRITICAL:` plus a
dozen invalid assignments that systemd discarded, so a real scrub failure
paged `Message: CRITICAL:` with no volume, no symptom and no remedy. The
truncation is invisible at runtime - only `systemd-analyze verify` warns about
it - which is why [`scripts/tests/systemd-units.sh`](../../../scripts/tests/systemd-units.sh)
now parses every tracked `Environment=` line instead of matching a phrase.
`%I` still expands to the instance name (`data`, `vault`) inside the quoted
value, so the message names the volume it is about.

### Installing the scrub set on an existing host

These files existed only on Core until 2026-10-21, so the live copies were the
last surviving version of what was actually running. The install loop below
overwrites them, so back them up and diff them first. The diff is also the cheap
way to confirm the host matches this page: when the files were adopted they were
compared with the live units, and three of them were byte-identical while the
notifier and the failure handler each differed by the whitespace and quoting
described below.

Core itself took this install on **2026-10-21**, so its copies now match the
tracked ones exactly and the diffs below are what a host that has *not* been
updated still shows. Core's pre-install copies were kept at
`/root/systemd-backup-2026-10-21/` (mode `0700`, the four units plus
`smartd-notify.sh`), which is the rollback material for that install.

```bash
stamp="$(date +%Y%m%dT%H%M%SZ)"
backup="/root/systemd-backup-$stamp"
sudo install -d -m 0700 "$backup"
sudo cp -a /etc/systemd/system/btrfs-scrub@.service \
           /etc/systemd/system/btrfs-scrub-data.timer \
           /etc/systemd/system/btrfs-scrub-vault.timer \
           /etc/systemd/system/btrfs-scrub-failure@.service "$backup"/
sudo cp -a /usr/local/bin/smartd-notify.sh "$backup/smartd-notify.sh"
for unit in btrfs-scrub@.service btrfs-scrub-data.timer \
            btrfs-scrub-vault.timer btrfs-scrub-failure@.service; do
  sudo diff -u "$backup/$unit" "/srv/homelab/infra/hosts/core/systemd/$unit"
done
sudo diff -u "$backup/smartd-notify.sh" /srv/homelab/infra/scripts/smartd-notify.sh
```

Expect exactly this, and nothing else:

- `btrfs-scrub@.service`, `btrfs-scrub-data.timer` and
  `btrfs-scrub-vault.timer` — no output; the tracked copies are identical to
  the live ones.
- `btrfs-scrub-failure@.service` — one hunk, and only one: the
  `Environment=SMARTD_MESSAGE=...` line gains its surrounding quotes, and the
  repository copy adds the comment block above it that records why. Any other
  hunk means the host has drifted from what this page describes; read it and
  decide before overwriting anything.
- `smartd-notify.sh` — one whitespace-only line, and only that: a line inside the
  priority block loses four trailing spaces, which is a hygiene change and not a
  behaviour change. The tracked copy's sha256 is
  `d5ed554712cc56547deae9c1902e67076bb75eb7dbd55eb764c66210a63b5d92`; a host copy
  predating the 2026-10-21 install hashes
  `c8df7321a92cbb7e9541cbc15bdc332029a19689bcdc0d5b3863f9b7571881c3` and differs
  from it only at that line. Confirm the pairing before installing:

  ```bash
  sudo sha256sum /usr/local/bin/smartd-notify.sh /srv/homelab/infra/scripts/smartd-notify.sh
  ```

  A tracked-side hash that is neither of the two above means the notifier changed
  for a real reason; read the diff rather than treating it as the expected hunk.

If a `cp` reports a missing file, stop before installing: that unit lives
somewhere this page does not describe, and `systemctl cat btrfs-scrub@data.service`
names the fragment path it is actually loaded from.

Rollback, from the same shell so `$backup` still points at the copy taken
before the install:

```bash
sudo cp -a "$backup/btrfs-scrub@.service" "$backup/btrfs-scrub-data.timer" \
           "$backup/btrfs-scrub-vault.timer" "$backup/btrfs-scrub-failure@.service" \
           /etc/systemd/system/
sudo cp -a "$backup/smartd-notify.sh" /usr/local/bin/smartd-notify.sh
sudo systemctl daemon-reload
```

Then install the units and enable them with the loop and enable lines in
[Install and enable](#install-and-enable). The loop does not cover the notifier,
because it is a root-owned copy in `/usr/local/bin` rather than a unit file:

```bash
sudo install -o root -g root -m 0755 \
  /srv/homelab/infra/scripts/smartd-notify.sh /usr/local/bin/smartd-notify.sh
```

After the install, `systemctl show btrfs-scrub-failure@data.service -p
Environment` must print the whole message, volume and remedy included. A value
that ends at `CRITICAL:` is the truncation this set exists to remove.

Core has done this, on **2026-10-21**, with the expected result:

```text
Environment=SMARTD_DEVICE=/srv/data SMARTD_FAILTYPE=BTRFS_Scrub_Error "SMARTD_MESSAGE=CRITICAL: BTRFS scrub detected checksum or I/O errors on /srv/data! Run 'sudo btrfs scrub status /srv/data' to inspect."
```

`btrfs-scrub-failure@vault.service` resolves the same value with `/srv/vault` in
both places, so the instance specifier expands per volume. Comparing a host
against that string is the cheapest way to tell a real install from a tracked
file that was never installed.

Do not run a scrub on demand as an install step: each one reads a whole
filesystem, and the timer is already scheduled.

## Install and enable

On a running Core, install changed files with
[`ansible/core.yml`](../../../ansible/README.md#core-system-settings). It fills in
the real account for `User=operator`; the commands below do not.

```bash
for unit in /srv/homelab/infra/hosts/core/systemd/*.service \
            /srv/homelab/infra/hosts/core/systemd/*.timer; do
  sudo install -o root -g root -m 0644 "$unit" /etc/systemd/system/
done
sudo mkdir -p /etc/systemd/system/docker.service.d
sudo install -o root -g root -m 0644 \
  /srv/homelab/infra/hosts/core/systemd/docker.service.d/override.conf \
  /etc/systemd/system/docker.service.d/override.conf
sudo chmod 0755 /srv/homelab/infra/hosts/core/systemd/homelab-git-pull \
  /srv/homelab/infra/hosts/core/systemd/homelab-backup-onfailure \
  /srv/homelab/infra/hosts/core/systemd/homelab-backup-freshness \
  /srv/homelab/infra/hosts/core/systemd/homelab-kopia-freshness \
  /srv/homelab/infra/hosts/core/systemd/homelab-container-alerts
sudo chmod 0755 /srv/homelab/infra/backups/kopia-core-snapshot.sh \
  /srv/homelab/infra/backups/kopia-vault-snapshot.sh \
  /srv/homelab/infra/backups/kopia-vault-retry.sh \
  /srv/homelab/infra/backups/homelab-kopia-backup.sh \
  /srv/homelab/infra/backups/homelab-kopia-verify-full.sh
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-backup-freshness.timer
sudo systemctl enable --now homelab-git-pull.timer
sudo systemctl enable --now homelab-kopia-backup.timer homelab-kopia-verify-full.timer homelab-kopia-freshness.timer kopia-core-snapshot.timer
# One timer per vault source, from the roster. Enable them together: the
# freshness check pages for a source whose timer is missing, so a partially
# installed set is an alert, not a silent gap.
for unit in /srv/homelab/infra/hosts/core/systemd/kopia-vault-*.timer; do
  # Templates (kopia-vault-retry@.timer) are armed by OnFailure=, never enabled.
  case "$unit" in *@*) continue ;; esac
  sudo systemctl enable --now "$(basename "$unit")"
done
sudo systemctl enable --now core-wol.timer
sudo systemctl enable --now homelab-container-alerts.timer
sudo systemctl enable --now btrfs-scrub-data.timer btrfs-scrub-vault.timer
```

Enable `homelab-kopia-backup.timer` only after the activation gate passes, and
`homelab-kopia-freshness.timer` together with it so paired points are monitored
from the first scheduled run. Enable `homelab-kopia-verify-full.timer` with
them: until it has recorded a full verification, the nightly expiry gate refuses
to expire (safe, but retention stalls and the nightly job pages). Auto-deploy remains
opt-in through its separately installed drop-in; Markdown and tests are
sync-only and never deploy applications.

`kopia-vault-snapshot@.service` runs the tracked
`backups/kopia-vault-snapshot.sh`; an older host may still carry an untracked
`/usr/local/bin/kopia-vault-snapshot.sh` copy from before the payload moved into
the repository. Remove it once the template is installed:

```bash
sudo rm -f /usr/local/bin/kopia-vault-snapshot.sh
```

## Independence and quarantine

Git pull never merges divergent histories or touches a dirty tree. An
unavailable remote can fail a timer run but cannot block local status, deploy,
rollback, backup, or recovery. A failed approved reconciliation is retried from
the bounded commit range recorded at `/srv/homelab/runtime/git-pull-reconcile-pending`.
Retries are bounded per target commit (#725): attempt 1, then 5 minutes, then
15 minutes, then the tick pages once through `OnFailure=` and stops retrying,
recording the give-up state at
`/srv/homelab/runtime/git-pull-reconcile-attempts`. The attempt is written
before reconcile starts, so a tick killed by `TimeoutStartSec` still consumes
budget; the file is written beside its target and renamed, so an `ENOSPC`
partial write cannot read as attempt 0, and a write that cannot land at all
fails the tick so the page fires instead of every tick reading "attempt 1/3".
A persistent write failure pages **once** per target commit: the tick leaves
`/run/homelab-git-pull-reconcile-suppressed.<sha>`, logs that it is skipping the
deploy of that commit (no reconcile is attempted), stays quiet while the marker
is younger than six hours, pages once more after that and refreshes it, and a
successful state write removes it;
the backoff is measured from when the reconcile actually finished, not from
before it started; and a `next_at` further out than the longest backoff (900 s)
is treated as damage and retried now rather than silently waiting. A new commit pushed to `origin/master`, or deleting that state
file, starts a fresh budget of three.
An unchanged failing deploy therefore pages a person once instead of every five
minutes.
A dirty tree that blocks pulling while `origin/master` is ahead records state at
`/srv/homelab/runtime/git-pull-dirty-freeze`; after 6 consecutive ticks (30m)
it fails closed with `OnFailure=` notification to ntfy. Preflight also asserts
that all files are owned by the service user and writable, failing closed before
fetch if unowned or root-owned files appear.
The repository does not delete untracked units.

`statsd.service` is the Linux agent of the Stats macOS menu-bar app
(`system-stats.com`, developer Serhiy Mytrovtsiy). It publishes Core's CPU,
memory and disk stats over MQTT/TLS so the Mac's Stats app shows them under
Remote. Its remote control is disabled. It runs as root and reads
`$HOME/.statsd/config.json`; the unit sets `HOME=/var/lib/statsd` (a root-owned
`StateDirectory=`), so the config must not live under a user's home. The config
is outside the backup archive. Before installing this unit over an older one,
move the config into place:

```bash
sudo install -d -o root -g root -m 0700 /var/lib/statsd/.statsd
sudo install -o root -g root -m 0600 <old-config> /var/lib/statsd/.statsd/config.json
```

Keep its binary
`root:root 0755`; reinstall it with the operator account and sudo. It is not
the packaged `gdu` disk-usage tool.

The 1Panel units and binaries were removed from Core on 2026-12-01.

## Deploy now

To skip the 5-minute wait after a merge, run the timer's job by hand and read its result:

```bash
ssh core 'sudo systemctl start homelab-git-pull.service; journalctl -u homelab-git-pull -n 5 --no-pager'
```

`pulled <sha>` means it deployed, `skip: mutator lock held by another
operation` means another deploy is running (the next tick retries), and no new
line means Core was already on `origin/master`.

