<!-- hl-contract
service: svc:immich
listen: 127.0.0.1:2283
data: /srv/homelab/appdata/immich
secrets: /srv/homelab/secrets/immich/immich.env
backup: immich-postgres.dump
verify: curl -fsS -o /dev/null -w "%{http_code}" http://127.0.0.1:2283/
verified: 2026-09-20
-->

# Immich contract

- Private URL: `https://immich.tailnet.example`
- Tailscale service: `svc:immich`
- Loopback listener: `127.0.0.1:2283`
- Serve backend: `http://127.0.0.1:3112` via `infra/apps/service-gateway`
- Machine learning: immich tries the URLs in order, set in Administration → Settings → Machine Learning (stored in the database, which overrides `IMMICH_MACHINE_LEARNING_URL`):
  1. `https://mainframe.tailnet.example:8450`, the GPU worker photos also uses (`immich-ml-photos` on Mainframe's WSL Docker). Set 2026-11-30; the earlier `http://<mainframe-ip>:3003` entry had been unreachable, so all ML ran on Core's CPU.
  2. `http://immich-machine-learning:3003`, the local CPU container on the internal `immich-ml` network, used while Mainframe sleeps.
- Deployment: `/srv/homelab/infra/apps/immich` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Managed media: `/srv/vault/private/photos`
- PostgreSQL: `/srv/homelab/appdata/immich/postgres`
- Machine-learning cache: `/srv/homelab/cache/immich`
- Secrets: `/srv/homelab/secrets/immich/immich.env`
- Source version: `3.4.2`
- Memory limits (`immich-server`, 2026-11-10/11): `mem_limit: 4g`, `mem_reservation: 3g`, `memswap_limit: 4352m`. Jack applied these live on Core after the 2026-11-11 memory thrash (Core unreachable ~12:31–12:42 AM PT; load ~388, swap full). They are persisted here so a recreate or auto-deploy cannot drop the cap. The 256 MiB swap allowance replaces the earlier `memswap_limit: 4g` (equal to `mem_limit`), which is expected not to survive `systemctl daemon-reload`; after a deploy and a daemon-reload the container scope should show `MemorySwapMax=268435456`.

## Source-of-truth findings

The authoritative Nexus deployment is `~/Documents/Immich`. Its base Compose file contains a stale PostgreSQL bind path, but the active override and live container both use the Docker volume `immich_postgres_data`. The migration therefore uses an application-level PostgreSQL dump from that live volume rather than copying the stale path or raw database files.

The source database contains one user, 2,329 assets, 212 people, no albums, and no external-library records. The former read-only external snapshot binds are retired from compose; that media is already in the live vault at `/data`. Host directories under `/srv/data/immich/external/` are left in place and are not mounted.

## Storage contract

All active Immich storage is on Core's native Linux filesystem. The only container-visible library path is `/data` (`/srv/vault/private/photos`).

PostgreSQL uses a local bind directory under `/srv/homelab/appdata`, not a network share. Managed media and database data are writable. Machine-learning models are cache and may be regenerated.

The server enforces the storage-mount dependency pattern ([Layers 3-4](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/STORAGE-MOUNT-DEPENDENCY-PATTERN.md)): `operations/preflight` fails closed unless `/srv/vault` is mounted, the live media tree exists, and it carries Immich's native marker (`encoded-video/.immich`); it provisions the read-only `/srv/vault/private/photos/.mount-ready` sentinel, and `immich-server` refuses to start (and fails its healthcheck) without `/data/.mount-ready` inside the container.

## Disaster recovery and backup

Immich disaster recovery combines two complementary systems:

1. **Database & metadata (Small-state)**: Automated nightly PostgreSQL dumps included in `/srv/homelab/backups/automated` by `homelab-backup.service`. That stamp is written and read locally on Core; the retired `remote-m1` replication ([Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)) is not part of it. Immich's database is also covered off-host by the paired Kopia backup below.
2. **Image library / originals (active)**: The [Immich media recovery contract](../../backups/IMMICH-RECOVERY.md) defines the complete upload-root and paired-dump recovery set, with the Kopia repository/server on Nexus and client-side execution on Core. `homelab-kopia-backup.timer` is **enabled and active**, running nightly at 02:00 (`backups/homelab-kopia-backup.sh`, `hosts/core/systemd/homelab-kopia-backup.service`). Each run quiesces writers, dumps PostgreSQL, and snapshots the media upload root `/srv/vault/private/photos` as one paired recovery point to the Kopia repository on **Nexus** (`/Volumes/Reserve/kopia-repository`, a 22.0 TB drive). A verified run on 2026-10-18 took ~98 minutes (02:03:38 -> 03:41:16, `Result=success`); that run included the full (`--verify-files-percent=100`) repository verification, which now runs separately through `homelab-kopia-verify-full.timer` (weekly Sat 03:30) so the nightly job returns to its short pre-decoupling duration and does not hold the shared backup lock for the full pass ([#531](https://github.com/KGBos/homelab-infra/issues/531)). There is no in-repo measurement of that short duration: ~7 minutes is a residual derived by subtracting the full pass from the 97m38s run, and the real figure should be recorded on first deploy. The media source holds 35 snapshots (newest 16.56 GB / 36,801 files, complete) and the paired-dump source 13 (newest 93,270,336 B), and retention is applied on each run. The legacy unquiesced `kopia-immich-hourly.timer` is retired.

Drill coverage qualifies the two systems. The paired dump has been restore-drilled off-Core: the 2026-10-17 Nexus restore in [DRILLS.md](../../backups/DRILLS.md) ran `pg_restore` into a disposable PostgreSQL that matched production counts, with the dump sha256 matching the recorded value. The **quarterly full-application** drill remains open. There is **no off-site copy** — Core and Nexus are in the same location, so Nexus is an off-host but not an off-site failure domain.

## Restore acceptance gates

- All four images run at the exact source digests recorded in `compose.yaml`.
- PostgreSQL initializes on Core with data checksums and restores the dump without errors.
- Database counts match the source: one user, 2,329 assets, 212 people, zero albums, and zero libraries.
- `/api/server/ping` returns `pong` and all containers become healthy.
- Managed media file count matches 7,224 before the Core server accepts writes.
- The only host listener is `127.0.0.1:2283`.
- The existing private HTTPS URL reaches Core only after the restored instance passes checks.
- A fresh post-cutover database dump is created, then an isolated restore is tested against it (the `homelab-backup.service` stamp is local to Core; the paired Kopia backup covers Immich off-host on Nexus).

## Cutover and rollback

The data copy and database restore are performed before changing the Tailscale route. During the final delta copy, Immich Server on Nexus is stopped to prevent database/filesystem drift. If Core validation fails, stop the Core stack and restart the unchanged Nexus stack; do not attempt to merge two writable instances.

## Current status

Immich 3.2.2 is the live user-facing instance on Core at `127.0.0.1:2283` and `svc:immich`. The Photos split is staged separately and does not replace this route until its database backup, application behavior, and service cutover have been verified with a rollback path.

The prior `https://monolith.tailnet.example:2284` Serve route is disabled. All four Nexus Immich containers are stopped, but their Compose definitions, `immich_postgres_data` volume, and EVO media remain intact for rollback.

The 2026-08-29 audit recorded the retired Restic repository as missing. That
Restic service and helper remain historical artifacts and are not the active
path. The active path is the paired Kopia backup above: the Nexus
repository/server and Core client enrollment are live, snapshots and retention
run nightly, and the paired-dump restore was drilled off-Core on 2026-10-17. The
quarterly full-application drill remains open, and because Core and Nexus share
a location there is no off-site copy.

The final frozen source dump is:

```text
Onyx: /Volumes/Onyx/backups/homelab/immich/2026-07-29-cutover/database/immich.sql.gz
SHA-256: e36e4c2540cad33163a4897b0059405ceea22fdcd19dca1def966495b2c69744
```

The post-cutover Core dump is stored on both Core and Onyx:

```text
Core:  /srv/homelab/backups/immich/20260729-cutover/immich.sql.gz
Onyx: /Volumes/Onyx/backups/homelab/immich/2026-07-29-post-cutover/database/immich.sql.gz
SHA-256: 78157535aaf23f92e03304d6f7971242f0d86f9479b573056e1b2c4b184bed38
```

An isolated fresh PostgreSQL container restored the post-cutover dump transactionally and reproduced one user, 2,329 assets, 212 people, zero albums, zero libraries, and zero checksum failures. The temporary container and `/srv/homelab/scratch/immich-restore-drill` directory were removed after the test.
