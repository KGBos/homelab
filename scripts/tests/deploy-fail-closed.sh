#!/usr/bin/env bash
# Issue #433 regression: every mandatory deploy stage must fail closed in BOTH
# the single-app and the `--all` path.
#
# The --all loop calls deploy_one from `if ! deploy_one "$app"`, and that `!`
# disables errexit for the whole function body. Before #433, only the pre-deploy
# backup (#184) returned explicitly, so a failed preflight, `compose config`,
# pull, `up --wait`, reload/restart or metadata write fell through to the next
# stage and still printed the success summary and wrote
# $HL_RUNTIME_ROOT/deployments/<app>.json.
#
# This suite injects one failure at a time in a throwaway fixture repository and
# asserts, per stage and per path: nonzero exit, no deployments/<app>.json, no
# success summary, and no later stage in the fake docker log.
#
# Issue #466 adds one more invariant: metadata publication is staged and
# failure-safe. A failed compose-snapshot write must leave the previous
# deployments/<app>.json byte-identical, with no torn files or stray staging
# files left behind.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fixture="$(mktemp -d)"
cleanup() { rm -rf "$fixture"; }
trap cleanup EXIT

repo="$fixture/repo"
runtime="$fixture/runtime"
mkdir -p "$repo/scripts/lib" "$repo/apps/alpha" "$repo/apps/bravo/operations" "$fixture/bin"

# The deploy entrypoint and its libraries are copied verbatim from the checkout
# under test, so the fixture repo runs the real script with a controlled roster.
cp "$ROOT/scripts/deploy" "$repo/scripts/deploy"
chmod +x "$repo/scripts/deploy"
cp "$ROOT/scripts/lib/ui.sh" "$repo/scripts/lib/ui.sh"
cp "$ROOT/scripts/lib/lock.sh" "$repo/scripts/lib/lock.sh"
cp "$ROOT/scripts/lib/deploy-record.sh" "$repo/scripts/lib/deploy-record.sh"
cp "$ROOT/scripts/lib/deployment-relevance.sh" "$repo/scripts/lib/deployment-relevance.sh"
cp "$ROOT/scripts/lib/deployment-relevance.py" "$repo/scripts/lib/deployment-relevance.py"
cp "$ROOT/scripts/lib/core-apps.sh" "$repo/scripts/lib/core-apps.sh"
cp "$ROOT/scripts/lib/stamp-contract.sh" "$repo/scripts/lib/stamp-contract.sh"

# alpha: no hooks, so it exercises config/pull/up/restart/ps/metadata directly.
cat >"$repo/apps/alpha/compose.yaml" <<'EOF'
services:
  alpha:
    image: example.invalid/alpha:1
EOF
# bravo: has preflight and reload hooks whose outcome is injected, plus a clean
# run used as the healthy app in the --all continuation test.
cat >"$repo/apps/bravo/compose.yaml" <<'EOF'
services:
  bravo:
    image: example.invalid/bravo:1
EOF
cat >"$repo/apps/bravo/operations/preflight" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'bravo:preflight\n' >>"${FAKE_HOOK_LOG:?}"
[[ "${FAKE_PREFLIGHT_RC:-0}" -eq 0 ]] || exit "${FAKE_PREFLIGHT_RC}"
EOF
cat >"$repo/apps/bravo/operations/reload" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'bravo:reload\n' >>"${FAKE_HOOK_LOG:?}"
printf 'bravo:reload\n' >>"${FAKE_DOCKER_LOG:?}"
[[ "${FAKE_RELOAD_RC:-0}" -eq 0 ]] || exit "${FAKE_RELOAD_RC}"
EOF
chmod +x "$repo/apps/bravo/operations/preflight" "$repo/apps/bravo/operations/reload"

printf 'alpha\nbravo\n' >"$fixture/managed-apps.txt"
printf '# no stateful apps in this fixture\n' >"$fixture/stateful-apps.txt"

# check_repo requires ROOT to be inside a git work tree; --allow-dirty keeps the
# run independent of the fixture's own working-tree state.
git -C "$repo" init -q
git -C "$repo" symbolic-ref HEAD refs/heads/master
git -C "$repo" add -A
git -C "$repo" \
  -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
  -c commit.gpgsign=false commit -qm 'fixture: deploy fail-closed'

