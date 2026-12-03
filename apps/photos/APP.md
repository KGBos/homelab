<!-- hl-contract
service: svc:photos
listen: 127.0.0.1:2284
data: /srv/homelab/appdata/photos
secrets: /srv/homelab/secrets/photos/photos.env
backup: photos-postgres.dump
verify: curl -fsS -o /dev/null -w "%{http_code}" http://127.0.0.1:2284/api/server/ping
verified: 2026-11-20
-->

# Photos contract

- Private URL: `https://photos.tailnet.example`
- Tailscale service: `svc:photos`
- Loopback listener: `127.0.0.1:2284`
- Serve backend: `http://127.0.0.1:3129` via `infra/apps/service-gateway`
- Family photo library (immich is the private collection). Auto-deploys (`config/auto-deploy-apps.txt`)
- Deployment: `/srv/homelab/infra/apps/photos` (`scripts/deploy photos`)
- Managed media: `/srv/vault/photos/media`
- PostgreSQL: `/srv/homelab/appdata/photos/postgres`
- Remote Machine Learning: `https://mainframe.tailnet.example:8450` (RTX 2080 Ti on Mainframe, Docker-in-WSL2, Tailscale Serve)
- Secrets: `/srv/homelab/secrets/photos/photos.env`
- Source version: `3.1.0`
- Memory limits (added 2026-11-21 after Core zram thrash #753): `photos-server` (`mem_limit: 3g`, `mem_reservation: 1536m`, `memswap_limit: 3328m`) and `photos-postgres` (`mem_limit: 1536m`, `mem_reservation: 512m`, `memswap_limit: 1792m`). Each gets 256 MiB of swap: with `memswap_limit` equal to `mem_limit`, the zero-swap setting did not survive `systemctl daemon-reload`. Expected after a deploy and a daemon-reload: `MemorySwapMax=268435456` on both container scopes.
- **Do not resume the paused thumbnail queue, and do not run a "Missing" or "All" thumbnail job,** until the thumbnail queue has been cleared and the library exclusions are in place (step 2 of the #753 design in `KGBos/homelab-infra`).

## Purpose and Architecture

`photos` is the archive-access Immich deployment. It indexes historical photo
artifacts in place through read-only external libraries; the live family
instance remains `immich` on `svc:immich`.

1. **Archive Access**: Historical bundles, device imports, and recovered files
   are mounted read-only and indexed in place. No artifact is copied, moved,
   renamed, or modified by a scan.
2. **Frozen Sources**: The original Aperture and Apple Photos packages stay
   intact. External libraries are an index over them, not a second copy.
3. **Derived Media**: Thumbnails, previews, encoded video, and the PostgreSQL
   database are the only new data this instance writes, under `/data`.
4. **Remote Machine Learning**: Face detection and CLIP embeddings run on
   Mainframe's RTX 2080 Ti. Core only serves the image data; it does not run the
   ML models for this instance.

## Backup

Stateful app (`config/stateful-apps.txt`). `backups/homelab-backup.sh` produces `photos-postgres.dump` via `pg_dump -Fc` once deployed. Before the database container exists it skips the dump (`not deployed yet`); once deployed, the snapshot fails closed if the database container cannot be dumped.

## Upgrading PostgreSQL to a new major version

A new Postgres major cannot open the previous major's data directory: changing
the image tag alone leaves `photos-postgres` restart-looping with `database
files are incompatible with server` (2026-11-29, #14, reverted in #18).
Dependabot therefore never offers a Postgres major. The upgrade is this manual
dump and restore. Budget about an hour; photos is down for most of it.

Do it when Immich's release notes or its current `docker-compose.yml` name the
newer `ghcr.io/immich-app/postgres` tag. Use that tag, not plain `postgres`:
Immich's image carries the `vchord` and `vector` extensions it needs.

Facts on 2026-11-29: Postgres 14.19, database `photos` 8.5 GB, data directory
11 GB, 47 GB free on `/`, `asset` table 828,950 rows. The old data directory is
kept until the new one is proven, so you need roughly twice its size free.

Run on Core. `$NEW` is the target image, for example
`ghcr.io/immich-app/postgres:16-vectorchord0.4.3-pgvectors0.2.0`. The dump and
restore run as small scripts under `set -euo pipefail` that print `OK` as their
last line only when every check passed. If a step does not print `OK`, stop and
use the rollback for that step.

Merges deploy to Core on their own through `homelab-git-pull.timer`, so step
1 stops the timer and step 8 starts it again. Do not start it in between, or
after a rollback has started: a deploy that carries a photos change would
start the whole stack against a half-restored database.

1. **Pause GitOps and close photos to clients.** The **pause script** stops
   `homelab-git-pull.timer` and waits for any pull already running
   (`homelab-git-pull.service` may run for up to an hour). It is safe to
   repeat and the rollback runs it again. Draining `svc:photos` then stops new client
   connections; open ones stay until they close. The second command is the
   **client check** used again in step 8: it prints `OK` only if the socket
   query succeeded and found no established connection to the photos gateway
   port (`127.0.0.1:3129`, photos only). Repeat it until it prints `OK`:

   ```bash
   sudo bash -s <<'EOF'
   set -euo pipefail
   systemctl stop homelab-git-pull.timer
   while :; do
     s=$(systemctl show -p ActiveState --value homelab-git-pull.service)
     case "$s" in
       inactive|failed) break ;;
       activating|active|deactivating|reloading) echo "homelab-git-pull.service $s; waiting"; sleep 10 ;;
       *) echo "unexpected state: $s"; exit 1 ;;
     esac
   done
   tailscale serve drain svc:photos
   echo OK
   EOF
   out=$(sudo ss -Htn state established '( dport = :3129 )') && [ -z "$out" ] && echo OK
   ```

2. **Back up, and prove the new stamp holds a readable photos dump.** The
   backup skips photos whenever its database container is stopped, so check.
   The chain stops if the backup command fails, accepts only a stamp that did
   not exist before this run, and reads the dump's listing in full before
   searching it:

   ```bash
   cd /srv/homelab/infra
   stamps=/srv/data/homelab/backups/automated
   before=$(sudo sh -c "ls -1td $stamps/*/ 2>/dev/null | head -1")
   HL_MUTATOR_LOCK=/srv/homelab/runtime/hl-mutator.lock scripts/backup run \
     && stamp=$(sudo sh -c "ls -1td $stamps/*/ | head -1") \
     && [ -n "$stamp" ] && [ "$stamp" != "$before" ] \
     && listing=$(sudo sh -c "docker exec -i photos-postgres pg_restore -l < '${stamp}photos-postgres.dump'") \
     && grep -c 'dbname: photos' <<<"$listing" && echo "$stamp" && echo OK
   df -h /
   ```

3. **Stop the app, record the baseline, and dump everything** (roles and the
   `photos` database). Save the counts; step 7 compares against them. The dump
   is written to a temporary name and kept only if `pg_dumpall` exited 0,
   `gzip -t` passes, and the file ends with the completion marker:

   ```bash
   cd /srv/homelab/infra/apps/photos
   sudo docker compose stop server
   sudo docker exec photos-postgres psql -U postgres -d photos -Atc \
     'select version(); select count(*) from asset; select count(*) from album; select count(*) from asset_face'
   sudo bash -s <<'EOF'
   set -euo pipefail
   dump=/srv/homelab/appdata/photos/pg-upgrade.sql.gz
   rm -f "$dump.tmp"
   docker exec photos-postgres pg_dumpall --clean --if-exists -U postgres | gzip > "$dump.tmp"
   gzip -t "$dump.tmp"
   tail_lines=$(gzip -dc "$dump.tmp" | tail -n 5)
   grep -c 'PostgreSQL database cluster dump complete' <<<"$tail_lines" >/dev/null
   mv "$dump.tmp" "$dump"
   ls -lh "$dump"
   echo OK
   EOF
   ```

   Only after `OK`:

   ```bash
   sudo docker compose down
   ```

4. **Set the old data aside** (renamed, not deleted) and give the new major an
   empty directory at the same path, so `compose.yaml` keeps its volume line.
   The script first runs the same safety gates as the rollback: GitOps paused
   and no photos container running, each confirmed by a query that succeeded.
   It then refuses to overwrite an existing `postgres-14` and prints `OK` only
   when the saved directory is the Postgres 14 cluster:

   ```bash
   sudo bash -s <<'EOF'
   set -euo pipefail
   d=/srv/homelab/appdata/photos
   # Safety gates. Each query's result is captured first, so a failed query
   # stops the script (set -e) instead of reading as "nothing running".
   timer=$(systemctl show -p ActiveState --value homelab-git-pull.timer)
   [ "$timer" = inactive ] || { echo "GitOps timer is '$timer': run step 1's pause script first"; exit 1; }
   svc=$(systemctl show -p ActiveState --value homelab-git-pull.service)
   case "$svc" in
     inactive|failed) ;;
     *) echo "homelab-git-pull.service is '$svc': run step 1's pause script first"; exit 1 ;;
   esac
   ids=$(docker ps -q --filter label=com.docker.compose.project=photos)
   [ -z "$ids" ] || { echo "photos containers still running: $ids"; exit 1; }
   [ ! -e "$d/postgres-14" ]
   [ "$(cat "$d/postgres/PG_VERSION")" = 14 ]
   mv "$d/postgres" "$d/postgres-14"
   install -d -m 0700 "$d/postgres"
   [ "$(cat "$d/postgres-14/PG_VERSION")" = 14 ]
   echo OK
   EOF
   ```

5. **Change the image in the repo.** Open a PR that changes only the
   `database` image in `apps/photos/compose.yaml` to `$NEW` (with its digest),
   merge it, then pull on Core by hand. The timer stays stopped: it would
   deploy all of photos, not only the database:

   ```bash
   cd /srv/homelab/infra && git pull --ff-only
   grep 'immich-app/postgres' apps/photos/compose.yaml
   ```

6. **Start only the database and restore into it.** The `sed` restores the
   `search_path`, which Immich's extensions need (Immich's documented restore).
   `OK` prints only if every pipeline stage exited 0, the log was scanned
   successfully, and it holds no SQL error beyond the two expected ones. The
   full `psql` output stays in `pg-restore.log`:

   ```bash
   cd /srv/homelab/infra/apps/photos
   sudo docker compose up -d --wait database
   sudo bash -s <<'EOF'
   set -euo pipefail
   dump=/srv/homelab/appdata/photos/pg-upgrade.sql.gz
   log=/srv/homelab/appdata/photos/pg-restore.log
   gzip -dc "$dump" \
     | sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" \
     | docker exec -i photos-postgres psql -X -U postgres -d postgres > "$log" 2>&1
   # grep exits 1 for "no match" (fine) and 2 for a read error (fails the step).
   errors=$(grep -E 'ERROR|FATAL|PANIC' "$log") || [ $? -eq 1 ]
   printf '%s\n' "$errors" | sed '/^$/d' | sort | uniq -c
   unexpected=$(printf '%s\n' "$errors" | sed '/^$/d' \
     | grep -vE 'current user cannot be dropped|role "postgres" already exists') || [ $? -eq 1 ]
   [ -z "$unexpected" ]
   echo OK
   EOF
   sudo docker exec photos-postgres vacuumdb -U postgres -d photos --analyze-in-stages
   ```

   The two expected errors come from the fresh database already having the
   `postgres` role. Without `OK`, read the whole log
   (`sudo less /srv/homelab/appdata/photos/pg-restore.log`) and roll back.

7. **Verify before starting the app.** The version must be the new major and the
   counts must match step 3 exactly:

   ```bash
   sudo docker exec photos-postgres psql -U postgres -d photos -Atc \
     'select version(); select count(*) from asset; select count(*) from album; select count(*) from asset_face; select extname, extversion from pg_extension'
   ```

8. **Start photos and accept it while it is still closed to clients.**
   `svc:photos` stays drained; confirm again that no client connection is open
   before starting, and check through an SSH tunnel from the Mac:

   ```bash
   out=$(sudo ss -Htn state established '( dport = :3129 )') && [ -z "$out" ] && echo OK   # client check: must print OK
   cd /srv/homelab/infra
   HL_MUTATOR_LOCK=/srv/homelab/runtime/hl-mutator.lock scripts/deploy photos
   curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:2284/api/server/ping
   HL_MUTATOR_LOCK=/srv/homelab/runtime/hl-mutator.lock scripts/reconcile --check
   ```

   On the Mac, run `ssh -N -L 2284:127.0.0.1:2284 core` and open
   `http://localhost:2284`. Browse a few albums, run a search, and open a face;
   that is the acceptance test, not the ping. Change nothing while checking.
   The tunnel goes straight to `:2284`, so the `:3129` count still measures
   clients only; the client check must still print `OK` when you finish. Only
   then reopen:

   ```bash
   out=$(sudo ss -Htn state established '( dport = :3129 )') && [ -z "$out" ] && echo OK \
     && sudo tailscale serve advertise svc:photos
   ```

   Then start deploys again: `sudo systemctl start homelab-git-pull.timer`.

9. **Clean up after a week of normal use:**

   ```bash
   sudo rm -rf /srv/homelab/appdata/photos/postgres-14 /srv/homelab/appdata/photos/pg-upgrade.sql.gz /srv/homelab/appdata/photos/pg-restore.log
   ```

**Rollback.** Before step 4 nothing has moved: run `scripts/deploy photos`
(with the lock setting above) to start the old database and app again, then
reopen as below. From step 4 on:

1. Run step 1's pause script again and wait for `OK`. A pull must not
   redeploy photos mid-rollback.
2. Stop the stack and put the old cluster back. The two are one chained
   command, so nothing moves unless `docker compose down` succeeded, and the
   script repeats step 4's safety gates: it refuses to run unless the timer
   reads `inactive`, the pull service `inactive` or `failed`, and a successful
   container query finds no photos container. It handles every state step 4 can leave: old cluster never
   moved (nothing to do), moved with no replacement directory yet, or moved
   with a replacement or failed new cluster in place (renamed to
   `postgres-failed`). It prints `OK` only when `postgres` holds the Postgres 14
   cluster; do not start anything until it does:

```bash
cd /srv/homelab/infra/apps/photos && sudo docker compose down && sudo bash -s <<'EOF'
set -euo pipefail
d=/srv/homelab/appdata/photos
# Safety gates. Each query's result is captured first, so a failed query
# stops the script (set -e) instead of reading as "nothing running".
timer=$(systemctl show -p ActiveState --value homelab-git-pull.timer)
[ "$timer" = inactive ] || { echo "GitOps timer is '$timer': run step 1's pause script first"; exit 1; }
svc=$(systemctl show -p ActiveState --value homelab-git-pull.service)
case "$svc" in
  inactive|failed) ;;
  *) echo "homelab-git-pull.service is '$svc': run step 1's pause script first"; exit 1 ;;
esac
ids=$(docker ps -q --filter label=com.docker.compose.project=photos)
[ -z "$ids" ] || { echo "photos containers still running: $ids"; exit 1; }
if [ ! -e "$d/postgres-14" ]; then
  echo "postgres-14 absent: step 4 never moved the old cluster"
else
  [ -s "$d/postgres-14/PG_VERSION" ]
  if [ -e "$d/postgres" ]; then
    [ ! -e "$d/postgres-failed" ]
    mv "$d/postgres" "$d/postgres-failed"
  fi
  mv "$d/postgres-14" "$d/postgres"
fi
[ "$(cat "$d/postgres/PG_VERSION")" = 14 ]
echo OK
EOF
```

Revert the image PR if it merged, `git pull --ff-only` on Core, run
`scripts/deploy photos` with the lock setting above, then reopen with
`sudo tailscale serve advertise svc:photos`. Leave the timer off.

A rollback before step 8 reopens photos loses nothing, because clients were
drained throughout. A rollback after reopening drops database changes made
since then (new uploads' records, albums, edits), which stay only in
`postgres-failed`. Uploaded files remain under `/srv/vault/photos/media`, and
the Immich phone app re-uploads any asset the server no longer knows about on
its next backup; album or metadata edits from that window have to be redone.

## Machine learning

Face detection, CLIP embeddings, and OCR are offloaded to Mainframe's dedicated
GPU worker at `https://mainframe.tailnet.example:8450` running
`ghcr.io/immich-app/immich-machine-learning:v3.1.0-cuda` on its NVIDIA RTX 2080 Ti
(11 GiB VRAM). Live verified on 2026-10-26 with the `WSL Keepalive Ubuntu-24.04`
guard.

This instance does not run its own ML container and no longer loads Core's CPU.

Conservative limits for this archive instance:

- `faceDetection` concurrency: **1**
- `smartSearch` concurrency: **1**
- `videoConversion` concurrency: **1**
- Server CPU weight: `cpu_shares: 512`
- Server CPU ceiling: `cpus: 1.0` (one core for the whole container, including
  video conversion; a conversion that used ~1.5 cores now takes proportionally
  longer, which is the accepted trade for keeping the rest of Core responsive)
- Scans stay manual; do not run a bulk scan during an integrity-manifest pass.
- Immich settings live in [`config/immich.json`](config/immich.json) (`IMMICH_CONFIG_FILE`),
  so the admin Settings page is read-only; change settings in the file. It
  holds the concurrency limits above, the storage template, and:
- Nightly task **Missing thumbnails: off**. With it on, the 00:00 nightly run re-queued thumbnails for every asset
  without one: 18,616 on 2026-12-01, mostly corrupt or unsupported files in the
  read-only archive libraries that fail every night. Large TIFFs and videos
  pushed `photos-server` past its 3g limit, and it was OOM-killed 4–6 times a
  night from at least 2026-11-25 to 2026-12-01. New uploads still get thumbnails
  when they are processed. Do not retry missing ones with a "Missing" or "All"
  thumbnail run yet (see the memory limits note above); after that, run it by
  hand while watching memory.

The Mainframe ML worker is managed under `workers/mainframe/immich-ml/` via
`manage-immich-ml.ps1` and Tailscale Serve port 8450. Models are cached in the
`immich-ml-cache` volume in WSL2. If Mainframe is unavailable or offline,
`apps/photos` ML jobs queue gracefully; immediate fallback to Core's local
shared container (`http://immich-machine-learning:3003`) is preserved via the
`immich-ml` network attachment. Video transcoding remains local to `photos-server`.

## Storage and mount resilience

Managed media lives at `/srv/vault/photos/media` on the ProBox multi-disk array (`LABEL=ProBox`, `/srv/vault`).
To prevent silent root filesystem directory creation and continuous crash looping if Core boots while `/srv/vault` is absent or unmounted:
1. `compose.yaml` declares the media bind with `type: bind` and `create_host_path: false`. If `/srv/vault/photos/media` does not exist on the host, Docker engine fails container startup immediately (`bind source path does not exist`) rather than generating an empty directory on the root NVMe filesystem.
2. `operations/preflight` asserts `findmnt -M /srv/vault` before creating directories or generating secrets.
3. Systemd drop-in `hosts/core/systemd/docker.service.d/override.conf` orders `docker.service` after `srv-vault.mount` with `After=/Wants=`, waiting up to 90 seconds for multi-disk spindle spin-up before Docker starts.

## External archive libraries

The archive sources are mounted read-only into the container. Each mount backs
one or more Immich external libraries; a library is an index over the source
tree, never a copy.

| Host source | Container path | Artifact |
| --- | --- | --- |
| `/srv/vault/triage/photo-libraries` | `/mnt/archives/photo-libraries` | Aperture canonical bundle |
| `/srv/vault/triage/photo-archive` | `/mnt/archives/photo-archive` | Numbered archive, extracted Photos, event libraries |
| `/srv/vault/personal/photos` | `/mnt/archives/personal-photos` | Legacy memories and personal media |
| `/srv/vault/triage/inbox` | `/mnt/archives/inbox` | Loose import and export buckets |
| `/srv/vault/triage/system/imports` | `/mnt/archives/device-imports` | WD-2TB and Seagate drive imports |
| `/srv/vault/triage/system/exports` | `/mnt/archives/exports` | People exports |
| `/srv/vault/triage/projects/recovery` | `/mnt/archives/recovery` | Recovered 5 TB filesystem |
| `/srv/vault/triage/projects` | `/mnt/archives/projects` | Dedupe workspace payloads |

Operational rules:

- Every mount uses `create_host_path: false`; a missing source is a startup
  failure, never an empty directory on the root filesystem. Stable parents are
  bound for transient trees (`inbox/`, `projects/`) so draining an inbox or
  dedupe workspace does not prevent the instance from starting.
- Scans are manual. Do not run a bulk scan while an integrity manifest pass is
  reading the same disks.
- Removing an external library removes Immich database records only; the source
  files are untouched.
- The source trees are the only copies. This document claims no backup,
  off-host replica, or recovery guarantee for them; the Immich index is the only
  thing that can be rebuilt from them.
- `/srv/vault/triage/private-collection.photoslibrary` was removed from
  `photos-server` mounts so private media stays strictly isolated on `immich`.

## Service boundary

`photos` serves on `svc:photos` (`https://photos.tailnet.example`) as the
family and archive Immich instance. Do not repoint or drain `svc:immich` for
this instance (`immich` remains the separate private instance).

## Scan and capacity gate

Before a bulk scan, confirm free space on `/srv/vault`. Thumbnails, previews, and
encoded video are written under `/data` on the same volume (about 2.1 TiB free on
2026-10-20, 86% used). Machine learning runs on Mainframe; local disk contention
comes from thumbnail generation and video transcoding. Do not run a bulk scan
during an integrity-manifest pass. `Recovered 5TB` and the dedupe libraries are working/derived sets; they may
duplicate assets already indexed from the archive and are separate libraries by
intent.
