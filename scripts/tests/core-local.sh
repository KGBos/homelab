#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

if [[ -z "${HL_MUTATOR_LOCK:-}" ]]; then
  _CORE_LOCAL_TMP="$(mktemp -d)"
  export HL_MUTATOR_LOCK="$_CORE_LOCAL_TMP/hl-mutator.lock"
fi

for script in deploy stop status diff rollback backup reconcile retire serve new seed-kuma; do
  bash -n "$ROOT/scripts/$script"
done
bash -n "$ROOT/backups/restore-test.sh"
bash -n "$ROOT/backups/homelab-kopia-backup.sh"
bash -n "$ROOT/hosts/nexus/kopia-server-start"
[[ -x "$ROOT/hosts/nexus/kopia-server-start" ]]
grep -Fq 'readonly CACHE_DIRECTORY=' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq 'Kopia server environment must be mode 600' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq 'Kopia TLS key must be mode 600' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq 'KOPIA_PASSWORD must be set' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq 'KOPIA_SERVER_PASSWORD must be set' "$ROOT/hosts/nexus/kopia-server-start"
! grep -Fq -- '--password=' "$ROOT/hosts/nexus/kopia-server-start" || { echo "core-local.sh:22: forbidden match present" >&2; exit 1; }
! grep -Fq -- '--server-password=' "$ROOT/hosts/nexus/kopia-server-start" || { echo "core-local.sh:23: forbidden match present" >&2; exit 1; }
grep -Fq -- '--config-file="${HOME}/Library/Application Support/kopia/repository.config"' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq -- '--cache-directory="${CACHE_DIRECTORY}"' "$ROOT/hosts/nexus/kopia-server-start"
# Core reaches this server over the tailnet, so it must bind the tailnet
# address. A loopback (127.0.0.1) bind looks healthy on Nexus and silently
# breaks every Core snapshot; the preflight refuses to start without a
# tailnet address for the same reason.
grep -Fq -- '--address="https://${TAILSCALE_IPV4}:51516"' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq 'Tailscale IPv4 address is unavailable' "$ROOT/hosts/nexus/kopia-server-start"
! grep -Eq -- '--address=https://(127\.0\.0\.1|localhost)' "$ROOT/hosts/nexus/kopia-server-start" || { echo "core-local.sh:32: forbidden match present" >&2; exit 1; }
grep -Fq -- '--tls-cert-file="${CERT_FILE}"' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq -- '--tls-key-file="${KEY_FILE}"' "$ROOT/hosts/nexus/kopia-server-start"
grep -Fq -- '--server-username="${KOPIA_SERVER_USERNAME:-$(id -un)}"' "$ROOT/hosts/nexus/kopia-server-start"
! grep -Fq -- '--insecure' "$ROOT/hosts/nexus/kopia-server-start" || { echo "core-local.sh:36: forbidden match present" >&2; exit 1; }

if grep -Eq '\b(ssh|rsync)\b' "$ROOT/scripts/deploy" "$ROOT/scripts/status" "$ROOT/scripts/new" "$ROOT/scripts/seed-kuma" "$ROOT/scripts/reconcile"; then
  echo "Core-local scripts must not use ssh or rsync" >&2
  exit 1
fi

grep -Fqx 'uptime-kuma' "$ROOT/config/managed-apps.txt"
grep -Fqx 'beszel' "$ROOT/config/managed-apps.txt"
! grep -Fqx 'servarr' "$ROOT/config/managed-apps.txt" || { echo "core-local.sh:45: forbidden match present" >&2; exit 1; }
! grep -Fqx 'decypharr' "$ROOT/config/managed-apps.txt" || { echo "core-local.sh:46: forbidden match present" >&2; exit 1; }
grep -Eq '^uptime-kuma[[:space:]]+ops[[:space:]]+' "$ROOT/config/surfaces.tsv"
grep -Fqx 'uptime-kuma' "$ROOT/config/stateful-apps.txt"
! grep -Fqx 'servarr' "$ROOT/config/stateful-apps.txt" || { echo "core-local.sh:49: forbidden match present" >&2; exit 1; }
! grep -Fqx 'decypharr' "$ROOT/config/stateful-apps.txt" || { echo "core-local.sh:50: forbidden match present" >&2; exit 1; }
if grep -Fqx 'servarr' "$ROOT/config/auto-deploy-apps.txt" \
  || grep -Fqx 'decypharr' "$ROOT/config/auto-deploy-apps.txt"; then
  echo "retired media apps must not be auto-deployed" >&2
  exit 1
fi
grep -Eq '^servarr\|' "$ROOT/config/retired-apps.txt"
grep -Eq '^decypharr\|' "$ROOT/config/retired-apps.txt"
[[ ! -e "$ROOT/apps/servarr/compose.yaml" ]]
[[ ! -e "$ROOT/apps/decypharr/compose.yaml" ]]
while IFS= read -r app; do
  [[ -n "$app" ]] || continue
  grep -Fqx "$app" "$ROOT/config/managed-apps.txt" || {
    echo "auto-deploy app is not managed: $app" >&2
    exit 1
  }
done < <(sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$ROOT/config/auto-deploy-apps.txt")
grep -Fqx 'cifs-utils' "$ROOT/hosts/core/packages.txt"

# Long-running services use Docker restart persistence, except Buzz's MinIO
# initializer, which is a one-shot dependency and must not restart after
# completion.
while IFS= read -r -d '' compose_file; do
  app="${compose_file#"$ROOT/apps/"}"
  app="${app%%/*}"
  no_count="$(grep -Ec '^[[:space:]]*restart:[[:space:]]*"no"[[:space:]]*$' "$compose_file" || true)"
  unless_count="$(grep -Ec '^[[:space:]]*restart:[[:space:]]*unless-stopped[[:space:]]*$' "$compose_file" || true)"
  total_count=$((no_count + unless_count))
  case "$app" in
    buzz)
      [[ "$no_count" -eq 1 && "$unless_count" -eq 4 && "$total_count" -eq 5 ]] || {
        echo "Buzz restart policy drifted from long-running plus one-shot split" >&2
        exit 1
      }
      ;;
    *)
      [[ "$total_count" -gt 0 && "$no_count" -eq 0 && "$unless_count" -eq "$total_count" ]] || {
        echo "$app must use unless-stopped for all Compose services" >&2
        exit 1
      }
      ;;
  esac
done < <(find "$ROOT/apps" -mindepth 2 -maxdepth 2 -name compose.yaml -print0 | sort -z)

# Optional first-deploy database guards must discover stopped Compose containers.
# A stopped stateful database is deployed state that must fail closed in
# dump_postgres, not be misclassified as "not deployed yet" and skipped.
backup_guard="$(sed -n '/^has_compose_container()/,/^}/p' "$ROOT/backups/homelab-backup.sh")"
grep -Fq 'ids="$(docker ps -aq \' <<<"$backup_guard"
! grep -Fq 'docker ps -q ' <<<"$backup_guard" || { echo "core-local.sh:99: forbidden match present" >&2; exit 1; }
grep -Fq 'return 2' <<<"$backup_guard"

# Two Immich instances: immich (private collection, :2283) and photos (family
# library, :2284). Immich no longer mounts the retired external snapshot binds.
grep -Fq '127.0.0.1:2283:2283' "$ROOT/apps/immich/compose.yaml"
! grep -Fq '/srv/data/immich/external/colossus-output:/external:ro' "$ROOT/apps/immich/compose.yaml" || { echo "core-local.sh:105: forbidden match present" >&2; exit 1; }
! grep -Fq '/srv/data/immich/external/private-collection:/external-private-collection:ro' "$ROOT/apps/immich/compose.yaml" || { echo "core-local.sh:106: forbidden match present" >&2; exit 1; }
grep -Fq '127.0.0.1:2284:2283' "$ROOT/apps/photos/compose.yaml"
grep -Fq 'source: /srv/vault/photos/media' "$ROOT/apps/photos/compose.yaml"
photos_media_vol="$(sed -n '/source: \/srv\/vault\/photos\/media/,/create_host_path/p' "$ROOT/apps/photos/compose.yaml")"
grep -Fq 'create_host_path: false' <<<"$photos_media_vol"
bash -n "$ROOT/apps/photos/operations/preflight"
[[ -x "$ROOT/apps/photos/operations/preflight" ]]
grep -Fq 'findmnt -M /srv/vault' "$ROOT/apps/photos/operations/preflight"
grep -Fq 'create_host_path: false' "$ROOT/apps/photos/APP.md"
immich_networks="$(sed -n '/^networks:/,$p' "$ROOT/apps/immich/compose.yaml")"
photos_networks="$(sed -n '/^networks:/,$p' "$ROOT/apps/photos/compose.yaml")"
grep -Fq 'external: true' <<<"$immich_networks"
# photos uses the remote ML service on Mainframe; it must not join the local
# immich-ml bridge network.
grep -Fq 'IMMICH_MACHINE_LEARNING_URL: "${HL_PHOTOS_ML_URL:?Set HL_PHOTOS_ML_URL in the project .env}"' "$ROOT/apps/photos/compose.yaml"
! grep -Fq 'immich-ml' <<<"$photos_networks" || { echo "core-local.sh:121: forbidden match present" >&2; exit 1; }
! grep -Fq 'docker network create immich-ml' "$ROOT/apps/photos/operations/preflight" || { echo "core-local.sh:122: forbidden match present" >&2; exit 1; }
grep -Fq 'cpu_shares: 512' "$ROOT/apps/photos/compose.yaml"
# Hard CPU ceiling: one core for the whole staged server container, so a single
# video conversion cannot spread across cores and starve the rest of Core. It
# must stay on `server` only (database and redis are untouched).
grep -Fq 'cpus: 1.0' "$ROOT/apps/photos/compose.yaml"
photos_server_block="$(sed -n '/^  server:/,/^  [a-z]*:$/p' "$ROOT/apps/photos/compose.yaml")"
grep -Fq 'cpus: 1.0' <<<"$photos_server_block"
[[ "$(grep -c 'cpus: 1.0' "$ROOT/apps/photos/compose.yaml")" -eq 1 ]]
bash -n "$ROOT/apps/immich/operations/preflight"
[[ -x "$ROOT/apps/immich/operations/preflight" ]]
grep -Fq 'findmnt -M /srv/vault' "$ROOT/apps/immich/operations/preflight"
grep -Fq 'SENTINEL_FILE="$DATA_MEDIA_DIR/.mount-ready"' "$ROOT/apps/immich/operations/preflight"
grep -Fq 'docker network inspect immich-ml' "$ROOT/apps/immich/operations/preflight"
grep -Eq '^immich[[:space:]]+http://127\.0\.0\.1:3112$' "$ROOT/hosts/core/tailscale/services.tsv"
grep -Eq '^immich[[:space:]]+daily[[:space:]]+loopback, public, page$' "$ROOT/config/surfaces.tsv"
grep -Fqx photos "$ROOT/config/auto-deploy-apps.txt"
for unit in homelab-backup homelab-kopia-backup homelab-kopia-verify-full kopia-core-snapshot; do
  grep -Fqx 'OnFailure=homelab-backup-onfailure@%n.service' \
    "$ROOT/hosts/core/systemd/$unit.service"
