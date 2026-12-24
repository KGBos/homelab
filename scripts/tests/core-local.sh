#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

for script in backup seed-kuma; do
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

grep -Fqx 'uptime-kuma' "$ROOT/config/managed-apps.txt"
grep -Fqx 'beszel' "$ROOT/config/managed-apps.txt"
! grep -Fqx 'servarr' "$ROOT/config/managed-apps.txt" || { echo "core-local.sh:45: forbidden match present" >&2; exit 1; }
! grep -Fqx 'decypharr' "$ROOT/config/managed-apps.txt" || { echo "core-local.sh:46: forbidden match present" >&2; exit 1; }
grep -Eq '^servarr\|' "$ROOT/config/retired-apps.txt"
grep -Eq '^decypharr\|' "$ROOT/config/retired-apps.txt"
[[ ! -e "$ROOT/apps/servarr/compose.yaml" ]]
[[ ! -e "$ROOT/apps/decypharr/compose.yaml" ]]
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
out="$($ROOT/scripts/backup -h 2>&1)"; code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'restore-test' <<<"$out"

bash -n "$ROOT/hosts/core/systemd/homelab-git-pull"
# The pull job only updates the checkout, so its unit stays confined to it.
grep -Eq '^NoNewPrivileges=true$' "$ROOT/hosts/core/systemd/homelab-git-pull.service"
grep -Eq '^ReadWritePaths=/srv/homelab/infra$' "$ROOT/hosts/core/systemd/homelab-git-pull.service"
grep -Eq '^OnFailure=homelab-backup-onfailure@%n\.service$' "$ROOT/hosts/core/systemd/homelab-git-pull.service"
grep -Fq 'homelab-git-pull)' "$ROOT/hosts/core/systemd/homelab-backup-onfailure"

# The pull job's behaviour is tested in git-pull.sh.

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
# non-interactive sudo.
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

deploy_test_cleanup

# tpb-proxy: exact-host allowlist with default deny (no wildcard subdomains).
tpb="$ROOT/apps/tpb-proxy"
grep -Fqx 'FilterDefaultDeny Yes' "$tpb/tinyproxy.conf"
grep -Fqx 'FilterURLs Off' "$tpb/tinyproxy.conf"
grep -Fqx 'FilterType ere' "$tpb/tinyproxy.conf"
grep -Fqx 'ConnectPort 443' "$tpb/tinyproxy.conf"
[ "$(grep -Ec '^Allow ' "$tpb/tinyproxy.conf")" -eq 2 ]
grep -Fqx 'Allow 100.120.27.3' "$tpb/tinyproxy.conf"
grep -Fqx 'Allow 127.0.0.1' "$tpb/tinyproxy.conf"
grep -Eqf "$tpb/filter" <<<'apibay.org'
for host in www.apibay.org evil.apibay.org apibay.org.evil.com xapibay.org thepiratebay.org example.com; do
  ! grep -Eqf "$tpb/filter" <<<"$host" || { echo "core-local.sh: tpb-proxy filter admits $host" >&2; exit 1; }
done

echo "Core-local script tests passed."
