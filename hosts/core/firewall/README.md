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
2. LAN DNS for Pi-hole (Decision 0001 exception; Deco DHCP → `<core-lan-ip>:53`).
3. A LAN SSH fallback for when `tailscaled` is down.

Docker-published ports (Pi-hole `53`, qBittorrent `6881`) are opened by Docker's
own chains and do not depend on these rules. There is no Docker-to-host allow:
no bridge container needs a host listener.

**Administrative SSH:** Primary SSH arrives over Tailscale. One scoped LAN
fallback rule (`ssh-lan-fallback`, `22/tcp` from `10.0.0.0/22`, key-only auth)
provides out-of-tailnet access if `tailscaled` fails (#753). Do not re-add the
former Coolify Docker-to-host SSH exceptions.

## Rules

Source `100.64.0.0/10` is the Tailscale CGNAT range; `10.0.0.0/22` is the LAN.

| Port / range | Proto | From | Label | Why | Removable when |
| --- | --- | --- | --- | --- | --- |
| 445 | tcp | tailnet | `smb-tailnet` | Samba for operator `operator`; shares are listed in [`../samba/README.md`](../samba/README.md). Not a Tailscale Service; direct MagicDNS:445. | Operator SMB into Core is retired |
| 53 | tcp, udp | LAN | `pihole-lan` | Pi-hole DNS for Deco DHCP (`<core-lan-ip>`). Tailnet DNS uses `tailscale0` (accepted before UFW). | Pi-hole LAN DNS is retired |
| 22 | tcp | LAN (`10.0.0.0/22`) | `ssh-lan-fallback` | Key-only LAN SSH fallback when Tailscale is down (#753). | Out-of-band IP-KVM makes LAN SSH redundant |

On 2026-12-01 the LiveKit, Dograh and ComfyUI-proxy rules (all for retired
apps) and an unlabeled `172.16.0.0/12` allow-all were removed. Their earlier
definitions are in Git history; the live files before removal are in
`/root/batch-a-20261201/` on Core.

## Apply and verify

```bash
sudo ufw status verbose
```

To reconcile the live set against this repository, compare the port, protocol,
and source of every line. Add a rule with an explicit source and comment:

```bash
sudo ufw allow proto tcp from 100.64.0.0/10 to any port 445 comment 'smb-tailnet'
```

Any change here must be recorded in `ufw.rules` and given a row in the table
above, including its removal condition. `/etc/ufw/user.rules`,
`/etc/ufw/user6.rules`, and `/etc/default/ufw` are captured in every backup
stamp under `host-config/`, so a rebuild can diff intent against what was
running.