done
grep -Fq 'ProtectSystem=strict' "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
grep -Fq 'ProtectHome=true' "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
grep -Fq 'ReadOnlyPaths=/srv/vault/private/photos' \
  "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
grep -Fq 'RequiresMountsFor=/srv/vault/private/photos /var/lib/kopia /var/cache/kopia' \
  "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
grep -Fq 'TimeoutStartSec=30min' "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
grep -Fq 'Environment=KOPIA_ENABLE_EXPIRY=1' \
  "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"
if grep -Eq 'TimeoutStartSec=(0|4h)' "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"; then
  echo "homelab-kopia-backup unit still disables or over-extends the run timeout" >&2
  exit 1
fi
# #531: the full (100%) repository verification is a separate unit. The nightly
# job must not run it inline (that pass reads the whole repository for ~98 min
# while the job holds the shared backup lock), and the verify unit must not take
# that lock at all.
if grep -Fq 'verify-files-percent=100' "$ROOT/backups/homelab-kopia-backup.sh"; then
  echo "the nightly Kopia job must not run the full (100%) verification inline (#531)" >&2
  exit 1
fi
[[ -f "$ROOT/backups/homelab-kopia-verify-full.sh" ]]
[[ -x "$ROOT/backups/homelab-kopia-verify-full.sh" ]]
grep -Fq 'snapshot verify --verify-files-percent=100' "$ROOT/backups/homelab-kopia-verify-full.sh"
grep -Fqx 'ExecStart=/srv/homelab/infra/backups/homelab-kopia-verify-full.sh' \
  "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
grep -Fq 'ProtectSystem=strict' "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
grep -Fq 'ProtectHome=true' "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
grep -Fq 'ReadWritePaths=/var/lib/kopia /var/cache/kopia' \
  "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
grep -Fq 'RequiresMountsFor=/var/lib/kopia /var/cache/kopia' \
  "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
grep -Fq 'TimeoutStartSec=8h' "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.service"
grep -Fq 'Unit=homelab-kopia-verify-full.service' "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.timer"
grep -Fq 'OnCalendar=Sat 03:30' "$ROOT/hosts/core/systemd/homelab-kopia-verify-full.timer"
grep -Fq 'OnCalendar=*-*-* 07:45:00' "$ROOT/hosts/core/systemd/homelab-backup.timer"
grep -Fq 'RandomizedDelaySec=600' "$ROOT/hosts/core/systemd/homelab-backup.timer"
if grep -Fq '/srv/homelab/appdata/immich/media' \
  "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"; then
  echo "homelab-kopia-backup unit still names the retired media path" >&2
  exit 1
fi
grep -Fq 'Unit=homelab-kopia-backup.service' "$ROOT/hosts/core/systemd/homelab-kopia-backup.timer"
grep -Fq 'OnCalendar=*-*-* 02:00:00' "$ROOT/hosts/core/systemd/homelab-kopia-backup.timer"
grep -Fq 'KOPIA_SERVER_URL must use HTTPS' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'KOPIA_SERVER_URL must not contain credentials' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'Kopia repository is not connected' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'snapshot list --json --max-results=1' "$ROOT/backups/homelab-kopia-backup.sh"
# The cache directory lives in the client repository config (written by
# `repository connect server --cache-directory`); kopia 0.23.1 rejects
# --cache-directory on snapshot subcommands (#483). Ignore comments that
# mention the flag.
kopia_backup_code="$(grep -v '^[[:space:]]*#' "$ROOT/backups/homelab-kopia-backup.sh")" || [[ $? -eq 1 ]]
if grep -Fq -- '--cache-directory' <<<"$kopia_backup_code"; then
  echo "homelab-kopia-backup.sh must not pass --cache-directory to snapshot subcommands" >&2
  exit 1
fi
! grep -Fq 'repository status >/dev/null' "$ROOT/backups/homelab-kopia-backup.sh" || { echo "core-local.sh:200: forbidden match present" >&2; exit 1; }
grep -Fq 'readonly EXPECTED_MEDIA_DIR=/srv/vault/private/photos' "$ROOT/backups/homelab-kopia-backup.sh"
! grep -Fq 'readonly MEDIA_DIR=' "$ROOT/backups/homelab-kopia-backup.sh" || { echo "core-local.sh:202: forbidden match present" >&2; exit 1; }
grep -Fq -- "{{json .Mounts}}" "$ROOT/backups/homelab-kopia-backup.sh"
! grep -Fq 'immich/external' "$ROOT/backups/homelab-kopia-backup.sh" || { echo "core-local.sh:204: forbidden match present" >&2; exit 1; }
grep -Fq 'docker stop --time 30' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'SERVER_STOPPED_BY_US=1' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'pg_dump -Fc' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'snapshot verify --verify-files-percent=1' "$ROOT/backups/homelab-kopia-backup.sh"
grep -Fq 'KOPIA_ENABLE_EXPIRY=1' "$ROOT/backups/homelab-kopia-backup.sh"
if grep -Eq '^ExecStart=.*(KOPIA_PASSWORD|KOPIA_SERVER_PASSWORD)' \
  "$ROOT/hosts/core/systemd/homelab-kopia-backup.service"; then
  echo "Kopia service must not place credentials in ExecStart" >&2
  exit 1
fi
if grep -Fq -- '--password=' "$ROOT/backups/homelab-kopia-backup.sh"; then
  echo "Kopia backup must pass the password through the environment, not argv" >&2
  exit 1
fi
grep -Fq 'failed_unit="${1:-${MONITOR_UNIT:-homelab-backup.service}}"' \
  "$ROOT/hosts/core/systemd/homelab-backup-onfailure"
