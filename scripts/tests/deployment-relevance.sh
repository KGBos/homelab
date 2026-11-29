#!/usr/bin/env bash
# Shared deployment-relevant input classification (#563).
# Proves deploy, reconcile --check, full reconcile, and selective reconcile
# share one fail-closed owner, and that inert docs/tests do not restart apps.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

bash -n "$ROOT/scripts/lib/deployment-relevance.sh"
bash -n "$ROOT/scripts/deploy"
bash -n "$ROOT/scripts/reconcile"
python3 -m py_compile "$ROOT/scripts/lib/deployment-relevance.py"

for script in "$ROOT/scripts/deploy" "$ROOT/scripts/reconcile"; do
  grep -Fq 'lib/deployment-relevance.sh' "$script" || {
    echo "$script does not source the shared classifier" >&2
    exit 1
  }
done

# shellcheck source=../lib/deployment-relevance.sh
source "$ROOT/scripts/lib/deployment-relevance.sh"

assert_eq() {
  local label="$1" got="$2" want="$3"
  [[ "$got" == "$want" ]] || {
    echo "$label: got '$got' want '$want'" >&2
    exit 1
  }
}

relevance() {
  local root="$1" app="$2" path="$3" rc=0
  python3 "$ROOT/scripts/lib/deployment-relevance.py" relevant \
    --root "$root" --app "$app" --path "$path" >/dev/null 2>&1 || rc=$?
  printf '%s' "$rc"
}

# --- Direct classifier fixtures --------------------------------------------
tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

fix="$tmp/repo"
mkdir -p "$fix/apps/alpha/site" "$fix/apps/alpha/operations" \
  "$fix/apps/alpha/config" "$fix/apps/alpha/tests" \
  "$fix/apps/broken" "$fix/apps/missing/docs"

cat >"$fix/apps/alpha/compose.yaml" <<'EOF'
services:
  alpha:
    image: example.invalid/alpha:1
    volumes:
      - ./site:/usr/share/nginx/html:ro
      - ./notes.md:/app/notes.md:ro
      - /srv/homelab/infra/apps/alpha/config.yaml:/app/config.yaml:ro
    env_file:
      - /srv/homelab/secrets/alpha/alpha.env
    build:
      context: .
      dockerfile: Dockerfile
EOF
printf 'FROM scratch\nCOPY site /site\n' >"$fix/apps/alpha/Dockerfile"
printf 'site\n' >"$fix/apps/alpha/site/index.html"
printf 'notes\n' >"$fix/apps/alpha/notes.md"
printf 'config: {}\n' >"$fix/apps/alpha/config.yaml"
printf '# docs\n' >"$fix/apps/alpha/APP.md"
printf 'hook\n' >"$fix/apps/alpha/operations/preflight"
printf 'widget: {}\n' >"$fix/apps/alpha/config/widgets.yaml"
printf 'print("test")\n' >"$fix/apps/alpha/tests/test_behavior.py"
printf '[]\n' >"$fix/apps/broken/compose.yaml"
printf '# docs\n' >"$fix/apps/missing/docs/APP.md"

assert_eq 'APP.md is inert' "$(relevance "$fix" alpha APP.md)" 1
assert_eq 'test file is inert' "$(relevance "$fix" alpha tests/test_behavior.py)" 1
assert_eq 'bind-mounted html is relevant' "$(relevance "$fix" alpha site/index.html)" 0
assert_eq 'bind-mounted markdown is relevant' "$(relevance "$fix" alpha notes.md)" 0
assert_eq 'absolute infra bind is relevant' "$(relevance "$fix" alpha config.yaml)" 0
assert_eq 'preflight hook is relevant' "$(relevance "$fix" alpha operations/preflight)" 0
assert_eq 'config directory is relevant' "$(relevance "$fix" alpha config/widgets.yaml)" 0
assert_eq 'compose.yaml is relevant' "$(relevance "$fix" alpha compose.yaml)" 0
assert_eq 'Dockerfile COPY source is relevant' "$(relevance "$fix" alpha Dockerfile)" 0
assert_eq 'invalid compose fails closed' "$(relevance "$fix" broken APP.md)" 0
assert_eq 'missing compose fails closed' "$(relevance "$fix" missing docs/APP.md)" 0

nopyaml="$tmp/nopyaml"
mkdir -p "$nopyaml"
printf 'raise ImportError("python3-yaml is unavailable")\n' >"$nopyaml/yaml.py"
nopyaml_rc=0
PYTHONPATH="$nopyaml${PYTHONPATH:+:$PYTHONPATH}" python3 \
  "$ROOT/scripts/lib/deployment-relevance.py" relevant \
  --root "$fix" --app alpha --path APP.md >/dev/null 2>&1 || nopyaml_rc=$?
