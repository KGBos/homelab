# Ansible

[Nexus](#nexus-trial) and [Core](#core). Neither has a scheduler that applies
anything: a real run needs the owner's approval for that run.

## Nexus trial

Homebrew formula updates and the storage-watcher install on Nexus
([#59](https://github.com/KGBos/homelab/issues/59)). A trial: no scheduler, and
no real run until the owner approves that run.

Needs `ansible-core` (`uv tool install ansible-core`), Homebrew, uv, and a clean
checkout of `master`. `I` is the private inventory; copy
[`inventory.example.yml`](inventory.example.yml) to see its shape.

```sh
I=<private-checkout>/ansible/inventory/nexus.yml
ansible-playbook -i "$I" ansible/nexus.yml --check --diff   # shows, changes nothing
ansible-playbook -i "$I" ansible/nexus.yml                  # only after approval
ansible-playbook -i "$I" ansible/nexus-rollback.yml         # watcher only
```

### Pre-checks

A failure, or a signal that cannot be read, stops the run before any change.

| Check | Fails when |
| --- | --- |
| Lock | the lock directory exists |
| uv | `uv --version` fails |
| Disk | under 5 GiB free on `/` |
| Reboot pending | a macOS update is staged for restart (`InstallAtLogout`) |
| In use: input | keyboard or mouse input in the last 15 minutes |
| In use: backup | a Time Machine backup is running |

A killed run leaves the lock behind. Once no `ansible-playbook` is running,
remove it: `rmdir ~/.state/nexus-ansible.lock`.

### What a run does

1. Watcher: installs the commit pinned in [`vars.yml`](vars.yml), renders the
   LaunchAgent from that commit's template, reloads, and checks that it runs
   from the installed path and writes a fresh `latest.json`. Before the first
   change it saves the plist, the old program link and the installed commit. A
   failure restores them. The LaunchAgent is written with mode 0600.
   Every real run, changed or not, checks the watcher before and after
   Homebrew; a hung watcher fails the run.
2. Homebrew: `brew update`, then `brew upgrade --formula`. Old versions are not
   cleaned up, but there is no automatic Homebrew rollback. Acceptable means no
   `Error:` from `brew doctor` and nothing outdated except pinned formulae.

Check mode does not run `brew update`, so its list reflects the metadata already
on disk. Ansible and Homebrew may still write their own temporary and cache files.

## Core

Core's apt updates other than Debian security
([#63](https://github.com/KGBos/homelab/issues/63)). `unattended-upgrades` keeps
installing security updates; nothing here changes it.

Run from a clean checkout of `master` on a controller that has `ansible-core`
and SSH to Core with sudo (add `--ask-become-pass` if sudo asks).

```sh
I=<private-checkout>/ansible/inventory/core.yml
ansible-playbook -i "$I" ansible/core.yml --check --diff    # shows, changes nothing
ansible-playbook -i "$I" ansible/core.yml                   # only after approval
ansible-playbook -i "$I" ansible/core.yml -e core_include_docker=true   # restarts every container
```

Check mode does not run `apt-get update`, so its list reflects the metadata
already on Core. It still copies and runs the read-only checker.

### What happens to each pending package

| Class | Packages | A real run |
| --- | --- | --- |
| ordinary | everything not below | upgrades it |
| tailscale | `tailscale`, its keyring | upgrades it last |
| docker | `docker-ce`, its CLI and rootless extras, `containerd.io` | only with `core_include_docker=true` |
| security | from a `-security` suite | leaves it to `unattended-upgrades` |
| reboot | kernel, GRUB, shim, `mdadm`, DKMS, firmware, microcode | never; the owner installs it and reboots |
| held | `apt-mark hold` | never |

It only upgrades installed packages, removes none, and stops before changing
anything if apt would pull in a docker, reboot or held package it must leave.

### Reboots

The playbook never reboots. It reports reboot-class packages and
`/run/reboot-required`. The owner installs them with `sudo apt full-upgrade` and
reboots when it suits (see [`hosts/core/README.md`](../hosts/core/README.md)).
While a reboot is pending, the next run refuses to start. Other upgrades, such
as `systemd` or the C library, may not raise that flag but take full effect only
after a reboot.

### What a restart touches

| Event | Affected | Checked after a run |
| --- | --- | --- |
| Tailscale upgrade (`tailscaled` restarts) | every named service in [`tailscale/services.tsv`](../hosts/core/tailscale/services.tsv); tailnet SSH, Samba and Cockpit; `homelab-kopia-proxy` and the Kopia snapshots and backups to Nexus; tailnet DNS through Pi-hole; the Beszel and Stats agents' remote view | `tailscaled` up, serve configuration unchanged, listed units active |
| Docker or containerd upgrade (opt-in) | every container, so every app, Pi-hole DNS and Uptime Kuma included; container alerts | the same containers run (not restarting), health checks finished, none newly unhealthy |
| Reboot (owner only) | all of the above, the `/srv/data` and `/srv/vault` mounts, Home Assistant on the LAN and every timer | nothing: check `scripts/status` and `systemctl --failed` afterwards |
| Ordinary packages | whatever their own install scripts restart, such as Samba, SSH or Cockpit | listed units, mounts and timers active; no newly failed unit |

The checks do not open apps over the tailnet. After a Tailscale or Docker
upgrade, look at Uptime Kuma. If the tailnet does not come back, Core still
takes key-only SSH from the LAN.

### Pre-checks

A failure, or a signal that cannot be read, stops the run before any change:
wrong host, lock present, under 5 GiB free on `/`, reboot pending,
`dpkg --audit` not empty, a backup, scrub, deploy or apt run active, a backup or
deploy lock held, Tailscale not running, or Core's checkout lacking the checker.
Avoid starting a run just before the nightly backups; the checks do not stop
their timers. `homelab-git-pull.timer` is paused while packages change.

apt runs in the transient unit `homelab-core-apt`, so a dropped SSH session
does not interrupt it, and the play retries SSH until the connection is back.
If the play gives up while apt is still running, deploys stay paused and the
lock stays: wait until `systemctl show -p ActiveState homelab-core-apt` is no
longer `activating`, check `dpkg --audit`, run `sudo apt-mark auto` on the
names the play printed, then `sudo systemctl stop homelab-core-apt`, remove the
lock and start the deploy timer. A failed or killed run can leave the lock
(`sudo rmdir /run/homelab-core-ansible.lock` once no run is active), the paused
deploy timer (`sudo systemctl start homelab-git-pull.timer`) or the unit
(`systemctl status homelab-core-apt`). There is no automatic apt rollback; old
and new versions are in `/var/log/apt/history.log`.

### The overdue-update page

A real run installs `homelab-update-check.timer`. Daily it refreshes apt
metadata and pages ntfy when any package, of any class, has been pending 14 days
(`HL_STALE_DAYS`), counted from the first check that saw it. It pages again
after 7 days, or sooner when another package becomes overdue. A check that fails
pages through `OnFailure=`. A security entry on the page means
`unattended-upgrades` is not installing it.