bash -n "$ROOT/hosts/core/systemd/homelab-backup-onfailure"
grep -Fq 'quarantined incomplete stamp' "$ROOT/backups/homelab-backup.sh"
grep -Fq 'secrets.tar.age' "$ROOT/backups/homelab-backup.sh"
grep -Fq 'remote_stamp_count=' "$ROOT/backups/homelab-backup.sh"
# Decision 0006: off-host replication is retired and off by default.
grep -Fq 'REPLICATE_REMOTE="${REPLICATE_REMOTE:-0}"' "$ROOT/backups/homelab-backup.sh"
grep -Fq 'off-host replication retired' "$ROOT/hosts/core/systemd/homelab-backup-freshness"
grep -Fq 'REPLICATE_REMOTE=0' "$ROOT/backups/backup.env.example"
grep -Fq 'HOSTNAME: "127.0.0.1"' "$ROOT/apps/homepage/compose.yaml"
# Pi-hole v6 skips dns.revServers entries that omit the domain field.
pihole_rev="$(sed -n 's/.*FTLCONF_dns_revServers: "\([^"]*\)".*/\1/p' "$ROOT/apps/pihole/compose.yaml")"
if [[ "$pihole_rev" != 'true,100.64.0.0/10,100.100.100.100,${HL_TAILNET_DNS:?Set HL_TAILNET_DNS in the project .env}' ]]; then
  echo "Pi-hole FTLCONF_dns_revServers must be enabled,cidr,server,domain (got '${pihole_rev:-missing}')" >&2
  exit 1
fi
grep -Eq '^lab[[:space:]]+http://127.0.0.1:3090' "$ROOT/hosts/core/tailscale/services.tsv"
[[ -f "$ROOT/hosts/core/systemd/homelab-backup-onfailure" ]]
[[ -f "$ROOT/hosts/core/systemd/homelab-backup-onfailure@.service" ]]
grep -Fqx 'ExecStart=/srv/homelab/infra/hosts/core/systemd/homelab-backup-onfailure %i' \
  "$ROOT/hosts/core/systemd/homelab-backup-onfailure@.service"
for unit in homelab-servarr.service homelab-servarr-watchdog.service homelab-servarr-watchdog.timer; do
  [[ ! -e "$ROOT/hosts/core/systemd/$unit" ]] || {
    echo "retired Servarr unit still tracked: $unit" >&2
    exit 1
  }
done
for unit in srv-media-helix.mount srv-media-downloads-torrents.mount srv-media-library-shared-media.mount; do
  [[ ! -e "$ROOT/hosts/core/systemd/$unit" ]] || {
    echo "retired media mount still tracked: $unit" >&2
    exit 1
  }
done
if grep -REq 'srv-media-|homelab-media-stack' \
  "$ROOT/hosts/core/systemd" "$ROOT/backups/RESTORE.md"; then
  echo "active Core configuration still references retired media units" >&2
  exit 1
fi
# docker.service.d is reconstructable host state. Top-level *.service/*.timer
# globs never copy it, so install, restore, and stamp paths must name it.
docker_dropin="$ROOT/hosts/core/systemd/docker.service.d/override.conf"
[[ -f "$docker_dropin" ]]
grep -Eq '^After=.*srv-vault\.mount' "$docker_dropin"
grep -Eq '^Wants=.*srv-vault\.mount' "$docker_dropin"
found_docker_dropin=0
while IFS= read -r -d '' dropin; do
  rel="${dropin#"$ROOT/hosts/core/systemd/"}"
  [[ "$rel" == "docker.service.d/override.conf" ]] && found_docker_dropin=1
done < <(find "$ROOT/hosts/core/systemd" -mindepth 2 -maxdepth 2 -type f -name '*.conf' -print0)
[[ "$found_docker_dropin" -eq 1 ]]
# The Git path appears in inventory prose; the live install destination does not.
grep -Fq '/etc/systemd/system/docker.service.d' "$ROOT/hosts/core/systemd/README.md"
grep -Fq '/etc/systemd/system/docker.service.d' "$ROOT/backups/RESTORE.md"
snapshot_host="$(sed -n '/^snapshot_host_state()/,/^}/p' "$ROOT/backups/homelab-backup.sh")"
grep -Fq -- '-mindepth 2' <<<"$snapshot_host"
grep -Fq -- "-name '*.conf'" <<<"$snapshot_host"
if grep -Fqx 'arcane' "$ROOT/config/managed-apps.txt"; then
  echo "arcane must not be managed" >&2
  exit 1
fi

set +e
out="$($ROOT/scripts/deploy --dry-run --allow-dirty arcane 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'Refusing unmanaged app: arcane' <<<"$out"

# Mutator lock fallback: test empty-dir steal and dead-PID steal separately
lock_tmp="$(mktemp -d)"
(
  # shellcheck source=../lib/lock.sh
  source "$ROOT/scripts/lib/lock.sh"
  export HL_MUTATOR_LOCK="$lock_tmp/test.lock"
  export HL_LOCK_FORCE_FALLBACK=1

  # Case 1: Empty abandoned lock dir (crashed before writing pid)
  mkdir -p "$lock_tmp/test.lock.d"
  hl_acquire_mutator_lock
  [[ -f "$lock_tmp/test.lock.d/pid" ]]
  [[ "$(cat "$lock_tmp/test.lock.d/pid")" == "$$" ]]

  # Case 2: Dead PID owner stealing
  # (clear the reentrancy sentinel: each case is an independent acquisition)
  unset HL_MUTATOR_HELD
  printf '%s\n' "999999" >"$lock_tmp/test.lock.d/pid"
  hl_acquire_mutator_lock
  [[ "$(cat "$lock_tmp/test.lock.d/pid")" == "$$" ]]

  # Case 3: Active owner refusal
  unset HL_MUTATOR_HELD
  set +e
  ( hl_acquire_mutator_lock ) 2>/dev/null
  refuse_code=$?
  set -e
  [[ "$refuse_code" -eq 75 ]]
)
rm -rf "$lock_tmp"

# Lock path errors are distinct from contention: a missing parent dir fails
# fast with "permission/path error" and exit 73, not a hang or a "held by
# another mutator" claim (75 stays contention-only). Covered on both the
# flock and mkdir-fallback paths.
for hl_probe_fallback in "" 1; do
  set +e
  out="$(HL_MUTATOR_LOCK="/nonexistent-hl-lock-dir-$$/hl-mutator.lock" \
    HL_LOCK_FORCE_FALLBACK="$hl_probe_fallback" \
    bash -c 'source "$0/scripts/lib/lock.sh"; hl_acquire_mutator_lock' "$ROOT" 2>&1)"
  code=$?
  set -e
  [[ "$code" -eq 73 ]]
  grep -Fq "permission/path error, not lock contention" <<<"$out"
done

# Default lock path: an explicit HL_MUTATOR_LOCK wins; otherwise Core's runtime
# dir (shared with the git-pull service) when it exists; otherwise TMPDIR.
lock_default_tmp="$(mktemp -d)"
mkdir "$lock_default_tmp/runtime"
lock_path_of() { env -u HL_MUTATOR_LOCK "$@" bash -c 'source "$0/scripts/lib/lock.sh"; hl_mutator_lock_path' "$ROOT"; }
[[ "$(lock_path_of HL_CORE_RUNTIME_DIR="$lock_default_tmp/runtime" TMPDIR="$lock_default_tmp")" == "$lock_default_tmp/runtime/hl-mutator.lock" ]]
[[ "$(lock_path_of HL_CORE_RUNTIME_DIR="$lock_default_tmp/missing" TMPDIR="$lock_default_tmp")" == "$lock_default_tmp/hl-mutator.lock" ]]
[[ "$(lock_path_of HL_MUTATOR_LOCK="$lock_default_tmp/explicit.lock" HL_CORE_RUNTIME_DIR="$lock_default_tmp/runtime")" == "$lock_default_tmp/explicit.lock" ]]
rm -rf "$lock_default_tmp"

# Existing lock owners must preserve path errors instead of rewriting them
# as ordinary contention.
set +e
out="$(HL_MUTATOR_LOCK="/nonexistent-hl-caller-lock-dir-$$/lock" \
  "$ROOT/scripts/deploy" --allow-dirty actual-budget 2>&1)"
code=$?
set -e
[[ "$code" -eq 73 ]]
grep -Fq 'permission/path error, not lock contention' <<<"$out"
! grep -Fq 'holds' <<<"$out" || { echo "core-local.sh:342: forbidden match present" >&2; exit 1; }

set +e
out="$($ROOT/scripts/stop --dry-run arcane 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'Refusing unmanaged app: arcane' <<<"$out"

set +e
out="$($ROOT/scripts/stop --dry-run upsnap 2>&1)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'compose' <<<"$out"
grep -Fq 'stop' <<<"$out"

stop_lock="${HL_MUTATOR_LOCK}.stop-test"
mkdir -p "$stop_lock.d"
printf '%s\n' "$$" >"$stop_lock.d/pid"
set +e
out="$(HL_MUTATOR_LOCK="$stop_lock" HL_LOCK_FORCE_FALLBACK=1 \
  "$ROOT/scripts/stop" upsnap 2>&1)"
code=$?
set -e
[[ "$code" -eq 75 ]]
grep -Fq 'holds' <<<"$out"
rm -rf "$stop_lock.d"

# Rollback's read-only Compose validation happens before locking; its first
# state-changing command is refused while the shared lock is held.
rollback_fixture="$(mktemp -d)"
mkdir -p "$rollback_fixture/bin"
cat >"$rollback_fixture/bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$ROLLBACK_COMMAND_LOG"
EOF
chmod +x "$rollback_fixture/bin/sudo"
rollback_lock="$rollback_fixture/mutator.lock"
mkdir -p "$rollback_lock.d"
printf '%s\n' "$$" >"$rollback_lock.d/pid"
set +e
out="$(PATH="$rollback_fixture/bin:$PATH" ROLLBACK_COMMAND_LOG="$rollback_fixture/commands" \
  HL_MUTATOR_LOCK="$rollback_lock" HL_LOCK_FORCE_FALLBACK=1 \
  "$ROOT/scripts/rollback" upsnap --to HEAD 2>&1)"
code=$?
set -e
[[ "$code" -eq 75 ]]
grep -Fq 'holds' <<<"$out"
[[ ! -e "$rollback_fixture/commands" || "$(cat "$rollback_fixture/commands")" == *'config --quiet'* ]]
rm -rf "$rollback_fixture"

set +e
out="$($ROOT/scripts/reconcile --check arcane 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'Unknown or unmanaged app: arcane' <<<"$out"

set +e
out="$($ROOT/scripts/backup -h 2>&1)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'restore-test' <<<"$out"

# Stale-resource reconciliation is a read-only preview. It must report owned
# stale resources, leave unowned resources ineligible, and fail closed when an
# inventory source is unavailable.
prune_tmp="$(mktemp -d)"
prune_cleanup() { rm -rf "$prune_tmp"; }
trap prune_cleanup EXIT
mkdir -p "$prune_tmp/repo/apps/active" "$prune_tmp/repo/apps/retired" "$prune_tmp/repo/units"
printf 'active\n' >"$prune_tmp/repo/config-managed-apps.txt"
printf 'active\thttp://127.0.0.1:3000\n' >"$prune_tmp/repo/services.tsv"
printf 'active\n' >"$prune_tmp/repo/units/homelab-active.service"
cat >"$prune_tmp/repo/owned-monitors.txt" <<'EOF'
Active Monitor|desired
Retired Monitor|retired
EOF
cat >"$prune_tmp/docker.tsv" <<'EOF'
active-container|active|/srv/homelab/infra/apps/active|active:latest
retired-container|retired|/srv/homelab/infra/apps/retired|retired:latest
manual-container|||manual:latest
EOF
cat >"$prune_tmp/tailscale.json" <<'EOF'
{
  "Self": {
    "CapMap": {
      "services/active": [{"Name": "svc:active"}],
      "services/foreign-peer": [{"Name": "svc:foreign-peer"}],
      "services/old": [{"Name": "svc:old"}],
      "service-host": [
        {"svc:active": ["100.1.2.3"], "svc:old": ["100.1.2.3"]}
      ]
    }
  }
}
EOF
cat >"$prune_tmp/serve.json" <<'EOF'
{"Services":{"svc:active":{},"svc:old":{}}}
EOF
printf 'homelab-active.service enabled\nhomelab-stale.timer enabled\nmanual.service enabled\n' >"$prune_tmp/systemd.txt"
printf 'Active Monitor\nRetired Monitor\nManual Monitor\n' >"$prune_tmp/monitors.txt"
prune_before="$(find "$prune_tmp" -type f ! -name result.json -exec sha256sum {} + | sort)"
out="$(
  HL_MANAGED_FILE="$prune_tmp/repo/config-managed-apps.txt" \
  HL_SERVICES_FILE="$prune_tmp/repo/services.tsv" \
  HL_SYSTEMD_UNITS_DIR="$prune_tmp/repo/units" \
  HL_KUMA_MONITORS="$prune_tmp/repo/owned-monitors.txt" \
  HL_RECONCILE_DOCKER_PS_FILE="$prune_tmp/docker.tsv" \
  HL_RECONCILE_TS_STATUS_FILE="$prune_tmp/tailscale.json" \
  HL_RECONCILE_TS_SERVE_FILE="$prune_tmp/serve.json" \
  HL_RECONCILE_SYSTEMD_FILE="$prune_tmp/systemd.txt" \
  HL_RECONCILE_MONITORS_FILE="$prune_tmp/monitors.txt" \
  HL_RECONCILE_ROOT="$prune_tmp/repo" \
  HL_RUNTIME_ROOT="$prune_tmp/runtime" \
  "$ROOT/scripts/reconcile" --prune
)"
grep -Fq 'read-only stale-resource preview' <<<"$out"
grep -Fq 'STALE container retired-container' <<<"$out"
grep -Fq 'UNMANAGED container manual-container' <<<"$out"
grep -Fq 'STALE named-service old' <<<"$out"
! grep -Fq 'foreign-peer' <<<"$out" || { echo "core-local.sh:461: forbidden match present" >&2; exit 1; }
grep -Fq 'STALE scheduler homelab-stale.timer' <<<"$out"
grep -Fq 'STALE monitor Retired Monitor' <<<"$out"
grep -Fq 'UNMANAGED monitor Manual Monitor' <<<"$out"
prune_after="$(find "$prune_tmp" -type f ! -name result.json -exec sha256sum {} + | sort)"
[[ "$prune_before" == "$prune_after" ]]

set +e
HL_MANAGED_FILE="$prune_tmp/repo/config-managed-apps.txt" \
HL_SERVICES_FILE="$prune_tmp/repo/services.tsv" \
HL_SYSTEMD_UNITS_DIR="$prune_tmp/repo/units" \
HL_KUMA_MONITORS="$prune_tmp/repo/owned-monitors.txt" \
HL_RECONCILE_DOCKER_PS_FILE="$prune_tmp/docker.tsv" \
HL_RECONCILE_TS_STATUS_FILE="$prune_tmp/tailscale.json" \
HL_RECONCILE_TS_SERVE_FILE="$prune_tmp/serve.json" \
HL_RECONCILE_SYSTEMD_FILE="$prune_tmp/systemd.txt" \
HL_RECONCILE_MONITORS_FILE="$prune_tmp/monitors.txt" \
HL_RECONCILE_ROOT="$prune_tmp/repo" \
HL_RUNTIME_ROOT="$prune_tmp/runtime" \
  "$ROOT/scripts/reconcile" --prune --dry-run --json >"$prune_tmp/result.json"
code=$?
set -e
[[ "$code" -eq 0 ]]
jq -e '.read_only and .stale_count == 4 and .unmanaged_count == 3 and .unavailable_count == 0' \
  "$prune_tmp/result.json" >/dev/null

set +e
HL_MANAGED_FILE="$prune_tmp/repo/config-managed-apps.txt" \
HL_SERVICES_FILE="$prune_tmp/repo/services.tsv" \
HL_SYSTEMD_UNITS_DIR="$prune_tmp/repo/units" \
HL_KUMA_MONITORS="$prune_tmp/repo/owned-monitors.txt" \
HL_RECONCILE_DOCKER_PS_FILE="$prune_tmp/missing-docker.tsv" \
HL_RECONCILE_TS_STATUS_FILE="$prune_tmp/tailscale.json" \
HL_RECONCILE_TS_SERVE_FILE="$prune_tmp/serve.json" \
HL_RECONCILE_SYSTEMD_FILE="$prune_tmp/systemd.txt" \
HL_RECONCILE_MONITORS_FILE="$prune_tmp/monitors.txt" \
HL_RECONCILE_ROOT="$prune_tmp/repo" \
HL_RUNTIME_ROOT="$prune_tmp/runtime" \
  "$ROOT/scripts/reconcile" --prune >/dev/null 2>&1
code=$?
set -e
[[ "$code" -eq 1 ]]
trap - EXIT
prune_cleanup

bash -n "$ROOT/hosts/core/systemd/homelab-git-pull"
# Default pull path stays confined. Auto-deploy privileges live only in the
# opt-in drop-in; installing the unit file must not grant them by itself.
grep -Eq '^NoNewPrivileges=true$' "$ROOT/hosts/core/systemd/homelab-git-pull.service"
grep -Eq '^ReadWritePaths=/srv/homelab/infra$' "$ROOT/hosts/core/systemd/homelab-git-pull.service"
if grep -Eq '^ReadWritePaths=.*[[:space:]]?(/srv/homelab|/run/docker\.sock|/run/sudo|/run)([[:space:]]|$)' \
  "$ROOT/hosts/core/systemd/homelab-git-pull.service"; then
  echo "homelab-git-pull.service must not widen the sandbox unless auto-deploy is installed" >&2
  exit 1
fi
if grep -Eq '^(Environment=HL_AUTO_DEPLOY=|TimeoutStartSec=)' "$ROOT/hosts/core/systemd/homelab-git-pull.service"; then
  echo "homelab-git-pull.service must not enable auto-deploy or the reconcile timeout by default" >&2
  exit 1
fi
auto_deploy_dropin="$ROOT/hosts/core/systemd/homelab-git-pull.auto-deploy.conf"
[[ -f "$auto_deploy_dropin" ]]
grep -Fq 'Environment=HL_AUTO_DEPLOY=1' "$auto_deploy_dropin"
grep -Eq '^NoNewPrivileges=false$' "$auto_deploy_dropin"
grep -Eq '^ReadWritePaths=.*[[:space:]]?/srv/homelab([[:space:]]|$)' "$auto_deploy_dropin"
grep -Fq '/run/docker.sock' "$auto_deploy_dropin"
grep -Fq '/run/sudo' "$auto_deploy_dropin"
# The pre-deploy backup hook creates and flocks /run/homelab-backup.lock.
# ProtectSystem=strict keeps /run read-only, and ReadWritePaths= cannot grant
# write access to a regular file that does not exist yet, so the containing
# directory must be allow-listed. Without this, reconcile fails closed on the
# first stateful app whose backup hook actually runs.
if ! grep -Eq '^ReadWritePaths=.*[[:space:]]?/run([[:space:]]|$)' "$auto_deploy_dropin"; then
  echo "homelab-git-pull.auto-deploy.conf must allow-list /run for the backup lock" >&2
  exit 1
fi
if ! grep -Eq '^ReadWritePaths=.*[[:space:]]/srv/data/homelab/backups([[:space:]]|$)' "$auto_deploy_dropin"; then
  echo "homelab-git-pull.auto-deploy.conf must allow-list /srv/data/homelab/backups for the pre-deploy backup" >&2
  exit 1
fi
grep -Eq '^TimeoutStartSec=' "$auto_deploy_dropin"
if grep -Eq 'scripts/reconcile".*\|' "$ROOT/hosts/core/systemd/homelab-git-pull"; then
  echo "homelab-git-pull must not swallow scripts/reconcile failures" >&2
  exit 1
fi
grep -Fq 'git-pull-reconcile-pending' "$ROOT/hosts/core/systemd/homelab-git-pull"
grep -Fq '/srv/homelab/runtime/git-pull-reconcile-pending' "$ROOT/hosts/core/systemd/README.md"
grep -Fq 'git-pull-dirty-freeze' "$ROOT/hosts/core/systemd/homelab-git-pull"
grep -Fq '/srv/homelab/runtime/git-pull-dirty-freeze' "$ROOT/hosts/core/systemd/README.md"
grep -Eq '^OnFailure=homelab-backup-onfailure@%n\.service$' "$ROOT/hosts/core/systemd/homelab-git-pull.service"
grep -Fq 'homelab-git-pull)' "$ROOT/hosts/core/systemd/homelab-backup-onfailure"

# Selective reconciliation must ignore documentation-only changes, deploy only
# changed allowlisted apps, and leave non-allowlisted apps for manual approval.
selective_tmp="$(mktemp -d)"
selective_cleanup() { rm -rf "$selective_tmp"; }
trap selective_cleanup EXIT
mkdir -p "$selective_tmp/repo/apps/alpha/site" \
  "$selective_tmp/repo/apps/beta" \
  "$selective_tmp/repo/apps/gamma" \
  "$selective_tmp/repo/config" \
  "$selective_tmp/runtime/deployments"
printf 'alpha\nbeta\ngamma\n' >"$selective_tmp/repo/config/managed-apps.txt"
printf 'beta\n' >"$selective_tmp/repo/config/stateful-apps.txt"
printf 'alpha\ngamma\n' >"$selective_tmp/repo/config/auto-deploy-apps.txt"
for app in alpha beta gamma; do
  printf '# %s\n' "$app" >"$selective_tmp/repo/apps/$app/APP.md"
done
# alpha's site/ files are bind-mounted, so a later content change is a real
# deploy input. beta/gamma compose files have no app-tree mounts.
cat >"$selective_tmp/repo/apps/alpha/compose.yaml" <<'EOF'
services:
  alpha:
    image: example.invalid/alpha:1
    volumes:
      - ./site:/usr/share/nginx/html:ro
EOF
printf 'services: {}\n' >"$selective_tmp/repo/apps/beta/compose.yaml"
printf 'services: {}\n' >"$selective_tmp/repo/apps/gamma/compose.yaml"
printf 'seed\n' >"$selective_tmp/repo/apps/alpha/site/index.html"
git -C "$selective_tmp/repo" -c init.defaultBranch=master init >/dev/null
# The shared git_identity array is declared below for git-pull fixtures; use
# explicit identity here so this fixture remains independent.
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false add .
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false commit -m seed >/dev/null
selective_base="$(git -C "$selective_tmp/repo" rev-parse HEAD)"
printf 'documentation only\n' >>"$selective_tmp/repo/apps/gamma/APP.md"
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false add apps/gamma/APP.md
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false commit -m docs >/dev/null
selective_docs="$(git -C "$selective_tmp/repo" rev-parse HEAD)"

set +e
out="$(
  HL_RECONCILE_ROOT="$selective_tmp/repo" \
  HL_RUNTIME_ROOT="$selective_tmp/runtime" \
  "$ROOT/scripts/reconcile" --check --auto --from "$selective_base" --to "$selective_docs" 2>&1
)"
code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'No deployment-relevant managed app changes' <<<"$out"