assert_eq 'missing python3-yaml fails closed' "$nopyaml_rc" 0

mkdir -p "$fix/apps/jsoncopy" "$fix/apps/sym" "$fix/apps/cfgs" \
  "$fix/apps/outbuild" "$fix/apps/interp" "$fix/apps/extends" "$fix/apps/include"
cat >"$fix/apps/jsoncopy/compose.yaml" <<'EOF'
services:
  jsoncopy:
    build:
      context: .
      dockerfile: Dockerfile
EOF
printf 'FROM scratch\nCOPY ["file.txt", "/app/file.txt"]\n' >"$fix/apps/jsoncopy/Dockerfile"
assert_eq 'unknown JSON COPY fails closed' "$(relevance "$fix" jsoncopy APP.md)" 0

cat >"$fix/apps/sym/compose.yaml" <<'EOF'
services:
  sym:
    image: example.invalid/sym:1
    volumes:
      - ./link.md:/app/link.md:ro
EOF
ln -s /tmp/homelab-relevance-outside.md "$fix/apps/sym/link.md"
assert_eq 'symlink bind mount fails closed' "$(relevance "$fix" sym APP.md)" 0
assert_eq 'symlink path itself fails closed' "$(relevance "$fix" sym link.md)" 0

cat >"$fix/apps/cfgs/compose.yaml" <<'EOF'
services:
  cfgs:
    image: example.invalid/cfgs:1
configs:
  - not-a-mapping
EOF
assert_eq 'configs list fails closed' "$(relevance "$fix" cfgs APP.md)" 0

cat >"$fix/apps/outbuild/compose.yaml" <<'EOF'
services:
  outbuild:
    build:
      context: /tmp
EOF
assert_eq 'build context outside app dir fails closed' "$(relevance "$fix" outbuild APP.md)" 0

cat >"$fix/apps/interp/compose.yaml" <<'EOF'
services:
  interp:
    image: example.invalid/interp:1
    volumes:
      - ${HOST_PATH}:/data
EOF
assert_eq 'interpolated volume fails closed' "$(relevance "$fix" interp APP.md)" 0

cat >"$fix/apps/extends/compose.yaml" <<'EOF'
services:
  extends:
    image: example.invalid/extends:1
    extends:
      file: missing.yaml
      service: base
EOF
assert_eq 'missing extends file fails closed' "$(relevance "$fix" extends APP.md)" 0

cat >"$fix/apps/include/compose.yaml" <<'EOF'
include:
  - missing.yaml
services:
  include:
    image: example.invalid/include:1
EOF
assert_eq 'missing include fails closed' "$(relevance "$fix" include APP.md)" 0

# Real app-tree smoke: docs stay inert; files Compose or hooks actually use do not.
assert_eq 'lab APP.md is inert' "$(relevance "$ROOT" lab APP.md)" 1
assert_eq 'lab site is relevant' "$(relevance "$ROOT" lab site/index.html)" 0
assert_eq 'homepage config is relevant' "$(relevance "$ROOT" homepage config/settings.yaml)" 0
assert_eq 'ai-routing config bind is relevant' "$(relevance "$ROOT" ai-routing config.yaml)" 0

# --- Reconcile and deploy entrypoints --------------------------------------
repo="$tmp/entry/repo"
runtime="$tmp/entry/runtime"
mkdir -p "$repo/scripts/lib" "$repo/apps/alpha/site" "$repo/apps/alpha/operations" \
  "$repo/apps/alpha/config" "$repo/apps/bravo" "$repo/config" "$runtime/deployments" \
  "$tmp/entry/bin"
cp "$ROOT/scripts/deploy" "$repo/scripts/deploy"
cp "$ROOT/scripts/lib/ui.sh" "$repo/scripts/lib/ui.sh"
cp "$ROOT/scripts/lib/lock.sh" "$repo/scripts/lib/lock.sh"
cp "$ROOT/scripts/lib/deploy-record.sh" "$repo/scripts/lib/deploy-record.sh"
cp "$ROOT/scripts/lib/deployment-relevance.sh" "$repo/scripts/lib/deployment-relevance.sh"
cp "$ROOT/scripts/lib/deployment-relevance.py" "$repo/scripts/lib/deployment-relevance.py"
cp "$ROOT/scripts/lib/core-apps.sh" "$repo/scripts/lib/core-apps.sh"
cp "$ROOT/scripts/lib/stamp-contract.sh" "$repo/scripts/lib/stamp-contract.sh"

