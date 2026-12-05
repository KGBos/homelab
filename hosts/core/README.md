# Core desired host state

Core is the sole operational control plane. Nexus and the Git remote are
optional replicas; neither is required to deploy, monitor, back up, or reboot
Core.

This directory intentionally captures only operator-managed host state. It
does not mirror distribution-owned unit files, host identities, Tailscale
keys, SSH keys, Docker credentials, or application secrets.

- `systemd/` contains source units installed into `/etc/systemd/system`.
- `docker/daemon.json` is the sanitized Docker daemon policy.
- `firewall/ufw.rules` records the intended application-specific UFW rules.
- `samba/` is Core's Tailscale-only SMB server; its shares are listed in `samba/README.md`.
- `tailscale/services.tsv` records named private HTTPS services.
- `packages.txt` records required host capabilities; vendor-repository package
  names are documented rather than blindly passed to apt.
- `apt/52homelab-unattended-upgrades` has `unattended-upgrades` install Debian
  and Tailscale updates; see [Updates](#updates).

## Updates

`unattended-upgrades` installs Debian (security and regular) and Tailscale
updates daily and never reboots. Docker and MX repository packages are not
included; the [pending-update alert](#pending-update-alert) lists them. Nothing
alerts when an update fails; check `/var/log/unattended-upgrades/`.

Kernels, DKMS modules, GRUB and `mdadm` are skipped (the blacklist under
[Base OS](#base-os)), so automatic runs will seldom or never raise a reboot
notice.

When `/run/reboot-required` appears, `homelab-reboot-required.path` sends one
ntfy notice per boot through the existing pager.

Install once, from `/srv/homelab/infra` (merging alone changes nothing here):

```bash
sudo install -m 0644 hosts/core/apt/52homelab-unattended-upgrades /etc/apt/apt.conf.d/
d=homelab-backup-onfailure@homelab-reboot-required.service.d
sudo install -D -m 0644 "hosts/core/systemd/$d/once.conf" "/etc/systemd/system/$d/once.conf"
sudo install -m 0644 hosts/core/systemd/homelab-reboot-required.path /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-reboot-required.path
```

Check before relying on it: `apt-config dump | grep -E 'Origins-Pattern|Automatic-Reboot|Periodic'`
and `sudo unattended-upgrade --dry-run --debug`.
In that dry run, the `Allowed origins are:` line must show only Debian and Tailscale.

### Pending-update alert

`apticron` mails the list of all pending updates once a day to ntfy.sh, which
publishes it at default priority. Use a new, long random topic used for nothing
else: ntfy.sh offers no TLS for mail, so the topic and list travel in cleartext.

```bash
sudo apt install --no-install-recommends apticron bsd-mailx msmtp-mta
sudo systemctl disable --now msmtpd
printf '%s\n' 'account default' 'host mx1.ntfy.sh' 'from core@localhost' | sudo tee /etc/msmtprc
read -rsp 'ntfy updates topic: ' t; echo
sudo install -m 0600 /dev/null /etc/apticron/apticron.conf
printf '%s\n' "EMAIL=ntfy-$t@ntfy.sh" 'SYSTEM=core' 'IPADDRESSES=" "' | sudo tee /etc/apticron/apticron.conf >/dev/null
sudo apticron  # sends now if anything is pending
```

## Base OS

Core runs MX Linux 25 on Debian 13 and boots to `multi-user.target`. The
desktop was removed on 2026-12-01. Manage it over SSH or Cockpit.

Keep `mx-system`, `mx-repo-list`, `mx-gpg-keys`, `mx-debian-firmware` and
`grub-files-mx`. `mx-system` installs the udev rules that set Btrfs mount
options and the swappiness and dirty-bytes sysctls. The others supply the
apt sources, keys, firmware and boot menu. NetworkManager manages `eth0`.

`unattended-upgrades` skips kernels, DKMS modules, GRUB and `mdadm`
(`/etc/apt/apt.conf.d/51unattended-upgrades-blacklist`). Install those by hand
with `sudo apt full-upgrade`, then reboot. Do it when
`/var/run/reboot-required` exists or a kernel security notice applies. The
previous kernel stays in the GRUB menu as a fallback.

The panel services (`1panel-*`), Arcane, and Coolify are deliberately absent.
Their retirement is a separate, reversible live operation; these files do not
stop or delete anything by themselves.

## Site settings

Before merging a change that introduces this layout on an existing Core, create
`/srv/homelab/site` as root with mode `0750` and group `1000`. Write
`site.env` there with mode `0640` and group `1000`. Use the
[example](../../config/site.env.example) to record your tailnet DNS suffix,
the Pi-hole address configured in Tailscale DNS, and the current Photos ML URL.
The Pi-hole address must agree with `tailscale ip -4` on Core.

For the seven Compose projects below, set the keys their Compose files use in
the project's ignored `.env`. When no `.env` exists, point a symlink at the
shared file. Preserve any existing project settings.

```bash
cd /srv/homelab/infra
for app in homebox-companion homepage mealie paperless photos pihole vaultwarden; do
  if [ ! -e "apps/$app/.env" ] && [ ! -L "apps/$app/.env" ]; then
    ln -s /srv/homelab/site/site.env "apps/$app/.env"
  fi
done
```

Also prepare these files under `/srv/homelab/site`:

| File | Contents |
| --- | --- |
| `tailnet.conf` | One Nginx `map` directive, such as `map "" $hl_tailnet_dns { default tailnet.example; }`, using the same suffix as `site.env`. Lab and the gateway use this for their HTML links. |
| `upsnap-known-hosts` | The existing pinned UpSnap host keys. Copy `apps/upsnap/known_hosts` from the pre-migration checkout before it is removed. On a fresh setup, verify fingerprints out of band before adding pins. |
| `beszel-agent.env` | `HUB_URL=https://beszel.tailnet.example`, using the actual Beszel address. |
| `kopia-proxy.env` | `KOPIA_SERVER_HOST=backup-host.tailnet.example`, using the current Kopia server hostname. |

The last two files are needed when installing the matching systemd unit
templates. For the Git pull service, set `User` and `Group` in a local
drop-in to match the account that owns the checkout. On a Samba reinstall,
set the permitted Unix user in both shares before installing the sample.

The encrypted backup stamp includes the site directory when it exists.
Restore it with its original permissions, then recreate the ignored Compose
links. On the backup Mac, the Kopia launcher uses the running account's home
directory. Set `KOPIA_SERVER_USERNAME` in its existing `server.env` when the
repository server login differs from the local account.

Validate affected Compose projects with `docker compose config --quiet` from
each project directory before enabling automatic deploys from this revision.