for app in alpha beta gamma; do
  mkdir -p "$selective_tmp/runtime/deployments/$app"
  cp "$selective_tmp/repo/apps/$app/compose.yaml" "$selective_tmp/runtime/deployments/$app/compose.yaml"
  compose_sha="$(sha256sum "$selective_tmp/repo/apps/$app/compose.yaml" | awk '{print $1}')"
  jq -n --arg commit "$selective_docs" --arg compose_sha256 "$compose_sha" \
    '{commit:$commit,compose_sha256:$compose_sha256}' \
    >"$selective_tmp/runtime/deployments/$app.json"
done
printf 'runtime change\n' >"$selective_tmp/repo/apps/alpha/site/index.html"
printf 'services:\n  beta: {}\n' >"$selective_tmp/repo/apps/beta/compose.yaml"
printf 'test only\n' >"$selective_tmp/repo/apps/gamma/test_behavior.py"
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false add .
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false commit -m runtime >/dev/null
selective_head="$(git -C "$selective_tmp/repo" rev-parse HEAD)"

set +e
out="$(
  HL_RECONCILE_ROOT="$selective_tmp/repo" \
  HL_RUNTIME_ROOT="$selective_tmp/runtime" \
  "$ROOT/scripts/reconcile" --check --auto --from "$selective_docs" --to "$selective_head" 2>&1
)"
code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'Manual approval required for changed apps (1)' <<<"$out"
grep -Fq '  - beta' <<<"$out"
grep -Fq 'Drifted or undeployed apps (1)' <<<"$out"
grep -Fq '  - alpha' <<<"$out"
if grep -Fq '  - gamma' <<<"$out"; then
  echo "test-only app changes must not trigger reconciliation" >&2
  exit 1
fi

