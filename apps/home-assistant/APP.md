<!-- hl-contract
service: svc:home-assistant
listen: 0.0.0.0:8123
data: /srv/homelab/appdata/home-assistant
secrets: none
backup: home-assistant-v2.db, home-assistant-config.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8123/manifest.json
verified: 2026-08-24
-->

# Home Assistant contract

- Private URL: `https://home-assistant.tailnet.example`
- Tailscale service: `svc:home-assistant`
- HTTP listener: `0.0.0.0:8123` (Decision 0001 LAN exception so WiFi and other
  LAN devices can open Home Assistant's HTTP server; host networking also binds
  `[::]:8123`. Loopback `127.0.0.1:8123` remains valid for the gateway health
  check and local probes.)
- Serve backend: `http://127.0.0.1:3125` via `infra/apps/service-gateway`
- Public exposure: none. No Tailscale Funnel is configured on Core (verified
  2026-10-05, #168). Remote humans use the private `svc:home-assistant` route.
  Core still retained Funnel *capability* on ports `443`, `8443`, and `10000`
  in the 2026-10-05 check; removing that shared `tag:app` grant is a separately
  gated live policy change. See
  [hosts/core/tailscale/FUNNEL-CAPABILITY-REMOVAL.md](../../hosts/core/tailscale/FUNNEL-CAPABILITY-REMOVAL.md).
- State: `/srv/homelab/appdata/home-assistant` (`configuration.yaml`, `home-assistant_v2.db`, storage registry)
- Secrets: none (secrets managed via Home Assistant internal `secrets.yaml` inside `/srv/homelab/appdata/home-assistant`)
- Deployment: `/srv/homelab/infra/apps/home-assistant` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image digest: `ghcr.io/home-assistant/home-assistant:2026.8.0`

## Storage contract

Home Assistant configuration, SQLite database (`home-assistant_v2.db`), integration storage, and lovelace dashboards live on Core local disk under `/srv/homelab/appdata/home-assistant` (mapped to `/config`).

## Reverse proxy configuration

When running behind `service-gateway` (Nginx) and Tailscale Serve, Home Assistant requires HTTP reverse proxy headers to be trusted. In Home Assistant 2026.8+, HTTP reverse proxy settings are migrated to storage (`.storage/http`) and managed in the UI under **Settings > System > Network**:

- `use_x_forwarded_for: true`
- `trusted_proxies: [127.0.0.1, ::1, 172.16.14.0/24, 172.16.0.0/12]`

## Advertise (Core)

Defined in the tailnet via the Tailscale VIP Services API (`PUT /tailnet/-/services/svc:home-assistant`, `tcp:443`, `tags: ["tag:homelab-service", "tag:app"]`, VIP `100.94.32.240`).
Then advertised via:

```bash
sudo tailscale serve --yes --service=svc:home-assistant --https=443 http://127.0.0.1:3125
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8123/manifest.json
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3125/manifest.json
curl -sS -o /dev/null -w '%{http_code}\n' https://home-assistant.tailnet.example/
```

## Current status

Deployed on Core 2026-08-25. `svc:home-assistant` is **ONLINE** (`https://home-assistant.tailnet.example`). Reverse proxy verified via `service-gateway` `:3125`. Private ingress only for remote humans: no public Funnel is configured for this app (verified 2026-10-05, #168). The HTTP server bind is the LAN exception in [Decision 0001](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0001-core-layout-and-private-exposure.md).

## HTTP listener (intended)

the operator recorded on 2026-10-08 that Home Assistant must **not** bind HTTP only to
loopback ([#323](https://github.com/KGBos/homelab-infra/issues/323)). LAN and
WiFi devices must be able to open the HTTP server without that bind causing
unexpected inbound failures (Cast local media, battery Shelly WebSocket, Sonos
playback of HA-served files, LAN webhooks or HTTP sensors, Companion app local
URL). The private-mesh design still applies: there is no Funnel for Home Assistant,
and remote humans use `svc:home-assistant`.

On Home Assistant 2026.8 and later, the HTTP server settings are owned by the
UI, not by Compose or `configuration.yaml`. Use **Settings > System > Network >
HTTP server**. Keep port `8123`. Leave **Listen addresses** blank so Home
Assistant listens on all interfaces (`0.0.0.0` and `[::]`). Do **not** set
Listen addresses to `127.0.0.1`. Do not add `http.server_host` YAML: HTTP YAML
settings migrate to UI storage and are ignored after migration. See the
[Home Assistant HTTP integration documentation](https://www.home-assistant.io/integrations/http/).

Saving a Listen addresses change restarts Home Assistant and asks an
administrator to confirm within five minutes. That window is also automatic
rollback: if the change is not confirmed, Home Assistant restores the prior
settings. Do not change this UI setting unless the operator separately authorizes that
live edit.

Keep `network_mode: host`: the native LiteLLM integration depends on reaching
Core's LiteLLM proxy at `127.0.0.1:4004`, and several LAN integrations need
host networking for discovery. Restricting the HTTP bind is not a substitute
for that host-network dependency. Do not change Compose networking to apply
this contract.

The all-interfaces HTTP bind is not a UFW allow. Core's default incoming policy
is deny. The 2026-10-09 read-only check found no UFW allow for TCP `8123` and a
LAN connect from `<client-lan-ip>` to `<core-lan-ip>:8123` timed out, while
`https://home-assistant.tailnet.example/` returned HTTPS 200. Adding or
removing firewall rules for `:8123` is a separate live change and is not
authorized by this contract.

## Remaining Funnel capability

No active Funnel endpoint was observed on 2026-10-05, but Core's shared
`tag:app` still carried Funnel capability (`funnel` and
`funnel-ports` for `443`, `8443`, and `10000`). Removing that capability is a
tailnet policy change with shared-tag blast radius. Prepare and apply it only
from
[hosts/core/tailscale/FUNNEL-CAPABILITY-REMOVAL.md](../../hosts/core/tailscale/FUNNEL-CAPABILITY-REMOVAL.md).
This contract does not authorize that live policy edit. Never run
`tailscale serve reset` or `tailscale funnel reset`.

## Voice Brain & Assist LLM integration

**Complete — Core plumbing, the native LiteLLM entry, and the Assist
conversation agent are live.** The container uses
`network_mode: host`, allowing the native Home Assistant LiteLLM integration to
reach Core at `http://127.0.0.1:4004`. The live config entry stores the
normalized `/v1` endpoint, and LiteLLM returns the configured local model list
from inside the running container.

The live Home Assistant state has a `litellm` config entry with the
`gemma4:e2b` conversation agent, Home Assistant control enabled in Assist mode,
and the default pipeline selecting `conversation.gemma4_e2b`. the operator verified an
Assist request that turned the lights on and another that turned them off; Core
LiteLLM logs show successful authenticated chat-completion responses.

Home Assistant 2026.8 provides a native LiteLLM integration. Configure the
base URL without `/v1` because the integration appends that path, provide the
LiteLLM API or virtual key, and select a model discovered from the proxy.
Enable Home Assistant control only for the intended exposed entities.

Completion gate:

1. Add the LiteLLM integration through **Settings > Devices & services** while
   authenticated, using `http://127.0.0.1:4004` and the LiteLLM key held outside
   Git. **Live: complete.**
2. Add a conversation agent using a model discovered from LiteLLM, enable Home Assistant control for
   the intended exposed entities, and select the resulting conversation agent
   in the default Assist pipeline. **Live: complete — `gemma4:e2b`, Assist
   control, and `conversation.gemma4_e2b`.**
3. Verify a text/voice Assist request, one exposed-entity control, and the
   LiteLLM request log on Core. Record the observed result here and in the
   backlog before marking AI-01 complete. **Live: complete — bidirectional
   light control confirmed by the operator and authenticated chat-completion responses
   recorded on Core.**
