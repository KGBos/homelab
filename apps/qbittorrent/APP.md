<!-- hl-contract
service: svc:qbittorrent
listen: 127.0.0.1:8180, *:6881
data: /srv/homelab/appdata/qbittorrent
secrets: /srv/homelab/secrets/qbittorrent/webui-credentials, /srv/homelab/secrets/qbittorrent/uptime-kuma-push-url
backup: qbittorrent-state.tar.gz
verify: test "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 https://qbittorrent.tailnet.example/api/v2/app/preferences)" = 403 && test "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:8180/api/v2/app/preferences)" = 403 && test "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:3115/api/v2/app/preferences)" = 403 && test -x /usr/local/libexec/homelab/qbittorrent-transfer-monitor
verified: pending
-->

# qBittorrent contract

Standalone qBittorrent on Core for seeding to IPTorrents (issue
[#228](https://github.com/KGBos/homelab-infra/issues/228)). This replaces
nothing: the Core Servarr/Decypharr stack is retired
([Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)) and LiteFlix owns
acquisition. There is no Radarr, Sonarr, Prowlarr, Decypharr, or other Servarr
component in this app, and no import/rename/move logic: downloads stay in the
staging path and are seeded in place.

- Private URL: `https://qbittorrent.tailnet.example`
- Tailscale service: `svc:qbittorrent` (define/advertise state is confirmed at
  deploy time; see [Live prerequisites](#live-prerequisites-operator))
- Loopback WebUI: `http://127.0.0.1:8180`
- Serve backend: `http://127.0.0.1:3115` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/qbittorrent`
- Deployment: `/srv/homelab/infra/apps/qbittorrent` (`scripts/deploy qbittorrent`)
- Source image digest: `sha256:65c5c08ef4adf2c971b3a20f9440fa17a2061584141e0f2eaf501a09baf79e70`
  (`ghcr.io/hotio/qbittorrent:release`)
- Runs as `PUID`/`PGID` `1000` (`operator`), matching the preserved appdata and
  `/srv/data` ownership used by the retired stack.

## Endpoints

| Listener | Purpose |
| --- | --- |
| `127.0.0.1:8180` | qBittorrent WebUI (loopback only; reached through `svc:qbittorrent`) |
| `*:6881/tcp`, `*:6881/udp` | BitTorrent peer listener (published for inbound peers) |

The WebUI is never published off-loopback in Compose. Public access is the
Tailscale Service only. The BitTorrent listener is intentionally host-published
and bypasses UFW through Docker's iptables rules.

## Authentication & Trust Boundary

- qBittorrent listens on loopback only. Disable `bypass_local_auth`; keep subnet-bypass enabled only for `127.0.0.1/32`, which covers the container-local healthcheck. Do not add the shared Compose gateway, LAN, or Tailscale ranges to the authentication-bypass list.
- Keep `web_ui_reverse_proxy_enabled` on, but trust only `127.0.0.1` in `web_ui_reverse_proxies_list`. The shared Compose gateway is not trusted; qBittorrent will not use forwarded client-IP headers from that peer. WebUI requests through the Tailscale Service must require the WebUI username and password.
- Keep CSRF protection and Host header validation enabled. `web_ui_domain_list` must contain the exact qBittorrent service hostname plus the loopback hostnames used by health and monitoring probes; do not use `*`.
- Core-local callers reaching the published host port are translated through Docker's bridge and do not receive the container-local `127.0.0.1/32` exception. They must authenticate. The approved transfer-status probe does so using the root-only WebUI credentials; it sends only a sanitized status to a separate Uptime Kuma Push monitor.
- The root-owned authenticated monitoring probe is this PR's implementation. Completely disabling the container-local `127.0.0.1/32` API bypass (issue #264) remains a separately authorized preference change after the probe is live; see [AUTHENTICATED-MONITORING-PROBE.md](./AUTHENTICATED-MONITORING-PROBE.md).

These are desired preferences. They have not been applied on Core. After
separate authorization, apply them through the authenticated WebUI. If the API
is used, authenticate and send `POST /api/v2/app/setPreferences`; never put
credentials or the Push URL in command arguments or logs.

```json
{"bypass_local_auth":false,"bypass_auth_subnet_whitelist_enabled":true,"bypass_auth_subnet_whitelist":"127.0.0.1/32","web_ui_reverse_proxy_enabled":true,"web_ui_reverse_proxies_list":"127.0.0.1","web_ui_csrf_protection_enabled":true,"web_ui_host_header_validation_enabled":true,"web_ui_domain_list":"qbittorrent.tailnet.example;127.0.0.1;localhost"}
```

After an authorized application, verify that unauthenticated requests through
Tailscale and the host-published loopback API are rejected, while the
authenticated transfer probe succeeds. The shared gateway must not appear in
either whitelist. The `connection_status` field reports transfer-layer
connectivity; it does not prove torrents are actively seeding.

The `verify:` contract above is read-only and does not run the probe.
The probe's Push heartbeat changes Uptime Kuma state, so run it only as an
explicitly authorized monitoring check: `sudo
/usr/local/libexec/homelab/qbittorrent-transfer-monitor --require-connected`.
The strict option returns failure when transfer connectivity is down, after
reporting the DOWN heartbeat. The systemd timer omits that option so a delivered
DOWN heartbeat remains a successful run and Kuma can alert on the condition.

## Storage

| Host path | Container path | Notes |
| --- | --- | --- |
| `/srv/homelab/appdata/qbittorrent` | `/config` | hotio layout under `config/` and `data/` (see below) |
| `/srv/data/torrents` | `/data/torrents` | Only qBittorrent payload storage; content deletion is confined to this tree |

### Live hotio layout

The running hotio image uses:

| Host path under appdata | Role |
| --- | --- |
| `config/qBittorrent.conf` | Live preferences (WebUI, share limits, save paths) |
| `config/categories.json` | Category → save-path map |
| `config/rss/feeds.json` | RSS feed subscriptions |
| `config/rss/download_rules.json` | RSS auto-download rules (created when rules exist) |
| `data/BT_backup/` | Live `.torrent` metainfo and `.fastresume` |
| `data/logs/` | Live qBittorrent logs |

Legacy leftovers from earlier layouts may still exist on disk (`qBittorrent/`,
`.config/qBittorrent/`). They are unused by the running container. Do **not**
delete them as part of ordinary ops; treat them as frozen rollback material.

qBittorrent can write only `/data/torrents`; Compose must not mount the broader
`/srv/data` tree into the container. The host path must already exist because
the bind mount disables automatic host-path creation. Automated IPTorrents
grabs land under `/data/torrents/ipt-auto` (category `ipt-auto`). No external
script may move, rename, or touch staged release folders. The
private-tracker `.torrent` metainfo files under `data/BT_backup/` embed
passkeys: never commit, log, or paste them, and keep them out of anything but
the root-readable backup stamp.

### `/srv/homelab/appdata/qbittorrent` must be a real directory

The Servarr retirement left `/srv/homelab/appdata/qbittorrent` as a legacy
**symlink** to `servarr/qbittorrent` (the retirement-era alias of the preserved
appdata). That alias must not survive the deploy: the Compose bind mount
resolves through it, and any tool that archives the path without following the
top-level symlink (GNU `tar` does not, without `-h`) records an empty recovery
point. This exact failure was found live on 2026-09-21: the mandatory
pre-deploy snapshot produced a 119-byte `qbittorrent-state.tar.gz` (GNU tar; the
defect is the single symlink member, not the size) holding no live
`config/qBittorrent.conf` and no `data/BT_backup/*.torrent` (issue #191).

The deploy plan therefore **materializes** the real directory first and keeps
the alias source untouched as rollback material. The app's container must not be
running while its appdata path is replaced (`scripts/stop qbittorrent`, or
`sudo docker stop qbittorrent` when the container exists):

```bash
scripts/stop qbittorrent                                            # container stopped (skip if it never deployed)
sudo test -d /srv/homelab/appdata/servarr/qbittorrent          # preserved rollback source must exist
sudo rm -f /srv/homelab/appdata/qbittorrent                    # legacy symlink only, never its target
sudo install -d -m 0750 -o operator -g operator /srv/homelab/appdata/qbittorrent
sudo rsync -a /srv/homelab/appdata/servarr/qbittorrent/ /srv/homelab/appdata/qbittorrent/
```

`sudo rm -f` removes only the link; the preserved `servarr/qbittorrent` tree is
never deleted. Do not use `rm -rf` on the path once it is a real directory:
move it aside instead (`sudo mv /srv/homelab/appdata/qbittorrent{,.deploy-<ts>}`)
so state written after materialization survives alongside the preserved copy.
The symlink is the rollback: `sudo ln -s servarr/qbittorrent
/srv/homelab/appdata/qbittorrent`.

## Secrets

- `/srv/homelab/secrets/qbittorrent/webui-credentials` — root-only WebUI
  credentials in `username=...` and `password=...` lines. The live PBKDF2 hash
  lives in
  `config/qBittorrent.conf`. Inspect the username only with
  `apps/qbittorrent/operations/webui-credential`; the helper never prints the
  password. This app consumes no secret as a Compose `env_file`, so the value is
  not injected into the container environment.
- `/srv/homelab/secrets/qbittorrent/uptime-kuma-push-url` — root-only URL for
  the manually created Uptime Kuma Push monitor. Treat the path token as a
  bearer secret. Never put it in Git, command arguments, logs, or issue/PR
  comments. It must target the Core-local Uptime Kuma endpoint on port `3002`.

## Backup and restore

The small-state stamp writes `qbittorrent-state.tar.gz` from
`/srv/homelab/appdata/qbittorrent` (see
[backups/README.md](../../backups/README.md)). The snapshot resolves the path
first and fails closed — no silent skip — when the appdata path is missing or
dangling, when the resolved directory is not named `qbittorrent`, or when the
archive holds no live `config/qBittorrent.conf`. Live
`data/BT_backup/*.torrent` members are counted when present; zero torrents is
allowed because the 14-day rotation can empty the client. A symlink-only or
truncated artifact that lacks the live config can never satisfy the backup
check (issue #191). This app is listed in `config/stateful-apps.txt`.

Restore:

```bash
sudo docker compose --project-directory apps/qbittorrent -f apps/qbittorrent/compose.yaml stop
sudo test -d /srv/homelab/appdata/servarr/qbittorrent   # preserved source; only needed if never materialized
sudo rm -f /srv/homelab/appdata/qbittorrent             # legacy symlink only; see the note below
sudo install -d -m 0750 -o operator -g operator /srv/homelab/appdata/qbittorrent
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/qbittorrent-state.tar.gz"
sudo docker compose --project-directory apps/qbittorrent -f apps/qbittorrent/compose.yaml up -d
```

Remove the legacy link **before** extracting, and only while the preserved
`servarr/qbittorrent` source still exists: `install -d` does not replace an
existing symlink, so extracting while the link is present writes the
passkey-bearing archive through it into the preserved tree. `rm -f` never
follows or deletes the link's target; against a real directory it fails with
`Is a directory` and deletes nothing. If
`/srv/homelab/appdata/qbittorrent` is already a real directory, move it aside
(`sudo mv … .restore-<ts>`) rather than deleting it, then extract.

The payload under `/srv/data` is not in the stamp; restoring seeding also
requires that filesystem to survive.

## Retention

Global share limit (live preference):

- `Session\GlobalMaxSeedingMinutes=20220` — 336 hours (IPTorrents minimum) plus
  60 minutes of slack.
- `Session\ShareLimitAction=RemoveWithContent` — when the limit is reached,
  remove the torrent **and** its files. The container mount makes `/data/torrents`
  the only writable payload tree, so this action cannot reach `/data/media`,
  `/srv/vault`, or another host path.

the operator approved this rotation for issue #228: drained seeding payload must not
keep consuming disk. Scope is qBittorrent-owned content under `/data/torrents`
only. `/data/media`, `/srv/vault`, and anything outside `/data/torrents` is
never deleted by this rule. Manual adds inherit the same global limit; RSS
auto-grabs in category `ipt-auto` also set the limit explicitly on each torrent
so rotation holds even if the global preference changes later.

Recorded in [Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)
amendment 2026-10-01.

## Feeding (IPTorrents RSS)

Automated feeding uses qBittorrent's built-in RSS auto-downloader (no new app).
Revisit autobrr only if a 7-day trial shows weak ratio gains.

### Operator: build and paste the feed (the operator)

1. In IPTorrents, create a personal RSS URL for the categories you want, with
   freeleech only (`free=on` on the feed URL).
2. Open the qBittorrent WebUI → RSS → New subscription and paste the URL.
3. Never commit, log, or paste the feed URL into Git or chat — it embeds a
   passkey.

### Dry-run (before enabling auto-download)

Use the authenticated WebUI for all interactive qBittorrent operations. Do not
call `/api/v2` endpoints with unauthenticated `curl`; the loopback API is
expected to reject requests without credentials after the approved preferences
are applied. The root-owned transfer monitor only checks transfer connectivity
and is not a general-purpose API client.

In **Tools → Options → RSS**, enable RSS, set refresh to 10 minutes, enable
repack processing, leave smart episode filters empty, and keep auto-download
disabled. Refresh the RSS view and inspect article titles in the WebUI only;
never copy or export full article data because links can contain passkeys.

the operator spot-checks a few titles on the site and confirms they are freeleech. If
`free=on` does not filter the feed, stop and open a follow-up for autobrr.

### Category and rule (Core)

In **Downloads → Categories**, create `ipt-auto` with save path
`/data/torrents/ipt-auto`. In **RSS → Download Rules**, create an enabled rule
named `ipt-freeleech` for the subscribed IPTorrents feed. Use regex matching,
leave `mustContain` empty, and set `mustNotContain` to
`2160p|REMUX|BD50|BD25|COMPLETE`. Assign category `ipt-auto` and use
`/data/torrents/ipt-auto` as the save path. Set the rule's torrent parameters to
ratio limit `-2`, seeding time limit `20220`, inactive seeding time limit `-2`,
and share-limit action `RemoveWithContent`.

Keep RSS auto-download disabled until the operator has reviewed the dry-run titles and
confirmed the freeleech filter. Only then enable auto-download in the WebUI.

Watch the first grabs in the authenticated WebUI: category `ipt-auto`, at most 5
active downloads (global queue), files under `/data/torrents/ipt-auto`, and
per-torrent `seeding_time_limit=20220`. Never export raw torrent API data;
tracker URLs can embed passkeys.

## Live prerequisites (operator)

These are outside Compose and must hold for connectable seeding:

1. **Router port forward**: forward public TCP **and** UDP `6881` to Core
   (`<core-lan-ip>`) for inbound peers. This is a router concern, not a UFW rule.
   Docker publishes `6881` directly, so UFW default-deny does not cover it.
2. **Tailscale Service**: confirm the live definition/advertisement state at
   deploy time, then follow the [Tailscale Services guide](https://github.com/KGBos/homelab-infra/blob/master/docs/agents/operations.md#tailscale-services)
   order. `svc:qbittorrent` may already be defined from before the retirement, or
   absent because `scripts/retire servarr --apply` **drained and cleared** the media
   Services (see
   [apps/servarr/RETIREMENT.md](https://github.com/KGBos/homelab-infra/blob/master/apps/servarr/RETIREMENT.md)); do not assume
   either.
   - **Defined**: `Self.CapMap["services/qbittorrent"]` exists → advertise.
   - **UNDEFINED**: define it first with `scripts/serve define qbittorrent` (or the
     documented VIP Services API `PUT` using tags `tag:homelab-service` +
     `tag:app`), then advertise.
   - Advertise with
     `sudo tailscale serve --service=svc:qbittorrent --https=443 http://127.0.0.1:3115`,
     confirm Core is registered via the matching `service-host` CapMap entry, and
     verify end to end from another tailnet device. Serve target is the gateway
     `http://127.0.0.1:3115`. Do not run `tailscale serve reset`.
3. **IPTorrents**: the tracker must allow the host's current public address and
   the torrents must stay seeding. Never commit or log the private passkey.
4. **Disk alert**: Beszel (or equivalent) must watch `/srv/data` free space so a
   stuck rotation cannot fill the Glyph volume unnoticed. Target ~80% used as
   the soft alert.

## Deploy

qbittorrent is in `config/auto-deploy-apps.txt`, so the Update button
redeploys it with the other apps when its inputs change. A redeploy restarts
the container mid-seed. On Core the appdata path has been a real directory since
the step below was done (checked 2026-11-29), so it is only needed on a fresh host.

Materialize the real appdata directory **first** (replace the legacy symlink,
copy the preserved state, keep the source) so the bind mount and the mandatory
pre-deploy snapshot both operate on a real directory — see
[`/srv/homelab/appdata/qbittorrent` must be a real directory](#srvhomelabappdataqbittorrent-must-be-a-real-directory).
Then deploy:

```bash
scripts/deploy qbittorrent
scripts/status --ps qbittorrent
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8180/
stamp="$(sudo ls -1d /srv/homelab/backups/automated/2* | sort | tail -1)"
sudo tar -tzf "$stamp/qbittorrent-state.tar.gz" | grep -c 'config/qBittorrent\.conf$'
sudo tar -tzf "$stamp/qbittorrent-state.tar.gz" | grep -c 'data/BT_backup/.*\.torrent$' || true
```

The config member must be present. The torrent count may be zero after rotation;
the pre-deploy snapshot fails closed on a missing live config instead of
recording an empty recovery point (issue #191).

## Advertise (Core)

Confirm the definition first. If `Self.CapMap["services/qbittorrent"]` is absent
(it was cleared with the retired media stack), define it before advertising:

```bash
scripts/serve define qbittorrent
```

`scripts/serve define` PUTs `svc:qbittorrent` with `tag:homelab-service` + `tag:app`
via the tailnet VIP Services API (the same call documented in
[Tailscale Services guide](https://github.com/KGBos/homelab-infra/blob/master/docs/agents/operations.md#tailscale-services)). Then advertise the gateway:

```bash
sudo tailscale serve --yes --service=svc:qbittorrent --https=443 http://127.0.0.1:3115
scripts/serve status qbittorrent
```

`scripts/serve status` proves definition, host registration, and the local backend;
it is not end-to-end proof. Also confirm Core appears in the matching
`service-host` CapMap entry and load
`https://qbittorrent.tailnet.example` from another authorized tailnet device.

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8180/   # expect 200 (login page)
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3115/   # gateway → WebUI
curl -sS -o /dev/null -w '%{http_code}\n' https://qbittorrent.tailnet.example/api/v2/app/preferences # expect 403 without credentials
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8180/api/v2/app/preferences # expect 403 without credentials
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3115/api/v2/app/preferences # expect 403 without credentials
sudo docker exec qbittorrent test -w /data/torrents                  # seeding path writable
sudo docker exec qbittorrent test ! -e /data/media                   # media library is not mounted
# Inspect mounts: only /config and /data/torrents may be present.
sudo docker inspect qbittorrent --format '{{range .Mounts}}{{println .Destination}}{{end}}'
# Live hotio resume count (may be zero after rotation)
ls /srv/homelab/appdata/qbittorrent/data/BT_backup/*.fastresume 2>/dev/null | wc -l
# Explicitly updates Kuma and fails if transfer connectivity is DOWN.
sudo /usr/local/libexec/homelab/qbittorrent-transfer-monitor --require-connected
# For seeding acceptance, inspect torrent state in the authenticated WebUI.
# Record counts/state only; never export raw API data or tracker URLs.
```

The WebUI root serves the login page with `200` even when authentication is
enabled, so the container healthcheck can use `curl -f`. The old unauthenticated
`qBittorrent seeding` keyword monitor is retired by the seed script. Create a
Push monitor named `qBittorrent transfer status` manually in Uptime Kuma, set
its heartbeat timeout to at least 180 seconds for the one-minute timer
interval, and store its local Push URL in the protected file above. The Push
monitor is preserved by the status-page and notification seeders. Its state
means only that the authenticated transfer API reports
`connection_status=connected`; it does not
prove that a torrent is active, announcing to a tracker, sustaining upload, or
resuming after a restart.

The probe and its units are defined in
[`hosts/core/operations/qbittorrent-transfer-monitor`](../../hosts/core/operations/qbittorrent-transfer-monitor)
and `hosts/core/systemd/qbittorrent-transfer-monitor.{service,timer}`. Install
the executable under a root-owned path; never run root services from the
the operator-owned checkout. The service is not installed or enabled by this PR.
Installing the files, creating the Push monitor and token, applying qBittorrent
preferences, and enabling the timer each require explicit live authorization.
Authorized live cutover order, tracked in
[#266](https://github.com/KGBos/homelab-infra/issues/266): create the Push
monitor and store its URL, install the probe and enable the timer so heartbeats
start, then run `scripts/seed-kuma`. Merge-triggered Uptime Kuma reconciliation
restarts the app but does not seed; until that seed the retired keyword monitor
stays as previously stored.

The probe uses qBittorrent's documented WebUI API settings and Uptime Kuma's
Push endpoint. Uptime Kuma labels this endpoint part of its internal API and
warns that it may change between versions; monitor it after any Kuma upgrade.
See [qBittorrent WebUI API](https://github.com/qbittorrent/qBittorrent/wiki/WebUI-API-%28qBittorrent-4.1%29)
and [Uptime Kuma Push API](https://github.com/louislam/uptime-kuma/wiki/Internal-API#push-endpoint).

End-to-end check from another authorized tailnet device:

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' https://qbittorrent.tailnet.example/
```

Once the live deploy checks pass, record that date in this contract's
`verified:` field (currently `pending`) in a follow-up commit. Leave it
`pending` in the repository until the live run actually happens — the staging
contract must not claim an unperformed verification.
