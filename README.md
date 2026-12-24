# Homelab

> [!IMPORTANT]
> **This repository has moved and is no longer used.** Core has been managed
> from the private `KGBos/homelab-private` repository since 2026-12-21. Changes
> merged here never reach Core. Agents: do not clone this repository or open
> issues or pull requests here.

This repository holds the Docker Compose app definitions, Ansible playbooks,
host configuration and backup runbooks for Core, a Debian homelab server.
Nexus stores nightly Kopia snapshots for Core.

## Layout

| Path | What it holds |
| --- | --- |
| `apps/<app>/` | `compose.yaml`, config and `APP.md` (the app's contract) |
| `config/` | Lists of managed and retired apps; Kopia vault sources |
| `hosts/core/` | Firewall, Samba, Docker, apt sources, Tailscale services, systemd units |
| `hosts/nexus/kopia-server-start` | Starts the Kopia repository server on Nexus |
| `hosts/nexus/storage-dropout-watch/` | External-storage watcher on Nexus; see [`hosts/nexus/README.md`](hosts/nexus/README.md) |
| `ansible/` | Core's system settings and apps, and a Nexus trial; see [`ansible/README.md`](ansible/README.md) |
| `backups/` | Backup and restore payloads, restore runbooks and drill records |
| `scripts/` | `backup`, `seed-kuma`, `test` |

## Browse and check the configuration

- Open an app's `APP.md` for its purpose, dependencies and operating notes.
- Run `bash scripts/test` from the repository root to check changes offline.
  The [contributor guide](CONTRIBUTING.md) covers pull requests and CI.
- Use the [Ansible app guide](ansible/README.md#core-apps) to set up an inventory
  and preview app changes with Ansible's check mode.

## Operate Core

Core pulls `master` into `/srv/homelab/infra` every five minutes. App changes
take effect when an operator applies them with Ansible.

- [Core setup and system updates](hosts/core/README.md)
- [Core services and checkout controls](hosts/core/systemd/README.md)
- [Backups](backups/README.md) and [restore instructions](backups/RESTORE.md)

From Core's checkout, run `sudo docker ps -a` to list containers and
`scripts/backup status` to check the latest backup stamp. Before risky work,
take a backup with `scripts/backup run`.

Retired apps, older docs and earlier history are in the read-only
[homelab-infra archive](https://github.com/KGBos/homelab-infra).