cat >"$repo/apps/alpha/compose.yaml" <<'EOF'
services:
  alpha:
    image: example.invalid/alpha:1
    volumes:
      - ./site:/usr/share/nginx/html:ro
      - ./mounted.md:/app/mounted.md:ro
EOF
printf 'hello\n' >"$repo/apps/alpha/site/index.html"
printf 'mounted\n' >"$repo/apps/alpha/mounted.md"
printf '# alpha\n' >"$repo/apps/alpha/APP.md"
cat >"$repo/apps/alpha/operations/preflight" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$repo/apps/alpha/operations/preflight"
printf 'widget: 1\n' >"$repo/apps/alpha/config/widgets.yaml"
cat >"$repo/apps/bravo/compose.yaml" <<'EOF'
services:
  bravo:
    image: example.invalid/bravo:1
EOF
printf '# bravo\n' >"$repo/apps/bravo/APP.md"
printf 'alpha\nbravo\n' >"$repo/config/managed-apps.txt"
printf 'alpha\n' >"$repo/config/auto-deploy-apps.txt"
printf '# none\n' >"$repo/config/stateful-apps.txt"

git -C "$repo" init -q
git -C "$repo" symbolic-ref HEAD refs/heads/master
git -C "$repo" add -A
git -C "$repo" \
  -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
  -c commit.gpgsign=false commit -qm seed
seed="$(git -C "$repo" rev-parse HEAD)"

record_for() {
  local app="$1" commit="$2"
  mkdir -p "$runtime/deployments/$app"
  cp "$repo/apps/$app/compose.yaml" "$runtime/deployments/$app/compose.yaml"
  compose_sha="$(sha256sum "$repo/apps/$app/compose.yaml" | awk '{print $1}')"
  jq -n --arg commit "$commit" --arg compose_sha256 "$compose_sha" \
    '{commit:$commit,compose_sha256:$compose_sha256}' \
    >"$runtime/deployments/$app.json"
}

record_for alpha "$seed"
record_for bravo "$seed"

run_reconcile() {
  HL_RECONCILE_ROOT="$repo" \
    HL_RUNTIME_ROOT="$runtime" \
    HL_MANAGED_FILE="$repo/config/managed-apps.txt" \
    HL_AUTO_DEPLOY_FILE="$repo/config/auto-deploy-apps.txt" \
    "$ROOT/scripts/reconcile" "$@" 2>&1
}

commit_change() {
  local message="$1"
  shift
  git -C "$repo" \
    -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
    -c commit.gpgsign=false add "$@"
  git -C "$repo" \
    -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
    -c commit.gpgsign=false commit -qm "$message"
}

# APP.md-only: no drift in full check, selective range, or auto.
printf 'docs only\n' >>"$repo/apps/alpha/APP.md"
commit_change docs apps/alpha/APP.md
docs="$(git -C "$repo" rev-parse HEAD)"

set +e
out="$(run_reconcile --check)"; code=$?
set -e
assert_eq 'full --check ignores APP.md' "$code" 0
grep -Fq 'all managed apps match desired state' <<<"$out"

set +e
out="$(run_reconcile --check --auto --from "$seed" --to "$docs")"; code=$?
set -e
assert_eq 'selective --check ignores APP.md' "$code" 0
grep -Fq 'No deployment-relevant managed app changes' <<<"$out"

# Bind-mounted files, hooks, and config still drift.
printf 'changed html\n' >"$repo/apps/alpha/site/index.html"
commit_change site apps/alpha/site/index.html
site="$(git -C "$repo" rev-parse HEAD)"
set +e
out="$(run_reconcile --check)"; code=$?
set -e
assert_eq 'bind-mounted file drifts' "$code" 1
grep -Fq '  - alpha' <<<"$out"
record_for alpha "$site"

printf 'changed mounted md\n' >"$repo/apps/alpha/mounted.md"
commit_change mountedmd apps/alpha/mounted.md
mounted="$(git -C "$repo" rev-parse HEAD)"
set +e
out="$(run_reconcile --check)"; code=$?
set -e
assert_eq 'bind-mounted markdown drifts' "$code" 1
record_for alpha "$mounted"

printf 'changed hook\n' >>"$repo/apps/alpha/operations/preflight"
commit_change hook apps/alpha/operations/preflight
hook="$(git -C "$repo" rev-parse HEAD)"
set +e
out="$(run_reconcile --check)"; code=$?
set -e
assert_eq 'hook change drifts' "$code" 1
record_for alpha "$hook"