# sudo: -n docker passthrough, the generic stateful backup hook (unused here),
# real install for every metadata write except the injected failure, so a
# wrongly-continued deploy really does leave a metadata file behind.
cat >"$fixture/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == '-n' ]] && shift
case "${1:-}" in
  docker)
    shift
    exec docker "$@"
    ;;
  */homelab-backup.sh)
    echo 'simulated pre-deploy backup failure' >&2
    exit 42
    ;;
  install)
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-dir && "${2:-}" == '-d' ]]; then
      echo 'simulated deployment metadata directory install failure' >&2
      exit 61
    fi
    # Fail only the staged deployments/<app>.json.new write; nothing is
    # committed from staging after this failure, so the live record and
    # snapshot stay untouched.
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-json && "${2:-}" == '-m' && "${5:-}" == *.json.new ]]; then
      echo 'simulated deployment metadata install failure' >&2
      exit 62
    fi
    # Fail only the staged compose-snapshot write; the previous record must
    # survive byte-identical (#466).
    if [[ "${FAKE_SUDO_FAIL:-none}" == meta-snapshot && "${2:-}" == '-m' && "${5:-}" == *.yaml.new ]]; then
      echo 'simulated deployment compose-snapshot install failure' >&2
      exit 63
    fi
    shift
    exec install "$@"
    ;;
  *)
    exec "$@"
    ;;
esac
EOF

# docker: logs Compose stages, serves config/ps JSON fixtures, and fails an
# injected stage. Poll fixtures live under FAKE_PS_DIR as 1.json, 2.json, etc.
cat >"$fixture/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
app="${3:-}"; app="${app##*/}"
cmd="${6:-unknown}"
sub="${7:-}"
token="$cmd"
case "$cmd:$sub" in
  config:--quiet|config:--images) token="$cmd $sub" ;;
  config:--format) token="$cmd --format ${8:-}" ;;
  ps:--all) token="$cmd --all --format ${9:-}" ;;
  *) [[ -z "$sub" ]] || token="$cmd $sub" ;;
esac
printf '%s\n' "$token" >>"${FAKE_DOCKER_LOG:?}"
# FAKE_DOCKER_FAIL injects the failing stage; FAKE_DOCKER_FAIL_APP narrows it to
# one app so a --all run can fail alpha and still exercise a healthy bravo.
if [[ -n "${FAKE_DOCKER_FAIL:-}" && "$token" == "$FAKE_DOCKER_FAIL" ]]; then
  if [[ -z "${FAKE_DOCKER_FAIL_APP:-}" || "$app" == "$FAKE_DOCKER_FAIL_APP" ]]; then
    echo "simulated ${token} failure in ${app}" >&2
    exit 51
  fi
fi
if [[ "$token" == 'config --format json' ]]; then
  if [[ -n "${FAKE_CONFIG_JSON:-}" ]]; then
    printf '%s\n' "$FAKE_CONFIG_JSON"
  else
    printf '{"services":{"%s":{"restart":"unless-stopped"}}}\n' "$app"
  fi
elif [[ "$token" == 'ps --all --format json' ]]; then
  [[ -z "${FAKE_PS_SLEEP:-}" ]] || sleep "$FAKE_PS_SLEEP"
  if [[ -f "${FAKE_PS_COUNT_FILE:-}" ]]; then
    poll="$(cat "$FAKE_PS_COUNT_FILE")"
  else
    poll=0
  fi
  poll=$((poll + 1))
  printf '%s\n' "$poll" >"${FAKE_PS_COUNT_FILE:?}"
  if [[ -f "${FAKE_PS_DIR:-}/$app/$poll.json" ]]; then
    cat "$FAKE_PS_DIR/$app/$poll.json"
  elif [[ -f "${FAKE_PS_DIR:-}/$poll.json" ]]; then
    cat "$FAKE_PS_DIR/$poll.json"
  elif [[ -n "${FAKE_PS_JSON:-}" ]]; then
    printf '%s\n' "$FAKE_PS_JSON"
  else
    printf '[{"Service":"%s","State":"running","Health":"healthy","ExitCode":0}]\n' "$app"
  fi
fi
exit 0
EOF
chmod +x "$fixture/bin/sudo" "$fixture/bin/docker"

FAKE_DOCKER_FAIL='' FAKE_DOCKER_FAIL_APP='' FAKE_SUDO_FAIL='none'
FAKE_PREFLIGHT_RC=0 FAKE_RELOAD_RC=0
FAKE_CONFIG_JSON='' FAKE_PS_JSON=''
WAIT_TIMEOUT=180 HL_HEALTH_POLL_SECONDS=2
export FAKE_DOCKER_FAIL FAKE_DOCKER_FAIL_APP FAKE_SUDO_FAIL FAKE_PREFLIGHT_RC FAKE_RELOAD_RC
export FAKE_CONFIG_JSON FAKE_PS_JSON
export WAIT_TIMEOUT HL_HEALTH_POLL_SECONDS

