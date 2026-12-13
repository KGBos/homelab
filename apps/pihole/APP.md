<!-- hl-contract
service: svc:pihole
listen: 127.0.0.1:8089, 0.0.0.0:53
data: /srv/homelab/appdata/pihole
secrets: /srv/homelab/secrets/pihole/pihole.env
backup: pihole-appdata.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8089/admin/
verified: 2026-08-16
-->

# Pi-hole contract

- Private URL: `https://pihole.tailnet.example`
- Tailscale service: `svc:pihole` (`tcp:443`, `tag:homelab-service`)
- Loopback listener (admin UI): `127.0.0.1:8089`
- DNS listener: `0.0.0.0:53` (TCP and UDP) — tailnet `192.0.2.10` and LAN `<core-lan-ip>`
- Serve backend: `http://127.0.0.1:3124` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/pihole`
- Secrets: `/srv/homelab/secrets/pihole/pihole.env` (`FTLCONF_webserver_api_password`)
- Deployment: `/srv/homelab/infra/apps/pihole` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image digest: `sha256:5b9c8cf51de7d6d3f2240dbe72baf5f06e1fd39cb4d77a99fab4fa13e23bd1be` (`pihole/pihole:latest`)

## Purpose

DNS ad blocking for Tailscale clients and the home LAN. The admin UI
follows the usual loopback + named Tailscale Service path. DNS is a
Decision 0001 exception: port 53 is published on `0.0.0.0` so both
tailnet devices (`192.0.2.10`) and the Deco DHCP pool (`<core-lan-ip>`)
can use it as a nameserver. DHCP and NTP stay off.

## Storage contract

Gravity, FTL databases, and `pihole.toml` live on Core local disk under
`/srv/homelab/appdata/pihole` (mapped to `/etc/pihole`). Do not place this
on NFS or SMB. The web password is a Git-ignored env file under
`/srv/homelab/secrets/pihole/`; Compose must not embed it.

The container uses Cloudflare (`1.1.1.1` / `1.0.0.1`) and Google (`8.8.8.8` / `8.8.4.4`)
as Pi-hole upstreams and Cloudflare as its own resolvers so it cannot DNS-loop through Tailscale
MagicDNS. FQDN forwarding sends `tailnet.example` to `100.100.100.100`.
Reverse lookups for Tailscale CGNAT (`100.64.0.0/10`) use the four-field
`dns.revServers` form `enabled,cidr,server,domain`. A missing domain is
invalid and FTL skips the entry, so PTR queries never reach MagicDNS.
The domain is `tailnet.example` (not empty): that emits
`server=/tailnet.example/100.100.100.100`, not `server=//`.
`dns.domainNeeded` stays on so unqualified names are never forwarded.

Preflight refuses to deploy if `tailscale ip -4` differs from the `HL_PIHOLE_TAILSCALE_IP` in site.env
(the tailnet nameserver identity). Compose publishes DNS on `0.0.0.0:53`,
not that address alone. If the Tailscale IPv4 ever changes, update this
contract and the Tailscale DNS nameserver together.

## Snapshots and restore

The nightly backup writes `pihole-appdata.tar.gz` into its stamp. Deploys take
no snapshot; `apps/pihole/operations/backup` writes one on demand to
`/srv/homelab/backups/pihole/<stamp>-pihole-appdata.tar.gz` (plus `.sha256`)
and runs before `scripts/retire`. Its members extract straight into
`/srv/homelab/appdata`.

FTL writes `pihole-FTL.db` in WAL mode continuously and `gravity.db` is
rewritten on every gravity update, so the snapshot does not archive the live
tree as raw files. Every top-level `*.db` (`gravity.db`, `gravity_old.db`,
`pihole-FTL.db`, …) is captured with SQLite's online backup API (`.backup`)
under a 30 s busy timeout, so a live writer is waited out rather than failing
with `database is locked`. A copy is accepted only when it is non-empty and
passes `PRAGMA quick_check`, is closed out to a single self-contained file, and
is archived at its usual relative path. Raw `*.db` files and their
`-wal`/`-shm`/`-journal` sidecars are never archived, at any depth; a copy that
is empty or fails its check aborts the snapshot (no archive, no checksum,
deploy blocked) instead of recording a torn recovery point. The container is
never stopped or restarted, so DNS keeps answering during the snapshot and a
failed deploy still has the untouched running container to roll back to.

