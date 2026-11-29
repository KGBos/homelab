#!/usr/bin/env bash
# Fixture tests for the shared container-health classifier (#562).
# Proves status and reconcile --runtime share one factual state for
# the same Docker inventory, and that reporting commands only issue read verbs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

bash -n "$ROOT/scripts/lib/container-health.sh"
bash -n "$ROOT/scripts/status"
bash -n "$ROOT/scripts/reconcile"

for script in "$ROOT/scripts/status" "$ROOT/scripts/reconcile"; do
  grep -Fq 'lib/container-health.sh' "$script" || {
    echo "$script does not source the shared classifier" >&2
    exit 1
  }
done

# shellcheck source=../lib/container-health.sh
source "$ROOT/scripts/lib/container-health.sh"

assert_eq() {
  local label="$1" got="$2" want="$3"
  [[ "$got" == "$want" ]] || {
    echo "$label: got '$got' want '$want'" >&2
    exit 1
  }
}

classify() { hl_container_health_classify "$1" "$2"; }

# --- Direct classifier fixtures (no Docker) --------------------------------
rt_unless='{"web":{"restart":"unless-stopped","exit":0}}'
assert_eq 'running/healthy' \
  "$(classify '{"Name":"web","State":"running","Health":"healthy"}' "$rt_unless")" HEALTHY
assert_eq 'running/no-healthcheck array' \
  "$(classify '[{"Name":"web","State":"running","Health":""}]' "$rt_unless")" HEALTHY
assert_eq 'starting' \
  "$(classify '{"Name":"web","State":"running","Health":"starting"}' "$rt_unless")" STARTING
assert_eq 'unhealthy' \
  "$(classify '{"Name":"web","State":"running","Health":"unhealthy"}' "$rt_unless")" UNHEALTHY
assert_eq 'restarting' \
  "$(classify '{"Name":"web","State":"restarting","Health":""}' "$rt_unless")" RESTARTING
assert_eq 'stopped expected-to-run' \
  "$(classify '{"Name":"web","State":"exited","Health":""}' "$rt_unless")" STOPPED

failed_ps=$'{"Name":"web","State":"running","Health":"healthy"}\n{"Name":"init","State":"exited","Health":""}'
failed_rt='{"web":{"restart":"unless-stopped","exit":0},"init":{"restart":"no","exit":1}}'
assert_eq 'failed one-shot' "$(classify "$failed_ps" "$failed_rt")" UNHEALTHY

ok_ps=$'{"Name":"web","State":"running","Health":"healthy"}\n{"Name":"init","State":"exited","Health":""}'
ok_rt='{"web":{"restart":"unless-stopped","exit":0},"init":{"restart":"no","exit":0}}'
assert_eq 'successful one-shot with running sibling' "$(classify "$ok_ps" "$ok_rt")" HEALTHY
assert_eq 'successful one-shot only' \
  "$(classify '{"Name":"init","State":"exited","Health":""}' '{"init":{"restart":"no","exit":0}}')" HEALTHY

assert_eq 'empty string' "$(classify '' '{}')" EMPTY
assert_eq 'empty array' "$(classify '[]' '{}')" EMPTY
assert_eq 'unreadable JSON' "$(classify 'not-json' '{}')" UNKNOWN
assert_eq 'EMPTY deployed presents STOPPED' "$(hl_container_health_present EMPTY 1)" STOPPED
assert_eq 'EMPTY undeployed presents NOT_DEPLOYED' "$(hl_container_health_present EMPTY 0)" NOT_DEPLOYED

# Starting must not be swallowed into HEALTHY or UNHEALTHY; restarting must not
# be UNHEALTHY when Health is empty; a completed one-shot must not be STOPPED.
assert_eq 'starting beats healthy sibling' \
  "$(classify $'{"Name":"a","State":"running","Health":"healthy"}\n{"Name":"b","State":"running","Health":"starting"}' \
    '{"a":{"restart":"unless-stopped","exit":0},"b":{"restart":"unless-stopped","exit":0}}')" STARTING
assert_eq 'partial expected-to-run is UNHEALTHY' \
  "$(classify $'{"Name":"web","State":"running","Health":"healthy"}\n{"Name":"worker","State":"exited","Health":""}' \
    '{"web":{"restart":"unless-stopped","exit":0},"worker":{"restart":"unless-stopped","exit":0}}')" UNHEALTHY

# --- Shared fake Docker inventory for all three commands -------------------
tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

fix="$tmp/repo"
mkdir -p "$fix/config" "$fix/runtime/deployments" "$fix/bin" "$fix/ps" \
  "$fix/hosts/core/systemd" "$fix/backups/automated/20260824-120000" \
  "$fix/scripts"
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n/dev/zram0\tpartition\t4194300\t0\t100\n' \
  >"$tmp/proc-swaps"

