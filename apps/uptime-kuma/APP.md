<!-- hl-contract
service: svc:uptime-kuma
listen: 127.0.0.1:3002
data: /srv/homelab/appdata/uptime-kuma
secrets: /srv/homelab/secrets/uptime-kuma/ntfy.env
backup: uptime-kuma/kuma.db, uptime-kuma-files.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:3002/
verified: 2026-08-11
-->

# Uptime Kuma contract

- Private URL: `https://uptime-kuma.tailnet.example`
- Tailscale service: `svc:uptime-kuma`
- Loopback listener: `127.0.0.1:3002`
- Serve backend: `http://127.0.0.1:3118` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/uptime-kuma`
- Deployment: `/srv/homelab/infra/apps/uptime-kuma` (`scripts/deploy uptime-kuma`)
- Backups: `/srv/homelab/backups/uptime-kuma`
- Source image digest: `sha256:3e24e96c89efff0e3a4b0698cbdd36c15ad3022371db57166e5588853002ee5c` (`louislam/uptime-kuma:2`)

## Storage contract

SQLite state lives on Core local disk under `/srv/homelab/appdata/uptime-kuma` (mapped to `/app/data`). Do not place this on NFS or SMB.

The container uses `network_mode: host` with `UPTIME_KUMA_HOST=127.0.0.1` and `UPTIME_KUMA_PORT=3002` so it can probe other Core apps on loopback (those listeners are `127.0.0.1`-only and unreachable from a bridge network). Tailscale Serve targets the service-gateway at `http://127.0.0.1:3118`, which proxies to `:3002`.

## Docker host

Uptime Kuma has **no** access to the Docker socket. It talks to a
`docker-socket-proxy` sidecar that holds the socket read-only and permits only
the read endpoints Kuma needs (`CONTAINERS`, `EVENTS`, `INFO`, `PING`,
`VERSION`) with `POST: 0`.

- Settings → Docker Hosts entry: `Core`, type `tcp`, daemon `tcp://127.0.0.1:2376`
- Seed script: `scripts/seed-docker-host.sh` (idempotent by name)
- The proxy publishes `127.0.0.1:2376` only; the socket is mounted into the
  proxy container, never into Kuma.