cat >"$selective_tmp/fake-deploy" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\${*: -1}" >>"$selective_tmp/deploy.log"
EOF
chmod +x "$selective_tmp/fake-deploy"
HL_RECONCILE_ROOT="$selective_tmp/repo" \
  HL_RUNTIME_ROOT="$selective_tmp/runtime" \
  HL_RECONCILE_DEPLOY="$selective_tmp/fake-deploy" \
  "$ROOT/scripts/reconcile" --auto --from "$selective_docs" --to "$selective_head" >/dev/null
[[ "$(cat "$selective_tmp/deploy.log")" == alpha ]]

# A recovered range whose endpoints match for beta (changed, then reverted)
# still reconciles beta when the partial deploy left it on the middle version.
beta_before="$(cat "$selective_tmp/repo/apps/beta/compose.yaml")"
printf 'services:\n  beta:\n    image: beta:2\n' >"$selective_tmp/repo/apps/beta/compose.yaml"
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false commit -qam beta-2
cp "$selective_tmp/repo/apps/beta/compose.yaml" "$selective_tmp/runtime/deployments/beta/compose.yaml"
printf '%s\n' "$beta_before" >"$selective_tmp/repo/apps/beta/compose.yaml"
git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false commit -qam beta-revert
selective_revert="$(git -C "$selective_tmp/repo" rev-parse HEAD)"
[[ -z "$(git -C "$selective_tmp/repo" diff --name-only "$selective_head" "$selective_revert")" ]]
: >"$selective_tmp/deploy.log"
HL_RECONCILE_ROOT="$selective_tmp/repo" \
  HL_RUNTIME_ROOT="$selective_tmp/runtime" \
  HL_RECONCILE_DEPLOY="$selective_tmp/fake-deploy" \
  "$ROOT/scripts/reconcile" --from "$selective_head" --to "$selective_revert" >/dev/null
grep -qx beta "$selective_tmp/deploy.log"

# The same, with both the change and the revert made only in merge commits.
sg() { git -C "$selective_tmp/repo" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false "$@"; }
merge_with_beta() { # <branch> <beta compose>
  sg checkout -qb "$1"; printf '%s\n' "$1" >"$selective_tmp/repo/apps/gamma/APP.md"; sg commit -qam "$1"
  sg checkout -q -; sg merge -q --no-ff --no-commit "$1"
  printf '%s\n' "$2" >"$selective_tmp/repo/apps/beta/compose.yaml"; sg commit -qam "merge $1"
}
merge_with_beta beta-v3 "$(printf 'services:\n  beta:\n    image: beta:3')"
cp "$selective_tmp/repo/apps/beta/compose.yaml" "$selective_tmp/runtime/deployments/beta/compose.yaml"
merge_with_beta beta-back "$beta_before"
selective_merges="$(sg rev-parse HEAD)"
[[ -z "$(sg diff --name-only "$selective_revert" "$selective_merges" -- apps/beta)" ]]
: >"$selective_tmp/deploy.log"
HL_RECONCILE_ROOT="$selective_tmp/repo" \
  HL_RUNTIME_ROOT="$selective_tmp/runtime" \
  HL_RECONCILE_DEPLOY="$selective_tmp/fake-deploy" \
  "$ROOT/scripts/reconcile" --from "$selective_revert" --to "$selective_merges" >/dev/null
grep -qx beta "$selective_tmp/deploy.log"
trap - EXIT
selective_cleanup

# `--check` reports configuration reconciliation only, so a stopped or
# unhealthy container must never be described as reconciled. `--runtime` adds a
# clearly labeled, read-only runtime-health view. Nothing here may deploy or
# restart anything, runtime state must not change the config-drift exit code,
# and a completed one-shot initializer must never be a permanent anomaly
# (issue #436).
runtime_tmp="$(mktemp -d)"
runtime_cleanup() { rm -rf "$runtime_tmp"; }
trap runtime_cleanup EXIT
mkdir -p "$runtime_tmp/repo/config" "$runtime_tmp/runtime/deployments" \
  "$runtime_tmp/bin" "$runtime_tmp/ps"
printf 'mixedapp\nstoppedapp\nunhealthyapp\npartialapp\nfailedinitapp\nundeployedapp\n' \
  >"$runtime_tmp/repo/config/managed-apps.txt"
for app in mixedapp stoppedapp unhealthyapp partialapp failedinitapp undeployedapp; do
  mkdir -p "$runtime_tmp/repo/apps/$app"
  printf 'services:\n  %s:\n    image: demo@sha256:x\n' "$app" \
    >"$runtime_tmp/repo/apps/$app/compose.yaml"
done
git -C "$runtime_tmp/repo" -c init.defaultBranch=master init -q
git -C "$runtime_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false add .
git -C "$runtime_tmp/repo" -c user.name=test -c user.email=test@example.com \
  -c commit.gpgsign=false commit -qm seed
runtime_head="$(git -C "$runtime_tmp/repo" rev-parse HEAD)"
# Every app but undeployedapp has a deployment record and materialized compose
# file; undeployedapp models the deliberately-undeployed managed apps.
for app in mixedapp stoppedapp unhealthyapp partialapp failedinitapp; do
  mkdir -p "$runtime_tmp/runtime/deployments/$app"
  cp "$runtime_tmp/repo/apps/$app/compose.yaml" \
    "$runtime_tmp/runtime/deployments/$app/compose.yaml"
  jq -n --arg commit "$runtime_head" --arg sha x '{commit:$commit,compose_sha256:$sha}' \
    >"$runtime_tmp/runtime/deployments/$app.json"
done

cat >"$runtime_tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-n" ]] && shift
exec "$@"
EOF
# Fake docker. `compose ... ps --all --format json` prints the app's inventory
# as NDJSON, exactly like the live `docker compose ps --format json`, and
# `inspect --format ...` prints the container's own restart policy and exit
# code. Every invocation is logged so the test can prove only read-only reads
# ran.
cat >"$runtime_tmp/bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$runtime_tmp/docker.log"
if [[ "\${DOCKER_DOWN:-0}" == 1 ]]; then exit 1; fi
case "\${1:-}" in
  info) exit 0 ;;
  compose)
    app=""; prev=""
    for i in "\$@"; do
      [[ "\$prev" == "--project-directory" ]] && app="\$(basename "\$i")"
      prev="\$i"
    done
    f="$runtime_tmp/ps/\${app}.json"
    [[ -n "\$app" && -f "\$f" ]] && cat "\$f"
    exit 0
    ;;
  inspect)
    skip_next=0
    for arg in "\$@"; do
      if [[ "\$skip_next" -eq 1 ]]; then skip_next=0; continue; fi
      case "\$arg" in
        inspect) continue ;;
        --format) skip_next=1; continue ;;
        -*) continue ;;
      esac
      name="\${arg#/}"
      grep -F "/\$name|" "$runtime_tmp/inspect.txt" 2>/dev/null || printf '/%s|0|unknown\n' "\$name"
    done
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$runtime_tmp/bin/docker" "$runtime_tmp/bin/sudo"

# mixedapp: two long-running services plus one completed one-shot initializer.
cat >"$runtime_tmp/ps/mixedapp.json" <<'EOF'
{"Name":"mixedapp-web","State":"running","Health":"healthy"}
{"Name":"mixedapp-db","State":"running","Health":""}
{"Name":"mixedapp-init","State":"exited","Health":""}
EOF
# stoppedapp: its only service is expected to run but is not running.
printf '{"Name":"stoppedapp-web","State":"exited","Health":""}\n' >"$runtime_tmp/ps/stoppedapp.json"
printf '{"Name":"unhealthyapp-web","State":"running","Health":"unhealthy"}\n' \
  >"$runtime_tmp/ps/unhealthyapp.json"
# partialapp: one service running, one expected service stopped.
cat >"$runtime_tmp/ps/partialapp.json" <<'EOF'
{"Name":"partialapp-web","State":"running","Health":"healthy"}
{"Name":"partialapp-worker","State":"exited","Health":""}
EOF
# failedinitapp: a one-shot that exited non-zero.
cat >"$runtime_tmp/ps/failedinitapp.json" <<'EOF'
{"Name":"failedinitapp-web","State":"running","Health":"healthy"}
{"Name":"failedinitapp-init","State":"exited","Health":""}
EOF
cat >"$runtime_tmp/inspect.txt" <<'EOF'
/mixedapp-web|0|unless-stopped
/mixedapp-db|0|unless-stopped
/mixedapp-init|0|no
/stoppedapp-web|0|unless-stopped
/unhealthyapp-web|0|unless-stopped
/partialapp-web|0|unless-stopped
/partialapp-worker|0|unless-stopped
/failedinitapp-web|0|unless-stopped
/failedinitapp-init|1|no
EOF

run_reconcile_runtime() {
  PATH="$runtime_tmp/bin:$PATH" \
    HL_RECONCILE_ROOT="$runtime_tmp/repo" \
    HL_RUNTIME_ROOT="$runtime_tmp/runtime" \
    "$ROOT/scripts/reconcile" "$@" 2>&1
}

# (a) `--check` alone stays configuration-only: the clean message is explicitly
# configuration-scoped, says nothing about runtime health, and its exit code is
# unchanged (0 here for a deployed, matching app).
set +e
out="$(run_reconcile_runtime --check mixedapp)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'Configuration reconciliation: all managed apps match desired state.' <<<"$out"
grep -Fq 'runtime container health is not' <<<"$out"
grep -Fq 'scripts/reconcile --check --runtime' <<<"$out"
if grep -Fq 'Runtime container health' <<<"$out"; then
  echo "--check must not report runtime health without --runtime" >&2
  exit 1
fi
if grep -Eq 'HEALTHY|UNHEALTHY|STOPPED|NOT DEPLOYED' <<<"$out"; then
  echo "--check output must not imply runtime health states" >&2
  exit 1
fi

# (a2) `--check` over every managed app still reports undeployedapp as
# configuration drift (no deployment metadata) and never mentions containers.
set +e
out="$(run_reconcile_runtime --check)"; code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'Configuration drift detected' <<<"$out"
grep -Fq 'Drifted or undeployed apps (1):' <<<"$out"
grep -Fq '  - undeployedapp' <<<"$out"
if grep -Fq 'Runtime container health' <<<"$out"; then
  echo "--check alone must not report runtime health" >&2
  exit 1
fi

# (b) A completed one-shot (restart "no", exit 0) is not an anomaly: a project
# with running services plus such an initializer is HEALTHY and exits 0.
set +e
out="$(run_reconcile_runtime --runtime mixedapp)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'HEALTHY       mixedapp' <<<"$out"
grep -Fq 'Runtime health summary: 1 healthy, 0 starting, 0 unhealthy, 0 restarting, 0 stopped, 0 not deployed, 0 unknown.' <<<"$out"
if grep -Fq 'Runtime anomalies detected' <<<"$out"; then
  echo "a completed one-shot must not be a runtime anomaly" >&2
  exit 1
