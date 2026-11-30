# homelab

The apps, deploy tooling and backups for **Core**, the Debian host that runs
the homelab. Core checks this repository out at `/srv/homelab/infra` and runs
straight from it.

## How a change reaches Core

1. Open a pull request. CI runs `bash scripts/test` on GitHub-hosted runners.
2. Merge to `master`.
3. Every 5 minutes `homelab-git-pull.timer` fast-forwards Core's checkout and
   runs `scripts/reconcile --auto`, which deploys the apps listed in
   `config/auto-deploy-apps.txt` whose inputs changed. Other apps deploy by
   hand: `sudo scripts/deploy <app>`.

### Deploy button

Actions → Deploy → Run workflow (on `master`). The **plan** job lists the
commits, apps and image changes since the deployment baseline. The **apply**
job waits for approval in the `production` environment, then connects to
Core over Tailscale, fast-forwards to exactly the approved commit, and
reconciles the auto-deploy apps. qbittorrent and stirling-pdf still deploy by
hand.

`scripts/update` is then the only thing that moves Core's checkout. It writes
the range to `/srv/homelab/runtime/git-pull-reconcile-pending` before the
fast-forward and clears it only after reconcile succeeds, so pressing the button
again after a failure retries that range. It refuses to run while
`homelab-git-pull.timer` is active.

Cutover from the timer (once, on Core):

1. Run `sudo systemctl disable --now homelab-git-pull.timer`. Wait for any
   running `homelab-git-pull.service` tick to finish before moving the checkout.
2. Verify the last successfully deployed commit and record its full SHA.
   Core's checkout may be ahead of that commit. If Core needs `scripts/update`,
   fast-forward the checkout once as its owner to the reviewed commit that
   adds it. Keep the verified deployed SHA as the baseline.
3. Enter that SHA in **baseline** when running the button until the first
   button deploy succeeds. Subsequent runs use the last successful button
   deployment. Core also picks up ranges left pending by the timer or a
   previous button run, which may extend the planned range.

To deploy without GitHub, run `sudo -n -u <checkout owner> scripts/update
<sha> <last known deployed sha>` on Core. Finish any pending button
deployment before re-enabling the timer.

Data safety comes from the nightly Kopia snapshots to Nexus and restore tests,
not from deploys. Before a risky merge, run `scripts/backup run` by hand.

## Layout

| Path | What it holds |
| --- | --- |
| `apps/<app>/` | `compose.yaml`, config and `APP.md` (the app's contract) |
| `config/` | App rosters: managed, auto-deploy, stateful, retired; dashboard/monitor intent; Kopia vault sources |
| `hosts/core/` | Firewall, Samba, Docker, apt sources, Tailscale services, systemd units |
| `hosts/nexus/kopia-server-start` | Starts the Kopia repository server on Nexus |
| `backups/` | Backup and restore payloads, restore runbooks and drill records |
| `scripts/` | `deploy`, `update`, `reconcile`, `status`, `stop`, `rollback`, `diff`, `serve`, `new`, `retire`, `backup`, `seed-kuma`, `test` |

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
