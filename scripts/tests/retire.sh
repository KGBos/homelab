#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FIXTURE="$(mktemp -d)"
trap 'rm -rf "$FIXTURE"' EXIT

mkdir -p "$FIXTURE"/{apps/demo,runtime/deployments/demo,config,bin}
printf 'other\n' >"$FIXTURE/config/managed-apps.txt"
printf 'demo\n' >"$FIXTURE/config/stateful-apps.txt"
printf 'demo|2026-08-31|apps/demo/RETIREMENT.md|preserve recovery material\n' \
  >"$FIXTURE/config/retired-apps.txt"
cat >"$FIXTURE/apps/demo/APP.md" <<'EOF'
<!-- hl-contract
service: svc:demo
listen: 127.0.0.1:3999
data: /srv/homelab/appdata/demo
secrets: /srv/homelab/secrets/demo/demo.env
backup: demo
verify: true
-->
EOF
cat >"$FIXTURE/apps/demo/RETIREMENT.md" <<'EOF'
# Retirement tombstone: Demo

| `lifecycle` | `retired` |
| `retired_at` | `2026-08-31` |
| `former_service` | `svc:demo` |
EOF
cat >"$FIXTURE/runtime/deployments/demo/compose.yaml" <<'EOF'
services:
  web:
    image: example/demo:1
EOF
printf 'demo-web|demo|/srv/homelab/infra/apps/demo|example/demo:1\n' \
  >"$FIXTURE/docker.ps"
printf '{"Self":{"CapMap":{"services/demo":{}}}}\n' >"$FIXTURE/tailscale-status.json"
printf '{"Services":{"svc:demo":{}}}\n' >"$FIXTURE/tailscale-serve.json"
printf 'homelab-demo.timer enabled\n' >"$FIXTURE/systemd.units"

cat >"$FIXTURE/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == "-n" ]] && shift
printf '%s\n' "$*" >>"$HL_RETIRE_COMMAND_LOG"
exec "$@"
EOF
cat >"$FIXTURE/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "ps" ]]; then
  cat "$HL_RETIRE_DOCKER_PS_FILE"
elif [[ "${1:-}" == "rm" ]]; then
  printf '%s\n' "${@:3}" >>"$HL_RETIRE_DOCKER_REMOVED"
