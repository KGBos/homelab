# Core backup policy

This file owns the small-state backup policy. The ordered recovery procedure is
[RESTORE.md](./RESTORE.md); dated proof belongs in [DRILLS.md](./DRILLS.md).
The Immich media design is separately specified in
[IMMICH-RECOVERY.md](./IMMICH-RECOVERY.md). Do not merge those roles.
The include/exclude boundary for issue #226's off-host recovery set is
summarized in [SMALL-STATE-INVENTORY.md](./SMALL-STATE-INVENTORY.md).

## Small-state scope

Core creates a dated, integrity-checked stamp under
`/srv/data/homelab/backups/automated` (#725 decision 1: new stamps stay off the
boot SSD). Incomplete runs are quarantined under `automated/failed/` and are
never restore candidates. Stamp age and budget eviction use stamp names
(`YYYYmmdd-HHMMSS`), not directory mtimes.

The stamp root is only written when its filesystem is mounted:
`homelab-backup.service` carries `RequiresMountsFor=/srv/data`, and the script
refuses before `install -d` when `/srv/data` is not a mount point. Otherwise a
missing data disk would write a full stamp onto the boot SSD, hidden under the
mount point when the disk returns — the same failure the vault guards against
(#554, #725).

Stamps written before that move stay under `/srv/homelab/backups/automated`.
Nothing was copied or deleted: readers still count them until they age out, and
the backup run prunes that old root by `LOCAL_RETENTION_DAYS` with no floor of its
own, so the set drains instead of growing. One stamp is excepted until the move
has proved itself: the newest complete stamp on the old root survives pruning
until the new root holds a complete stamp, so a first run that fails cannot leave
Core with no local recovery point. `HL_BACKUP_ROOT` overrides the new root and
`HL_LEGACY_BACKUP_ROOT` the old one; rollback is one default, not a migration.

> **Off-host replication to `remote-m1` is retired (2026-09-17, [Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)).**
> `remote-m1` is not used because Core's `tag:app` identity cannot use Tailscale
> SSH to an untagged user device. The `REMOTE_*` path is dormant and off by
> default (`REPLICATE_REMOTE=0`); no `REMOTE_*` setting is required for a normal
> run. If it is ever re-enabled, a failed transfer now fails the run instead of
> logging success ([issue #467](https://github.com/KGBos/homelab-infra/issues/467)).
>
> **Off-host vs off-site.** An off-host copy of Core small-state **exists and is
> running**: `kopia-core-snapshot.timer` (every 12h) snapshots
> `/srv/homelab/appdata`, the Porkbun env, and a staging copy of the newest
> stamp's recovery set — database dumps, `secrets.tar.age`, the Git bundle,
> `host-config/`, deployment metadata when present, `MANIFEST.txt`, and
> `SHA256SUMS` (before this change it staged the dumps only; the first live run
> with the full set still needs checking). `homelab-kopia-backup.timer`
> (nightly 02:00) snapshots the
> Immich media library and its paired PostgreSQL dump, both to the **Nexus** Kopia
> repository. The full (`--verify-files-percent=100`) repository verification the
> destructive-expiry gate requires is performed weekly by
> `homelab-kopia-verify-full.timer` (Sat 03:30), not by the nightly job: a full
> pass reads the whole repository (~98 min) and running it inline made the nightly
> job hold the shared backup lock long enough to refuse the small-state backup and
> skip a night ([#531](https://github.com/KGBos/homelab-infra/issues/531)).
> What does **not** exist is an **off-site** copy — Nexus is a second
> machine in the same physical location, so it is not an independent failure
> domain. The qualification is drill coverage, not existence: the Immich paired
> dump was restored off-Core on 2026-10-17 ([DRILLS.md](./DRILLS.md)), while the
> `kopia-core-snapshot` path's restore has **never been drilled**. The off-site
> recovery gap therefore stands — a known gap, not an accepted end state.
>
> **Note on Decision 0006's "no off-host copy" wording.** [Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)
> was written about the retired `remote-m1` replication, before Core began
> snapshotting small-state to the Nexus Kopia repository (`kopia-core-snapshot.timer`,
> installed 2026-09-25; first run 2026-10-01). The repository itself was created
> earlier (2026-08-23) and predates the decision; what came after it was the
> Core→Nexus snapshot path, not the repository. "No off-host copy" there means
> that retired `remote-m1` path — it is not a claim that no copy exists on
> another machine. The Nexus Kopia route is a separate, later off-host path and
> is not addressed by that decision.

The stamp contains:

- PostgreSQL custom-format dumps for Immich (`immich-postgres.dump`),
  LiteLLM (`litellm-postgres.dump`), Dograh (`dograh-postgres.dump`),
  Paperless (`paperless-postgres.dump`), and (when deployed) Photos
  (`photos-postgres.dump`);
- SQLite-safe copies for Open WebUI, Beszel, Uptime Kuma, Vaultwarden, Actual
  Budget, Home Assistant, Homebox, Mealie, and Speedtest Tracker;
- application state archives for Actual Budget, Uptime Kuma, Vaultwarden,
  Paperless, Home Assistant, Homebox, Homebox Companion, Mealie, Speedtest
  Tracker, Pi-hole, Dograh MinIO, and (when deployed) UpSnap
  (`upsnap-appdata.tar.gz`), 9Router (`9router-appdata.tar.gz`), and OpenHands
  (`openhands-config.tar.gz`);
- the standalone qBittorrent seeding state (`qbittorrent-state.tar.gz`:
  `qBittorrent.conf` and `BT_backup` resume data; credential-bearing because the
  torrents embed private-tracker passkeys);
- Core deployment metadata, a Git bundle, and a small host-configuration
  snapshot; and
- the mandatory age-encrypted archive of `/srv/homelab/secrets`. A run with no
  configured age recipient fails closed: it exits non-zero and quarantines the
  incomplete stamp under `automated/failed/` instead of retaining a degraded
  "success", so no stamp in `automated/` lacks the recovery archive. The
  covered credentials are enumerated in
  [../platform/secrets-inventory.md](https://github.com/KGBos/homelab-infra/blob/master/platform/secrets-inventory.md).

### Required versus optional SQLite artifacts

A stamp must never record success while a deployed application's mandatory
SQLite database is absent ([issue #434](https://github.com/KGBos/homelab-infra/issues/434)).
Whether an absent database is a documented first-install skip or a failed
recovery point is decided by deployment state, never by directory existence
alone. `app_deployment_state` reads Compose container inventory
(`docker ps -a`, so a stopped container still counts as deployed):

| State | Meaning | Mandatory database |
| --- | --- | --- |
| `deployed` | a matching Compose container exists (running or stopped) | must exist; a missing database aborts the stamp |
| `persisted` | no container, but the appdata path still exists | must exist; a missing database aborts the stamp |
| `absent` | no container and no appdata path | documented first-install skip, recorded in the manifest |

A database that exists is always dumped and integrity-checked. Deployment state
is therefore consulted only once an artifact is already missing, so a healthy
run never depends on Docker inventory; only an inventory failure (rc=2) fails
closed. A Docker container that was removed while its bind-mounted appdata tree
remained is treated as `persisted` recovery material, the same rule
`dump_paperclip_postgres` applies to Paperclip's PostgreSQL data.

| App | Mandatory artifact | Rationale |
| --- | --- | --- |
| Vaultwarden | `vaultwarden/db.sqlite3` | the vault itself |
| Uptime Kuma | `uptime-kuma/kuma.db` | monitors, status pages, notifications |
| Actual Budget | `actual-budget/server-files/account.sqlite`, plus every `*.sqlite` under the appdata tree | server users/budget index, then each budget file |
| Homebox | `homebox/homebox.db` | the inventory |
| Mealie | `mealie/mealie.db` | recipes, users, settings |
| Speedtest Tracker | `speedtest-tracker/database.sqlite` | the only durable state |
| Pi-hole | `pihole/gravity.db` and `pihole/pihole-FTL.db`, stored **inside** `pihole-appdata.tar.gz` | DNS blocklists/custom records and FTL query history; without them a restored Pi-hole cannot serve its configured DNS. `gravity_old.db` is archived when present but is not required — FTL rebuilds gravity on demand |
| Open WebUI | `open-webui.db` | chats and settings |
| Beszel | `beszel-data.db` | hubs, systems, history |
| Home Assistant | `home-assistant-v2.db` (**optional**) | recorder history only: Home Assistant restores from `configuration.yaml` plus the `.storage` registry, and the `recorder` integration can be disabled or not yet initialized |

`MANIFEST.txt` records the policy decision for every app: the required artifact
as `sqlite_required=<label>|<path relative to the stamp>`, the optional Home
Assistant recorder database as `sqlite_optional=…`, and each documented skip as
`sqlite_skipped=<label>|not_deployed` (true first install) or
`sqlite_skipped=<label>|optional_absent`. When the database lives *inside* an
appdata archive instead of beside it (Pi-hole's `pihole-appdata.tar.gz`), the
entry names the archive and member as `<archive>::<member>`, for example
`sqlite_required=pihole/gravity.db|pihole-appdata.tar.gz::pihole/gravity.db`.
`scripts/backup verify` re-checks every declared artifact for presence and SQLite
integrity — extracting an archive-embedded member into a scratch directory to
check it — and requires an app's companion archive (for example
`vaultwarden-files.tar.gz`) to be accompanied by that app's mandatory database,
so a stamp that omits required SQLite state cannot verify.

Two capture-time guards back this up. Every `.backup` runs with a 30 s busy
timeout (`SQLITE_BUSY_TIMEOUT_MS`) so a live writer is waited out instead of
failing the stamp with `database is locked`, and a copy is only accepted when it
is non-empty and passes `PRAGMA quick_check` (a failed `.backup` leaves a
zero-byte file that an empty SQLite database would otherwise report as `ok`).
The Pi-hole snapshot also refuses to start when the backup volume cannot hold
its staged consistent copies plus the archive — twice the appdata tree plus
`PIHOLE_FREE_SPACE_MARGIN_KIB` (256 MiB) — instead of failing mid-write.

### First-deploy behavior

For stateful apps whose containers or appdata do not exist yet (such as Photos,
9Router, OpenHands, UpSnap, Paperclip, Dograh MinIO, and the SQLite-backed apps
in the table above), the snapshot functions check container inventory via
`has_compose_container` and skip uninstantiated state (`SKIP …: not deployed
yet`) instead of failing the backup. "Not deployed" means no matching compose
container exists, including stopped ones (`docker ps -a`). If Paperclip's db
container exists but is not running, the dump fails closed instead of
skipping. Once an app is deployed, missing appdata paths, inventory errors or
failing dumps abort the stamp.

### No backup at deploy time

`scripts/deploy` takes no backup (dropped 2026-11-29). The nightly
`homelab-backup.timer` stamp and the Kopia snapshots to Nexus are the recovery
point, and restore tests prove them. Before a risky change, such as a
major-version bump or a schema migration, run `scripts/backup run` by hand and
deploy once it finishes. `scripts/rollback` still takes a whole-host backup
before rolling back a stateful app, because a rollback can downgrade a schema.

The retired Servarr and Decypharr media stack stopped being snapshotted on
2026-09-21 ([Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)): a
current stamp has no `qbittorrent-config.tar.gz`, `servarr-apps.tar.gz`, or
`decypharr-state.*`. Historical stamps still contain them, and the retired media
appdata, secrets, and backups are preserved pending a separate disposition
approval.

The standalone `qbittorrent` app that returned on 2026-09-21 for IPTorrents
seeding (issue [#189](https://github.com/KGBos/homelab-infra/issues/189)) is a
different, current scope and **is** snapshotted as `qbittorrent-state.tar.gz`
from `/srv/homelab/appdata/qbittorrent`. Do not confuse it with the retired
composite `qbittorrent-config.tar.gz`, which is never produced again.

That source path was a legacy symlink to `servarr/qbittorrent` after the
retirement, and `tar` archived the symlink itself — a ~119-byte empty recovery
point under GNU tar (the defective property is the single symlink member; the
exact size is tar-implementation specific), issue
[#191](https://github.com/KGBos/homelab-infra/issues/191). The snapshot now
resolves the path before archiving, requires the resolved directory to be named
`qbittorrent` (the archive prefix must match the documented restore), and fails
closed when the appdata path is missing or dangling, when the archive lists
fewer than two members, or when it holds no live hotio
`config/qBittorrent.conf`. Live `data/BT_backup/*.torrent` members are counted
when present; zero torrents is allowed because the 14-day seeding rotation can
empty the client (issue [#228](https://github.com/KGBos/homelab-infra/issues/228)).
A legacy-only `qBittorrent/` tree must not satisfy the check. A missing path is
therefore **not** a skip for this app: qBittorrent always owns durable state on
Core, and a silent skip would let the pre-deploy gate pass with no recovery
point.

`snapshot_qbittorrent` never returns 0 without writing
`qbittorrent-state.tar.gz`. When it fails, the failure aborts the whole run and
quarantines the stamp under `automated/failed/`, so a bad qBittorrent appdata
also fails the nightly stamp for every other app — the same fail-closed
trade-off as the required secrets archive ([#155](https://github.com/KGBos/homelab-infra/issues/155))
and the `AGE_RECIPIENTS` gate ([#177](https://github.com/KGBos/homelab-infra/pull/177)).
The app path must still be materialized as a real directory by the deploy plan;
see [apps/qbittorrent/APP.md](../apps/qbittorrent/APP.md).

Servarr payloads under Core `/srv/data`, Immich originals, generated virtualenvs,
and Tailscale Serve state are not small-state stamp contents. Their current
authority or recovery status belongs in the relevant app/path/recovery contract.

## Freshness and retention thresholds

- **Free-space guard before the first artifact:** the run refuses with one line
  and a non-zero exit when the stamp filesystem has less free space than the
  largest complete stamp already there plus
  `BACKUP_FREE_SPACE_MARGIN_MIB` (default 2048). With no complete stamp to
  measure — the first run on a new root — it uses the `BACKUP_FIRST_STAMP_MIB`
  floor (default 5120, above the 4.7 GiB stamps measured on 2026-11-16) in place
  of a measured size. Nothing is created: the check
  runs before the stamp tree, so a nearly full target cannot be pushed over the
  edge by a backup that then fails (#725). Recovery from a refusal is freeing
  space or lowering the margin deliberately, not re-running.
- **Local freshness threshold:** the newest complete local stamp must be younger
  than 26h; otherwise `homelab-backup-freshness.timer` pages. The small-state
  timer (`homelab-backup.timer`) runs daily at 07:45 (±10 min), which keeps the
  24h stamp cadence and the 26h threshold's 2h margin unchanged.
- **Local stamp retention:** `LOCAL_RETENTION_DAYS` (default 3) is the age
  window, `BACKUP_MIN_STAMPS` (default 3) is the floor, and
  `BACKUP_MAX_STAMPS` (default 7) is a hard ceiling on complete local stamps in
  `automated/`. Quarantined trees under `failed/` are bounded separately by
  `BACKUP_MAX_FAILED_STAMPS` (default 3) on both failure and success paths.
  A run killed before its exit trap (timeout, OOM, SIGKILL, power loss) cannot
  quarantine its own partial tree, so the next run moves every incomplete stamp
  in `automated/` into `failed/` before writing a new one; those orphans are
  therefore bounded by the same quarantine cap. Ceilings run even when stamps
  are inside the age window, so a deploy-loop burst cannot fill the disk. The
  two tiers never evict each other: quarantine bursts cannot delete restorable
  stamps, and failed runs cannot satisfy the recovery floor. The oldest stamps
  are pruned first; the current stamp is never deleted.
- **Paired Immich freshness:** `homelab-kopia-freshness.timer` pages when the
  newest complete paired media/PostgreSQL point is missing, incomplete, or older
  than `HL_KOPIA_MAX_AGE_HOURS` (default 26h).
- The off-host presence threshold (at least one remote stamp) and two-stamp
  retention floor are dormant while replication is retired
  ([Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)). They return if
  an off-host destination is reinstated.
- A current complete local stamp and recent successful output do not prove that
  decryption or restore works; verify each separately.

## Commands

```bash
scripts/backup
scripts/backup run
scripts/backup verify
scripts/backup restore-test <app>
sudo ./backups/verify-backup.sh --restore-postgres
```

`scripts/backup` accepts `run`, `status`, `verify` and `restore-test`; an
unknown action prints usage and exits 2.

`scripts/backup verify` checks hashes, SQLite integrity, PostgreSQL archive
readability, tar archives, and the Git bundle. PostgreSQL restore verification
uses a temporary network-isolated container. SQLite restore tests use fresh
temporary database files and never mount live appdata. The verifier does not
decrypt `secrets.tar.age` or `decypharr-state.tar.age`; do those checks on the
recovery device holding the private age identity.

### What verification establishes (and what it does not)

`verify-backup.sh` reports two separate things, and its output names both:

- **Internal consistency** — `SHA256SUMS` match, SQLite `PRAGMA quick_check`
  passes, archives list, and the Git bundle verifies. These prove the stamp
  still agrees with itself.
- **Contract coverage** — every artifact listed in
  [`required-artifacts.txt`](./required-artifacts.txt) is present. That file is
  owned by the repository, not written by the backup, so it is an expectation
  the stamp's own `MANIFEST.txt` cannot satisfy or excuse.

`MANIFEST.txt` and `SHA256SUMS` are written by the same run that produced the
stamp, so on their own they prove only internal consistency: a stamp built
wrong passes as long as it agrees with itself ([issue
#527](https://github.com/KGBos/homelab-infra/issues/527)). The independent
expectation closes that gap for the artifacts every complete stamp must hold.
It is a structural check only — it does not prove the stamp has been restored,
and "verified" is not restore evidence. Dated restore proof belongs in
[DRILLS.md](./DRILLS.md).

## Installation and configuration

Copy `backup.env.example` to the protected Core secrets path and configure
public age recipients. Install units from `hosts/core/systemd`, then enable the
small-state timer deliberately. Backup and recovery commands must work from
Core’s local worktree without GitHub, Nexus, dashboards, or future cluster
services.

The Core Kopia implementation is active for the Immich media set as of
2026-10-17. Its enrollment, repository health, retention, snapshots, and
restore acceptance are defined by [IMMICH-RECOVERY.md](./IMMICH-RECOVERY.md);
dated drill evidence lives in [DRILLS.md](./DRILLS.md). Repository source
inventory decisions, including the 2026-10-20 removal of the orphaned sources
left by the retired hourly job, are recorded there too. This policy still does
not claim a full application recovery drill.

## Rotation

Do not rotate age identities per backup. For suspected compromise, lost
custody, or deliberate rotation: add the new recipient, verify a new archive
with it, and retain the old identity until all backups encrypted only to it have
expired. Never place private keys, repository passwords, or control commands in
Git.
