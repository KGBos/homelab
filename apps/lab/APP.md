<!-- hl-contract
service: svc:lab
listen: 127.0.0.1:3090
data: none
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:3090/
verified: 2026-08-11
-->

# Lab launchpad contract

- Private URL: `https://lab.tailnet.example`
- Tailscale service: `svc:lab`
- Loopback listener: `127.0.0.1:3090`
- Deployment: `/srv/homelab/infra/apps/lab` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- State: none. Static site only; there is no `/srv/homelab/appdata/lab`.
- Secrets: none.
- Source image digest: `sha256:df221db836e1754089190208cee7eeda94f233197056426eda74a43ab1abeac2` (`nginx:alpine`)

## Purpose

Daily launchpad for the homelab: grouped app links, orientation, and a recovery
map. Homepage (`https://homepage.tailnet.example`) remains the widget / ops
dashboard. Not a wiki and not a monitoring product — the live pulse links out to
the Uptime Kuma status page.

## Storage contract

The site is served read-only from `site/` in this directory, bind-mounted to
`/usr/share/nginx/html:ro`. Nginx SSI is on (`nginx/default.conf`) so the home
page and `/map/` share `site/includes/launchpad.html`. Edit that include when
adding an app; do not copy the list into both HTML files. Because the content
is the deployable artifact, `site/` is tracked in Git and this app has no
`appdata` and no backup target: restoring it means checking out the repository.

## Deploy

Deploy with [Ansible](../../ansible/README.md#core-apps), then check:

```bash
scripts/status --ps lab
```

## Advertise (Core)

Requires sudo or the Tailscale operator role. `svc:lab` is already defined and
advertised; this is the command that established it. Reference config shape:
[tailscale-service.json](./tailscale-service.json).

```bash
sudo tailscale serve --yes --service=svc:lab --https=443 http://127.0.0.1:3090
```

Optional device-Serve rollback while waiting for host approval:

```bash
sudo tailscale serve --yes https://core.tailnet.example:3090 http://127.0.0.1:3090
```

## Verification

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3090/   # expect 200
scripts/serve status lab                                                 # expect ONLINE
```

## Rollback

Static content with no state, so rollback is a Git operation:

```bash
scripts/rollback lab --to <commit>
```
