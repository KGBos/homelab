# Core firewall reference

`ufw.rules` is the intended rule set as a TSV. This file explains *why* each rule
exists and *when it can be removed*, because an undocumented wide UDP range is a
rule nobody ever dares delete.

## Baseline

```text
Default: deny (incoming), allow (outgoing), deny (routed)
Logging: on (low)
New profiles: skip
```

Most things Core serves to a human over HTTPS are loopback listeners published
through a named Tailscale Service, so those need **no** UFW rule — Tailscale
terminates TLS and connects to `127.0.0.1`. See
[Decision 0001](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0001-core-layout-and-private-exposure.md).

Home Assistant is a Decision 0001 LAN exception: its HTTP server binds
`0.0.0.0:8123` so WiFi and other LAN devices can open that port. That bind is
**not** a UFW allow. There is no `8123` row below; Core's default incoming
policy remains deny, and a 2026-10-09 check found no matching allow. Adding a
LAN allow for `:8123` would be a separate live firewall change. Remote humans
still use `svc:home-assistant`. See
[apps/home-assistant/APP.md](../../../apps/home-assistant/APP.md).

That means every rule below exists for one of only four reasons:

1. A real-time media protocol that cannot go through an HTTPS reverse proxy.
2. A container that must reach a host-networked process.
3. A non-HTTP protocol served directly on the Tailscale address (SMB).
4. LAN DNS for Pi-hole (Decision 0001 exception; Deco DHCP → `<core-lan-ip>:53`).

**Administrative SSH:** Primary SSH arrives over Tailscale. One scoped LAN
fallback rule (`ssh-lan-fallback`, `22/tcp` from `10.0.0.0/22`, key-only auth)
provides out-of-tailnet access if `tailscaled` fails (#753). Do not re-add the
former Coolify Docker-to-host SSH exceptions.

## Rules

Source `100.64.0.0/10` is the Tailscale CGNAT range; `10.0.0.0/22` is the LAN;
`172.16.0.0/12` is Docker's bridge space.

| Port / range | Proto | From | Label | Why | Removable when |
| --- | --- | --- | --- | --- | --- |
| 7880 | tcp | tailnet, LAN | `livekit-tailnet`, `livekit-lan` | LiveKit SFU signalling and HTTP | LiveKit voice is retired |
| 7881 | tcp | tailnet, LAN | `livekit-tailnet`, `livekit-lan` | LiveKit TCP media fallback for clients that cannot use UDP | LiveKit voice is retired |
| 50000:60000 | udp | tailnet, LAN | `livekit-*-media` | LiveKit RTP media. Accepted in use — phone conversation passed 2026-08-03. | LiveKit voice is retired |
| 3478 | udp | tailnet, LAN | `livekit-turn*` | STUN/TURN for LiveKit clients | LiveKit voice is retired |
| 30000:40000 | udp | tailnet, LAN | `livekit-turn-relay*` | LiveKit TURN relay allocation range | LiveKit voice is retired |
| 32768:60999 | udp | tailnet, LAN | `dograh-webrtc-*` | Ephemeral aioice/WebRTC ports for Dograh's host-networked API | **Candidate now** — see below |
| 8000 | tcp | Docker only | `dograh-api-from-docker` | The Dograh UI container reaching the host-networked API. Not reachable from tailnet or LAN. | Dograh's API stops using host networking |
| 8188 | tcp | Docker only | `comfy-proxy-from-docker` | Docker bridge containers (e.g. 9Router) reaching host-networked ComfyUI affinity proxy (`comfy_proxy.py`). | 9Router or ComfyUI affinity proxy is retired |
| 445 | tcp | tailnet | `smb-tailnet` | Samba for operator `operator`; shares are listed in [`../samba/README.md`](../samba/README.md). Not a Tailscale Service; direct MagicDNS:445. | Operator SMB into Core is retired |
| 53 | tcp, udp | LAN | `pihole-lan` | Pi-hole DNS for Deco DHCP (`<core-lan-ip>`). Tailnet DNS uses `tailscale0` (accepted before UFW). | Pi-hole LAN DNS is retired |
| 22 | tcp | LAN (`10.0.0.0/22`) | `ssh-lan-fallback` | Key-only LAN SSH fallback when Tailscale is down (#753). | Out-of-band IP-KVM makes LAN SSH redundant |

## Two things to know about the ranges

**The Dograh range supersets the LiveKit ranges.** `32768:60999/udp` already
covers LiveKit's `50000:60000` and `30000:40000` for both sources. The LiveKit
rules are therefore currently redundant for tailnet and LAN traffic. Keep them
anyway: they are the narrow, intentional grant, and they must survive removal of
the Dograh range.

**The Dograh range is a removal candidate.** It exists only for *browser* voice
calls, and browser voice was **skipped on 2026-08-10** by the operator — see
the historical close record preserved in Git history.
Dograh's HTTPS path through `svc:dograh` does not need it. Before deleting,
confirm no in-flight browser-media work is planned, then remove both rules and
re-verify the Dograh acceptance steps in
[apps/dograh/RETIREMENT.md](https://github.com/KGBos/homelab-infra/blob/master/apps/dograh/RETIREMENT.md). This has not been done, so
the rules remain.

## Apply and verify

UFW comments are labels only; the two `*-media` labels in `ufw.rules` currently
appear as `livekit-tailnet` and `livekit-lan` in live output. That difference is
cosmetic and does not affect matching.

```bash
sudo ufw status verbose
```

To reconcile the live set against this repository, compare the port, protocol,
and source of every line. Add a rule with an explicit source and comment:

```bash
sudo ufw allow proto udp from 100.64.0.0/10 to any port 50000:60000 comment 'livekit-tailnet-media'
```

Any change here must be recorded in `ufw.rules` and given a row in the table
above, including its removal condition. `/etc/ufw/user.rules`,
`/etc/ufw/user6.rules`, and `/etc/default/ufw` are captured in every backup
stamp under `host-config/`, so a rebuild can diff intent against what was
running.