apps=(healthyapp startingapp unhealthyapp restartingapp stoppedapp \
  failedinitapp oneshotokapp oneshotonlyapp emptyapp undeployedapp)
printf '%s\n' "${apps[@]}" >"$fix/config/managed-apps.txt"
for app in "${apps[@]}"; do
  mkdir -p "$fix/apps/$app"
  printf 'services:\n  %s:\n    image: demo@sha256:x\n' "$app" >"$fix/apps/$app/compose.yaml"
  cat >"$fix/apps/$app/APP.md" <<EOF
<!--
name: $app
verify: true
-->
EOF
done

git -C "$fix" -c init.defaultBranch=master init -q
git -C "$fix" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false add .
git -C "$fix" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -qm seed
head="$(git -C "$fix" rev-parse HEAD)"
for app in "${apps[@]}"; do
  [[ "$app" == undeployedapp ]] && continue
  mkdir -p "$fix/runtime/deployments/$app"
  cp "$fix/apps/$app/compose.yaml" "$fix/runtime/deployments/$app/compose.yaml"
  sha="$(sha256sum "$fix/apps/$app/compose.yaml" | awk '{print $1}')"
  jq -n --arg commit "$head" --arg sha "$sha" '{commit:$commit,compose_sha256:$sha}' \
    >"$fix/runtime/deployments/$app.json"
done

printf x >"$fix/hosts/core/systemd/srv-media.mount"
printf x >"$fix/hosts/core/systemd/homelab-backup.timer"
printf x >"$fix/backups/automated/20260824-120000/secrets.tar.age"
printf '{"BackendState":"Running"}' >"$fix/tailscale.json"

# Inventory: NDJSON like live `docker compose ps --format json`.
printf '{"Name":"healthyapp-web","State":"running","Health":"healthy"}\n' >"$fix/ps/healthyapp.json"
printf '{"Name":"startingapp-web","State":"running","Health":"starting"}\n' >"$fix/ps/startingapp.json"
printf '{"Name":"unhealthyapp-web","State":"running","Health":"unhealthy"}\n' >"$fix/ps/unhealthyapp.json"
printf '{"Name":"restartingapp-web","State":"restarting","Health":""}\n' >"$fix/ps/restartingapp.json"
printf '{"Name":"stoppedapp-web","State":"exited","Health":""}\n' >"$fix/ps/stoppedapp.json"
cat >"$fix/ps/failedinitapp.json" <<'EOF'
{"Name":"failedinitapp-web","State":"running","Health":"healthy"}
{"Name":"failedinitapp-init","State":"exited","Health":""}
EOF
cat >"$fix/ps/oneshotokapp.json" <<'EOF'
{"Name":"oneshotokapp-web","State":"running","Health":"healthy"}
{"Name":"oneshotokapp-init","State":"exited","Health":""}
EOF
printf '{"Name":"oneshotonlyapp-init","State":"exited","Health":""}\n' >"$fix/ps/oneshotonlyapp.json"
# emptyapp and undeployedapp have no ps file: compose ps succeeds with no rows.

cat >"$fix/inspect.txt" <<'EOF'
/healthyapp-web|0|unless-stopped
/startingapp-web|0|unless-stopped
/unhealthyapp-web|0|unless-stopped
/restartingapp-web|0|unless-stopped
/stoppedapp-web|0|unless-stopped
/failedinitapp-web|0|unless-stopped
/failedinitapp-init|1|no
/oneshotokapp-web|0|unless-stopped
/oneshotokapp-init|0|no
/oneshotonlyapp-init|0|no
EOF

cat >"$fix/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-n" ]] && shift
exec "$@"
EOF
cat >"$fix/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
cmd="$1"
case "$cmd" in
  is-active) echo active; exit 0 ;;
  is-enabled) echo enabled; exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat >"$fix/bin/tailscale" <<EOF
#!/usr/bin/env bash
cat "$fix/tailscale.json"
EOF
cat >"$fix/bin/docker" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$tmp/docker.log"
if [[ "\${DOCKER_DOWN:-0}" == 1 ]]; then exit 1; fi
case "\${1:-}" in
  info) exit 0 ;;
  compose)
    app=""; prev=""
    for i in "\$@"; do
      [[ "\$prev" == "--project-directory" ]] && app="\$(basename "\$i")"
      prev="\$i"
    done
    f="$fix/ps/\${app}.json"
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
      grep -F "/\$name|" "$fix/inspect.txt" 2>/dev/null || printf '/%s|0|unknown\n' "\$name"
    done
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$fix/bin/"*