fi
if grep -Fq 'mixedapp-init' <<<"$out"; then
  echo "a completed one-shot must not be reported at all" >&2
  exit 1
fi

# (c) `--runtime` alone distinguishes every state, labels each anomaly with an
# exact next command, and counts only real anomalies.
set +e
out="$(run_reconcile_runtime --runtime)"; code=$?
set -e
[[ "$code" -eq 3 ]]
grep -Fq 'Runtime container health (read-only' <<<"$out"
grep -Fq 'HEALTHY       mixedapp' <<<"$out"
grep -Fq 'UNHEALTHY     unhealthyapp' <<<"$out"
grep -Fq 'inspect: scripts/status unhealthyapp' <<<"$out"
grep -Fq 'UNHEALTHY     partialapp' <<<"$out"
grep -Fq 'UNHEALTHY     failedinitapp' <<<"$out"
grep -Fq 'STOPPED       stoppedapp' <<<"$out"
grep -Fq 'NOT DEPLOYED  undeployedapp' <<<"$out"
grep -Fq 'deploy: scripts/deploy undeployedapp' <<<"$out"
grep -Fq 'Runtime health summary: 1 healthy, 0 starting, 3 unhealthy, 0 restarting, 1 stopped, 1 not deployed, 0 unknown.' <<<"$out"
grep -Fq 'NOT DEPLOYED is informational and is not counted as a runtime anomaly.' <<<"$out"
grep -Fq 'never restarted automatically' <<<"$out"
if grep -Fq 'Configuration reconciliation' <<<"$out"; then
  echo "--runtime alone must not print the configuration report" >&2
  exit 1
fi

# (d) A service expected to run (unless-stopped) that is not running is an
# anomaly with a correct, complete, actionable STOPPED line.
set +e
out="$(run_reconcile_runtime --runtime stoppedapp)"; code=$?
set -e
[[ "$code" -eq 3 ]]
grep -Fqx 'STOPPED       stoppedapp       deployed but no running container (may be an intentional manual stop or a scaled-to-zero workload); review: scripts/status stoppedapp; restart only if unintended: scripts/deploy stoppedapp' <<<"$out"
grep -Fq 'Runtime anomalies detected (1).' <<<"$out"

# (e) An undeployed managed app is printed with its next action but is not an
# anomaly: on its own it exits 0.
set +e
out="$(run_reconcile_runtime --runtime undeployedapp)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'NOT DEPLOYED  undeployedapp    no deployment recorded; deploy: scripts/deploy undeployedapp' <<<"$out"
grep -Fq 'NOT DEPLOYED is informational and is not counted as a runtime anomaly.' <<<"$out"
if grep -Fq 'Runtime anomalies detected' <<<"$out"; then
  echo "an undeployed app must not be counted as a runtime anomaly" >&2
  exit 1
fi

# (f) Combined: a clean configuration with a runtime anomaly labels both
# sections and exits 3.
set +e
out="$(run_reconcile_runtime --check --runtime stoppedapp)"; code=$?
set -e
[[ "$code" -eq 3 ]]
grep -Fq 'Configuration reconciliation: all managed apps match desired state.' <<<"$out"
grep -Fq 'Runtime container health (read-only' <<<"$out"
grep -Fq 'STOPPED       stoppedapp' <<<"$out"

# (g) Configuration drift keeps the established exit 1 even when the same run
# observes runtime anomalies.
set +e
out="$(run_reconcile_runtime --check --runtime)"; code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'Drifted or undeployed apps (1):' <<<"$out"
grep -Fq '  - undeployedapp' <<<"$out"
grep -Fq 'STOPPED       stoppedapp' <<<"$out"

# (h) An unmeasurable container state is reported, not silently treated as
# healthy, and the check exits 3.
export DOCKER_DOWN=1
set +e
out="$(run_reconcile_runtime --runtime mixedapp)"; code=$?
set -e
unset DOCKER_DOWN
if [[ "$code" -ne 3 ]]; then
  echo "unmeasurable runtime state must exit 3 (got $code)" >&2
  exit 1
fi
grep -Fq 'UNKNOWN       mixedapp' <<<"$out"

# (i) Once everything is deployed and healthy, both views are clean, and the
# combined run exits 0.
for app in mixedapp stoppedapp unhealthyapp partialapp failedinitapp; do
  printf '{"Name":"%s-web","State":"running","Health":"healthy"}\n' "$app" \
    >"$runtime_tmp/ps/$app.json"
  printf '/%s-web|0|unless-stopped\n' "$app" >>"$runtime_tmp/inspect.txt"
done
mkdir -p "$runtime_tmp/runtime/deployments/undeployedapp"
cp "$runtime_tmp/repo/apps/undeployedapp/compose.yaml" \
  "$runtime_tmp/runtime/deployments/undeployedapp/compose.yaml"
jq -n --arg commit "$runtime_head" --arg sha x '{commit:$commit,compose_sha256:$sha}' \
  >"$runtime_tmp/runtime/deployments/undeployedapp.json"
printf '{"Name":"undeployedapp-web","State":"running","Health":"healthy"}\n' \
  >"$runtime_tmp/ps/undeployedapp.json"
printf '/undeployedapp-web|0|unless-stopped\n' >>"$runtime_tmp/inspect.txt"
set +e
out="$(run_reconcile_runtime --check --runtime)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'Configuration reconciliation: all managed apps match desired state.' <<<"$out"
grep -Fq 'Runtime health summary: 6 healthy, 0 starting, 0 unhealthy, 0 restarting, 0 stopped, 0 not deployed, 0 unknown.' <<<"$out"

# (j) Runtime health is read-only: only `compose ps` / `inspect` reads were
# issued, and no docker mutation verb was ever invoked.
if grep -Eq ' (up|down|start|stop|restart|kill|rm|create|scale)( |$)' "$runtime_tmp/docker.log"; then
  echo "--runtime must not invoke any docker mutation verb" >&2
  exit 1
fi
grep -Fq ' ps --all --format json' "$runtime_tmp/docker.log"
grep -Fq 'inspect --format' "$runtime_tmp/docker.log"

# (k) --runtime rejects the paths it cannot participate in, including the
# deploy-only options that would otherwise be silently ignored.
set +e
out="$(run_reconcile_runtime --runtime --prune 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'cannot be combined' <<<"$out"
set +e
out="$(run_reconcile_runtime --runtime --auto --from "$runtime_head" --to "$runtime_head" 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'cannot be combined with --auto, --from or --to' <<<"$out"
set +e
out="$(run_reconcile_runtime --runtime --dry-run 2>&1)"; code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'cannot be combined with the deploy-only options' <<<"$out"

trap - EXIT
runtime_cleanup

# Optional auto-deploy must fail the unit when reconcile fails, retry on later
# ticks after SHAs already match, and must not run reconcile unless requested.
git_pull_tmp="$(mktemp -d)"
git_pull_cleanup() { rm -rf "$git_pull_tmp"; }
trap git_pull_cleanup EXIT
mkdir -p "$git_pull_tmp/bin" "$git_pull_tmp/runtime"
cat >"$git_pull_tmp/bin/logger" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$git_pull_tmp/logger.log"
exit 0
EOF
chmod +x "$git_pull_tmp/bin/logger"
cat >"$git_pull_tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${HL_TEST_SUDO_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "$HL_TEST_SUDO_LOG"
fi
if [[ "${1:-}" == "-n" ]]; then shift; fi
for arg in "$@"; do
  [[ "$arg" == -* ]] && continue
  d="$(dirname -- "$arg" 2>/dev/null || true)"
  if [[ -n "$d" && -d "$d" && ! -w "$d" ]]; then
    chmod 755 "$d" 2>/dev/null || true
    "$@"
    ret=$?
    chmod 555 "$d" 2>/dev/null || true
    exit "$ret"
  fi
done
exec "$@"
EOF
chmod +x "$git_pull_tmp/bin/sudo"
echo 0 >"$git_pull_tmp/reconcile.exit"
cat >"$git_pull_tmp/ahead-reconcile" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$git_pull_tmp/reconcile.log"
exit "\$(cat "$git_pull_tmp/reconcile.exit")"
EOF

git_identity=(
  -c user.name=test
  -c user.email=test@example.com
  -c init.defaultBranch=master
  -c commit.gpgsign=false
)
git "${git_identity[@]}" init --bare "$git_pull_tmp/origin.git" >/dev/null
git "${git_identity[@]}" clone "$git_pull_tmp/origin.git" "$git_pull_tmp/ahead" >/dev/null 2>&1
mkdir -p "$git_pull_tmp/ahead/scripts"
cp "$git_pull_tmp/ahead-reconcile" "$git_pull_tmp/ahead/scripts/reconcile"
chmod +x "$git_pull_tmp/ahead/scripts/reconcile"
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" add scripts/reconcile
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit -m 'seed' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1
git "${git_identity[@]}" clone "$git_pull_tmp/origin.git" "$git_pull_tmp/infra" >/dev/null 2>&1
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1

export PATH="$git_pull_tmp/bin:$PATH"
export HL_GIT_PULL_REPO="$git_pull_tmp/infra"
export HL_RUNTIME_ROOT="$git_pull_tmp/runtime"
pending="$HL_RUNTIME_ROOT/git-pull-reconcile-pending"

set +e
"$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
pulled_sha="$(git -C "$git_pull_tmp/infra" rev-parse HEAD)"
remote_sha="$(git -C "$git_pull_tmp/infra" rev-parse origin/master)"
[[ "$pulled_sha" == "$remote_sha" ]]
[[ ! -f "$pending" ]]
[[ ! -f "$git_pull_tmp/reconcile.log" ]]

echo 1 >"$git_pull_tmp/reconcile.exit"
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead again' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1

set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
pulled_sha="$(git -C "$git_pull_tmp/infra" rev-parse HEAD)"
remote_sha="$(git -C "$git_pull_tmp/infra" rev-parse origin/master)"
[[ "$pulled_sha" == "$remote_sha" ]]
[[ -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 1 ]]
# A first failure is attempt 1 under the #725 cap: it records a backoff and
# does not page, so the tick itself still exits 0.
attempts_file="$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
[[ -f "$attempts_file" ]]
[[ "$(awk '{print $2}' "$attempts_file")" -eq 1 ]]
grep -Eq '^--auto --from [0-9a-f]{40} --to [0-9a-f]{40}$' "$git_pull_tmp/reconcile.log"
[[ "$(wc -w <"$pending")" -eq 2 ]]

