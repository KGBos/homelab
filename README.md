# homelab

The apps, deploy tooling and backups for **Core**, the Debian host that runs
the homelab. Core checks this repository out at `/srv/homelab/infra` and runs
straight from it.

## How a change reaches Core

1. Open a pull request. CI runs `bash scripts/test` on GitHub-hosted runners.
2. Merge to `master`. `.github/workflows/auto-merge.yaml` turns on auto-merge
   for every non-draft PR, so it squash-merges once approved with `test` green.
   Paths listed in `.github/CODEOWNERS` (hosts, deploy scripts, config,
   backups, workflows) also need the owner's approval, enforced by the
   "Require review from Code Owners" rule on `master`.
3. Core's `homelab-git-pull.timer` checks `origin/master` every 5 minutes,
   fast-forwards the checkout and runs `scripts/reconcile`, which deploys the
   apps listed in `config/auto-deploy-apps.txt` whose inputs changed. It sends
   one ntfy message per merge pulled. Other apps deploy by hand:
   `sudo scripts/deploy <app>`.

So merging is deploying. To deploy without waiting for the next tick, see
"Deploy now" in [`hosts/core/systemd/README.md`](hosts/core/systemd/README.md).
To pause deploys during risky host work, run
`sudo systemctl stop homelab-git-pull.timer` and start it again afterwards.

Host updates are moving to Ansible
([#59](https://github.com/KGBos/homelab/issues/59), a Nexus trial so far); Core
keeps Debian's `unattended-upgrades` for security updates. Its other updates are
manual for now (see [`hosts/core/README.md`](hosts/core/README.md)). The earlier custom host-maintenance code was removed
([#61](https://github.com/KGBos/homelab/issues/61)) and remains in Git history.

Data safety comes from the nightly Kopia snapshots to Nexus and restore tests,
not from deploys. Before a risky merge, run `scripts/backup run` by hand.

## Layout

| Path | What it holds |
| --- | --- |
| `apps/<app>/` | `compose.yaml`, config and `APP.md` (the app's contract) |
| `config/` | App rosters: managed, auto-deploy, stateful, retired; dashboard/monitor intent; Kopia vault sources |
| `hosts/core/` | Firewall, Samba, Docker, apt sources, Tailscale services, systemd units |
| `hosts/nexus/kopia-server-start` | Starts the Kopia repository server on Nexus |
| `hosts/nexus/storage-dropout-watch/` | External-storage watcher on Nexus; see [`hosts/nexus/README.md`](hosts/nexus/README.md) |
| `ansible/` | Trial: Nexus Homebrew and storage-watcher playbooks; see [`ansible/README.md`](ansible/README.md) |
| `backups/` | Backup and restore payloads, restore runbooks and drill records |
| `scripts/` | `deploy`, `reconcile`, `status`, `stop`, `rollback`, `diff`, `serve`, `new`, `retire`, `backup`, `seed-kuma`, `test` |

## Common commands (on Core, from `/srv/homelab/infra`)

```bash
scripts/status                       # health of every managed app
scripts/reconcile --check            # does Core match the repo?
sudo scripts/deploy <app>            # deploy one app
scripts/rollback <app> --to <commit> # roll one app back
scripts/backup status                # newest backup stamp
```

Restore: [`backups/RESTORE.md`](backups/RESTORE.md).

Retired and parked apps, older docs and the full history live in the
read-only archive, `KGBos/homelab-infra`.