fi
EOF
cat >"$FIXTURE/bin/tailscale" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'tailscale %s\n' "$*" >>"$HL_RETIRE_COMMAND_LOG"
EOF
cat >"$FIXTURE/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'systemctl %s\n' "$*" >>"$HL_RETIRE_COMMAND_LOG"
EOF
cat >"$FIXTURE/backup" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
touch "$HL_RETIRE_BACKUP_MARKER"
EOF
chmod +x "$FIXTURE/bin"/* "$FIXTURE/backup"

export PATH="$FIXTURE/bin:$PATH"
export HL_RETIRE_ROOT="$FIXTURE"
export HL_RETIRE_DOCKER_PS_FILE="$FIXTURE/docker.ps"
export HL_RETIRE_TS_STATUS_FILE="$FIXTURE/tailscale-status.json"
export HL_RETIRE_TS_SERVE_FILE="$FIXTURE/tailscale-serve.json"
export HL_RETIRE_SYSTEMD_FILE="$FIXTURE/systemd.units"
export HL_RETIRE_RUNTIME_ROOT="$FIXTURE/runtime"
export HL_RETIRE_BACKUP_COMMAND="$FIXTURE/backup"
export HL_RETIRE_BACKUP_MARKER="$FIXTURE/backup-ran"
export HL_RETIRE_DOCKER_REMOVED="$FIXTURE/docker-removed"
export HL_RETIRE_COMMAND_LOG="$FIXTURE/commands.log"
export HL_RETIRE_DRAIN_WAIT_SECONDS=0

if bash "$ROOT/scripts/retire" demo >"$FIXTURE/no-apply.out" 2>&1; then
  echo "retire without --apply unexpectedly succeeded" >&2
  exit 1
fi
grep -Fq -- '--apply is required' "$FIXTURE/no-apply.out"

rm -f "$HL_RETIRE_COMMAND_LOG" "$HL_RETIRE_BACKUP_MARKER"
bash "$ROOT/scripts/retire" demo --dry-run >"$FIXTURE/dry-run.out"
grep -Fq 'DRY-RUN' "$FIXTURE/dry-run.out"
grep -Fq 'backup' "$FIXTURE/dry-run.out"
grep -Fq 'docker rm -f demo-web' "$FIXTURE/dry-run.out"
[[ ! -e "$HL_RETIRE_BACKUP_MARKER" ]]
[[ ! -e "$HL_RETIRE_COMMAND_LOG" ]]

# A retirement PR replaces APP.md with the tombstone (#778). The tombstone's
# former_service row must keep the plan resolvable after APP.md is gone.
mv "$FIXTURE/apps/demo/APP.md" "$FIXTURE/apps/demo/APP.md.saved"
bash "$ROOT/scripts/retire" demo --dry-run >"$FIXTURE/dry-run-tombstone.out"
grep -Fq 'tailscale serve drain svc:demo' "$FIXTURE/dry-run-tombstone.out"
mv "$FIXTURE/apps/demo/APP.md.saved" "$FIXTURE/apps/demo/APP.md"

# A plan stays read-only while another mutator owns the lock; apply returns
# contention before backup, drain, or cleanup begins.
lock="$FIXTURE/mutator.lock"
mkdir -p "$lock.d"
printf '%s\n' "$$" >"$lock.d/pid"
HL_MUTATOR_LOCK="$lock" HL_LOCK_FORCE_FALLBACK=1 \
  bash "$ROOT/scripts/retire" demo --dry-run >"$FIXTURE/locked-dry-run.out"
set +e
out="$(HL_MUTATOR_LOCK="$lock" HL_LOCK_FORCE_FALLBACK=1 \
  bash "$ROOT/scripts/retire" demo --apply 2>&1)"; code=$?
set -e
[[ "$code" -eq 75 ]]
grep -Fq 'holds' <<<"$out"
[[ ! -e "$HL_RETIRE_BACKUP_MARKER" ]]
[[ ! -e "$HL_RETIRE_COMMAND_LOG" ]]
rm -rf "$lock.d"

bash "$ROOT/scripts/retire" demo --apply >"$FIXTURE/apply.out"
grep -Fq 'tailscale serve drain svc:demo' "$HL_RETIRE_COMMAND_LOG"
grep -Fq 'tailscale serve clear svc:demo' "$HL_RETIRE_COMMAND_LOG"
grep -Fq 'systemctl disable --now homelab-demo.timer' "$HL_RETIRE_COMMAND_LOG"
grep -Fq 'demo-web' "$HL_RETIRE_DOCKER_REMOVED"
[[ -e "$HL_RETIRE_BACKUP_MARKER" ]]
if grep -Fq -- '-v' "$HL_RETIRE_COMMAND_LOG"; then
  echo 'retirement command targeted volumes' >&2
  exit 1
fi
grep -Fq 'Retirement apply evidence' "$FIXTURE/apps/demo/RETIREMENT.md"

printf 'demo-web|demo|/untrusted/path|example/demo:1\n' >"$HL_RETIRE_DOCKER_PS_FILE"
rm -f "$HL_RETIRE_COMMAND_LOG" "$HL_RETIRE_BACKUP_MARKER"
if bash "$ROOT/scripts/retire" demo --apply >"$FIXTURE/unsafe.out" 2>&1; then
  echo "retire accepted an unowned container" >&2
  exit 1
fi
grep -Fq 'Refusing' "$FIXTURE/unsafe.out"
[[ ! -e "$HL_RETIRE_BACKUP_MARKER" ]]

# Invariant: Unmanaged app rejection (fails closed)
rm -f "$HL_RETIRE_COMMAND_LOG" "$HL_RETIRE_BACKUP_MARKER"
if bash "$ROOT/scripts/retire" unmanaged-app --apply >"$FIXTURE/unmanaged.out" 2>&1; then
  echo "retire accepted an unmanaged app" >&2
  exit 1
fi
grep -Fq 'Refusing retirement of unmanaged-app' "$FIXTURE/unmanaged.out"
[[ ! -e "$HL_RETIRE_COMMAND_LOG" ]]

# Invariant: Missing rollback Compose material (fails closed before backup or cleanup)
printf 'demo-web|demo|/srv/homelab/infra/apps/demo|example/demo:1\n' >"$HL_RETIRE_DOCKER_PS_FILE"
rm -f "$FIXTURE/runtime/deployments/demo/compose.yaml"
rm -f "$HL_RETIRE_COMMAND_LOG" "$HL_RETIRE_BACKUP_MARKER"
if bash "$ROOT/scripts/retire" demo --apply >"$FIXTURE/missing-rollback.out" 2>&1; then
  echo "retire proceeded without rollback Compose material" >&2
  exit 1
fi
grep -Fq 'rollback Compose material is missing' "$FIXTURE/missing-rollback.out"
[[ ! -e "$HL_RETIRE_BACKUP_MARKER" ]]
[[ ! -e "$HL_RETIRE_COMMAND_LOG" ]]

# Restore rollback Compose material for subsequent test
cat >"$FIXTURE/runtime/deployments/demo/compose.yaml" <<'EOF'
services:
  web:
    image: example/demo:1
EOF

# Invariant: Failed preflight / stateful backup hook failure (halts before exposure or container cleanup)
cat >"$FIXTURE/bin/failing-backup" <<'EOF'
#!/usr/bin/env bash
echo "preflight backup hook failed" >&2
exit 1
EOF
chmod +x "$FIXTURE/bin/failing-backup"
export HL_RETIRE_BACKUP_COMMAND="$FIXTURE/bin/failing-backup"
rm -f "$HL_RETIRE_COMMAND_LOG" "$HL_RETIRE_DOCKER_REMOVED"
tombstone_size_before="$(wc -c <"$FIXTURE/apps/demo/RETIREMENT.md")"

if bash "$ROOT/scripts/retire" demo --apply >"$FIXTURE/failed-backup.out" 2>&1; then
  echo "retire proceeded despite failed preflight backup" >&2
  exit 1
fi
grep -Fq 'preflight backup hook failed' "$FIXTURE/failed-backup.out"
[[ ! -e "$HL_RETIRE_DOCKER_REMOVED" ]]
tombstone_size_after="$(wc -c <"$FIXTURE/apps/demo/RETIREMENT.md")"
[[ "$tombstone_size_before" -eq "$tombstone_size_after" ]]

echo "Retire script tests passed."