docker_log=''
out=''
code=0

fail() {
  echo "$1" >&2
  printf 'exit=%s\n' "$code" >&2
  printf '%s\n' "${out:-<no output>}" >&2
  [[ -f "$docker_log" ]] && { echo '--- docker log ---' >&2; cat "$docker_log" >&2; }
  exit 1
}

run_deploy() {
  local label="$1"
  shift
  docker_log="$fixture/docker.$label.log"
  : >"$docker_log"
  : >"$fixture/hooks.$label.log"
  set +e
  out="$(
    PATH="$fixture/bin:$PATH" \
      FAKE_DOCKER_LOG="$docker_log" \
      FAKE_HOOK_LOG="$fixture/hooks.$label.log" \
      FAKE_PS_DIR="$fixture/ps.$label" \
      FAKE_PS_COUNT_FILE="$fixture/ps-count.$label" \
      WAIT_TIMEOUT="$WAIT_TIMEOUT" \
      HL_HEALTH_POLL_SECONDS="$HL_HEALTH_POLL_SECONDS" \
      HL_MANAGED_FILE="$fixture/managed-apps.txt" \
      HL_STATEFUL_FILE="$fixture/stateful-apps.txt" \
      HL_RUNTIME_ROOT="$runtime" \
      HL_MUTATOR_LOCK="$fixture/mutator.lock.$label" \
      HL_LOCK_FORCE_FALLBACK=1 \
      NO_COLOR=1 \
      "$repo/scripts/deploy" --allow-dirty "$@" 2>&1
  )"
  code=$?
  set -e
}

# A failed mandatory stage must not report success or persist success metadata.
expect_failure() {
  local label="$1" app="$2" message="$3"
  [[ "$code" -ne 0 ]] || fail "$label: deploy exited 0 after an injected failure"
  [[ ! -e "$runtime/deployments/$app.json" ]] || fail "$label: wrote deployments/$app.json after a failed stage"
  grep -Fq "$message" <<<"$out" || fail "$label: missing failure message '$message'"
  if grep -Fq 'Summary' <<<"$out"; then
    fail "$label: printed the success summary after a failed stage"
  fi
}

assert_stage_ran() {
  local label="$1" stage="$2"
  grep -Fqx "$stage" "$docker_log" || fail "$label: stage '$stage' did not run"
}

assert_stage_skipped() {
  local label="$1" stage="$2"
  if grep -Fqx "$stage" "$docker_log"; then
    fail "$label: stage '$stage' ran after the injected failure"
  fi
}

assert_stage_count() {
  local label="$1" stage="$2" want="$3" got
  got="$(grep -Fxc "$stage" "$docker_log" || true)"
  [[ "$got" == "$want" ]] || fail "$label: stage '$stage' ran $got time(s), expected $want"
}

assert_stage_after() {
  local label="$1" before="$2" after="$3" before_line after_line
  before_line="$(grep -nF -m1 "$before" "$docker_log" | cut -d: -f1 || true)"
  after_line="$(grep -nF -m1 "$after" "$docker_log" | cut -d: -f1 || true)"
  [[ -n "$before_line" && -n "$after_line" && "$before_line" -lt "$after_line" ]] || \
    fail "$label: expected '$after' after '$before'"
}

# --- --all path: a failed app must not stop, nor be reported as successful ---
# This is the path the #433 bug lived in: `if ! deploy_one "$app"` disables
# errexit inside deploy_one, so a failed stage used to fall through to the
# metadata write and the success summary.

FAKE_DOCKER_FAIL='pull'
FAKE_DOCKER_FAIL_APP=alpha
run_deploy all-pull --all
[[ "$code" -ne 0 ]] || fail 'all-pull: --all exited 0 while alpha failed'
grep -Eq 'Failed apps:.*alpha' <<<"$out" || fail 'all-pull: alpha was not listed in the failed-app summary'
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'all-pull: wrote alpha metadata despite the pull failure'
[[ -e "$runtime/deployments/bravo.json" ]] || fail 'all-pull: bravo was not deployed after alpha failed'
grep -Fq 'bravo:preflight' "$fixture/hooks.all-pull.log" || fail 'all-pull: --all did not continue to bravo'
grep -Fq 'bravo:reload' "$fixture/hooks.all-pull.log" || fail 'all-pull: bravo reload hook did not run'
# Exactly one app reached the success summary; alpha must not be reported as one.
[[ "$(grep -c 'Summary' <<<"$out")" -eq 1 ]] || fail 'all-pull: the failed app reached the success summary'
# Stage counts across the whole --all run: alpha must stop at pull, so only
# bravo validates/pulls/recreates/reads state/writes metadata.
assert_stage_count all-pull 'config --quiet' 2
assert_stage_count all-pull pull 2
assert_stage_count all-pull 'up -d' 1
assert_stage_count all-pull restart 0
assert_stage_count all-pull ps 1
assert_stage_count all-pull 'config --images' 1
# And in order: alpha validates then fails at pull; only bravo continues.
expected_stages='config --quiet
pull
config --quiet
pull
up -d
bravo:reload
config --format json
ps --all --format json
ps
config --images'
[[ "$(cat "$docker_log")" == "$expected_stages" ]] || fail 'all-pull: docker stages did not run in the expected order'