# SHAs already match; auto-deploy must still retry the failed reconcile once
# the recorded 5-minute backoff has passed (cleared here instead of sleeping).
printf '%s 1 0 0\n' "$(awk '{print $1}' "$attempts_file")" >"$attempts_file"
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 2 ]]
[[ "$(sed -n '1p' "$git_pull_tmp/reconcile.log")" == "$(sed -n '2p' "$git_pull_tmp/reconcile.log")" ]]

# Dirty tree must skip the retry and keep the pending marker.
echo dirty >"$git_pull_tmp/infra/uncommitted"
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 2 ]]
rm -f "$git_pull_tmp/infra/uncommitted"

# Success on the next eligible attempt clears the marker and the attempt state.
printf '%s 2 0 0\n' "$(awk '{print $1}' "$attempts_file")" >"$attempts_file"
echo 0 >"$git_pull_tmp/reconcile.exit"
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ ! -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 3 ]]

set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 3 ]]

git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead with auto-deploy flag' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1

set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" --auto-deploy >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ ! -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 4 ]]

# Non-writable runtime root (simulating root:root ownership on Core) uses sudo -n fallback
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead with root runtime' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1
export HL_TEST_SUDO_LOG="$git_pull_tmp/sudo.log"
chmod 555 "$HL_RUNTIME_ROOT"
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
chmod 755 "$HL_RUNTIME_ROOT"
[[ "$code" -eq 0 ]]
[[ ! -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 5 ]]
grep -Fq "tee $pending" "$HL_TEST_SUDO_LOG"
grep -Fq "rm -f $pending" "$HL_TEST_SUDO_LOG"
unset HL_TEST_SUDO_LOG

# A leftover one-SHA marker must not fail the unit or skip a later fast-forward.
printf '%s\n' "$(git -C "$git_pull_tmp/infra" rev-parse HEAD)" >"$pending"
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead after legacy marker' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
pulled_sha="$(git -C "$git_pull_tmp/infra" rev-parse HEAD)"
remote_sha="$(git -C "$git_pull_tmp/infra" rev-parse origin/master)"
[[ "$pulled_sha" == "$remote_sha" ]]
[[ ! -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 6 ]]

# A two-token marker whose target is not HEAD must not block later pulls.
printf '%s %s\n' "$(git -C "$git_pull_tmp/infra" rev-parse HEAD~1)" \
  "$(git -C "$git_pull_tmp/infra" rev-parse HEAD~1)" >"$pending"
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead after stale target' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
pulled_sha="$(git -C "$git_pull_tmp/infra" rev-parse HEAD)"
remote_sha="$(git -C "$git_pull_tmp/infra" rev-parse origin/master)"
[[ "$pulled_sha" == "$remote_sha" ]]
[[ ! -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq 7 ]]

# Reentrant mutator lock: with HL_MUTATOR_LOCK set (as the auto-deploy
# drop-in does), git-pull holds the lock while reconcile runs. A
# reconcile/deploy that re-acquires the lock (like scripts/deploy does)
# must not refuse against the parent tick's own lock, or every
# auto-deploy would fail and retry forever.
mkdir -p "$git_pull_tmp/ahead/scripts/lib"
cp "$ROOT/scripts/lib/lock.sh" "$git_pull_tmp/ahead/scripts/lib/lock.sh"
cat >"$git_pull_tmp/ahead/scripts/reconcile" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$git_pull_tmp/reconcile.log"
# Exercise the real lock.sh under test: nested acquisition must no-op.
# shellcheck disable=SC1091
source "$ROOT/scripts/lib/lock.sh"
hl_acquire_mutator_lock || { echo "nested lock refused" >&2; exit 75; }
exit 0
EOF
chmod +x "$git_pull_tmp/ahead/scripts/reconcile"
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" add scripts/reconcile scripts/lib/lock.sh
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit -qm 'reconcile re-acquires mutator lock'
git -C "$git_pull_tmp/ahead" push -q origin master

# The unit only takes the lock when scripts/lib/lock.sh exists in its
# checkout, so the tick that pulls it in still runs unlocked: a single
# tick cannot both deliver the lock-aware reconcile and hold the lock for
# it. Fast-forward first, then assert on a tick that actually holds it.
set +e
HL_AUTO_DEPLOY=1 HL_MUTATOR_LOCK="$git_pull_tmp/hl-mutator.lock" \
  "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ ! -f "$pending" ]]
[[ -f "$git_pull_tmp/infra/scripts/lib/lock.sh" ]]
reconcile_before="$(wc -l <"$git_pull_tmp/reconcile.log")"
[[ "$reconcile_before" -ge 1 ]]

# A lock path whose parent directory is missing is a 73 (path error, not
# contention): the tick must fail loudly with exit 1, log the unwritable
# path, leave no pending marker, and never run reconcile. Works on both
# mechanisms: the flock branch probes the lock file, the fallback probes
# its parent directory.
set +e
HL_AUTO_DEPLOY=1 HL_MUTATOR_LOCK="$git_pull_tmp/no-such-dir/hl-mutator.lock" \
  "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'unwritable' "$git_pull_tmp/logger.log"
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq "$reconcile_before" ]]
[[ ! -f "$pending" ]]

# Assertion tick: the checkout now has scripts/lib/lock.sh, so the parent
# acquires the mutator lock before the fast-forward and holds it across
# reconcile. The child must no-op via the inherited HL_MUTATOR_HELD=1
# instead of refusing against (or deadlocking on) the parent's own lock.
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'trigger auto-deploy under held lock' >/dev/null
git -C "$git_pull_tmp/ahead" push -q origin master
reconcile_before="$(wc -l <"$git_pull_tmp/reconcile.log")"
set +e
HL_AUTO_DEPLOY=1 HL_MUTATOR_LOCK="$git_pull_tmp/hl-mutator.lock" \
  "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ ! -f "$pending" ]]
[[ "$(wc -l <"$git_pull_tmp/reconcile.log")" -eq $((reconcile_before + 1)) ]]

# Dirty tree while origin/master is ahead records dirty freeze marker and fails closed at threshold
freeze_file="$HL_RUNTIME_ROOT/git-pull-dirty-freeze"
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -m 'ahead with uncommitted work' >/dev/null
git -C "$git_pull_tmp/ahead" push origin master >/dev/null 2>&1
echo dirty >"$git_pull_tmp/infra/uncommitted"

# Tick 1: skip notice, creates freeze file with count 1
set +e
HL_AUTO_DEPLOY=1 HL_GIT_PULL_MAX_DIRTY_SKIPS=2 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ -f "$freeze_file" ]]
[[ "$(awk '{print $1}' "$freeze_file")" -eq 1 ]]

# Tick 2: reaches threshold 2, fails closed with exit code 1
set +e
HL_AUTO_DEPLOY=1 HL_GIT_PULL_MAX_DIRTY_SKIPS=2 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 1 ]]
[[ -f "$freeze_file" ]]
[[ "$(awk '{print $1}' "$freeze_file")" -eq 2 ]]

# Cleaning the worktree allows fast-forward to succeed and clears the freeze marker
rm -f "$git_pull_tmp/infra/uncommitted"
set +e
HL_AUTO_DEPLOY=1 HL_GIT_PULL_MAX_DIRTY_SKIPS=2 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
[[ "$code" -eq 0 ]]
[[ ! -f "$freeze_file" ]]

# Preflight check: unwritable file outside .git fails closed
touch "$git_pull_tmp/infra/unwritable-file"
chmod 000 "$git_pull_tmp/infra/unwritable-file"
set +e
HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log"
code=$?
set -e
rm -f "$git_pull_tmp/infra/unwritable-file"
if [[ "$(id -u)" -ne 0 ]]; then
  [[ "$code" -eq 1 ]]
fi

# --- Core follows master: a merge is the deploy approval ---
# Each check runs in its own errexit subshell, so a baseline run reports every
# failing check instead of stopping at the first.
gate_failed=()
run_gate_check() { # <id> <function>
  local rc
  set +e
  ( set -e; "$2" )
  rc=$?
  set -e
  if [[ "$rc" -eq 0 ]]; then
    echo "git-pull follow check $1: pass"
  else
    echo "git-pull follow check $1: FAIL" >&2
    gate_failed+=("$1")
  fi
}
infra_head() { git -C "$git_pull_tmp/infra" rev-parse HEAD; }
push_empty() {
  git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit --allow-empty -qm "$1"
  git -C "$git_pull_tmp/ahead" push -q origin master
  git -C "$git_pull_tmp/ahead" rev-parse HEAD
}
gate_tick() {
  local rc=0
  : >"$git_pull_tmp/logger.log"
  : >"$git_pull_tmp/curl.log"
  HL_AUTO_DEPLOY=1 "$ROOT/hosts/core/systemd/homelab-git-pull" >/dev/null 2>>"$git_pull_tmp/logger.log" || rc=$?
  return "$rc"
}
reconcile_lines() { wc -l <"$git_pull_tmp/reconcile.log"; }
# Fake ntfy: record the request, never reach the network.
cat >"$git_pull_tmp/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$git_pull_tmp/curl.log"
exit 0
EOF
chmod +x "$git_pull_tmp/bin/curl"
printf 'NTFY_SERVER=https://ntfy.test\nNTFY_TOPIC="topic-secret"\n' >"$git_pull_tmp/ntfy.env"
export HL_NTFY_ENV="$git_pull_tmp/ntfy.env"

# A reconcile that honours reconcile.exit (the lock checks above committed one
# that always succeeds), delivered by one tick before the checks start.
cat >"$git_pull_tmp/ahead/scripts/reconcile" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$git_pull_tmp/reconcile.log"
# shellcheck disable=SC1091
source "$ROOT/scripts/lib/lock.sh"
hl_acquire_mutator_lock || { echo "nested lock refused" >&2; exit 75; }
exit "\$(cat "$git_pull_tmp/reconcile.exit")"
EOF
git -C "$git_pull_tmp/ahead" "${git_identity[@]}" commit -qam 'reconcile honours reconcile.exit'
git -C "$git_pull_tmp/ahead" push -q origin master
rm -f "$pending" "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
echo 0 >"$git_pull_tmp/reconcile.exit"
gate_tick
rm -f "$pending" "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
gate_A="$(infra_head)"
[[ "$gate_A" == "$(git -C "$git_pull_tmp/origin.git" rev-parse master)" ]]
gate_B="$(push_empty 'gate B: merged')"

