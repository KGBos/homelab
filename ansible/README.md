# Ansible

## Core: system settings

[`core.yml`](core.yml) installs the files in [`hosts/core/`](../hosts/core/):
the Docker and Tailscale apt signing keys, the package update settings and
the host programs listed in `packages.txt`, the `/srv/homelab` folder layout,
systemd units and overrides, the drive temperature watchdog script, the two
storage mounts, Docker and Samba settings.
It runs from another computer over SSH. `I` is the private inventory.

```sh
I=<private-checkout>/ansible/inventory/core.yml
ansible-playbook -i "$I" ansible/core.yml --check --diff   # shows, changes nothing
ansible-playbook -i "$I" ansible/core.yml                  # only after approval
```

- Public files use the stand-in account `operator`. The playbook writes
  `core_operator` from the inventory instead, so do not copy those files by hand.
  The name identifies both the account and its primary group. The playbook
  checks UID and GID 1000 first, creates whichever records are absent, and
  stops on a conflicting identity. A matching existing account is left alone.
- Establish working SSH and root escalation before running the playbook.
  [Recovery step 2](../backups/RESTORE.md#2-rebuild-the-host) creates the operator
  during Debian setup. If the account is still absent, Ansible needs an already
  authorized connection under a different account that can become root.
  For a blank Debian rehearsal that exercises account creation, that login must
  leave both UID and GID 1000 free. Before the first run, check that
  `getent passwd 1000` and `getent group 1000` report no entry. If either ID
  is in use, stop and correct the rehearsal setup without renumbering accounts.
  This step provisions the local identity only. It sets no password, SSH key,
  or elevated access.
- If account creation fails while creating the home directory, check the
  operator's record with `getent passwd <operator>` and its primary group with
  `getent group <operator>`. Use the home path in the account record. If both
  records match the intended name and IDs and only the home is missing, fix
  the original storage or permission problem before retrying. On the approved
  rehearsal host, verify the expected filesystem is mounted, the parent is
  root-controlled, and the home path is absent, including any symlink. Then
  create the empty home as root with
  `install -d -m 0700 -o 1000 -g 1000 -- <home-path>`, substituting the
  verified path. If an existing path has unexpected ownership or contents,
  stop and inspect it before making any changes. Verify the home is a real
  directory owned by 1000:1000 before rerunning the play. The play leaves a
  matching account alone and will skip home creation on retry.
- It reloads systemd but restarts and enables nothing. A changed long-running
  service, Docker or Samba keeps its old settings until it is restarted.
- Replaced unit, Docker and Samba files are kept beside the new ones, ending in `~`.
- The host packages are installed present-only from
  [`hosts/core/packages.txt`](../hosts/core/packages.txt), after the signing
  keys and shop addresses. Service activation and firewall rules stay separate.
- The `/srv/homelab` folders are created directories-and-modes only, from the
  path contract in [`backups/RESTORE.md`](../backups/RESTORE.md) plus the
  `site` folder from [`hosts/core/README.md`](../hosts/core/README.md).
- The `/srv/vault` and `/srv/data` lines in `/etc/fstab` are written here. The
  run mounts nothing; the new wait applies from the next boot.
- Not covered: firewall rules and secrets (including the contents of
  `/srv/homelab/site` and `/srv/homelab/secrets`). Files that leave Git stay
  on Core unless `core.yml` names them in "Remove what Git no longer
  installs".

## Core: apps

[`apps.yml`](apps.yml) deploys apps from Core's checkout of `master`. Merging
changes only the checkout; an app changes when someone runs this afterwards:

```sh
ansible-playbook -i "$I" ansible/apps.yml -e apps=all --check   # what is merged but not deployed?
ansible-playbook -i "$I" ansible/apps.yml -e apps=mealie,homebox --check --diff
ansible-playbook -i "$I" ansible/apps.yml -e apps=mealie,homebox   # only after approval
```

- Needs the `community.docker` collection, which the full `ansible` package includes.
- The preview lists the app's files that changed since its last deployment, and
  whether containers would be replaced. It does not run the app's own
  `operations/preflight` check, so a missing disk or secret shows up in the real run.
- It stops if this computer and Core are on different commits, or if files were
  edited on Core.
- It takes no backup. Before a risky update, run `scripts/backup run` on Core.
- Do not run `apps=all` without `--check` except on a rebuilt Core. It would also
  start Prometheus, which has never been deployed.
- To undo an update, revert its PR and run this again. That does not undo a
  database upgrade; see [`RESTORE.md`](../backups/RESTORE.md).

### Adding or removing an app

To add one, copy the folder of a similar app, fill in its `APP.md`, and list it
in `config/managed-apps.txt`. A web address also needs a row in `services.tsv`.

To remove one, stop it on Core while its files are still there. Its data stays:

```sh
cd /srv/homelab/infra/apps/<app> && sudo docker compose down
sudo tailscale serve drain svc:<app> && sudo tailscale serve clear svc:<app>
```

Then delete its folder and rows in a PR, and add it to `config/retired-apps.txt`
so the nightly backup does not fail on it.

## Core: Tailscale services

[`tailscale.yml`](tailscale.yml) makes Core offer the named services in
[`services.tsv`](../hosts/core/tailscale/services.tsv):

```sh
ansible-playbook -i "$I" ansible/tailscale.yml --check   # shows, changes nothing
ansible-playbook -i "$I" ansible/tailscale.yml           # only after approval
```

- A new name must also be defined and approved in the Tailscale admin console:
  port `tcp:443`, tags `tag:homelab-service` and `tag:app`. Until then the run
  fails at its last check.
- Pointing a service at another port can drop its open connections.
- It lists services that Core offers but Git does not, and leaves them alone.
  To remove one, see [Adding or removing an app](#adding-or-removing-an-app).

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