# A failing mandatory stage must stop that app before the metadata write even
# when the previous app in the same --all run succeeded.
FAKE_DOCKER_FAIL='up -d'
FAKE_DOCKER_FAIL_APP=alpha
run_deploy all-up --all
[[ "$code" -ne 0 ]] || fail 'all-up: --all exited 0 while alpha failed'
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'all-up: wrote alpha metadata despite the compose up failure'
[[ -e "$runtime/deployments/bravo.json" ]] || fail 'all-up: bravo was not deployed after alpha failed'

# A failed post-restart wait remains app-scoped in --all: bravo still deploys.
FAKE_DOCKER_FAIL='ps --all --format json'
FAKE_DOCKER_FAIL_APP=alpha
rm -rf "$runtime"
run_deploy all-post-restart --all
[[ "$code" -ne 0 ]] || fail 'all-post-restart: --all exited 0 while alpha failed'
grep -Fq 'alpha: post-restart health check failed' <<<"$out" || fail 'all-post-restart: missing alpha post-restart health failure'
grep -Eq 'Failed apps:.*alpha' <<<"$out" || fail 'all-post-restart: alpha was not listed as failed'
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'all-post-restart: wrote alpha metadata after failed post-restart wait'
[[ -s "$runtime/deployments/bravo.json" ]] || fail 'all-post-restart: bravo did not deploy after alpha failed'
assert_stage_ran all-post-restart 'ps --all --format json'
assert_stage_after all-post-restart restart 'ps --all --format json'

# A failing preflight hook must not be reported as a successful app either.
FAKE_DOCKER_FAIL=''
FAKE_DOCKER_FAIL_APP=''
FAKE_PREFLIGHT_RC=7
rm -f "$runtime/deployments/bravo.json"
run_deploy all-preflight --all
[[ "$code" -ne 0 ]] || fail 'all-preflight: --all exited 0 while bravo failed'
grep -Eq 'Failed apps:.*bravo' <<<"$out" || fail 'all-preflight: bravo was not listed in the failed-app summary'
[[ ! -e "$runtime/deployments/bravo.json" ]] || fail 'all-preflight: wrote bravo metadata despite the preflight failure'
[[ -e "$runtime/deployments/alpha.json" ]] || fail 'all-preflight: alpha was not deployed after bravo failed'
FAKE_PREFLIGHT_RC=0
rm -rf "$runtime"

# (#466) A failed metadata publication in the --all path must fail closed for
# every affected app: no records persisted, no success output.
FAKE_DOCKER_FAIL=''
FAKE_DOCKER_FAIL_APP=''
FAKE_SUDO_FAIL=meta-snapshot
run_deploy all-meta-snapshot --all
[[ "$code" -ne 0 ]] || fail 'all-meta-snapshot: --all exited 0 after injected metadata failures'
grep -Eq 'Failed apps:.*alpha' <<<"$out" || fail 'all-meta-snapshot: alpha was not listed as failed'
grep -Eq 'Failed apps:.*bravo' <<<"$out" || fail 'all-meta-snapshot: bravo was not listed as failed'
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'all-meta-snapshot: wrote alpha metadata despite the failed snapshot write'
[[ ! -e "$runtime/deployments/bravo.json" ]] || fail 'all-meta-snapshot: wrote bravo metadata despite the failed snapshot write'
! grep -Fq 'Summary' <<<"$out" || fail 'all-meta-snapshot: printed a success summary after failed metadata writes'
FAKE_SUDO_FAIL=none
rm -rf "$runtime"

# --- single-app path, alpha has no hooks -------------------------------------

FAKE_DOCKER_FAIL='config --quiet'
run_deploy single-config alpha
expect_failure single-config alpha 'alpha: compose config validation failed (exit 51)'
assert_stage_ran single-config 'config --quiet'
assert_stage_skipped single-config pull
assert_stage_skipped single-config 'up -d'
assert_stage_skipped single-config restart
assert_stage_skipped single-config ps
assert_stage_skipped single-config 'config --images'

