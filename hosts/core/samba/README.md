# Core Samba (SMB)

Exports Vault (`/srv/vault`) and the old Kopia snapshots over SMB for operator
access. No share exports `/`: the writable `root` share was removed on
2026-11-28 because it let one SMB password rewrite anything `operator` can write. This is not a
Tailscale Service — clients connect directly to Core's MagicDNS name on port
445 across the tailnet.

## Intent

| Item | Value |
| --- | --- |
| Shares | `Vault` → `/srv/vault` (writable); `KopiaBrowse` → `/home/operator/kopia-browse` (read-only) |
| Auth | Samba user `operator` (password independent of Unix login) |
| Network | `hosts allow` limited to `100.64.0.0/10` (+ loopback); UFW `445/tcp` from the same range. Samba cannot bind `tailscale0` (non-broadcast / POINTOPOINT), so listen is `*:445` with those filters. |
| Firewall | UFW `445/tcp` from `100.64.0.0/10` only |
| Privilege | Session maps to Unix `operator`; no `force user = root` |

Set the actual SMB account in each `valid users` entry before installing the sample.

Writable only where Unix permissions allow `operator`.

## Install / apply

```bash
sudo install -m 0644 hosts/core/samba/smb.conf /etc/samba/smb.conf
sudo mkdir -p /etc/systemd/system/smbd.service.d
sudo install -m 0644 hosts/core/samba/smbd.service.d/override.conf \
  /etc/systemd/system/smbd.service.d/override.conf
sudo testparm -s
sudo systemctl daemon-reload
sudo systemctl enable --now smbd.service
sudo systemctl disable --now nmbd.service 2>/dev/null || true
sudo ufw allow proto tcp from 100.64.0.0/10 to any port 445 comment 'smb-tailnet'
```

Set or reset the Samba password (does not change the Unix password):

```bash
sudo smbpasswd -a operator
```

## Connect

From another Tailscale device:

- macOS Finder: `smb://core.tailnet.example/Vault` (user `operator`)
- Windows: `\\core.tailnet.example\Vault`
- CLI: `smbclient //core.tailnet.example/Vault -U operator`

## Verify

```bash
sudo testparm -s
systemctl is-active smbd
ss -tlnp | grep ':445'
smbclient -L //127.0.0.1 -U operator
smbclient //127.0.0.1/Vault -U operator -c 'ls'
sudo ufw status | grep 445
```

## Removable when

Operator SMB into Core is retired. Then disable `smbd`, remove the UFW rule,
and delete this directory's installed copies.