check_1_merge_advances_and_reconciles_once() {
  local before rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_A"
  before="$(reconcile_lines)"
  gate_tick || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ "$(infra_head)" == "$gate_B" ]]
  [[ "$(reconcile_lines)" -eq $((before + 1)) ]]
  [[ "$(tail -n 1 "$git_pull_tmp/reconcile.log")" == "--auto --from $gate_A --to $gate_B" ]]
}

check_2_success_sends_one_message() {
  local rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_A"
  gate_tick || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ "$(grep -c 'Title: ' "$git_pull_tmp/curl.log")" -eq 1 ]]
  grep -Fq "Title: Core deployed ${gate_B:0:7}" "$git_pull_tmp/curl.log"
  grep -Fq 'https://ntfy.test/topic-secret' "$git_pull_tmp/curl.log"
  # The topic is a credential: it never reaches the journal.
  if grep -Fq 'topic-secret' "$git_pull_tmp/logger.log"; then return 1; fi
}

check_3_failure_sends_one_high_priority_message() {
  local rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_A"
  rm -f "$pending" "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
  echo 1 >"$git_pull_tmp/reconcile.exit"
  gate_tick || rc=$?
  echo 0 >"$git_pull_tmp/reconcile.exit"
  [[ "$rc" -eq 0 ]]
  [[ "$(grep -c 'Title: ' "$git_pull_tmp/curl.log")" -eq 1 ]]
  grep -Fq "Title: Core deploy failed: ${gate_B:0:7}" "$git_pull_tmp/curl.log"
  grep -Fq 'Priority: high' "$git_pull_tmp/curl.log"
  [[ -f "$pending" ]]
}

check_4_unreadable_ntfy_never_fails_the_deploy() {
  local rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_A"
  rm -f "$pending" "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
  HL_NTFY_ENV="$git_pull_tmp/no-such-ntfy.env" gate_tick || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ "$(infra_head)" == "$gate_B" ]]
  [[ ! -s "$git_pull_tmp/curl.log" ]]
  grep -Fq 'deploy message skipped' "$git_pull_tmp/logger.log"
}

check_5_leftover_release_target_is_ignored() {
  local rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_A"
  rm -f "$pending" "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
  printf '%s deployment=765 promoted_at=0 by=test\n' "$gate_A" >"$HL_RUNTIME_ROOT/core-release-target"
  gate_tick || rc=$?
  rm -f "$HL_RUNTIME_ROOT/core-release-target"
  [[ "$rc" -eq 0 ]]
  [[ "$(infra_head)" == "$gate_B" ]]
}

check_6_pending_retry_at_master() {
  local before rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_B"
  printf '%s %s\n' "$gate_A" "$gate_B" >"$pending"
  rm -f "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
  before="$(reconcile_lines)"
  gate_tick || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ "$(reconcile_lines)" -eq $((before + 1)) ]]
  [[ "$(tail -n 1 "$git_pull_tmp/reconcile.log")" == "--auto --from $gate_A --to $gate_B" ]]
  [[ ! -f "$pending" ]]
}

run_gate_check 1 check_1_merge_advances_and_reconciles_once
run_gate_check 2 check_2_success_sends_one_message
run_gate_check 3 check_3_failure_sends_one_high_priority_message
run_gate_check 4 check_4_unreadable_ntfy_never_fails_the_deploy
run_gate_check 5 check_5_leftover_release_target_is_ignored
run_gate_check 6 check_6_pending_retry_at_master

check_7_new_merge_keeps_failed_range() {
  local gate_C rc=0
  git -C "$git_pull_tmp/infra" reset -q --hard "$gate_B"
  rm -f "$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
  # A..B failed and is still pending (inside its backoff); C then merges.
  printf '%s %s\n' "$gate_A" "$gate_B" >"$pending"
  printf '%s 1 %s 0\n' "$gate_B" "$(( $(date +%s) + 300 ))" >"$HL_RUNTIME_ROOT/git-pull-reconcile-attempts"
  gate_C="$(push_empty 'gate C: merged while A..B pending')"
  gate_tick || rc=$?
  [[ "$rc" -eq 0 ]]
  [[ "$(infra_head)" == "$gate_C" ]]
  [[ "$(tail -n 1 "$git_pull_tmp/reconcile.log")" == "--auto --from $gate_A --to $gate_C" ]]
  [[ ! -f "$pending" ]]
}
run_gate_check 7 check_7_new_merge_keeps_failed_range
unset HL_NTFY_ENV
if [[ "${#gate_failed[@]}" -gt 0 ]]; then
  echo "git-pull follow checks failed: ${gate_failed[*]}" >&2
  exit 1
fi

unset HL_GIT_PULL_REPO HL_RUNTIME_ROOT
trap - EXIT
git_pull_cleanup


# --- Deploy reload hook and bind-mount change handling (issue #202) ---
for reload_script in "$ROOT"/apps/*/operations/reload "$ROOT"/apps/*/reload.sh; do
  [[ -e "$reload_script" ]] || continue
  bash -n "$reload_script"
  [[ -x "$reload_script" ]] || { echo "$reload_script must be executable" >&2; exit 1; }
done

deploy_test_tmp="$(mktemp -d)"
deploy_test_cleanup() { rm -rf "$deploy_test_tmp"; }
mkdir -p "$deploy_test_tmp/bin"
cat >"$deploy_test_tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-n" ]]; then shift; fi
exec "$@"
EOF
cat >"$deploy_test_tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_DOCKER_LOG:-}" ]]; then
  printf '%s\n' "$*" >>"$FAKE_DOCKER_LOG"
fi
if [[ "${FAKE_SUDO_DOCKER:-0}" != 1 ]]; then
  echo "docker invoked without sudo" >&2
  exit 77
fi
case "${1:-}" in
  compose) exit 0 ;;
  ps)
    case "${FAKE_DOCKER_MODE:-stopped}" in
      denied) echo "permission denied" >&2; exit 1 ;;
      running) echo "container-id" ;;
      stopped) ;;
      *) echo "unknown fake docker mode" >&2; exit 64 ;;
    esac
    ;;
  restart|exec) exit 0 ;;
  *) echo "unexpected docker command: $*" >&2; exit 64 ;;
esac
EOF
cat >"$deploy_test_tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-n" ]] || { echo "sudo must be non-interactive" >&2; exit 64; }
shift
[[ "${1:-}" == "docker" ]] || { echo "unexpected sudo command: $*" >&2; exit 64; }
export FAKE_SUDO_DOCKER=1
exec "$@"
EOF
chmod +x "$deploy_test_tmp/bin/sudo" "$deploy_test_tmp/bin/docker"

# Reload hooks must fail when Docker cannot be queried, and must use the
# non-interactive sudo path available to homelab-git-pull's service account.
for reload_script in \
  "$ROOT/apps/homepage/operations/reload" \
  "$ROOT/apps/lab/operations/reload" \
  "$ROOT/apps/service-gateway/operations/reload"; do
  : >"$deploy_test_tmp/docker.log"
  set +e
  FAKE_DOCKER_MODE=denied FAKE_DOCKER_LOG="$deploy_test_tmp/docker.log" \
    PATH="$deploy_test_tmp/bin:$PATH" bash "$reload_script" \
    >"$deploy_test_tmp/reload.out" 2>&1
  reload_rc=$?
  set -e
  [[ "$reload_rc" -ne 0 ]] || { echo "$reload_script hid Docker query failure" >&2; exit 1; }
  grep -Fq 'ps -q --filter' "$deploy_test_tmp/docker.log" || {
    echo "$reload_script did not query Docker through sudo" >&2
    exit 1
  }
  [[ "$(wc -l <"$deploy_test_tmp/docker.log")" -eq 1 ]] || {
    echo "$reload_script continued after Docker query failure" >&2
    exit 1
  }
done

# A missing container remains a successful no-op; a running container receives
# the app-specific reload/restart command.
for app in homepage lab service-gateway; do
  reload_script="$ROOT/apps/$app/operations/reload"
  : >"$deploy_test_tmp/docker.log"
  FAKE_DOCKER_MODE=stopped FAKE_DOCKER_LOG="$deploy_test_tmp/docker.log" \
    PATH="$deploy_test_tmp/bin:$PATH" bash "$reload_script"
  [[ "$(wc -l <"$deploy_test_tmp/docker.log")" -eq 1 ]] || {
    echo "$app reload did not skip cleanly when its container was stopped" >&2
    exit 1
  }

  : >"$deploy_test_tmp/docker.log"
  FAKE_DOCKER_MODE=running FAKE_DOCKER_LOG="$deploy_test_tmp/docker.log" \
    PATH="$deploy_test_tmp/bin:$PATH" bash "$reload_script"
  [[ "$(wc -l <"$deploy_test_tmp/docker.log")" -ge 2 ]] || {
    echo "$app reload did not act on its running container" >&2
    exit 1
  }
done

# Service-gateway has an operations/reload hook that must be planned in --dry-run
set +e
gw_deploy_out="$(PATH="$deploy_test_tmp/bin:$PATH" "$ROOT/scripts/deploy" --dry-run --allow-dirty service-gateway 2>&1)"
gw_deploy_rc=$?
set -e
[[ "$gw_deploy_rc" -eq 0 ]]
grep -Fq "Reloading service-gateway" <<<"$gw_deploy_out"
grep -Fq "apps/service-gateway/operations/reload" <<<"$gw_deploy_out"

# Lab has an operations/reload hook that must be planned in --dry-run
set +e
lab_deploy_out="$(PATH="$deploy_test_tmp/bin:$PATH" "$ROOT/scripts/deploy" --dry-run --allow-dirty lab 2>&1)"
lab_deploy_rc=$?
set -e
[[ "$lab_deploy_rc" -eq 0 ]]
grep -Fq "Reloading lab" <<<"$lab_deploy_out"
grep -Fq "apps/lab/operations/reload" <<<"$lab_deploy_out"

# Homepage has an operations/reload hook that must be planned in --dry-run
set +e
hp_deploy_out="$(PATH="$deploy_test_tmp/bin:$PATH" "$ROOT/scripts/deploy" --dry-run --allow-dirty homepage 2>&1)"
hp_deploy_rc=$?
set -e
[[ "$hp_deploy_rc" -eq 0 ]]
grep -Fq "Reloading homepage" <<<"$hp_deploy_out"
grep -Fq "apps/homepage/operations/reload" <<<"$hp_deploy_out"

deploy_test_cleanup

echo "Core-local script tests passed."