FAKE_DOCKER_FAIL='pull'
run_deploy single-pull alpha
expect_failure single-pull alpha 'alpha: image pull failed (exit 51)'
assert_stage_skipped single-pull 'up -d'
assert_stage_skipped single-pull restart
assert_stage_skipped single-pull ps
assert_stage_skipped single-pull 'config --images'

FAKE_DOCKER_FAIL='up -d'
run_deploy single-up alpha
expect_failure single-up alpha 'alpha: compose up failed (exit 51)'
assert_stage_ran single-up 'up -d'
assert_stage_skipped single-up restart
assert_stage_skipped single-up ps
assert_stage_skipped single-up 'config --images'

# --no-wait takes the other `compose up` branch and must fail closed too.
run_deploy single-up-nowait --no-wait alpha
expect_failure single-up-nowait alpha 'alpha: compose up failed (exit 51)'
assert_stage_ran single-up-nowait 'up -d'
assert_stage_skipped single-up-nowait ps
assert_stage_skipped single-up-nowait 'config --images'

# alpha has no reload hook and an unrecorded deployment, so the bind-mount
# restart stage runs instead of the reload hook.
FAKE_DOCKER_FAIL='restart'
run_deploy single-restart alpha
expect_failure single-restart alpha 'alpha: container restart failed (exit 51)'
assert_stage_skipped single-restart ps
assert_stage_skipped single-restart 'config --images'

FAKE_DOCKER_FAIL='ps --all --format json'
run_deploy single-post-restart alpha
expect_failure single-post-restart alpha 'alpha: post-restart health check failed'
assert_stage_ran single-post-restart restart
assert_stage_ran single-post-restart 'ps --all --format json'
assert_stage_after single-post-restart restart 'ps --all --format json'
assert_stage_skipped single-post-restart ps
assert_stage_skipped single-post-restart 'config --images'

FAKE_DOCKER_FAIL='config --format json'
run_deploy single-post-restart-config alpha
expect_failure single-post-restart-config alpha 'alpha: post-restart health check failed (exit 51)'
assert_stage_skipped single-post-restart-config 'ps --all --format json'
assert_stage_skipped single-post-restart-config 'config --images'

FAKE_DOCKER_FAIL='ps'
run_deploy single-ps alpha
expect_failure single-ps alpha 'alpha: compose ps failed (exit 51)'
assert_stage_skipped single-ps 'config --images'

# --- single-app path, hook stages (bravo) ------------------------------------

FAKE_DOCKER_FAIL=''
FAKE_PREFLIGHT_RC=7
run_deploy single-preflight bravo
expect_failure single-preflight bravo 'bravo: preflight hook failed (exit 7)'
grep -Fq 'bravo:preflight' "$fixture/hooks.single-preflight.log" || fail 'single-preflight: preflight hook did not run'
[[ -s "$docker_log" ]] && fail 'single-preflight: docker ran after a failed preflight hook'

FAKE_PREFLIGHT_RC=0
FAKE_RELOAD_RC=9
run_deploy single-reload bravo
expect_failure single-reload bravo 'bravo: reload hook failed (exit 9)'
grep -Fq 'bravo:reload' "$fixture/hooks.single-reload.log" || fail 'single-reload: reload hook did not run'
assert_stage_skipped single-reload ps
assert_stage_skipped single-reload 'config --images'

FAKE_RELOAD_RC=0
FAKE_DOCKER_FAIL='ps --all --format json'
FAKE_DOCKER_FAIL_APP=bravo
run_deploy single-reload-health bravo
expect_failure single-reload-health bravo 'bravo: post-restart health check failed'
assert_stage_ran single-reload-health 'ps --all --format json'
assert_stage_after single-reload-health bravo:reload 'ps --all --format json'
assert_stage_skipped single-reload-health ps
assert_stage_skipped single-reload-health 'config --images'
FAKE_DOCKER_FAIL=''
FAKE_DOCKER_FAIL_APP=''

