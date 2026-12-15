<!-- hl-contract
listen: 0.0.0.0:5000
data: /srv/homelab/appdata/registry-mirror
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:5000/v2/
verified: pending
-->

# Registry mirror contract

- LAN listener: `0.0.0.0:5000` (LAN exception, like Home Assistant: Docker
  daemons on Core, Colossus and Nexus must reach the mirror over LAN or
  tailnet. Loopback `127.0.0.1:5000` remains valid for local probes.)
- State: `/srv/homelab/appdata/registry-mirror`
- Deployment: `/srv/homelab/infra/apps/registry-mirror` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image: `docker.io/library/registry:3.0.0@sha256:6c5666b861f3505b116bb9aa9b25175e71210414bd010d92035ff64018f9457e`
- Public exposure: none. No Tailscale Funnel and no port-forward for this
  app; it is reachable only from the trusted LAN and tailnet.

## Purpose

Pull-through cache for Docker Hub (`proxy.remoteurl:
https://registry-1.docker.io`, set via `REGISTRY_PROXY_REMOTEURL`). Runner
and Docker-in-Docker (DinD) builds on the runner hosts pull base images
from Core at LAN speed instead of repeatedly pulling over the WAN, which
also keeps those pulls out of Docker Hub's anonymous rate limits. The
mirror only accelerates Docker Hub pulls: daemons fall back to the
upstream registry when it is unreachable, and other registries (GHCR)
are unaffected.

## Storage contract

- `/srv/homelab/appdata/registry-mirror` is mounted at `/var/lib/registry`
  and holds the cached layers and manifests only.
- The container runs as uid/gid `1000:1000` (operator), so create this
  directory owned by operator before deploying; do not let a first bind
  mount create it root-owned.
- This app declares `backup: none`. The cache is disposable: deleting it
  loses pull speed, never data, and it rebuilds itself from Docker Hub.

## Trust boundary

- No authentication: anyone who can reach `:5000` from the trusted LAN or
  tailnet can pull through the mirror. That is acceptable for a
  pull-through cache of public images on a trusted network, and it is why
  the listener must never be published beyond the LAN/tailnet. Keep the
  host firewall limited to those interfaces.
- Pushes are unsupported in proxy mode and are not needed; nothing here
  is a publishing registry.
- No upstream credentials are configured, and none should be added to
  this public repository.

## Client setup

Point runner-host Docker daemons at the mirror as a bare origin (scheme,
host and port only, no path), for example
`http://<core-lan-or-tailnet-host>:5000`:

- Plain Docker hosts: `registry-mirrors` in the host's Docker daemon
  configuration.
- GARM DinD sidecars: the `registry_mirrors` key in the per-host provider
  config (see [apps/garm/APP.md](../garm/APP.md)); do not also bake
  registry mirrors into a custom DinD image.

Plain HTTP is deliberate here and is only acceptable because the listener
stays on the trusted LAN/tailnet.

## Deploy

Merging does not deploy this app; Ansible does, after a preview:
[`ansible/README.md`](../../ansible/README.md#core-apps).

1. Create `/srv/homelab/appdata/registry-mirror` on Core, owned by the
   operator user.
2. Preview and apply:
   ```bash
   ansible-playbook -i "$I" ansible/apps.yml -e apps=registry-mirror --check --diff
   ansible-playbook -i "$I" ansible/apps.yml -e apps=registry-mirror
   ```
3. Verify the registry API answers and a small image pulls through it:
   ```bash
   curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:5000/v2/
   docker pull 127.0.0.1:5000/library/hello-world:latest
   ```

Once the live deploy checks pass, record that date in this contract's
`verified:` field (currently `pending`) in a follow-up commit. Leave it
`pending` in the repository until the live run actually happens — the
staging contract must not claim an unperformed verification.