- Do not replace this with a direct `socket` entry or a `docker.sock` mount in
  the Kuma service. Direct socket access is effectively host root, and removing
  it was a deliberate hardening step (see [STATUS.md](https://github.com/KGBos/homelab-infra/blob/master/STATUS.md)).

## Monitors

Ownership inventory: [`owned-monitors.txt`](owned-monitors.txt) (`name|desired` or `name|retired`). `seed-monitors.sh` and the read-only stale-resource preview both use this file. They do not scrape SQL for ownership. Names not listed are unmanaged and must not be claimed or deleted.

Seed script: `seed-monitors.sh` (idempotent by monitor name). Interval 60s. HTTP timeout 48s; host ping timeout 10s / 1 retry (do not leave timeout at 0 — Kuma mis-scales it and ping checks hang on down hosts).

- Loopback: Actual Budget, Vaultwarden, Paperless, Homebox, Homebox Companion, Homepage, Beszel, UpSnap, Immich, Open WebUI, LiteLLM, Pi-hole, Pi-hole DNS, Dograh UI/API, LiveKit UI/SFU, qBittorrent, Uptime Kuma, Cockpit
- Public Tailscale HTTPS: same apps via `*.tailnet.example` (Dograh UI + `/api` health; LiveKit UI via `svc:livekit-voice`; LiveKit SFU via `core:8443` Serve)
- GPU workers: ComfyUI Colossus / Mainframe via `comfyui-*.tailnet.example/system_stats`
- Photos ML Mainframe: the Immich machine-learning worker photos uses (`HL_PHOTOS_ML_URL`), via `mainframe.tailnet.example:8450/ping`. It was down unnoticed from 2026-10-30 to 2026-11-30; without it, photos smart search and face detection stop.
- Hosts (ICMP ping over Tailscale MagicDNS): Nexus, Core, Mainframe, Colossus
- Retired with the media stack (decision 0007): the Decypharr monitors were removed
- qBittorrent transfer connectivity is reported by the authenticated Core-local probe to the manually provisioned `qBittorrent transfer status` Push monitor. Its URL is a bearer secret at `/srv/homelab/secrets/qbittorrent/uptime-kuma-push-url`; `seed-monitors.sh` preserves and activates the Push monitor after provisioning. The retired unauthenticated `qBittorrent seeding` keyword monitor remains inactive and is removed from the Homelab Services page.
- Quarantined panels: Arcane monitors are deactivated on re-seed; do not re-add
Sleeping GPU hosts and their ComfyUI endpoints correctly show DOWN when asleep. That is intentional truth, not a monitor defect. Those monitors are **not** linked to ntfy (see [platform/monitoring.md](https://github.com/KGBos/homelab-infra/blob/master/platform/monitoring.md)).

## Notifications

Live via public ntfy.sh. Provider name: `ntfy homelab`. Topic/server in
`/srv/homelab/secrets/uptime-kuma/ntfy.env`. Seed script:
`scripts/seed-notifications.sh` (run with `sudo`, Kuma stopped; idempotent by
provider name). Only always-on loopback monitors plus `Host Core` / `Host Nexus`
are linked — full paging list and expected response are in
[platform/monitoring.md](https://github.com/KGBos/homelab-infra/blob/master/platform/monitoring.md).

Phone subscribe (topic is a credential; do not commit or paste into chat):

```bash
sudo grep '^NTFY_' /srv/homelab/secrets/uptime-kuma/ntfy.env
```

## Status page

- URL: `https://uptime-kuma.tailnet.example/status/homelab`
- Slug: `homelab`
- Group: Services (core Core loopback monitors, including Dograh UI/API)
- Seed script: `seed-status-page.sh` (idempotent)
- Search-engine indexing disabled; “Powered by” hidden

## Backup and restore

Backup script: `scripts/backup-db.sh` (stops the container briefly for a
consistent copy, then always restarts it via an `EXIT` trap).

```bash
ssh core '/srv/homelab/infra/apps/uptime-kuma/scripts/backup-db.sh'
```

Writes a timestamped `kuma.db` under `/srv/homelab/backups/uptime-kuma/` with `.sha256` and `.integrity` sidecars. `/srv/homelab/backups` is staging only; copy off-host to Onyx when that volume is available.

Restore:

```bash
ssh core 'cd /srv/homelab/infra/apps/uptime-kuma && sudo docker compose stop && \
  cp /srv/homelab/backups/uptime-kuma/<timestamp>-kuma.db /srv/homelab/appdata/uptime-kuma/kuma.db && \
  sqlite3 /srv/homelab/appdata/uptime-kuma/kuma.db "PRAGMA integrity_check;" && \
  sudo docker compose up -d'
```

## Deploy

```bash
scripts/deploy uptime-kuma
# or: scripts/deploy uptime-kuma
```

Re-seed (stops briefly):

```bash
scripts/seed-kuma
# or: scripts/seed-kuma
```

`scripts/seed-monitors.sh` inserts monitors whose name is missing, then
reconciles the seeded, data-driven fields (URL or hostname, accepted status
codes, `ignore_tls`, keyword, DNS resolver) of the monitors the seed names. A
monitor the seed does not name is never touched, and a value is written only
when it differs, so a re-run is a no-op. It prints the `inserted` and
`reconciled` row counts, so a seed change that reaches no live row is visible
rather than silent.

## Current status

Deployed and serving canonical HTTPS with host networking. Monitors cover Core
loopback apps (including Paperless and Homepage), their public Tailscale URLs,
both ComfyUI workers, the photos ML worker on Mainframe, and ICMP for all four hosts. Notifications: ntfy.sh via
`ntfy homelab` on always-on monitors only
([platform/monitoring.md](https://github.com/KGBos/homelab-infra/blob/master/platform/monitoring.md)).