# Read-only health results must fail closed before metadata and later stages.
FAKE_PS_JSON='[{"Service":"alpha","State":"exited","Health":"","ExitCode":7}]'
run_deploy exited-nonzero alpha
expect_failure exited-nonzero alpha 'alpha: post-restart health check failed'
grep -Fq 'alpha: post-restart health check failed: alpha (exited, exit 7)' <<<"$out" || fail 'exited-nonzero: missing the service state in the failure message'
assert_stage_skipped exited-nonzero 'config --images'
assert_stage_skipped exited-nonzero ps
FAKE_PS_JSON='[{"Service":"alpha","State":"exited","Health":"","ExitCode":0}]'
run_deploy exited-long-running alpha
expect_failure exited-long-running alpha 'alpha: post-restart health check failed'
grep -Fq 'alpha: post-restart health check failed: alpha (exited)' <<<"$out" || fail 'exited-long-running: missing the service state in the failure message'
FAKE_PS_JSON='[]'
run_deploy missing-container alpha
expect_failure missing-container alpha 'alpha: post-restart health check failed'
grep -Fq 'alpha: post-restart health check failed: alpha (no container)' <<<"$out" || fail 'missing-container: missing service name in the failure message'

# A cleanly exited one-shot (waited on with service_completed_successfully) can
# be ready beside an ordinary healthy service.
FAKE_CONFIG_JSON='{"services":{"init":{"restart":"no"},"alpha":{"depends_on":{"init":{"condition":"service_completed_successfully"}}}}}'
FAKE_PS_JSON='[{"Service":"init","State":"exited","Health":"","ExitCode":0},{"Service":"alpha","State":"running","Health":"healthy","ExitCode":0}]'
rm -rf "$runtime"
run_deploy one-shot alpha
[[ "$code" -eq 0 ]] || fail "one-shot: expected exit 0, got $code"
assert_stage_ran one-shot 'ps --all --format json'

# A one-shot still running is pending, not ready: it passes once it exits 0 and
# times out if it never finishes.
oneshot_ps() { printf '[{"Service":"init","State":"%s","Health":"","ExitCode":0},{"Service":"alpha","State":"running","Health":"healthy","ExitCode":0}]\n' "$1"; }
mkdir -p "$fixture/ps.one-shot-finishes/alpha"
oneshot_ps running >"$fixture/ps.one-shot-finishes/alpha/1.json"
oneshot_ps exited >"$fixture/ps.one-shot-finishes/alpha/2.json"
FAKE_PS_JSON='' WAIT_TIMEOUT=2 HL_HEALTH_POLL_SECONDS=0.2
rm -rf "$runtime"
run_deploy one-shot-finishes alpha
[[ "$code" -eq 0 ]] || fail "one-shot-finishes: expected exit 0, got $code"
assert_stage_count one-shot-finishes 'ps --all --format json' 2
FAKE_PS_JSON="$(oneshot_ps running)" WAIT_TIMEOUT=3
rm -rf "$runtime"
run_deploy one-shot-stuck alpha
expect_failure one-shot-stuck alpha 'alpha: post-restart health check timed out: init'
WAIT_TIMEOUT=180 HL_HEALTH_POLL_SECONDS=2
FAKE_PS_JSON='[{"Service":"init","State":"exited","Health":"","ExitCode":0},{"Service":"alpha","State":"running","Health":"healthy","ExitCode":0}]'

# Restart "no" is Compose's default, so it alone does not make a one-shot.
FAKE_CONFIG_JSON='{"services":{"init":{"restart":"no"},"alpha":{}}}'
rm -rf "$runtime"
run_deploy default-policy-exited alpha
expect_failure default-policy-exited alpha 'alpha: post-restart health check failed: init (exited)'
FAKE_CONFIG_JSON=''
FAKE_PS_JSON=''

# Both NDJSON and array Compose output are accepted; starting polls until ready.
mkdir -p "$fixture/ps.starting-then-healthy/alpha"
printf '%s\n' '{"Service":"alpha","State":"running","Health":"starting","ExitCode":0}' >"$fixture/ps.starting-then-healthy/alpha/1.json"
printf '%s\n' '{"Service":"alpha","State":"running","Health":"healthy","ExitCode":0}' >"$fixture/ps.starting-then-healthy/alpha/2.json"
WAIT_TIMEOUT=2 HL_HEALTH_POLL_SECONDS=0.2
rm -rf "$runtime"
run_deploy starting-then-healthy alpha
[[ "$code" -eq 0 ]] || fail "starting-then-healthy: expected exit 0, got $code"
assert_stage_count starting-then-healthy 'ps --all --format json' 2
WAIT_TIMEOUT=180 HL_HEALTH_POLL_SECONDS=2

