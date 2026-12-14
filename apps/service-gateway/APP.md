<!-- hl-contract
service: none
listen: 127.0.0.1:3106,3110,3111,3112,3113,3114,3115,3116,3117,3118,3119,3120,3121,3122,3123,3124,3125,3126,3127,3128,3129,3199
data: none
secrets: none
backup: none
verify: curl -fsS http://127.0.0.1:3199/
verified: 2026-11-20
-->

# Service gateway contract

- Role: always-on loopback reverse proxy between Tailscale Serve and Core apps
- Deployment: `/srv/homelab/infra/apps/service-gateway` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Health listen: `127.0.0.1:3199` (always 200; does not depend on apps)
- State: ephemeral per-service usage TSV logs live at `/srv/homelab/appdata/service-gateway/logs` (collector state at `/srv/homelab/appdata/service-gateway/state.json`); gateway config and down page live in this directory.
- Source image digest: `sha256:df221db836e1754089190208cee7eeda94f233197056426eda74a43ab1abeac2` (`nginx:alpine`)
- Network: `host` (required to reach apps bound to `127.0.0.1`)

## Purpose

When an app backend is down, Tailscale Serve alone returns a bare 502 and the
browser shows its default error page. This gateway still answers on the Serve
target and returns a Lab-branded page, so:

- Custom down page → Core + Tailscale + gateway are up; that app is not
- Browser connection failed → Core, Tailscale, or the gateway path is unreachable

`svc:lab` stays direct on `:3090` as the daily launchpad (no gateway hop).
Homepage widgets remain `svc:homepage` via gateway `:3119`.

## Gateway → app map

| Service | Gateway | Upstream |
| --- | --- | --- |
| 9router | `127.0.0.1:3127` | `:20128` |
| headroom | `127.0.0.1:3128` | `:8787` |
| actual-budget | `127.0.0.1:3106` | `:5006` |
| beszel | `127.0.0.1:3110` | `:8090` |
| dograh | `127.0.0.1:3111` | `:3010` + `/api/v1` → `:8000` |
| immich | `127.0.0.1:3112` | `:2283` |
| litellm | `127.0.0.1:3113` | `:4004` |
| livekit-voice | `127.0.0.1:3114` | `:3001` |
| qbittorrent | `127.0.0.1:3115` | `:8180` |
| open-webui | `127.0.0.1:3116` | `:8080` |
| upsnap | `127.0.0.1:3117` | `:8095` |
| uptime-kuma | `127.0.0.1:3118` | `:3002` |
| homepage | `127.0.0.1:3119` | `:3003` |
| vaultwarden | `127.0.0.1:3120` | `:8222` |
| paperless | `127.0.0.1:3121` | `:8010` |
| homebox | `127.0.0.1:3122` | `:7745` |
| homebox-companion | `127.0.0.1:3123` | `:8001` |
| pihole | `127.0.0.1:3124` | `:8089` |
| home-assistant | `127.0.0.1:3125` | `:8123` |
| buzz | `127.0.0.1:3126` | `:3011` |
| photos | `127.0.0.1:3129` | `:2284` |

Dograh path splitting is done here so Serve has a single target.

## Usage telemetry

Each app server block sets `$svc_name` so `nginx.conf` writes a tab-delimited
(`usage_tsv`) access log under `/var/log/service-usage/usage.log`
(bind-mounted to `/srv/homelab/appdata/service-gateway/logs`). Automated
probes (Uptime Kuma, Prometheus, healthcheck user agents, and `/health*` /
`/alive` / `/metrics` URIs) are tagged separately from interactive human traffic.
`scripts/service-usage-collector` (installed at
`/usr/local/bin/service-usage-collector`, triggered every minute by
`hosts/core/systemd/core-service-usage.timer`) increments persistent counts and
pushes `homelab_service_human_requests_total` and
`homelab_service_probe_requests_total` to Prometheus Pushgateway (`127.0.0.1:9092`).

## Deploy

Deploy with [Ansible](../../ansible/README.md#core-apps), then check:

```bash
sudo docker ps -a --filter label=com.docker.compose.project=service-gateway
curl -fsS http://127.0.0.1:3199/
```

## Advertise (Core)

Requires sudo or the Tailscale operator role. Retarget each named service to
its gateway port (service-scoped; never `tailscale serve reset`):

```bash
sudo tailscale serve --yes --service=svc:9router --https=443 http://127.0.0.1:3127
sudo tailscale serve --yes --service=svc:headroom --https=443 http://127.0.0.1:3128
sudo tailscale serve --yes --service=svc:actual-budget --https=443 http://127.0.0.1:3106
sudo tailscale serve --yes --service=svc:beszel --https=443 http://127.0.0.1:3110
sudo tailscale serve --yes --service=svc:dograh --https=443 http://127.0.0.1:3111
sudo tailscale serve --yes --service=svc:immich --https=443 http://127.0.0.1:3112
sudo tailscale serve --yes --service=svc:litellm --https=443 http://127.0.0.1:3113
sudo tailscale serve --yes --service=svc:livekit-voice --https=443 http://127.0.0.1:3114
sudo tailscale serve --yes --service=svc:qbittorrent --https=443 http://127.0.0.1:3115
sudo tailscale serve --yes --service=svc:open-webui --https=443 http://127.0.0.1:3116
sudo tailscale serve --yes --service=svc:upsnap --https=443 http://127.0.0.1:3117
sudo tailscale serve --yes --service=svc:uptime-kuma --https=443 http://127.0.0.1:3118
sudo tailscale serve --yes --service=svc:homepage --https=443 http://127.0.0.1:3119
sudo tailscale serve --yes --service=svc:vaultwarden --https=443 http://127.0.0.1:3120
sudo tailscale serve --yes --service=svc:paperless --https=443 http://127.0.0.1:3121
sudo tailscale serve --yes --service=svc:homebox --https=443 http://127.0.0.1:3122
sudo tailscale serve --yes --service=svc:homebox-companion --https=443 http://127.0.0.1:3123
sudo tailscale serve --yes --service=svc:pihole --https=443 http://127.0.0.1:3124
sudo tailscale serve --yes --service=svc:home-assistant --https=443 http://127.0.0.1:3125
sudo tailscale serve --yes --service=svc:buzz --https=443 http://127.0.0.1:3126
sudo tailscale serve --yes --service=svc:photos --https=443 http://127.0.0.1:3129
```

For Dograh, remove the old `/api/v1` Serve path after the single-target advertise:

```bash
sudo tailscale serve --yes --service=svc:dograh --https=443 --set-path=/api/v1 off
```

## Verify

```bash
# Gateway healthy
curl -fsS http://127.0.0.1:3199/

# Proxy works while app is up
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3117/

# Forced down page (stop the app container, then):
curl -si http://127.0.0.1:3117/ | head -20
# expect HTTP/1.1 502 and Lab HTML mentioning UpSnap
```
