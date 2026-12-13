<!-- hl-contract
service: svc:paperless
listen: 127.0.0.1:8010
data: /srv/homelab/appdata/paperless
secrets: /srv/homelab/secrets/paperless/paperless.env
backup: paperless-postgres.dump, paperless-files.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8010/
verified: 2026-08-11
-->

# Paperless-ngx contract

- Private URL: `https://paperless.tailnet.example`
- Tailscale service: `svc:paperless`
- Loopback listener: `127.0.0.1:8010`
- Serve backend: `http://127.0.0.1:3121` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/paperless` (`data`, `media`, `export`, `consume`, `postgres`, `redis`)
- Secrets: `/srv/homelab/secrets/paperless/paperless.env`
- Deployment: `/srv/homelab/infra/apps/paperless` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source version: `3.0.5` (PostgreSQL + Tika/Gotenberg)
- Source image digest: `sha256:65a4cabf0169ea7fbd90ab7bb28ba3f8b5909613635acda1a03ad606f34b456b` (`ghcr.io/paperless-ngx/paperless-ngx`); companion images (valkey, postgres, gotenberg, tika) are individually pinned in `compose.yaml`

## Storage contract

Application state, document media, consume/export drop folders, PostgreSQL, and
Valkey all live on Core local disk under `/srv/homelab/appdata/paperless`. Do not
place these on NFS or SMB. The web UI binds only `127.0.0.1:8010`. Drop new
files into `consume/` for automatic import (`USERMAP_UID`/`GID` 1000).

## First login

Admin credentials are in `paperless.env` as `PAPERLESS_ADMIN_USER` and
`PAPERLESS_ADMIN_PASSWORD` (do not commit or paste them). Open the private URL
and sign in with those values. Create a normal daily-use account afterward if
desired.

## Advertise (Core)

```bash
sudo tailscale serve --yes --service=svc:paperless --https=443 http://127.0.0.1:3121
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8010/
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3121/
curl -sS -o /dev/null -w '%{http_code}\n' https://paperless.tailnet.example/
```

## Current status

`ONLINE` on Core. Canonical HTTPS is `https://paperless.tailnet.example`
via `svc:paperless` and the service-gateway. Admin credentials live in
`paperless.env` (do not commit or paste them).
