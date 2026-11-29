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

- Private URL: `https://photos.tailebc581.ts.net`
- Tailscale service: `svc:photos`
- Loopback listener: `127.0.0.1:2284`
- Serve backend: `http://127.0.0.1:3129` via `infra/apps/service-gateway`
- Family photo library (immich is the private collection). Auto-deploys (`config/auto-deploy-apps.txt`)
- Deployment: `/srv/homelab/infra/apps/photos` (`scripts/deploy photos`)
- Managed media: `/srv/vault/photos/media`
- PostgreSQL: `/srv/homelab/appdata/photos/postgres`
- Remote Machine Learning: `https://mainframe.tailebc581.ts.net:8450` (RTX 2080 Ti on Mainframe, Docker-in-WSL2, Tailscale Serve)
- Secrets: `/srv/homelab/secrets/photos/photos.env`
- Source version: `3.1.0`
- Memory limits (added 2026-11-21 after Core zram thrash #753): `photos-server` (`mem_limit: 3g`, `mem_reservation: 1536m`, `memswap_limit: 3g`) and `photos-postgres` (`mem_limit: 1536m`, `mem_reservation: 512m`, `memswap_limit: 1536m`).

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

Stateful app (`config/stateful-apps.txt`). `backups/homelab-backup.sh` produces `photos-postgres.dump` via `pg_dump -Fc` once deployed. While staged or before initial container creation, the pre-deploy backup hook skips the dump cleanly (`not deployed yet`); once deployed, the snapshot fails closed if the database container cannot be dumped.

## Machine learning

Face detection, CLIP embeddings, and OCR are offloaded to Mainframe's dedicated
GPU worker at `https://mainframe.tailebc581.ts.net:8450` running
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

`photos` serves on `svc:photos` (`https://photos.tailebc581.ts.net`) as the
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
