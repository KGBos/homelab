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
- Host packages are patched by Debian `unattended-upgrades`; there is no
  repository-side maintenance controller.

The panel services (`1panel-*`), Arcane, and Coolify are deliberately absent.
Their retirement is a separate, reversible live operation; these files do not
stop or delete anything by themselves.
