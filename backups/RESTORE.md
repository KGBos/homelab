# Core recovery runbook

Ordered path from a dead or rebuilt Core back to a serving Core. Read
[README.md](./README.md) for what the backup contains and why; this file is what
you follow when Core is gone.

**Recovery order is not optional.** Secrets before applications, because every
app refuses to start without its environment file. Repository before host units,
because the units are installed from the worktree. Database container before
`pg_restore`, because the dumps restore into a live server.

## Before you start

| Requirement | Where it comes from |
| --- | --- |
| An age **private** identity | Recovery location A (Apple Passwords) or B (offline). Core holds public recipients only — see [Decision 0004](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0004-age-secret-recovery.md). |
| The local backup stamp | Off-host replication to `remote-m1` is retired ([Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)); stamps live on Core under `/srv/homelab/backups`. `kopia-core-snapshot` also stages the newest stamp's recovery set (dumps, `secrets.tar.age`, Git bundle, `host-config/`, metadata) to the Nexus Kopia repository — see [below](#recover-the-stamp-recovery-set-from-nexus-kopia). That restore is undrilled, and Nexus is in the same building, so do not count on it until a drill passes. |
| A Tailscale auth key | Tailscale admin console. Needed to rejoin the tailnet as `core`. |
| Debian 13 install media | Core's OS. See [HOST-INVENTORY.md](https://github.com/KGBos/homelab-infra/blob/master/docs/HOST-INVENTORY.md) for addressing. |

Work from a second machine (normally Nexus) until Core can serve. Do this from a
terminal you can leave open: several steps are slow.

> **Media stack retired 2026-09-21**
> ([decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)). New stamps no
> longer contain the retired composite `qbittorrent-config.tar.gz`,
> `servarr-apps.tar.gz`, or `decypharr-state.*`, and the live Servarr stack and
> its `homelab-servarr*` units no longer exist on Core. Historical stamps may
> still hold those artifacts; see the retired-media note in step 6. The
> standalone `qbittorrent` seeding app added the same day is current and is
> snapshotted as `qbittorrent-state.tar.gz`.

## What you cannot recover from a stamp

Be honest about this before promising a restore:

- **Immich originals.** They are not stored in the small-state stamp. The
  intended recovery source is the Kopia repository/server on Nexus, reached by
  the Core-side client/execution path after that design is implemented and
  verified. It is planned, not a validated restore procedure. The 2026-08-29
  audit recorded the Restic repository as missing; the tracked Restic helper
  and historical drill are not evidence of current Immich media recoverability.
- **Media library and torrent payloads.** Core `/srv/data` holds the preserved
  payload of the retired Servarr stack ([Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)).
  These payloads are not contained in the small-state stamp. The former
  Nexus/Helix SMB path is historical migration and rollback context, not the
  current authority.
- **Generated virtualenvs.** Deliberately excluded. `apps/ai-routing/deploy.sh`
  rebuilds them.
- **Tailscale Serve configuration.** Serve is per-host state, not file state.
  `host-config/tailscale-serve.json` in the stamp is a *reference copy* to
  reconstruct from, not something you can restore in place.