printf 'widget: 2\n' >"$repo/apps/alpha/config/widgets.yaml"
commit_change config apps/alpha/config/widgets.yaml
cfg="$(git -C "$repo" rev-parse HEAD)"
set +e
out="$(run_reconcile --check)"; code=$?
set -e
assert_eq 'config change drifts' "$code" 1
record_for alpha "$cfg"

# Invalid Compose cannot prove docs are inert: snapshot matches the garbage
# file, so only the classifier's fail-closed path can mark drift.
printf '[]\n' >"$repo/apps/alpha/compose.yaml"
commit_change invalid-compose apps/alpha/compose.yaml
invalid="$(git -C "$repo" rev-parse HEAD)"
record_for alpha "$invalid"
printf 'more docs\n' >>"$repo/apps/alpha/APP.md"
commit_change invalid-docs apps/alpha/APP.md
set +e
out="$(run_reconcile --check alpha)"; code=$?
set -e
assert_eq 'invalid compose fails closed' "$code" 1
grep -Fq '  - alpha' <<<"$out"

# Missing metadata still needs deploy even with an inert docs-only tree.
rm -f "$runtime/deployments/bravo.json"
set +e
out="$(run_reconcile --check bravo)"; code=$?
set -e
assert_eq 'missing metadata fails closed' "$code" 1
grep -Fq '  - bravo' <<<"$out"

# --- Deploy restart decision -----------------------------------------------
cat >"$tmp/entry/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == '-n' ]] && shift
case "${1:-}" in
  docker) shift; exec docker "$@" ;;
  install) shift; exec install "$@" ;;
  *) exec "$@" ;;
esac
EOF
cat >"$tmp/entry/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
app="${3:-}"; app="${app##*/}"
cmd="${6:-unknown}"
sub="${7:-}"
token="$cmd"
[[ -z "$sub" ]] || token="$cmd $sub"
printf '%s\n' "$token" >>"${FAKE_DOCKER_LOG:?}"
case "$token" in
  'config --format') printf '{"services":{"%s":{"restart":"unless-stopped"}}}\n' "$app" ;;
  'ps --all') printf '[{"Service":"%s","State":"running","Health":"healthy","ExitCode":0}]\n' "$app" ;;
esac
exit 0
EOF
chmod +x "$tmp/entry/bin/sudo" "$tmp/entry/bin/docker"

# Restore a valid alpha tree and matching metadata for restart checks.
git -C "$repo" checkout -q "$cfg" -- apps/alpha
git -C "$repo" \
  -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
  -c commit.gpgsign=false add apps/alpha
git -C "$repo" \
  -c user.name='homelab fixture' -c user.email='fixture@example.invalid' \
  -c commit.gpgsign=false commit -qm restore-alpha >/dev/null
restored="$(git -C "$repo" rev-parse HEAD)"
record_for alpha "$restored"
record_for bravo "$seed"

run_deploy() {
  local label="$1"
  shift
  : >"$tmp/entry/docker.$label.log"
  PATH="$tmp/entry/bin:$PATH" \
    FAKE_DOCKER_LOG="$tmp/entry/docker.$label.log" \
    HL_MANAGED_FILE="$repo/config/managed-apps.txt" \
    HL_STATEFUL_FILE="$repo/config/stateful-apps.txt" \
    HL_RUNTIME_ROOT="$runtime" \
    HL_MUTATOR_LOCK="$tmp/entry/mutator.lock.$label" \
    HL_LOCK_FORCE_FALLBACK=1 \
    NO_COLOR=1 \
    "$repo/scripts/deploy" --allow-dirty "$@" >/dev/null
}

printf 'docs only dirty\n' >>"$repo/apps/alpha/APP.md"
run_deploy docs-restart alpha
if grep -Fqx restart "$tmp/entry/docker.docs-restart.log"; then
  echo 'APP.md-only dirty tree restarted containers' >&2
  cat "$tmp/entry/docker.docs-restart.log" >&2
  exit 1
fi
git -C "$repo" checkout -q -- apps/alpha/APP.md

printf 'live html\n' >"$repo/apps/alpha/site/index.html"
run_deploy bind-restart alpha
grep -Fqx restart "$tmp/entry/docker.bind-restart.log" || {
  echo 'bind-mounted file change did not restart' >&2
  cat "$tmp/entry/docker.bind-restart.log" >&2
  exit 1
}

echo 'Deployment-relevance tests passed.'
