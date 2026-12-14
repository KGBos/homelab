# homelab

The apps, deployment playbooks and backups for **Core**, the Debian host that runs
the homelab. Core checks this repository out at `/srv/homelab/infra` and runs
straight from it.

## How a change reaches Core

1. Open a pull request. CI runs `bash scripts/test` on GitHub-hosted runners.
2. Merge to `master`. `.github/workflows/auto-merge.yaml` turns on auto-merge
   for every non-draft PR, so it squash-merges once approved with `test` green.
   Paths listed in `.github/CODEOWNERS` (hosts, scripts, playbooks, config,
   backups, workflows) also need the owner's approval, enforced by the
   "Require review from Code Owners" rule on `master`.
3. Core's `homelab-git-pull.timer` checks `origin/master` every 5 minutes,
   and fast-forwards the checkout.
4. Apps deploy with Ansible, after a preview:
   [`ansible/README.md`](ansible/README.md#core-apps). Merging alone does not
   change a running app.

To update Core's checkout without waiting for the next tick, see
"Pull now" in [`hosts/core/systemd/README.md`](hosts/core/systemd/README.md).
To stop Core pulling merges during risky host work, run
`sudo systemctl stop homelab-git-pull.timer` and start it again afterwards.

`unattended-upgrades` on Core covers Debian and Tailscale updates once the
one-time install in [`hosts/core/README.md`](hosts/core/README.md#updates) has
been run. The earlier custom
host-maintenance code was removed
([#61](https://github.com/KGBos/homelab/issues/61)) and remains in Git history.

Data safety comes from the nightly Kopia snapshots to Nexus and restore tests,
not from deploys. Before a risky update, run `scripts/backup run` by hand.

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

## Common commands

From another computer, with `I` as in [`ansible/README.md`](ansible/README.md):

```bash
ansible-playbook -i "$I" ansible/apps.yml -e apps=all --check   # what is merged but not deployed?
```

On Core, from `/srv/homelab/infra`:

```bash
sudo docker ps -a                    # state of every container
scripts/backup status                # newest backup stamp
```

Restore: [`backups/RESTORE.md`](backups/RESTORE.md).

Retired and parked apps, older docs and the full history live in the
read-only archive, `KGBos/homelab-infra`.