FAKE_PS_JSON='[{"Service":"alpha","State":"running","Health":"unhealthy","ExitCode":0}]'
WAIT_TIMEOUT=1 HL_HEALTH_POLL_SECONDS=0.2
rm -rf "$runtime"
run_deploy stuck-unhealthy alpha
expect_failure stuck-unhealthy alpha 'alpha: post-restart health check failed'
grep -Fq 'alpha: post-restart health check timed out' <<<"$out" || fail 'stuck-unhealthy: missing timeout message'
WAIT_TIMEOUT=180 HL_HEALTH_POLL_SECONDS=2
FAKE_PS_JSON=''

# A stalled `compose ps` is cut off at WAIT_TIMEOUT instead of hanging deploy.
FAKE_PS_SLEEP=30 WAIT_TIMEOUT=1
export FAKE_PS_SLEEP
rm -rf "$runtime"
stalled_start=$SECONDS
run_deploy stalled-ps alpha
expect_failure stalled-ps alpha 'alpha: post-restart health check failed (exit 124)'
(( SECONDS - stalled_start < 10 )) || fail 'stalled-ps: health check was not bounded by WAIT_TIMEOUT'
FAKE_PS_SLEEP='' WAIT_TIMEOUT=180

# --all reports the failed service while allowing the next healthy app through.
mkdir -p "$fixture/ps.all-health-fail/alpha"
printf '%s\n' '[{"Service":"alpha","State":"exited","Health":"","ExitCode":7}]' >"$fixture/ps.all-health-fail/alpha/1.json"
rm -rf "$runtime"
run_deploy all-health-fail --all
[[ "$code" -ne 0 ]] || fail 'all-health-fail: --all exited 0 while alpha was unhealthy'
grep -Eq 'Failed apps:.*alpha' <<<"$out" || fail 'all-health-fail: alpha was not listed in Failed apps'
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'all-health-fail: wrote alpha metadata after failed health check'
[[ -s "$runtime/deployments/bravo.json" ]] || fail 'all-health-fail: bravo did not deploy after alpha failed'
[[ "$(grep -c 'Summary' <<<"$out")" -eq 1 ]] || fail 'all-health-fail: failed alpha reached the success summary'
FAKE_PS_JSON=''

# --- single-app path, metadata writes ----------------------------------------

FAKE_SUDO_FAIL=meta-dir
run_deploy single-meta-dir alpha
expect_failure single-meta-dir alpha 'alpha: deploy metadata write failed (exit 61)'
[[ ! -e "$runtime/deployments/alpha/compose.yaml" ]] || fail 'single-meta-dir: wrote the compose snapshot after a failed metadata write'

FAKE_SUDO_FAIL=meta-json
run_deploy single-meta-json alpha
expect_failure single-meta-json alpha 'alpha: deploy metadata write failed (exit 62)'
[[ ! -e "$runtime/deployments/alpha/compose.yaml" ]] || fail 'single-meta-json: kept writing metadata after the app.json install failed'

# (#466) A failed compose-snapshot write must leave the previous valid record
# and snapshot byte-identical: publication is staged, and the record is only
# committed after the snapshot is in place.
FAKE_SUDO_FAIL=none
rm -rf "$runtime"
mkdir -p "$runtime/deployments/alpha"
record_sentinel='{"app":"alpha","commit":"previous","deployed_at":"2020-01-01T00:00:00Z"}'
snapshot_sentinel='# previous compose snapshot'
printf '%s\n' "$record_sentinel" >"$runtime/deployments/alpha.json"
printf '%s\n' "$snapshot_sentinel" >"$runtime/deployments/alpha/compose.yaml"
FAKE_SUDO_FAIL=meta-snapshot
run_deploy single-meta-snapshot alpha
[[ "$code" -ne 0 ]] || fail 'single-meta-snapshot: deploy exited 0 after an injected snapshot-write failure'
grep -Fq 'alpha: deploy metadata write failed (exit 63)' <<<"$out" || fail 'single-meta-snapshot: missing failure message'
! grep -Fq 'Summary' <<<"$out" || fail 'single-meta-snapshot: printed the success summary after a failed metadata write'
[[ "$(cat "$runtime/deployments/alpha.json")" == "$record_sentinel" ]] || fail 'single-meta-snapshot: replaced the previous record despite the failed snapshot write'
[[ "$(cat "$runtime/deployments/alpha/compose.yaml")" == "$snapshot_sentinel" ]] || fail 'single-meta-snapshot: replaced the previous snapshot despite the failed write'
[[ -z "$(find "$runtime/deployments" -name '*.new' -print -quit)" ]] || fail 'single-meta-snapshot: left staging files behind'
FAKE_SUDO_FAIL=none
rm -rf "$runtime"

