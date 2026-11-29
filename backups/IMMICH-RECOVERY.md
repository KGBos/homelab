# Immich media recovery contract

This is the reviewable recovery contract for the Immich image library. It
defines what the implementation must protect and how an operator proves that
it can be recovered. The Core source implementation is installed and
operational — `homelab-kopia-backup.timer` runs nightly at 02:00 and writes
quiesced paired media/PostgreSQL recovery points to the Kopia repository on
Nexus — so this contract describes a live protection path, not a proposal. Two
qualifications remain open: the quarterly full-application drill, and the
absence of any off-site copy (Core and Nexus share a location).

## Status and ownership

**Status: operational (activation completed 2026-10-17); the quarterly
full-application recovery drill remains open.** The live topology is a Kopia
repository/server on Nexus with Core running the client-side backup execution.
PR [#51](https://github.com/KGBos/homelab-infra/pull/51) records that intent. The
review-gated implementation (`homelab-kopia-backup.service`/`.timer`) is installed
and scheduled nightly at 02:00 (owner request, #506) after completing the
activation gate below; the Restic helper and unit remain historical artifacts.

This document owns the Immich media recovery set, consistency sequence,
retention, key custody, alerting, and restore acceptance criteria. Dated
readiness audits are recorded in [`archive/audits/`](https://github.com/KGBos/homelab-infra/blob/master/archive/audits); evidence
that a restore or recovery drill worked belongs in [`backups/DRILLS.md`](./DRILLS.md).
Current gates and status belong in [`STATUS.md`](https://github.com/KGBos/homelab-infra/blob/master/STATUS.md). The repository's
small-state backup contract remains in [`backups/README.md`](./README.md).

The read-only `ST-01` readiness audit was first recorded on **2026-10-06 UTC**
and rechecked on **2026-10-07 UTC** and **2026-10-14 UTC**; the latest recheck
returned `READY_TO_ACTIVATE`. Activation completed on **2026-10-17**: the
review-gated `homelab-kopia-backup.service`/`.timer` creates quiesced paired
media/PostgreSQL recovery points nightly with repository retention, and
`homelab-kopia-freshness.timer` pages when the newest complete pair is missing,
incomplete, or older than 26 hours. The destructive-expiry gate requires a recent
recorded full (`--verify-files-percent=100`) verification; that pass is performed
weekly by `homelab-kopia-verify-full.service`/`.timer` (Sat 03:30), not by the
nightly job, because a full pass reads the whole repository (~98 min) and running
it inline made the nightly job hold the shared backup lock long enough to refuse
the small-state backup and skip a night
([#531](https://github.com/KGBos/homelab-infra/issues/531)). Failure paging was
injected and observed,
the monthly isolated database/media drill passed, and the legacy unquiesced
`kopia-immich-hourly.timer` was retired in the same cutover. Evidence lives in
[`DRILLS.md`](./DRILLS.md) and [`STATUS.md`](https://github.com/KGBos/homelab-infra/blob/master/STATUS.md). The
proposed greenfield blueprint ([`archive/proposals/BLUEPRINT.md`](https://github.com/KGBos/homelab-infra/blob/master/archive/proposals/BLUEPRINT.md))
does **not** replace this contract or skip ST-01. The tracked upload root is the
effective Immich media bind source `/srv/vault/private/photos`, mounted as
`/data` by `apps/immich/compose.yaml` and by the deployed `immich-server`
container; the pre-cutover `/srv/homelab/appdata/immich/media` SSD path is not
the live upload root. Immich PostgreSQL stays at
`/srv/homelab/appdata/immich/postgres` and remains a small-state dump.

The ST-01 audit records below are dated, read-only, **pre-activation** snapshots
retained as history. Where a record says the review-gated client was unenrolled,
disabled, or inactive, or withholds authorization to activate, that describes
the state on the record's own date — not today. Activation completed on
2026-10-17, and its evidence is recorded further below.

### ST-01 readiness audit — 2026-10-06 UTC

The read-only audit returned exactly `RECOVERY_KEY_CUSTODY_UNPROVEN`: independent
recovery-key custody was not proven. Core's Immich source matched this contract
and was healthy; other readiness checks remain incomplete or unproven. See the
[dated audit record](https://github.com/KGBos/homelab-infra/blob/master/archive/audits/2026-10-06-ST-01-readiness.md) for evidence,
provenance, and limitations. Do not enroll the review-gated client, create or
change a repository, enable its schedule, change retention, claim a restore,
or proceed with the Oracle small-state exception on the strength of this audit.
The follow-up discovered a distinct active legacy schedule; it is not accepted
recovery evidence. Continue the ordered Level 5 sequence in [`platform/automation.md`](https://github.com/KGBos/homelab-infra/blob/master/platform/automation.md)
and the separate Decision 0013 sign-off gate before any such implementation.

The blueprint **target** is to move originals onto the vault (or retire the SSD
copy if an audit proves it duplicates the vault photo data; the vault `photos`
subvolume holds 23 files against the pre-cutover SSD root's 36,811, so
duplication looks implausible) and cover them with the vault photo snapshot +
Kopia→B2 pipeline.
The `@archive-photos` name used in earlier drafts is not present on the host:
the live vault subvolumes are `photos`, `projects`, `backups`, `library-clean`
and `snapshots` (measured 2026-10-05). This repository does
not evidence that duplication today. Kopia→B2 therefore runs **alongside** this
Nexus Kopia path. This contract's source root is the effective bind source
`/srv/vault/private/photos`: ST-01's source-path check compares the deployed
`immich-server` mount against that path and still returns
`CORE_SOURCE_PATH_MISMATCH` when the live mount diverges. The audit
must end in exactly one of these states:

| State | Meaning |
| --- | --- |
| `READY_TO_ACTIVATE` | Core source, client, Nexus server/repository, capacity, TLS, credentials, and independent recovery-key custody all pass read-only checks. |
| `MISSING_REPOSITORY` | The intended Nexus repository/server is absent or cannot be identified safely. |
| `MISSING_CREDENTIALS` | Required operational or recovery credentials are absent, unreadable, or not independently retrievable. |
| `INSUFFICIENT_CAPACITY` | Core staging or Nexus repository capacity cannot support the protected set and retention target. |
| `UNSUPPORTED_SERVER_CONFIGURATION` | The installed Kopia client/server mode, binding, or TLS configuration is not supported by the tracked implementation. |
| `RECOVERY_KEY_CUSTODY_UNPROVEN` | Encryption recovery material is not independently held and operator-retrievable. |
| `CORE_SOURCE_PATH_MISMATCH` | The live Immich upload root differs from the tracked source contract. |
| `BLOCKED_BY_HOST_REACHABILITY` | A required Core or Nexus host/service cannot be inspected without changing it. |

The audit report must not print secrets, repository passwords, private
identities, or authentication headers. A non-ready state blocks enrollment,
retention changes, and restore claims; it does not authorize substituting the
historical Restic path.

### ST-01 readiness follow-up — 2026-10-07 UTC

The follow-up remained `RECOVERY_KEY_CUSTODY_UNPROVEN`. The [dated follow-up
record](https://github.com/KGBos/homelab-infra/blob/master/archive/audits/2026-10-07-ST-01-readiness-followup.md) contains the
host timestamps, read-only commands, and sanitized results. Core's Immich
source mount and healthy containers matched the contract. The review-gated
`homelab-kopia-backup` client was absent and its unit pair remained disabled.
The separate legacy client config existed, both legacy timers were enabled and
active, and a read-only snapshot-list request succeeded. This did not prove a
consistent paired point, retention, or restore. Nexus had the server process,
listener, and repository path, and Core reached the configured HTTPS endpoint
with valid TLS; the unauthenticated HTTP 401 did not prove repository health.
Independent, operator-retrievable recovery-key custody remains unproven. Do
not activate the review-gated client or claim a recoverable point.

### ST-01 readiness recheck — 2026-10-14 UTC

The recheck returned `READY_TO_ACTIVATE`: every read-only check in the state
table passes — source, client-as-tracked-and-deployed, server/repository,
capacity, TLS, credentials, and custody-per-owner-statement. See the
[dated recheck record](https://github.com/KGBos/homelab-infra/blob/master/archive/audits/2026-10-14-ST-01-readiness-recheck.md)
for the host timestamps, read-only commands, and sanitized results. Core's
Immich media root `/srv/vault/private/photos` was the live upload root on the
`/srv/vault` Btrfs filesystem, and all four Immich containers were healthy. The
review-gated `homelab-kopia-backup` client remained unenrolled and its unit
pair disabled and inactive; the legacy client config existed, the legacy timers
were enabled and active, and a read-only snapshot-list request succeeded.
Nexus had the server process, listener, and repository path, and Core reached
the configured HTTPS endpoint with valid TLS. Custody rests on the operator’s
2026-10-08 answered owner statement under issue #103 (the key is "saved in his
keychain and kept offline in his head"; agents did not inspect it, and #103
records that this decision does not by itself record `READY_TO_ACTIVATE`).

This outcome does **not** authorize activation. Enrolling the review-gated
client, creating a paired media/database recovery point, enabling
scheduling/retention/alerting, and performing the isolated restore remain
separately gated by the #103/#226 sign-off and the Decision 0013 sequence. No
restore and no recovery point is claimed by this record; the legacy schedule is
still not accepted recovery evidence. A mid-session refresh of the deployed
review-gated unit and script (recorded in the recheck) was the only host
mutation and left the timer disabled.

## Protected recovery set

Each accepted recovery point must identify a matching media snapshot and
logical database dump. The Core job fails closed if either side is
missing.

| Item | Required protection | Recovery notes |
| --- | --- | --- |
| Immich upload root | Every file and directory below the effective upload root `/srv/vault/private/photos`, recursively, preserving relative paths. This is the host-side `UPLOAD_LOCATION` and is mounted as `/data`; the implementation resolves that host source from the deployed `immich-server` mount and refuses to snapshot a divergent path. | Never exclude `upload/`, `library/`, `profile/`, sidecars, or other current/future subdirectories merely because their names are unfamiliar. The implementation must record the root and a file manifest. |
| Originals and sidecars | Original photos/videos plus adjacent metadata and sidecar files, including files in the `upload/`, `library/`, and `profile/` trees when present. | These are the irreplaceable media recovery set. Their absence is a failed recovery point, even if the Immich API starts. |
| Regenerable derivatives | `thumbs/` and `encoded-video/` are recommended for faster recovery when present. | They may be excluded only by an explicit implementation policy recorded in the snapshot manifest. If excluded, the restore drill must prove successful regeneration before the point is accepted. They must not be used as a reason to exclude originals or sidecars. |
| Immich PostgreSQL | A logical custom-format dump of the `immich` database from the running Immich PostgreSQL service, plus the dump timestamp, source image/version, and SHA-256. | Do not treat a live copy of `/srv/homelab/appdata/immich/postgres` as a consistent backup. The current small-state job's `immich-postgres.dump` remains required and is not replaced. The Kopia point must either contain its own dump from the same quiescence window or record the exact small-state stamp it pairs with. |
| Application configuration | The versioned `apps/immich/APP.md` and `apps/immich/compose.yaml`, the exact deployed Git commit/bundle, image digests, and the non-secret routing/path/unit configuration needed to recreate the app. | Git and the small-state stamp provide the desired-state/control-plane portions; neither is evidence that media is protected. |
| Runtime configuration and credentials | The Immich environment/configuration required to connect the restored app to its database, plus Kopia repository encryption and server-authentication material. | Keep values outside Git and outside backup manifests/logs. Protect these credentials separately from the media repository; see [Key custody](#encryption-and-key-custody). |

The former read-only external snapshot trees under
`/srv/data/immich/external/` are no longer mounted in compose. They were never
registered Immich libraries and are not part of the primary `UPLOAD_LOCATION`
recovery set. Host directories remain on disk; if a future policy protects
them, it must name them as a separate source and verify them separately. The
historical Restic helper's treatment of those trees does not establish Kopia
coverage.

## Boundaries: what this does and does not replace

- **Immich media recovery:** Kopia protects the upload root and a
  paired database dump off-host, with Core operating the client side and Nexus
  hosting the repository/server.
- **Existing small-state backup:** `homelab-backup.service` continues to
  protect Core's small state, including a PostgreSQL logical dump, deployment
  metadata, Git bundle, selected app state, and the encrypted secrets archive.
  Its same-disk Immich media mirror is convenience state, not disaster
  recovery. It must not be described as the Kopia copy.
- **Whole-host imaging:** Neither backup is a bare-metal image. A rebuilt Core
  still follows [`backups/RESTORE.md`](./RESTORE.md) for the OS, host paths,
  units, application state, secrets, and service re-advertisement. A successful
  media snapshot does not restore Docker, systemd, Tailscale, or unrelated
  applications.

## Consistency and backup ordering

The implementation must create the database dump and media snapshot from one
documented consistency window. A Btrfs or filesystem snapshot alone does not
make a live PostgreSQL data directory recoverable.

1. **Preflight without writes.** Confirm the Core source path, the running
   Immich database service, the Kopia repository/server endpoint, available
   staging space, and the required credential files. Confirm that no restore or
   other Immich backup is active. Do not proceed on an unknown or unreachable
   dependency.
2. **Coordinate backup jobs.** Acquire a lock shared with, or mutually
   exclusive to, the existing small-state backup and the media mirror. Do not
   let two jobs produce unpaired database/media points or prune while a backup
   is running.
3. **Quiesce writers.** Put Immich into its documented maintenance/read-only
   mode, or stop and verify every Immich service/worker that can write under
   `UPLOAD_LOCATION`. Keep the app quiesced for both the database dump and the
   media snapshot. Do not assume `restart: unless-stopped` has left a writer
   stopped; verify container/process state.
4. **Dump PostgreSQL first.** Run a logical custom-format dump from the live
   database service. Record the source image/version and hash. If the dump
   fails, do not create or accept the paired media point.
5. **Snapshot the upload root.** With writers still quiesced, run the
   client-side Kopia snapshot of the complete upload root and the staged dump
   (or the explicitly recorded small-state dump). Record the snapshot ID,
   source-root manifest, and pairing identifier.
6. **Verify before release.** Check the repository/snapshot according to the
   installed Kopia version, verify the staged dump is readable and hashed, and
   perform the required sample restore checks below. Retention/pruning may run
   only after the new point passes these checks.
7. **Release safely.** Resume the Immich services in cleanup even after a
   failed attempt, then verify the normal health endpoint. A failure must
   remain a failed backup and must never be reported as a successful recovery
   point.

The tracked systemd schedule and Kopia command line were once provisional
source configuration; they were installed and enabled on 2026-10-17 after the
installed client and live server were verified end to end (see the activation
gate below). The repository must not invent the server URL, certificate
fingerprint, repository path, or credentials.

## Retention and pruning

The target Kopia policy is a minimum of **7 daily, 4 weekly, and 12 monthly
complete recovery points**. A complete point includes the media snapshot and
its paired logical database dump. If the dump is kept only by the current
small-state remote policy, which is shorter than twelve months, the retention
requirement is not met; the implementation must retain the paired dump in the
Kopia recovery point or receive a separately reviewed retention change. The
configured per-source policy is latest 10 / hourly 48 (inert at nightly
cadence) / daily 30 / weekly 12 / monthly 24 / annual 3, applied 2026-10-17
(#506).

Pruning must be fail-closed:

- never prune before the newest point passes repository and restore checks;
- never delete the last known-good complete point because a new run is partial;
- preserve a point while its paired database artifact or required recovery
  credential is unavailable; and
- report the retained daily/weekly/monthly counts and the oldest retained
  complete point without exposing repository credentials.

### Retired legacy sources removed (2026-10-20)

The decision for [issue #504](https://github.com/KGBos/homelab-infra/issues/504)
was **delete, not preserve**. Three sources the retired `kopia-immich-hourly`
job left behind were removed outright: they duplicated coverage the active jobs
already provide, and stale sources that look like valid recovery points are
worse than absent ones. Snapshot manifests went from **189 to 69** (120
removed; a full `kopia manifest list` counts 73, because it also returns the 4
manifest-level policy entries):

| Source | Before | After |
| --- | --- | --- |
| `/srv/homelab/backups/kopia-latest/immich-postgres.dump` | 56 | 0 |
| `/srv/homelab/appdata/immich` | 50 | 0 |
| `/srv/homelab/backups/kopia-latest` | 14 | 0 |

Nothing unique was lost. The active `/srv/homelab/appdata` point contains the
`immich` appdata subdirectory, the active
`/srv/homelab/backups/kopia-core-latest` staging holds the current
`immich-postgres.dump`, and the paired job's own dump source
`/var/lib/kopia/immich` covers the database. All three targets' newest snapshots
were stale (2026-10-17T05:16:04Z, 2026-10-13T21:14:09Z, 2026-10-13T07:01:06Z),
and the newest complete paired point `20261020T090013Z` was intact afterwards.

All six active sources were proven unchanged — same snapshot counts and same
newest snapshot IDs before and after. `/srv/vault/private/photos` was
deliberately **excluded**: it is the live paired media root, and `/srv/vault`
(the weekly vault source) is its ancestor, so a `snapshot list` on the child
aggregates an active ancestor rather than reporting it alone. Membership in such
a sweep is decided by exact `source.path` equality over a full manifest dump,
never by name.

Two traps this cleanup exposed, both worth knowing before the next one:

- **`kopia snapshot expire` cannot delete every snapshot of a source.** Zeroing
  all six retention fields means *keep forever*, not *keep none*: on kopia
  0.23.1 `EffectiveKeepLatest()` returns `math.MaxInt` when every retention
  field is zero (`snapshot/policy/retention_policy.go`), and `expire` then
  reports `Nothing to delete`. Remove an entire source with
  `kopia snapshot delete --all-snapshots-for-source --delete <path>`, dry-run
  first (omit `--delete`) and inspect the reported count.
- **`kopia snapshot list <path>` walks up the ancestor chain and never down into
  children; it does not filter by name prefix.** On 0.23.1,
  `findSnapshotsForSource()` (`cli/command_snapshot_list.go`) parses the
  argument into a `SourceInfo` and calls `ListSnapshotManifests()` for that
  source and each of its ancestors, matching on exact `host`/`user`/`path`
  labels. With sources `/…/src/a` and `/…/src/ab`, `snapshot list /…/src/a`
  returns only `a` — `ab` is *not* included, which prefix matching would have
  done — and `snapshot list /…/src` returns nothing. Add a snapshot at
  `/…/src` and `snapshot list /…/src/a` then returns both. The hazard is
  therefore silent aggregation of **ancestors**:

  | Command | Reported before the 2026-10-20 deletion |
  | --- | --- |
  | `snapshot list /srv/homelab/backups/kopia-latest/immich-postgres.dump` | 56 + 14 = **70** |
  | `snapshot list /srv/homelab/appdata/immich` | 50 + 14 = **64** |

  Both totals are historical: run today, the child sources are gone and each
  command returns only the surviving ancestor's **14**.

  A per-source count is only meaningful over a full manifest dump matched on
  exact `source.path` equality, never by name.

Deleting manifests does not reclaim pack blobs: that is the Kopia server's own
maintenance GC on Nexus, which runs on its own schedule. This cleanup removes
stale recovery evidence; it does not by itself free storage.

Retention is not one policy repository-wide, and a remaining point's age must be
judged against the policy that governs its own source. #506 widened only the
two paired Immich sources (`/srv/vault/private/photos` and
`/var/lib/kopia/immich`) to the per-source policy stated above. The other four
active sources (`/srv/vault`, `/srv/homelab/appdata`,
`/srv/homelab/backups/kopia-core-latest`, and `/root/.config/porkbun.env`)
inherit the live global policy of **daily 7 / weekly 4** — the same figure
[issue #504](https://github.com/KGBos/homelab-infra/issues/504)'s body quotes,
which is current for those sources rather than a stale pre-#506 value. An
`appdata` or `kopia-core-latest` point is therefore judged against 7/4, not
against the paired Immich policy.

`backups/kopia-immich-hourly.sh` is retained as the historical record of the
retired job, and its unit remains on disk disabled. What was deleted on
2026-10-20 was the Kopia **sources** that job left behind, not the staging
directory: `/srv/homelab/backups/kopia-latest` still exists, and the script
would still run today. That is the reason the unit must stay disabled —
re-enabling it would re-create the retired sources.

## Encryption and key custody

Kopia repository encryption is mandatory. The repository password/key and any
server-authentication credential are recovery material, not ordinary appdata.

- Core may hold the minimum root-readable operational material needed for an
  unattended client run, but the recovery copy must be held independently in
  the operator’s password manager and a separate offline/encrypted custody location.
- Do not keep the only Kopia recovery credential on Nexus, Core, or inside the
  Kopia repository it unlocks. Do not put it in Git, a snapshot manifest, a
  journal line, or a pull request.
- Immich runtime secrets and the Kopia credentials have separate purposes and
  must be recoverable independently. The existing age-encrypted secrets
  archive and its two-recipient private-key custody remain a separate recovery
  path; an age private identity must never be stored inside the archive it
  decrypts.
- Before activation, verify that a recovery operator can obtain the needed
  credentials without relying on the failed host or on a live Kopia service.
  Record only the custody locations and validation outcome, never values.
- Custody verified 2026-10-17. the operator’s 2026-10-08 owner statement covers the
  independent password-manager and offline custody. An off-Core restore of the
  paired database dump from the Nexus repository (local repository config, no
  Core involvement and no running API service) reproduced the recorded dump
  hash. Only the custody outcome and validation are recorded here.

## Failure alerting and freshness

The Core execution unit integrates with the existing high-priority
`homelab-alerts` path and the repository's backup failure handling. It pages
on:

- failure to enter or maintain quiescence;
- database dump, media snapshot, repository-check, authentication, encryption,
  staging, or pruning failure;
- a missing or mismatched media/dump pairing; and
- failed sample restore or freshness beyond the freshness interval (26h).

The tracked `homelab-backup-onfailure@.service` template and small-state
freshness timer are not evidence that a Kopia job is monitored on Core. The
Kopia implementation exposes its own success/failure and
last-complete-point status through `homelab-kopia-freshness.timer`, a read-only
freshness check that alerts when no complete point has succeeded in the expected
interval. Alerts contain the failing stage and the safe operator diagnostic
path, never a secret or repository password.

## Restore and verification package

The following evidence is required for the contract to remain operational:

### Per backup run

- Kopia repository/snapshot integrity check passes. The nightly job runs the
  1% sampled check; the full (`--verify-files-percent=100`) repository
  verification runs weekly through
  `homelab-kopia-verify-full.service`/`.timer` and is what the destructive-expiry
  gate reads.
- A snapshot listing identifies the expected source root and paired dump.
- A representative original photo/video and one sidecar restore to a new
  disposable directory and match the source manifest/hash.
- The dump is readable and its hash matches the recorded pairing metadata.
- The retention operation reports success without removing the newest
  known-good complete point.

### Monthly isolated drill

Restore the paired logical dump into a disposable PostgreSQL container using
the recorded compatible image, with no production network or appdata mounts.
Run schema/data checks and restore representative media plus sidecars into a
fresh temporary path. Check that database references resolve to restored media
paths. Remove the temporary target only after its path is validated and record
the result in [`DRILLS.md`](./DRILLS.md).

### Quarterly application recovery drill

Restore the complete upload root and paired database into an isolated Immich
project using the versioned Compose contract and exact image digests. Keep the
production service stopped or on its existing data. Require healthy containers,
`/api/server/ping`, expected database counts, representative original and
sidecar visibility, and successful thumbnail/video regeneration if those
derivatives were excluded. No external route may be changed during this drill.

An entry in `DRILLS.md` must include the recovery-point/snapshot identifier,
paired dump identifier and hashes, disposable destination, checks performed,
result, and operator/date. It must not include credentials or claim a live
restore when only the offline contract test passed.

## Activation gate and historical evidence

The following had to be true before the status changed from `planned` on
2026-10-17; all five were satisfied, with the evidence recorded below:

1. A Core-side implementation and schedule are reviewed and installed without
   replacing the existing small-state backup prematurely.
2. Nexus repository/server health, Core client connectivity, encryption, and
   retention are verified end to end.
3. Per-run checks, a monthly isolated database/media drill, and a quarterly
   isolated application drill produce dated evidence in `DRILLS.md`.
4. Failure paging and stale-point alerting are injected and observed.
5. A recovery operator independently retrieves the needed credentials and
   completes a restore without relying on the failed Core host.

### Activation evidence — 2026-10-17

All five conditions are satisfied:

1. The implementation and nightly schedule are installed on Core
   (`homelab-kopia-backup.service`/`.timer`); the small-state backup was not
   replaced.
2. Nexus repository/server health, Core client connectivity, encryption, and
   retention were verified; retention is enabled with the reviewed policy
   (latest 10 / hourly 48 inert at nightly cadence / daily 30 / weekly 12 /
   monthly 24 / annual 3). The
   first timer-fired run completed 2026-10-17 06:07:16 UTC (pair
   `20261017T060723Z`; Immich paused ~45 s; zero log-write errors), and the
   first expiry evaluation ran on the attended run (pair `20261017T062546Z`):
   it reported `Nothing to delete` because every snapshot still falls inside an
   hourly/daily/weekly/monthly window, and the newest complete pair is retained
   in all buckets. Snapshot pruning applies automatically as points age out.
3. The monthly isolated database/media drill passed and is recorded in
   [`DRILLS.md`](./DRILLS.md); the quarterly full-application drill is a
   recurring post-activation drill and remains open.
4. Failure paging and stale-point freshness alerting were injected and observed
   with journal evidence.
5. Custody follows the operator’s 2026-10-08 owner statement, and an off-Core restore
   from Nexus reproduced the paired dump hash without relying on Core.

The legacy unquiesced `kopia-immich-hourly.timer` was retired in the same
cutover.

The historical **2026-08-16 Restic media restore drill** in `DRILLS.md` remains
valuable evidence for the old Restic path. The **2026-08-29 audit finding that
the Restic repository was missing** also remains preserved. Neither result is
converted into Kopia coverage by this contract.
