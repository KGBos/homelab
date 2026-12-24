<!-- hl-contract
listen: 100.109.188.40:8888
data: none
secrets: none
backup: none
verify: curl -s -o /dev/null -w '%{http_code}' http://100.109.188.40:8888/
verified: pending
-->

# tpb-proxy contract

- Tailnet listener: `100.109.188.40:8888` (HTTP proxy)
- Deployment: `/srv/homelab/infra/apps/tpb-proxy` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Secrets, state, backup: none.

## Purpose

Prowlarr on liteflix-server (Oracle Cloud) searches The Pirate Bay through
`apibay.org`, which since 2026-12-16 refuses Oracle addresses (FlareSolverr
reports the IP as banned). This proxy lets that one indexer leave from home.
Prowlarr uses it as an HTTP indexer proxy, attached by tag to the TPB indexer
only. Torrent data does not pass through here: Decypharr fetches from TorBox.

## Trust boundary

Three layers, each enough on its own to keep it from being an open proxy:

1. The Tailscale policy grants only `100.120.27.3` (liteflix-server) TCP 8888
   on Core.
2. `tinyproxy.conf` allows only `100.120.27.3` and loopback.
3. `filter` (exact host, default deny) allows only `apibay.org`. `ConnectPort
   443` limits CONNECT tunnels to HTTPS. Tinyproxy has no setting to refuse
   plain-HTTP forwarding, so plain HTTP to `apibay.org` also works; it reaches
   no other host. `scripts/tests/core-local.sh` checks the filter offline.

To add a host, add a line to `filter` and redeploy.

## Remove

Detach the proxy in Prowlarr, stop the stack on Core, delete this folder and
its `managed-apps.txt` line, and drop the Tailscale grant.
