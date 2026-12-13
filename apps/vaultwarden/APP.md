<!-- hl-contract
service: svc:vaultwarden
listen: 127.0.0.1:8222
data: /srv/homelab/appdata/vaultwarden
secrets: /srv/homelab/secrets/vaultwarden/vaultwarden.env
backup: vaultwarden/db.sqlite3, vaultwarden-files.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8222/alive
verified: 2026-08-10
-->

# Vaultwarden contract

- Private URL: `https://vaultwarden.tailnet.example`
- Tailscale service: `svc:vaultwarden`
- Loopback listener: `127.0.0.1:8222`
- Serve backend: `http://127.0.0.1:3120` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/vaultwarden`
- Secrets: `/srv/homelab/secrets/vaultwarden/vaultwarden.env` (`ADMIN_TOKEN`)
- Deployment: `/srv/homelab/infra/apps/vaultwarden` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Backups: `/srv/homelab/backups/<stamp>/vaultwarden/`
- Source image digest: `sha256:ebdfe70701c60ac0c28c697e787cea767d7972940b786037b29fe0d507f821e8` (`vaultwarden/server:1.37.1`)

## Storage contract

SQLite vault state and attachments live on Core local disk under
`/srv/homelab/appdata/vaultwarden` (mapped to `/data`). Do not place this on
NFS or SMB. The container binds only `127.0.0.1:8222`, drops all capabilities,
and enables `no-new-privileges`.

## First login

1. Open `https://vaultwarden.tailnet.example` and create the first account
   while `SIGNUPS_ALLOWED=true`.
2. After the account exists, set `SIGNUPS_ALLOWED: "false"` in
   `compose.yaml`, redeploy, and keep invitations for any later users.
   Signups are off since 2026-12-01; the single account already exists.
3. Admin panel: `https://vaultwarden.tailnet.example/admin` — token is
   `ADMIN_TOKEN` in the secrets file (do not commit or paste it).

Saving settings in `/admin` writes `config.json`, which then overrides matching
environment variables. Prefer Compose env for the values documented here unless
you intentionally switch to admin-managed config.

## Advertise (Core)

```bash
sudo tailscale serve --yes --service=svc:vaultwarden --https=443 http://127.0.0.1:3120
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8222/alive
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3120/alive
curl -sS -o /dev/null -w '%{http_code}\n' https://vaultwarden.tailnet.example/
```

## Current status

`ONLINE` on Core. Canonical HTTPS is `https://vaultwarden.tailnet.example`
via `svc:vaultwarden` and the service-gateway. Signups remain allowed until the
first account is created.
