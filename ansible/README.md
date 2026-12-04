# Ansible trial: Nexus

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

## Pre-checks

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

## What a run does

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
