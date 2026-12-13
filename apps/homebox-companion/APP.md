<!-- hl-contract
service: svc:homebox-companion
listen: 127.0.0.1:8001,127.0.0.1:4010
data: /srv/homelab/appdata/homebox-companion
secrets: none
backup: homebox-companion.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8001/api/version
verified: 2026-08-12
-->

# Homebox Companion contract

- Private URL: `https://homebox-companion.tailnet.example`
- Tailscale service: `svc:homebox-companion` (`tcp:443`, `tag:homelab-service`)
- Loopback listeners: Companion `127.0.0.1:8001`, ChatGPT helper `127.0.0.1:4010`
- Serve backend: `http://127.0.0.1:3123` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/homebox-companion` (`settings.yaml` after first boot)
- Secrets: none. The ChatGPT helper stores OAuth tokens in
  `/srv/homelab/appdata/homebox-companion/chatgpt-oauth` (inside the backup).
  Companion still sends the dummy key `lm-studio` to the loopback helper.
- Deployment: `/srv/homelab/infra/apps/homebox-companion` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image digest: `sha256:3c381c647f9ec776e1b6d7d49164591c78ef1af5a29a6cae343542ffcffd15c4` (`duelion/homebox-companion:3.0.2`)

## Purpose

Unofficial AI helper for [Homebox](../homebox/APP.md): photograph items, let a
vision-capable model propose catalog entries, and chat against the inventory.
Login uses the existing Homebox account. Not affiliated with Homebox.

## Storage contract

First boot writes `data/settings.yaml` from environment variables; after that
the Settings UI owns LLM profiles and field preferences. Bind-mount that
directory to `/srv/homelab/appdata/homebox-companion`. Do not place this on NFS
or SMB.

The container uses `network_mode: host` with `HBC_SERVER_HOST=127.0.0.1` so it
can reach Homebox on `:7745`, the ChatGPT helper on `:4010`, and Colossus
LM Studio on `192.0.2.12:1234`. It drops all capabilities and enables
`no-new-privileges`.

## LLM path

Companion is unchanged: it speaks OpenAI-compatible HTTP. A loopback helper
(`homebox-companion-chatgpt` on `127.0.0.1:4010`) binds immediately, then
runs ChatGPT device-code OAuth in the background and bridges
`/v1/chat/completions` to `chatgpt/gpt-5.6-luna`. That uses the ChatGPT
subscription quota, not the Platform API. Tokens stay in `chatgpt-oauth/`
under appdata. Until login completes, the helper returns 503 and Companion
can fall back to Colossus.

The intended Colossus LM Studio **fallback** profile is
`openai/google/gemma-4-12b-qat` if the helper is logged out or ChatGPT rejects
the request. Companion's bundled LiteLLM client uses the `openai/` provider
prefix; the model ID returned by LM Studio is `google/gemma-4-12b-qat`.
Photo scanning still needs vision and structured output; this Codex path is
experimental for inventory photos.

The Settings UI persists LLM profiles in `settings.yaml`, so this contract
does not prove the live profile matches the intended fallback. A read-only
Core inspection on 2026-10-07 found the persisted profile still selected
`openai/google/gemma-4-26b-a4b-qat`, which was absent from Colossus's current
`/v1/models` response. The live fallback remains unverified until that setting
is corrected and a fallback request succeeds; see issue [#169](https://github.com/KGBos/homelab-infra/issues/169).

To (re)login, watch `sudo docker logs -f homebox-companion-chatgpt` and
complete the printed device code at https://auth.openai.com/codex/device

Change model or provider in the in-app Settings page after first boot; that
writes `settings.yaml` and later env changes are ignored for LLM config.

## Advertise (Core)

Requires the service definition to exist first
(`Self.CapMap["services/homebox-companion"]`). Then:

```bash
sudo tailscale serve --yes --service=svc:homebox-companion --https=443 http://127.0.0.1:3123
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8001/api/version
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:4010/health/liveliness
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3123/api/version
curl -sS -o /dev/null -w '%{http_code}\n' https://homebox-companion.tailnet.example/
```

## Current status

`ONLINE` on Core. Canonical HTTPS is
`https://homebox-companion.tailnet.example` via `svc:homebox-companion` and
the service-gateway. Sign in with the Homebox account. AI calls go to the loopback ChatGPT
OAuth helper (`127.0.0.1:4010` → `chatgpt/gpt-5.6-luna`); Colossus 26B is the
persisted but currently unserved profile. The intended Colossus fallback is
12B; actual fallback behavior remains unverified (issue #169).
