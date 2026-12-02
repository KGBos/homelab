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

That means every rule below exists for one of only three reasons:

1. A non-HTTP protocol served directly on the Tailscale address (SMB).
2. A record of LAN DNS for Pi-hole (Decision 0001 exception; Deco DHCP →
   `<core-lan-ip>:53`). The rule has no effect on traffic; see below.
3. A LAN SSH fallback for when `tailscaled` is down.

Docker-published ports (Pi-hole `53`, qBittorrent `6881`) are opened by Docker's
own chains and do not depend on these rules. `apps/pihole/compose.yaml`
publishes `53:53` on every interface, so Pi-hole DNS is reachable on all of
Core's addresses whatever `pihole-lan` says, and deleting that rule changes
nothing.

**Open exposure (owner decision pending):** Pi-hole answers DNS on every Core
address, not only the LAN. To close it, change the publish in
`apps/pihole/compose.yaml` to `<core-lan-ip>:53:53` for tcp and udp and
redeploy Pi-hole. Otherwise the owner accepts the exposure explicitly here.
Revisit if Core gains any interface reachable from outside the LAN or tailnet.

There is no Docker-to-host allow. As of 2026-12-01 no known bridge container
needs a host listener: the containers that reach one (Uptime Kuma, Homepage,
Home Assistant, service-gateway, Homebox Companion, UpSnap) use
`network_mode: host`, and no `apps/*/compose.yaml` points a bridge container at
`host.docker.internal`, `host-gateway` or a Core address. Nothing enforces this
list. The Beszel hub is on a bridge network; Core's `beszel-agent` dials out to
it over WebSocket, but the hub's SSH fallback to the agent on `45876/tcp` is now
dropped. If Core shows as down in Beszel while the agent runs, add
`172.16.0.0/12 tcp 45876 beszel-hub-to-agent`. Moving any container that needs a
host listener onto a bridge network needs a new `ufw.rules` row. A missing row
shows up as `[UFW BLOCK]` kernel log lines with a `SRC=172.x` address
(`sudo journalctl -k --grep 'UFW BLOCK'`), not as an error in the app.

**Administrative SSH:** Primary SSH arrives over Tailscale. One scoped LAN
fallback rule (`ssh-lan-fallback`, `22/tcp` from `10.0.0.0/22`, key-only auth)
provides out-of-tailnet access if `tailscaled` fails (#753). Do not re-add the
former Coolify Docker-to-host SSH exceptions.

## Rules

Source `100.64.0.0/10` is the Tailscale CGNAT range; `10.0.0.0/22` is the LAN.

| Port / range | Proto | From | Label | Why | Removable when |
| --- | --- | --- | --- | --- | --- |
| 445 | tcp | tailnet | `smb-tailnet` | Samba for operator `operator`; shares are listed in [`../samba/README.md`](../samba/README.md). Not a Tailscale Service; direct MagicDNS:445. | Operator SMB into Core is retired |
| 53 | tcp, udp | LAN | `pihole-lan` | Record of the Pi-hole LAN DNS exception for Deco DHCP (`<core-lan-ip>`). No effect on traffic: Docker's DNAT reaches Pi-hole before UFW, with or without this rule. Tailnet DNS uses `tailscale0` (accepted before UFW). | Pi-hole LAN DNS is retired. Deleting it earlier changes no traffic, only this record. |
| 22 | tcp | LAN (`10.0.0.0/22`) | `ssh-lan-fallback` | Key-only LAN SSH fallback when Tailscale is down (#753). | Out-of-band IP-KVM makes LAN SSH redundant |

On 2026-12-01 the LiveKit and Dograh rules, the `comfy-proxy-from-docker` rule
and an unlabeled `172.16.0.0/12` allow-all (any port, no repository row) were
removed. The allow-all is not in the pinned `ufw.rules` below; its live form is
in `/etc/ufw/user.rules` in Core backups taken before 2026-12-01. Prefer a
scoped row for the one port a restored app needs over re-adding it. The ComfyUI affinity
proxy (`comfy_proxy.py`) is not retired; its rule went because its only bridge
client, 9Router, is paused. Any bridge-network client of that proxy, 9Router
included, needs the `8188/tcp` row back. LiveKit, Dograh and 9Router are paused
with state preserved (`config/retired-apps.txt`), so restoring one also means
restoring its rules: take them from
[`ufw.rules` before removal](https://github.com/KGBos/homelab/blob/70a52bcf6dc9510c62bf36e4864b4e151f65dc01/hosts/core/firewall/ufw.rules)
and the rationale from the
[README at that commit](https://github.com/KGBos/homelab/blob/70a52bcf6dc9510c62bf36e4864b4e151f65dc01/hosts/core/firewall/README.md).

## Apply and verify

```bash
sudo ufw status verbose
```

To reconcile the live set against this repository, compare the port, protocol,
and source of every line. Add a rule with an explicit source and comment:

```bash
sudo ufw allow proto <tcp|udp> from <source-cidr> to any port <port> comment '<label>'
```

Any change here must be recorded in `ufw.rules` and given a row in the table
above, including its removal condition. `/etc/ufw/user.rules`,
`/etc/ufw/user6.rules`, and `/etc/default/ufw` are captured in every backup
stamp under `host-config/`, so a rebuild can diff intent against what was
running.