**Required recovery point:** `gravity.db` and `pihole-FTL.db`. A populated
appdata tree without either fails the snapshot — blocklists, custom DNS records,
and query history live in those two databases, so an archive without them cannot
restore a working resolver. `gravity_old.db` (FTL's previous gravity database)
is archived when present but is not required: FTL rebuilds gravity on demand.
Other nested `*.db` files (`gravity_backups/`, `config_backups/`,
`migration_backup/`) are not live — nothing writes them — so they stay in the
archive as ordinary files.

The snapshot stages uncompressed consistent copies next to the compressed
archive, so it needs about twice the appdata tree plus a 256 MiB margin
(`PIHOLE_FREE_SPACE_MARGIN_KIB`) free in `/srv/homelab/backups/pihole`, and
refuses to start (with the required and available KiB) when the volume cannot
hold that.

Restore with
`sudo tar -C /srv/homelab/appdata -xzf "$STAMP/pihole-appdata.tar.gz"`, then
verify the databases
(`sqlite3 /srv/homelab/appdata/pihole/pihole-FTL.db 'PRAGMA integrity_check;'`,
expect `ok`) before starting the container. See
[backups/RESTORE.md](../../backups/RESTORE.md).

## First login

Open `https://pihole.tailnet.example/admin` (or loopback
`http://127.0.0.1:8089/admin/`) and sign in with the password from
`/srv/homelab/secrets/pihole/pihole.env`. Do not print that file into
chat. Homepage's widget key is a Pi-hole v6 application password in
`/srv/homelab/secrets/homepage/pihole_api_key`, not the admin password.
After the first login, enable 2FA in the admin UI (Settings). Do not put
the TOTP secret in Git. The application password keeps the Homepage widget
working once 2FA is on.

Lost password: set a new `FTLCONF_webserver_api_password` in the env file
and deploy pihole with [Ansible](../../ansible/README.md#core-apps).

## Tailnet DNS (operator)

Tailscale global nameserver is Core's Tailscale IPv4 `192.0.2.10`, with
MagicDNS on and **Override local DNS** on. Set via the Tailscale DNS API
(`POST /tailnet/-/dns/nameservers` and `/dns/configuration`) using
`/srv/homelab/secrets/tailscale/api.env`. Do not add a public resolver
alongside Pi-hole or ads will leak.

Pi-hole forwards `tailnet.example` and Tailscale CGNAT reverse lookups to
`100.100.100.100` so MagicDNS names still resolve. The Pi-hole container
itself uses Cloudflare, not Tailscale DNS, so it cannot loop.

If Pi-hole is down, tailnet DNS is down. Restore with:

```bash
# emergency: public resolvers (ads will leak until Pi-hole is back)
curl -u "$TAILSCALE_API_KEY:" -X POST -H 'Content-Type: application/json' \
  --data '{"dns":["1.1.1.1","1.0.0.1"]}' \
  https://api.tailscale.com/api/v2/tailnet/-/dns/nameservers
```

LAN DHCP / Deco DNS is the Decision 0001 exception above: set the Deco
DHCP primary DNS to `<core-lan-ip>` and clear the secondary (STATUS gate 15).

## Advertise (Core)

Requires the service definition to exist first (`Self.CapMap["services/pihole"]`).
Create or update it with the Tailscale Services API (`PUT /tailnet/-/services/svc:pihole`,
`tcp:443`, `tag:homelab-service`) using `/srv/homelab/secrets/tailscale/api.env`.
Then:

```bash
sudo tailscale serve --yes --service=svc:pihole --https=443 http://127.0.0.1:3124
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8089/admin/
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3124/admin/
dig +short +time=2 +tries=1 @192.0.2.10 pi.hole
dig +tcp +short +time=2 +tries=1 @192.0.2.10 pi.hole
dig +short +time=2 +tries=1 @<core-lan-ip> example.com
dig +short +time=2 +tries=1 -x 192.0.2.10 @192.0.2.10
curl -sS -o /dev/null -w '%{http_code}\n' https://pihole.tailnet.example/
```

Admin HTTPS 302 proves the website, not DNS. Both UDP and TCP `:53` must
answer.

## Deploy

Deploy `pihole,service-gateway,homepage,lab` with [Ansible](../../ansible/README.md#core-apps), then run
`scripts/seed-kuma` on Core. First install creates
`/srv/homelab/secrets/pihole/pihole.env` in preflight.

## Current status

Deployed on Core 2026-08-16. `svc:pihole` is `ONLINE` (admin HTTPS 302 at
`https://pihole.tailnet.example`, root redirects to `/admin/`). DNS
UDP and TCP answer on `192.0.2.10:53` (tailnet nameserver, MagicDNS
+ override-local-DNS) and on LAN `<core-lan-ip>:53` (Deco). Gravity blocks
(`doubleclick.net` → `0.0.0.0`). Admin ONLINE is not a DNS health signal.