- **The Beszel agent credential pair.** `/etc/beszel-agent/{key,token}`
  (`root:beszel 0640`) is host state outside `/srv/homelab/secrets`, so
  `secrets.tar.age` never captures it and no stamp mode is restored onto those
  paths. The Hub's own database does come back in step 6, so a rebuild that
  skips the pair leaves the restored `core` record reporting nothing; re-enrol
  the agent in [step 7](#re-enrol-the-core-beszel-agent). See
  [platform/secrets-inventory.md](https://github.com/KGBos/homelab-infra/blob/master/platform/secrets-inventory.md).

## 1. Obtain and verify a stamp

Off-host replication is retired ([Decision 0006](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0006-retire-off-host-backup.md)),
so there is no copy on `remote-m1`. New stamps live on Core under
`/srv/data/homelab/backups/automated`; stamps taken before 2026-11-16 remain
under `/srv/homelab/backups/automated` until retention prunes them, and both
are valid restore sources. If Core's storage survived, mount it on the recovery
machine; otherwise recover a stamp copied elsewhere before the failure.
Without a stamp, small-state cannot be restored.

Stamps are `YYYYmmdd-HHMMSS` directories. Take the newest that contains
`secrets.tar.age`. Skip `automated/failed/` — those are quarantined incomplete
runs. `scripts/backup verify` already ignores them.

```bash
# On the recovery machine, with Core's backup storage available
STAMP=/path/to/automated/<chosen stamp>
cd "$STAMP" && sha256sum -c SHA256SUMS && cat MANIFEST.txt
```

`sha256sum -c` must report OK for every line. A stamp that fails here is not a
restore candidate — go back one stamp.

Confirm the secrets archive is encrypted to the number of recipients you expect
before you rely on it:

```bash
head -c 3000 secrets.tar.age | strings | grep -c X25519   # expect 2
```

### Recover the stamp recovery set from Nexus Kopia

If Core's local stamps are lost, list the Kopia snapshots (`--all`, because a
rebuilt host is not the `operator@core` identity that wrote them) and pick the newest
whose source is `operator@core:/srv/homelab/backups/kopia-core-latest`. Restore it
into a directory that does not exist yet (Kopia creates it), then verify the
recovered stamp files before using them:

```bash
KOPIA=/usr/bin/kopia
CFG=/path/to/authorized/repository.config
RECOVERY_DIR=/path/to/empty/recovered-stamp
"$KOPIA" --config-file="$CFG" snapshot list --all
"$KOPIA" --config-file="$CFG" snapshot restore <snapshot-id> "$RECOVERY_DIR"
(cd "$RECOVERY_DIR" && sha256sum --check --strict --ignore-missing SHA256SUMS)
```

The snapshot source contains every database copy in the stamp, including the
per-app SQLite copies in subdirectories (`vaultwarden/db.sqlite3`,
`uptime-kuma/kuma.db`, `actual-budget/…`, `homebox/`, `mealie/`,
`speedtest-tracker/`), plus the stamp recovery metadata, encrypted secrets, Git
bundle, host-config snapshot, and deployment metadata when present. App
archives other than database copies are not in this source; appdata must be
recovered from the separate `/srv/homelab/appdata` snapshot. Snapshots taken
before 2026-12-01 hold only the top-level dumps; for those, the per-app SQLite
files exist off-site only as live copies inside the appdata snapshot.

Vaultwarden was restored from the Nexus appdata snapshot on 2026-11-30 (see
[DRILLS.md](./DRILLS.md)); the full stamp-set restore from Nexus remains
undrilled.

## 2. Rebuild the host

1. Install Debian 13. Hostname `core`, user `operator`, static lease (address in HOST-INVENTORY.md).
2. Install host capabilities from `hosts/core/packages.txt` (recovered in step
   4; keep a copy from Git if you have one). Docker Engine and Tailscale come
   from vendor repositories, not plain `apt install`.
3. Join the tailnet and confirm MagicDNS resolves `core`.
4. Create the path contract with restrictive modes:

```bash
sudo install -d -m 0755 /srv/homelab
sudo install -d -m 0750 /srv/homelab/{appdata,backups,cache,scratch,runtime}
sudo install -d -m 0700 /srv/homelab/secrets
```

## 3. Restore secrets first

Nothing else will start without this.

```bash
age -d -i <age-identity-file> -o secrets.tar "$STAMP/secrets.tar.age"
sudo tar -C /srv/homelab -xf secrets.tar
sudo chown -R root:root /srv/homelab/secrets
sudo chmod 700 /srv/homelab/secrets
sudo find /srv/homelab/secrets -type f -exec chmod 600 {} +
shred -u secrets.tar
```

Then check the inventory in
[platform/secrets-inventory.md](https://github.com/KGBos/homelab-infra/blob/master/platform/secrets-inventory.md) — every path
listed there must exist before you deploy. Note that the archive deliberately
excludes `secrets/backup/age-identity.txt`: the recovery key is never inside the
thing it decrypts.

## 4. Restore the repository

The stamp carries a full Git bundle, so the repository is recoverable without
GitHub or Nexus.

```bash
git clone --branch master "$STAMP/homelab-infra.bundle" /srv/homelab/infra
cd /srv/homelab/infra
git remote add origin https://github.com/KGBos/homelab-infra.git
git remote add nexus <user>@nexus.tailnet.example:lab/homelab
git fetch origin && git status -sb    # if GitHub is reachable, pick up newer commits
```

The bundle is only as current as the backup. If GitHub is reachable it will
usually be ahead — prefer it, then confirm `git log` matches what you expect.

Run the tooling straight from the checkout (`scripts/*`); there is no CLI to
install.

## 5. Restore host configuration

Install units from the **worktree**, not from the stamp — the worktree is the
desired state and the stamp is evidence.

```bash
cd /srv/homelab/infra
sudo install -m 0644 hosts/core/systemd/*.service hosts/core/systemd/*.timer \
  /etc/systemd/system/
sudo mkdir -p /etc/systemd/system/docker.service.d
sudo install -m 0644 hosts/core/systemd/docker.service.d/override.conf \
  /etc/systemd/system/docker.service.d/override.conf
sudo chmod 0755 hosts/core/systemd/homelab-git-pull \
  hosts/core/systemd/homelab-backup-onfailure \
  hosts/core/systemd/homelab-backup-freshness
sudo install -m 0644 hosts/core/docker/daemon.json /etc/docker/daemon.json
sudo systemctl daemon-reload
sudo systemctl restart docker
```

Apply the firewall from [hosts/core/firewall/README.md](../hosts/core/firewall/README.md),
then enable timers:

```bash
sudo systemctl enable --now homelab-backup.timer core-wol.timer
```

`beszel-agent.service` is installed by the glob above but is not enabled in this
step. It reads `/etc/beszel-agent/{key,token}`, which lives outside
`/srv/homelab/secrets` and is therefore not in the stamp, so it is re-enrolled in
[step 7](#re-enrol-the-core-beszel-agent) once the Hub is serving rather than
here.

Compare against the stamp's `host-config/systemd/` to catch anything the
worktree is missing. A `WARN unit tracked in Git but not installed` line in the
backup log means the reverse drift.

Restore deployment metadata so `scripts/status`, `scripts/diff`, and `scripts/rollback` have a
baseline to compare against:

```bash
sudo tar -C /srv/homelab -xzf "$STAMP/deployment-metadata.tar.gz"
```

## 6. Restore application state

Restore state **before** first deploy where the app owns a database, so the app
does not initialize an empty schema and then fight the restore.

### SQLite and file blobs

```bash
sudo install -d -m 0750 -o operator -g operator /srv/homelab/appdata/{open-webui,beszel,uptime-kuma,vaultwarden,homebox,homebox-companion,pihole,speedtest-tracker}
sudo install -d -m 0750 -o root -g root /srv/homelab/appdata/{home-assistant,mealie,9router}
sudo install -m 0640 -o operator -g operator "$STAMP/open-webui.db"   /srv/homelab/appdata/open-webui/webui.db
sudo install -m 0640 -o operator -g operator "$STAMP/beszel-data.db"  /srv/homelab/appdata/beszel/data.db
sudo install -m 0640 -o operator -g operator "$STAMP/uptime-kuma/kuma.db" /srv/homelab/appdata/uptime-kuma/kuma.db
sudo tar -C /srv/homelab/appdata/uptime-kuma -xzf "$STAMP/uptime-kuma-files.tar.gz"
sudo install -m 0640 -o root -g root "$STAMP/vaultwarden/db.sqlite3" /srv/homelab/appdata/vaultwarden/db.sqlite3
sudo tar -C /srv/homelab/appdata/vaultwarden -xzf "$STAMP/vaultwarden-files.tar.gz"
sudo install -m 0640 -o root -g root "$STAMP/homebox/homebox.db" /srv/homelab/appdata/homebox/homebox.db
sudo tar -C /srv/homelab/appdata/homebox -xzf "$STAMP/homebox-files.tar.gz"
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/homebox-companion.tar.gz"
sudo install -m 0640 -o root -g root "$STAMP/home-assistant-v2.db" /srv/homelab/appdata/home-assistant/home-assistant_v2.db
sudo tar -C /srv/homelab/appdata/home-assistant -xzf "$STAMP/home-assistant-config.tar.gz"
sudo install -m 0640 -o root -g root "$STAMP/mealie/mealie.db" /srv/homelab/appdata/mealie/mealie.db
sudo tar -C /srv/homelab/appdata/mealie -xzf "$STAMP/mealie-appdata.tar.gz"
sudo install -m 0640 -o operator -g operator "$STAMP/speedtest-tracker/database.sqlite" /srv/homelab/appdata/speedtest-tracker/database.sqlite
sudo tar -C /srv/homelab/appdata/speedtest-tracker -xzf "$STAMP/speedtest-tracker-appdata.tar.gz"
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/pihole-appdata.tar.gz"
sudo install -d -m 0750 -o operator -g operator /srv/homelab/appdata/paperless
sudo tar -C /srv/homelab/appdata/paperless -xzf "$STAMP/paperless-files.tar.gz"
sudo install -d -m 0750 -o operator -g operator /srv/homelab/appdata/paperclip
sudo tar -C /srv/homelab/appdata/paperclip -xzf "$STAMP/paperclip-files.tar.gz"
sudo install -d -m 0750 -o 1000 -g 1000 /srv/homelab/appdata/paperclip/data
sudo chown -R -P 1000:1000 /srv/homelab/appdata/paperclip/data
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/upsnap-appdata.tar.gz"
sudo rsync -a "$STAMP/actual-budget/" /srv/homelab/appdata/actual-budget/
sudo install -d -m 0750 /srv/homelab/appdata/dograh/minio
sudo tar -C /srv/homelab/appdata/dograh/minio -xzf "$STAMP/dograh-minio.tar.gz"
sudo test -d /srv/homelab/appdata/servarr/qbittorrent   # preserved source; only needed if never materialized
sudo rm -f /srv/homelab/appdata/qbittorrent             # legacy symlink only; never its target
sudo install -d -m 0750 -o operator -g operator /srv/homelab/appdata/qbittorrent
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/qbittorrent-state.tar.gz"
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/9router-appdata.tar.gz"
sudo install -d -m 0750 -o 10001 -g 10001 /srv/homelab/appdata/openhands
sudo tar -C /srv/homelab/appdata -xzf "$STAMP/openhands-config.tar.gz"
sudo chown -R 10001:10001 /srv/homelab/appdata/openhands
```


Verify each SQLite file before trusting it:

```bash
sqlite3 /srv/homelab/appdata/open-webui/webui.db 'PRAGMA integrity_check;'   # expect ok
```

`qbittorrent-state.tar.gz` restores the standalone seeding app's config and
`BT_backup` resume data. It contains private-tracker passkeys, so keep it and
the restored appdata root-readable. The `/srv/data` seeding payload is not in
the stamp and must survive separately. If `/srv/homelab/appdata/qbittorrent` is
still the legacy symlink to `servarr/qbittorrent`, remove the link first
(`rm -f` removes only the link, never its target) so the extraction writes the
real directory instead of the preserved servarr tree; `install -d` keeps an
existing symlink, it does not replace it. If the path is already a real
directory, move it aside (`mv … .restore-<ts>`) rather than deleting it. See
[apps/qbittorrent/APP.md](../apps/qbittorrent/APP.md).

`9router-appdata.tar.gz` restores the 9Router provider credentials, routing
aliases, and settings stored in the appdata SQLite database
(`db/data.sqlite`, plus any `storage/` content). Those values live only in
appdata, so this archive is the only recovery material for a rebuilt 9Router —
treat it as credential-bearing and keep it and the restored appdata
root-readable. Verify the restored database with
`sqlite3 /srv/homelab/appdata/9router/db/data.sqlite 'PRAGMA integrity_check;'`
(expect `ok`). See [apps/9router/RETIREMENT.md](https://github.com/KGBos/homelab-infra/blob/master/apps/9router/RETIREMENT.md).

`pihole-appdata.tar.gz` restores the Pi-hole appdata tree (`pihole.toml`,
`dnsmasq.d/`, the databases, and the gravity/config/migration backup
directories) and extracts straight into `/srv/homelab/appdata`. FTL keeps
`pihole-FTL.db` in WAL mode and writes it continuously, so the archive does not
hold the raw live files: every top-level database (`gravity.db`,
`gravity_old.db`, `pihole-FTL.db`, …) is stored as one consistent, non-empty
copy taken with SQLite's online backup API and checked with
`PRAGMA quick_check`, and raw `*.db` files and their `-wal`/`-shm` sidecars are
excluded at every depth. `pihole/gravity.db` and `pihole/pihole-FTL.db` are
mandatory members — a stamp without either does not verify — while
`gravity_old.db` is archived only when present. Verify the restored databases
before starting the container:

```bash
sqlite3 /srv/homelab/appdata/pihole/pihole-FTL.db 'PRAGMA integrity_check;'   # expect ok
sqlite3 /srv/homelab/appdata/pihole/gravity.db 'PRAGMA integrity_check;'      # expect ok
```

See [apps/pihole/APP.md](../apps/pihole/APP.md).

`openhands-config.tar.gz` restores the OpenHands agent state
(`/home/openhands/.openhands`): the agent-server settings, the
`agent-canvas/secret-key.txt` encryption key that makes the stored model
credentials readable, the `agent-canvas/api-key.txt` session key, conversation
history and bash events, `storage/`, `workspaces/`, and the automation SQLite
database. The `-config` name follows the issue that created the app: this one
artifact archives that entire state tree, not a config subset. The archive is
credential-bearing and must be kept root-readable.

The container runs as `openhands` (UID/GID `10001`), so the restored tree must
end up owned by `10001:10001` (the `chown -R` above); a root-owned appdata tree
makes the app start but fail to persist settings. Verify the restored database
with
`sqlite3 /srv/homelab/appdata/openhands/automation/automations.db 'PRAGMA integrity_check;'`
(expect `ok`) before starting the app.

`/home/operator/projects` (`/projects` in the container) is **not** in the stamp:
it is external user data that must survive separately. After a rebuild, restore
or re-clone it and confirm UID `10001` can read and write it, otherwise the
agent starts but cannot edit code. See
[apps/openhands/RETIREMENT.md](https://github.com/KGBos/homelab-infra/blob/master/apps/openhands/RETIREMENT.md).

### Retired media-stack artifacts

The Core Servarr and Decypharr stack retired 2026-09-21
([Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)). A historical
stamp created before that date may still contain `decypharr-state.tar.age`,
`decypharr-state.manifest`, `qbittorrent-config.tar.gz`, and
`servarr-apps.tar.gz`. These are no longer produced, and no in-tree restore
path is supported for them. Reconstruct any procedure from Git history and
the preserved contracts
([`apps/servarr/RETIREMENT.md`](https://github.com/KGBos/homelab-infra/blob/master/apps/servarr/RETIREMENT.md),
[`apps/decypharr/RETIREMENT.md`](https://github.com/KGBos/homelab-infra/blob/master/apps/decypharr/RETIREMENT.md)).
Appdata, secrets, and backups are preserved pending a separate disposition
approval.

The standalone `qbittorrent` seeding app (issue
[#189](https://github.com/KGBos/homelab-infra/issues/189)) is **not** part of
that retirement. Its current artifact is `qbittorrent-state.tar.gz`, restored
in the file-blobs step above; the retired composite `qbittorrent-config.tar.gz`
is a different, historical artifact.

### PostgreSQL

PostgreSQL databases are restored into their own running container. Start the app
first so the server exists, then restore, then restart the app.

| App | Compose project / service | User | Database | Dump |
| --- | --- | --- | --- | --- |
| Immich | `immich` / `database` | `postgres` | `immich` | `immich-postgres.dump` |
| ai-routing | `ai-routing` / `litellm-db` | `litellm` | `litellmdb` | `litellm-postgres.dump` |
| Dograh | `dograh` / `postgres` | `postgres` | `postgres` | `dograh-postgres.dump` |
| Paperless | `paperless` / `db` | `paperless` | `paperless` | `paperless-postgres.dump` |
| Paperclip | `paperclip` / `db` | `paperclip` | `paperclip` | `paperclip-postgres.dump` |
| Photos | `photos` / `database` | `postgres` | `photos` | `photos-postgres.dump` |
| Documenso | `documenso` / `db` | `documenso` | `documenso` | `documenso-postgres.dump` |

```bash
scripts/deploy immich                     # creates an empty database
CID=$(sudo docker ps -q \
  --filter label=com.docker.compose.project=immich \
  --filter label=com.docker.compose.service=database)
sudo docker exec -i "$CID" pg_restore -U postgres -d immich --clean --if-exists \
  < "$STAMP/immich-postgres.dump"
scripts/deploy immich                     # restart against restored data
```

Repeat for `ai-routing`, `dograh`, `paperless`, `paperclip`, `photos`, and `documenso` with the row values above. Each dump has a
`.image` sidecar recording the exact database image used at backup time; restore
with that image if the current pin has moved.

## 7. Deploy and re-advertise

```bash
scripts/deploy --all
scripts/status --ps
```

Serve configuration is per-host and does not come back with the files. From
another computer, add every row in
[services.tsv](../hosts/core/tailscale/services.tsv), then confirm in the admin
console that the tailnet approved this host
([how](../ansible/README.md#core-tailscale-services)):

```bash
ansible-playbook -i "$I" ansible/tailscale.yml --check
ansible-playbook -i "$I" ansible/tailscale.yml
```

Follow the [Tailscale Services rules](https://github.com/KGBos/homelab-infra/blob/master/docs/agents/operations.md#tailscale-services).
Service definition, host advertisement, approval, and end-to-end reachability are
separate states. Dograh needs a
second `--set-path=/api/v1` endpoint; see
[apps/dograh/RETIREMENT.md](https://github.com/KGBos/homelab-infra/blob/master/apps/dograh/RETIREMENT.md).

### Re-enrol the Core Beszel agent

No step above creates `/etc/beszel-agent/{key,token}`, so a rebuilt Core comes
up with `beszel-agent.service` installed but with no credential to authenticate
with. The Hub is serving after `scripts/deploy --all`, and its database and
`beszel.env` came back in steps 6 and 3, so the `core` system record already
exists and only the agent's pair is missing.

The Hub provides the public `KEY` the agent encrypts metrics with and the
`TOKEN` it authenticates with, either as the key/token pair the **Add System**
dialog shows or as the universal token under **Settings → Tokens &
Fingerprints**. The token is the secret; the key is public. Install the agent
binary from the official [manual binary instructions](https://beszel.dev/guide/agent-installation#2-manual-download-and-start-linux-freebsd-others)
and [GitHub release assets](https://github.com/henrygd/beszel/releases),
checking the asset against that release's published checksums. Do not run the
upstream `install-agent.sh`: it adds `beszel` to the `docker` group. The steps
below create the dedicated account and `disk` membership without Docker access,
and leave the repository-managed hardened systemd unit from step 5 in place.

Choose a stable release version from the release page and run this block as the
ordinary recovery user. It is safe to repeat: it converges the account, binary,
credential ownership, and service state to the contracts below.

```bash
set -eu
umask 077
stage_dir=$(mktemp -d "${TMPDIR:-/tmp}/beszel-restore.XXXXXXXX")
cleanup() {
  rm -rf -- "$stage_dir"
  unset HUB_KEY HUB_TOKEN
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

read -rp 'Beszel release version (without v): ' BESZEL_VERSION
if [[ ! "$BESZEL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo 'Use a stable version such as 0.21.0.' >&2
  exit 1
fi
case "$(uname -m)" in
  x86_64) release_arch=amd64; asset_suffix=_glibc ;;
  aarch64) release_arch=arm64; asset_suffix= ;;
  armv6l|armv7l) release_arch=arm; asset_suffix= ;;
  *) echo "Unsupported Core architecture: $(uname -m)" >&2; exit 1 ;;
esac
archive="beszel-agent_linux_${release_arch}${asset_suffix}.tar.gz"
release_url="https://github.com/henrygd/beszel/releases/download/v${BESZEL_VERSION}"
curl -fsSL "$release_url/beszel_${BESZEL_VERSION}_checksums.txt" -o "$stage_dir/checksums.txt"
checksum=$(awk -v name="$archive" '$2 == name { print $1 }' "$stage_dir/checksums.txt")
if [[ ! "$checksum" =~ ^[[:xdigit:]]{64}$ ]]; then
  echo "No valid published checksum found for $archive." >&2
  exit 1
fi
curl -fsSL "$release_url/$archive" -o "$stage_dir/$archive"
printf '%s  %s\n' "$checksum" "$stage_dir/$archive" | sha256sum --check --status -
tar -tzf "$stage_dir/$archive" > "$stage_dir/archive-files.txt"
grep -Fxq beszel-agent "$stage_dir/archive-files.txt"
tar -xzf "$stage_dir/$archive" -C "$stage_dir" beszel-agent
test -s "$stage_dir/beszel-agent"
sudo install -d -m 0755 -o root -g root /opt/beszel-agent
sudo install -m 0755 -o root -g root "$stage_dir/beszel-agent" /opt/beszel-agent/beszel-agent

getent group beszel >/dev/null || sudo groupadd --system beszel
if getent passwd beszel >/dev/null; then
  sudo usermod --gid beszel --home /nonexistent --shell /usr/sbin/nologin beszel
else
  sudo useradd --system --gid beszel --home-dir /nonexistent --no-create-home \
    --shell /usr/sbin/nologin beszel
fi
getent group disk >/dev/null || { echo 'Required system group disk is missing.' >&2; exit 1; }
sudo usermod --append --groups disk beszel
if id -nG beszel | tr ' ' '\n' | grep -Fxq docker; then
  sudo gpasswd --delete beszel docker
fi
if id -nG beszel | tr ' ' '\n' | grep -Fxq docker; then
  echo 'Refusing to start Beszel while beszel belongs to docker.' >&2
  exit 1
fi

read -rsp 'Hub public key: ' HUB_KEY; echo
read -rsp 'Hub token:      ' HUB_TOKEN; echo
printf '%s\n' "$HUB_KEY" > "$stage_dir/key"
printf '%s\n' "$HUB_TOKEN" > "$stage_dir/token"
sudo install -d -m 0750 -o root -g beszel /etc/beszel-agent
sudo install -m 0640 -o root -g beszel "$stage_dir/key" /etc/beszel-agent/key
sudo install -m 0640 -o root -g beszel "$stage_dir/token" /etc/beszel-agent/token
rm -f -- "$stage_dir/key" "$stage_dir/token"
unset HUB_KEY HUB_TOKEN
sudo systemctl daemon-reload
sudo systemctl enable --now beszel-agent.service
sudo systemctl restart beszel-agent.service
```

The archive is checked against the checksum file published beside that exact
release asset before extraction. The private temporary directory is unique per
run, mode `0700` under `umask 077`, and removed by the exit trap; the staged key
and token are removed immediately after installation. The account uses
`beszel` as its primary group and has `disk` as a supplementary group, but is
kept out of `docker`; it reaches Docker only through the GET-only socket proxy
at `127.0.0.1:2376`. The unit reads `/etc/beszel-agent/{key,token}`, installed
as `root:beszel 0640`. Confirm the Hub shows `core` at `<core-lan-ip>` with fresh
telemetry, and that it appears once; the restored database already carried
that record. See [apps/beszel/APP.md](../apps/beszel/APP.md).

## 8. Acceptance

The restore is not done because containers are running.

1. `scripts/status` — every managed app `HEALTHY`, `CONFIG` `MATCH`.
2. `ansible/tailscale.yml --check` changes nothing, and each web service in
   `services.tsv` opens at `https://<name>.<tailnet>/`.
3. `scripts/reconcile --prune` — no stale or unmanaged resources (read-only preview).
4. Each app's `verify:` command from its `APP.md` contract block passes.
5. Log in to Open WebUI and Immich as a real user and confirm your own data is
   present — account and history counts, not just an HTTP 200.
6. `sudo systemctl list-timers 'homelab*'` — backup and mirror timers armed.
7. Run one backup and verify it, so the rebuilt host is protected:
   `scripts/backup run && scripts/backup verify`.
8. The Core Beszel agent reports in: the Hub lists `core` at `<core-lan-ip>` with
   fresh telemetry. `/etc/beszel-agent/{key,token}` is the one credential the
   stamp cannot carry, so an agent left unenrolled is the silent failure this
   step exists to catch ([step 7](#re-enrol-the-core-beszel-agent)).
9. Record the outcome in [DRILLS.md](./DRILLS.md).

## Partial recovery

Most incidents are not a dead host.

| Situation | Action |
| --- | --- |
| One app's data is corrupt | Restore only that app's section from step 6. No host rebuild. |
| One Arr / companion DB is corrupt | Retired with the media stack ([Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)); no in-tree restore path. Reconstruct from Git history and the tombstones if ever needed. |
| A bad deploy | `scripts/rollback <app> --to <commit>`; `scripts/diff <app>` first to see what moved. |
| A config change you have not deployed | `scripts/diff` shows worktree versus last deployed snapshot. |
| Secrets lost but host healthy | Step 3 only, then `scripts/deploy --all`. |
| Verifying backups without touching production | `scripts/backup verify`, `scripts/backup restore-test <app>`, and `verify-backup.sh --restore-postgres`, which use fresh SQLite targets or throwaway, network-isolated PostgreSQL containers. |