if date -d '2000-01-01 00:00:00 UTC' +%s >/dev/null 2>&1; then
  stamp_now="$(date -d '2026-08-24 13:00:00 UTC' +%s)"
else
  stamp_now="$(date -j -u -f '%Y-%m-%d %H:%M:%S' '2026-08-24 13:00:00' +%s)"
fi

export PATH="$fix/bin:$PATH"
common_env() {
  HL_ROOT="$fix" \
    HL_RECONCILE_ROOT="$fix" \
    HL_MANAGED_FILE="$fix/config/managed-apps.txt" \
    HL_RUNTIME_ROOT="$fix/runtime" \
    HL_BACKUP_ROOT="$fix/backups/automated" \
    HL_SYSTEMD_UNITS_DIR="$fix/hosts/core/systemd" \
    HL_NOW_EPOCH="$stamp_now" \
    HL_PROC_SWAPS="$tmp/proc-swaps" \
    "$@"
}

status_health() {
  local app="$1"
  common_env "$ROOT/scripts/status" --json | jq -r --arg app "$app" '
    .apps[] | select(.app == $app) | .health'
}

reconcile_state() {
  local app="$1" line
  line="$(common_env "$ROOT/scripts/reconcile" --runtime "$app" | grep -E '^(HEALTHY|STARTING|UNHEALTHY|RESTARTING|STOPPED|NOT DEPLOYED|UNKNOWN) ' | head -1)"
  case "$line" in
    'NOT DEPLOYED'*) printf 'NOT_DEPLOYED' ;;
    *) printf '%s' "${line%% *}" ;;
  esac
}

# Same fixture, same factual state from status and reconcile. EMPTY maps to
# STOPPED for both when a deployment record exists; undeployed EMPTY is the
# #436 exception (status HEALTH column stays STOPPED, reconcile prints
# NOT_DEPLOYED from the deploy record, not from a second health rule).
expect_shared=(
  healthyapp:HEALTHY
  startingapp:STARTING
  unhealthyapp:UNHEALTHY
  restartingapp:RESTARTING
  stoppedapp:STOPPED
  failedinitapp:UNHEALTHY
  oneshotokapp:HEALTHY
  oneshotonlyapp:HEALTHY
  emptyapp:STOPPED
)
for pair in "${expect_shared[@]}"; do
  app="${pair%%:*}"; want="${pair##*:}"
  got_status="$(status_health "$app")"
  got_reconcile="$(reconcile_state "$app")"
  assert_eq "status $app" "$got_status" "$want"
  assert_eq "reconcile $app" "$got_reconcile" "$want"
done
assert_eq 'status undeployed empty' "$(status_health undeployedapp)" STOPPED
assert_eq 'reconcile undeployed empty' "$(reconcile_state undeployedapp)" NOT_DEPLOYED

# Unavailable Docker: status and reconcile report UNKNOWN; reconcile --runtime exits 3; status still exits 0.
set +e
status_down="$(DOCKER_DOWN=1 common_env "$ROOT/scripts/status" --json)"
status_down_rc=$?
reconcile_down="$(DOCKER_DOWN=1 common_env "$ROOT/scripts/reconcile" --runtime healthyapp)"
reconcile_down_rc=$?
set -e
[[ "$status_down_rc" -eq 0 ]] || {
  echo "status must keep exit 0 when Docker is down (got $status_down_rc)" >&2
  exit 1
}
assert_eq 'status unavailable' "$(jq -r '.apps[] | select(.app=="healthyapp") | .health' <<<"$status_down")" UNKNOWN
[[ "$reconcile_down_rc" -eq 3 ]] || {
  echo "reconcile --runtime must exit 3 when Docker is down (got $reconcile_down_rc)" >&2
  exit 1
}
grep -Fq 'UNKNOWN       healthyapp' <<<"$reconcile_down"
# Reporting commands stay read-only: no mutation verbs in the Docker log.
if grep -Eq ' (up|down|start|stop|restart|kill|rm|create|scale)( |$)' "$tmp/docker.log"; then
  echo "reporting commands must not invoke any docker mutation verb" >&2
  cat "$tmp/docker.log" >&2
  exit 1
fi
# The unavailable runs plus the earlier reports should have issued only
# compose ps / inspect / info.
if grep -Eqv '^(info|compose .* ps --all --format json|inspect --format )' "$tmp/docker.log"; then
  echo "unexpected docker invocation in reporting path:" >&2
  cat "$tmp/docker.log" >&2
  exit 1
fi

echo "Container-health classifier tests passed."
