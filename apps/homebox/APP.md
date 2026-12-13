<!-- hl-contract
service: svc:homebox
listen: 127.0.0.1:7745
data: /srv/homelab/appdata/homebox
secrets: /srv/homelab/secrets/homebox/homebox.env
backup: homebox/homebox.db, homebox-files.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:7745/api/v1/status
verified: 2026-08-11
-->

# Homebox contract

- Private URL: `https://homebox.tailnet.example`
- Tailscale service: `svc:homebox`
- Loopback listener: `127.0.0.1:7745`
- Serve backend: `http://127.0.0.1:3122` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/homebox` (`homebox.db` plus attachments)
- Secrets: `/srv/homelab/secrets/homebox/homebox.env` (`HBOX_AUTH_API_KEY_PEPPER`); agent API key at `/srv/homelab/secrets/homebox/agent.env` (`HOMEBOX_API_KEY`, not mounted by Compose)
- Deployment: `/srv/homelab/infra/apps/homebox` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image digest: `sha256:b1ad7e3c63f732a5f6daa466e8116be4f545b3b120383a64dcb62beb00a660cc` (`sysadminsmedia/homebox:0.26.2`)

## Storage contract

SQLite inventory state and item attachments live on Core local disk under
`/srv/homelab/appdata/homebox` (mapped to `/data`). Do not place this on NFS or
SMB. The container binds only `127.0.0.1:7745`, drops all capabilities, and
enables `no-new-privileges`.

## First login

1. Open `https://homebox.tailnet.example` and create the first account while
   `HBOX_OPTIONS_ALLOW_REGISTRATION=true`.
2. After the account exists, set `HBOX_OPTIONS_ALLOW_REGISTRATION: "false"` in
   `compose.yaml`, redeploy, and keep registration off.
3. `HBOX_AUTH_API_KEY_PEPPER` is required (≥32 bytes). Rotating it invalidates
   issued API keys — do not rotate casually.
4. Agent access: create an API key in the UI (profile → API Keys), store it as
   `HOMEBOX_API_KEY` in `/srv/homelab/secrets/homebox/agent.env`, then call
   `Authorization: Bearer $HOMEBOX_API_KEY` against `http://127.0.0.1:7745/api/v1/...`.
   Inventory objects live under `/api/v1/entities` (not `/locations`).

## Advertise (Core)

Requires the service definition to exist first (`Self.CapMap["services/homebox"]`).
Then:

```bash
sudo tailscale serve --yes --service=svc:homebox --https=443 http://127.0.0.1:3122
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7745/api/v1/status
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3122/api/v1/status
curl -sS -o /dev/null -w '%{http_code}\n' https://homebox.tailnet.example/
```

## Current status

`ONLINE` on Core. Canonical HTTPS is `https://homebox.tailnet.example`
via `svc:homebox` and the service-gateway. Registration is disabled.
Agent API key lives in `secrets/homebox/agent.env` (not in Git).