# A previous success record must not be overwritten by a later failed deploy.
FAKE_SUDO_FAIL=none
mkdir -p "$runtime/deployments"
sentinel='{"app":"alpha","commit":"previous","deployed_at":"2020-01-01T00:00:00Z"}'
printf '%s\n' "$sentinel" >"$runtime/deployments/alpha.json"
FAKE_DOCKER_FAIL='pull'
run_deploy single-stale alpha
[[ "$code" -ne 0 ]] || fail 'single-stale: deploy exited 0 after an injected failure'
grep -Fq 'alpha: image pull failed (exit 51)' <<<"$out" || fail 'single-stale: missing failure message'
if grep -Fq 'Summary' <<<"$out"; then
  fail 'single-stale: printed the success summary after a failed stage'
fi
[[ "$(cat "$runtime/deployments/alpha.json")" == "$sentinel" ]] || fail 'single-stale: rewrote an existing success record after a failed stage'
rm -f "$runtime/deployments/alpha.json"

# --- dry run still returns before writing ------------------------------------

FAKE_DOCKER_FAIL=''
run_deploy dry-run --dry-run alpha
[[ "$code" -eq 0 ]] || fail "dry-run: expected exit 0, got $code"
[[ ! -e "$runtime/deployments/alpha.json" ]] || fail 'dry-run: wrote deployment metadata'
grep -Fq '[dry-run]' <<<"$out" || fail 'dry-run: did not print the planned commands'
grep -Fq 'verify_post_restart_health alpha' <<<"$out" || fail 'dry-run: did not print the post-restart health check'
assert_stage_skipped dry-run 'ps --all --format json'

# --- healthy path is unchanged -----------------------------------------------

FAKE_PREFLIGHT_RC=0
rm -rf "$runtime"
run_deploy healthy alpha
[[ "$code" -eq 0 ]] || fail "healthy: single-app deploy failed with exit $code"
grep -Fq 'Summary' <<<"$out" || fail 'healthy: missing the success summary'
[[ -s "$runtime/deployments/alpha.json" ]] || fail 'healthy: did not write deployment metadata'
[[ -f "$runtime/deployments/alpha/compose.yaml" ]] || fail 'healthy: did not write the compose snapshot'
assert_stage_ran healthy pull
assert_stage_ran healthy 'up -d'
assert_stage_count healthy 'up -d' 1
assert_stage_count healthy 'config --format json' 1
assert_stage_after healthy restart 'ps --all --format json'
assert_stage_ran healthy 'config --format json'
assert_stage_ran healthy 'ps --all --format json'
assert_stage_ran healthy ps
assert_stage_ran healthy 'config --images'

rm -rf "$runtime"
run_deploy healthy-reload bravo
[[ "$code" -eq 0 ]] || fail "healthy-reload: expected exit 0, got $code"
assert_stage_count healthy-reload 'up -d' 1
assert_stage_count healthy-reload 'config --format json' 1
assert_stage_after healthy-reload bravo:reload 'ps --all --format json'
assert_stage_ran healthy-reload 'config --format json'
assert_stage_ran healthy-reload 'ps --all --format json'

rm -rf "$runtime"
run_deploy healthy-all --all
[[ "$code" -eq 0 ]] || fail "healthy-all: --all failed with exit $code"
[[ -s "$runtime/deployments/alpha.json" ]] || fail 'healthy-all: alpha metadata missing'
[[ -s "$runtime/deployments/bravo.json" ]] || fail 'healthy-all: bravo metadata missing'
if grep -Fq 'Failed apps:' <<<"$out"; then
  fail 'healthy-all: reported failed apps on a clean run'
fi

# An APP.md-only dirty tree must not restart containers once a valid record
# exists (#563). Explicit deploy still pulls and recreates; it must skip the
# bind-mount restart stage.
printf '# documentation only\n' >"$repo/apps/alpha/APP.md"
run_deploy docs-only alpha
[[ "$code" -eq 0 ]] || fail "docs-only: expected exit 0, got $code"
assert_stage_ran docs-only pull
assert_stage_ran docs-only 'up -d'
assert_stage_count docs-only 'up -d' 1
assert_stage_count docs-only 'ps --all --format json' 0
assert_stage_skipped docs-only restart
grep -Fq 'Summary' <<<"$out" || fail 'docs-only: missing the success summary'

# --no-wait keeps the existing no-health-wait behavior after a restart.
rm -rf "$runtime"
run_deploy no-wait-restart --no-wait alpha
[[ "$code" -eq 0 ]] || fail "no-wait-restart: expected exit 0, got $code"
assert_stage_ran no-wait-restart restart
assert_stage_count no-wait-restart 'ps --all --format json' 0

echo 'Deploy fail-closed tests passed.'
