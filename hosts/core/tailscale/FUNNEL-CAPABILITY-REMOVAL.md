# Shared `tag:app` Funnel-capability removal plan

Status: **plan only**. This is not an authorization to change the live tailnet
policy, Funnel, Serve, firewall, or any host. the operator recorded on 2026-10-08 that
Home Assistant must not have a Funnel and asked for this plan
([#323](https://github.com/KGBos/homelab-infra/issues/323)). Applying the
policy change still needs his separate explicit authorization after the live
policy is captured and the shared-tag impact below is confirmed against that
capture.

This repository does not track the tailnet ACL or `nodeAttrs` source. Treat
the live policy as truth. Do not invent a replacement JSON from this file.

## Why

Tailscale Funnel can publish a local backend to the public internet on ports
`443`, `8443`, and `10000`. Funnel requires a `nodeAttrs` grant of `funnel` in
the tailnet policy. When Funnel is enabled from the CLI, Tailscale can add
that attribute itself. See
[Tailscale Funnel](https://tailscale.com/docs/features/tailscale-funnel) and
[policy `nodeAttrs`](https://tailscale.com/kb/1337/policy-syntax#nodeattrs).

Named Tailscale Services (`svc:<name>`) are a different control: they stay
private to the tailnet. Removing Funnel capability does not drain or reset
those Services.

Dated Core evidence (2026-10-05, issue #323 and #168):

- `tailscale serve status --json` reported `AllowFunnel: None` / no active
  Funnel endpoint.
- Core `Self.CapMap` still included `funnel` and
  `https://tailscale.com/cap/funnel-ports?ports=443,8443,10000`.
- Home Assistant remains reachable on the private named Service.

The intended result after an authorized apply: Core (`tag:app`) can no longer
create a Funnel, while private Serve and named Services keep working.

## Shared-tag blast radius

The capability sits on **shared** `tag:app`, not on Home Assistant alone.
Every device with that tag loses Funnel if the grant targeting `tag:app` is
removed. Confirm the live `nodeAttrs` target before editing:

| Surface | Current contract | Effect of removing Funnel from `tag:app` |
| --- | --- | --- |
| Home Assistant | No Funnel; private `svc:home-assistant` | Intended. Capability to create a public HA route goes away. |
| Tesla portal | No Funnel configured; a future public route would need the operator’s explicit approval | A later approved Funnel would also need a **new**, narrower `nodeAttrs` target. Do not treat this plan as approval for a Tesla Funnel. |
| Stremio helper | No public route configured | Same as Tesla portal. |
| Other `tag:app` hosts and apps | Private named Services | Private Serve stays. Any future Funnel on those hosts needs its own grant and the operator’s approval. |
| Untagged user devices (`autogroup:member`) | Unknown until live policy is read | If Funnel is granted to members rather than `tag:app`, editing the wrong `nodeAttrs` row would miss Core or would strip Funnel from laptops. Refresh live policy; do not assume the target. |

Tagged Core cannot use Tailscale SSH to untagged user devices
([Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)).
This plan does not change SSH grants, Service auto-approvers, or access ACLs
tracked in [#108](https://github.com/KGBos/homelab-infra/issues/108).

## Hard limits

- Never run `tailscale serve reset` or `tailscale funnel reset`. Those commands
  can remove unrelated Serve endpoints.
- Do not remove or overwrite unrelated Serve endpoints while changing Funnel
  capability.
- Do not change Home Assistant Listen addresses as part of this plan. The LAN
  HTTP bind is a separate Decision 0001 exception.
- Do not add or remove UFW rules for `:8123` as part of this plan.
- Do not apply a guessed policy. Capture, diff, and restore from the captured
  text.

## Prepare (still unauthorized)

Do this only when the operator has authorized a **read-only** live policy capture, or
as part of an authorized apply window. Record commands and output on #323.
Redact tokens, emails, and keys.

1. Confirm no active Funnel and capture Serve state on Core:

   ```bash
   sudo tailscale serve status --json
   sudo tailscale funnel status
   ```

   Expect no `AllowFunnel` entry and no public Funnel URL. If any Funnel is
   active, stop. Disabling an unexpected Funnel is a separate,
   service-scoped `tailscale funnel --https=<port> off` decision, not this plan.

2. Confirm Core still advertises Funnel capability:

   ```bash
   sudo tailscale status --json | python3 -c '
   import json,sys
   cap=json.load(sys.stdin)["Self"]["CapMap"]
   keys=sorted(k for k in cap if "funnel" in k.lower())
   print("\n".join(keys) or "no funnel keys")
   '
   ```

3. Capture the live tailnet policy from the admin console or the documented
   Core-side policy read used in the
   [NET-02 audit](https://github.com/KGBos/homelab-infra/blob/master/archive/audits/2026-08-30-NET-02-tailscale-services.md).
   Store the full text off-Git with a SHA-256 of the file. Identify every
   `nodeAttrs` object whose `attr` list includes `funnel` or a `funnel-ports`
   value, and write down its `target`.

4. Decide the edit from that capture, not from this paragraph:

   - If a row targets only `tag:app` and grants `funnel` / `funnel-ports`,
     remove those attributes from that row (or remove the row if it would then
     be empty).
   - If a broader target such as `autogroup:member` or `*` is what actually
     grants Core Funnel, **stop**. That is a different blast radius than this
     `tag:app` plan. Return to the operator with the observed target before editing.
   - If Core has Funnel from more than one matching `nodeAttrs` row, Tailscale
     combines matching permissions. Removing only one row may not clear
     `Self.CapMap`. List every matching row.

5. Write the rollback packet before any save: the unmodified policy text, its
   hash, the intended diff, and the Core Serve JSON from step 1.

## Authorized apply (not granted by this file)

When the operator separately authorizes this exact policy edit:

1. Recapture policy and Serve JSON. If they differ from the rollback packet,
   stop and refresh the plan.
2. Apply only the Funnel `nodeAttrs` change identified above. Do not mix in ACL
   least-privilege work from #108.
3. Wait for Core to refresh policy, then re-run the CapMap check. Success is
   the absence of `funnel` and `funnel-ports` keys on Core.
4. Re-check Serve JSON: private named Services still present; still no
   `AllowFunnel`.
5. From another authorized tailnet device, load
   `https://home-assistant.tailnet.example/` and confirm the authenticated UI
   still works.
6. Record the new policy hash, CapMap evidence, and private-URL result on #323.

If Core still shows Funnel capability, a second matching `nodeAttrs` row or a
CLI auto-grant is still in effect. Do not keep editing. Restore the captured
policy and report.

## Rollback

Restore the captured policy text in the admin console (or the same API path
used to apply). Confirm Core `Self.CapMap` again shows the previous Funnel
keys and that `svc:home-assistant` still answers. Serve JSON should match the
pre-change capture aside from timestamps.

If a Funnel endpoint was created during the window, disable **only** that
port with `sudo tailscale funnel --https=<port> off`. Do not reset Serve.

## Verification this plan cannot claim

This file cannot prove the current live `nodeAttrs` target, whether Funnel
still appears in Core `CapMap` today, or that Tesla/Stremio devices are
untagged. Re-read live state at apply time. The 2026-10-05 / 2026-10-06
observations are dated evidence, not a standing guarantee.
