<!-- hl-contract
service: svc:homepage
listen: 127.0.0.1:3003
data: /srv/homelab/appdata/homepage
secrets: /srv/homelab/secrets/homepage
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:3003/
verified: 2026-08-11
-->

# Homepage contract

- Private URL: `https://homepage.tailnet.example`
- Tailscale service: `svc:homepage` (`tcp:443`, `tag:homelab-service`)
- Loopback listener: `127.0.0.1:3003`
- Serve backend: `http://127.0.0.1:3119` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/homepage` (runtime copy of YAML + caches)
- Desired config: `apps/homepage/config/*.yaml` in Git (synced by preflight)
- Deployment: `/srv/homelab/infra/apps/homepage` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image digest: `sha256:643bd0be730d40f69d58028a55d1a896739333e8815786df42bc97f109ecbe61` (`ghcr.io/gethomepage/homepage:latest`)

## Purpose

Widget / ops dashboard for named Tailscale Services. Core app links match the
Lab launchpad; this dashboard also lists worker services (Ollama, LM Studio,
ComfyUI, Speaches, SwarmUI) with siteMonitor dots. Daily front door is Lab
(`https://lab.tailnet.example`).

## Storage contract

- Git holds the authoritative YAML under `apps/homepage/config/`.
- `operations/preflight` copies those files into `/srv/homelab/appdata/homepage`
  before every deploy.
- No Docker socket mount. Container stats / label discovery are out of scope
  until a GET-only proxy integration is deliberately added.
- Widget secrets live under `/srv/homelab/secrets/homepage/` (`root:operator 0640`,
  dir `0750`), provisioned by `operations/provision-widget-secrets` and mounted
  read-only at `/run/secrets/homepage`. Compose passes them as `HOMEPAGE_FILE_*`;
  YAML uses `{{HOMEPAGE_FILE_*}}` placeholders. Do not put API keys in Git.
  Homepage runs as UID/GID 1000 (`operator`), so the group read bit is required.
- Immich key is a dedicated `homepage-widget` API key with `server.statistics`
  only. Beszel uses a dedicated PocketBase superuser
  `homepage-widget@homelab.local` (not the operator’s login). Pi-hole’s widget key is a
  copy of `FTLCONF_webserver_api_password` from `secrets/pihole/pihole.env`.
  The retired Servarr/Decypharr widget credentials were removed with the media
  stack (decision 0007).

Because desired state is Git and runtime state is regenerable, this app is not
listed in `config/stateful-apps.txt` and declares `backup: none`.

## Deploy

Deploy with [Ansible](../../ansible/README.md#core-apps), then check:

```bash
scripts/status --ps homepage
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3003/
```

## Advertise (Core)

Requires the service definition to exist first (`Self.CapMap["services/homepage"]`).
Then:

```bash
sudo tailscale serve --yes --service=svc:homepage --https=443 http://127.0.0.1:3119
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3003/   # expect 200
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3119/   # gateway → app
scripts/serve status homepage                                            # expect ONLINE
curl -fsS -o /dev/null -w '%{http_code}\n' https://homepage.tailnet.example/
# HTTPS may fail with a cert error while ACME is rate-limited; loopback +
# `scripts/serve status homepage` (ONLINE) are the authoritative local checks.
# See STATUS.md Homepage row.
```
