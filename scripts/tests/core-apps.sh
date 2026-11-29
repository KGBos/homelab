#!/usr/bin/env bash
# Fixture tests for the shared Core-local roster, Compose argv, and runtime
# path helpers (#564). Command policy (allowlists, dry-run, exit codes) stays
# with each command; this suite covers the library contract those commands
# now share.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="$ROOT/scripts/lib/core-apps.sh"

bash -n "$LIB"
for script in deploy stop status reconcile diff new rollback; do
  bash -n "$ROOT/scripts/$script"
  grep -Fq 'lib/core-apps.sh' "$ROOT/scripts/$script" || {
    echo "$script does not source the shared Core-local helpers" >&2
    exit 1
  }
  if grep -F "s/[[:space:]]*#.*\$//" "$ROOT/scripts/$script"; then
    echo "$script still inlines the roster comment-stripper" >&2
    exit 1
  fi
done

# Rollback's historical Compose file is a temp snapshot, not apps/<app>/compose.yaml.
grep -Fq 'cmd=(sudo -n docker compose --project-directory "$ROOT/apps/$APP" -f "$tmp")' \
  "$ROOT/scripts/rollback" || {
  echo "rollback must keep its temp-file Compose argv" >&2
  exit 1
}

# Deploy/stop/status keep a compose() wrapper so dry-run still prints `compose`.
for script in deploy stop status; do
  grep -Fq 'compose() { hl_compose "$ROOT" "$@"; }' "$ROOT/scripts/$script" || {
    echo "$script must wrap hl_compose as compose() for dry-run argv" >&2
    exit 1
  }
done

# shellcheck source=../lib/core-apps.sh
source "$LIB"

assert_eq() {
  local label="$1" got="$2" want="$3"
  [[ "$got" == "$want" ]] || {
    echo "$label: got '$got' want '$want'" >&2
    exit 1
  }
}

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

roster="$tmp/managed-apps.txt"
cat >"$roster" <<'EOF'
# header comment
alpha
# skipped name
beta  # trailing comment
gamma#inline-comment

delta

EOF

names=()
while IFS= read -r line; do
  [[ -n "$line" ]] && names+=("$line")
done < <(hl_roster_lines "$roster")
assert_eq 'commented roster line count' "${#names[@]}" 4
assert_eq 'roster[0]' "${names[0]}" alpha
assert_eq 'roster[1] trailing comment' "${names[1]}" beta
assert_eq 'roster[2] hash without space' "${names[2]}" gamma
assert_eq 'roster[3] after blanks' "${names[3]}" delta

hl_roster_has "$roster" alpha
hl_roster_has "$roster" beta
hl_roster_has "$roster" gamma
hl_roster_has "$roster" delta
if hl_roster_has "$roster" 'gamma#inline-comment'; then
  echo 'hash comments must strip even without a leading space' >&2
  exit 1
fi
if hl_roster_has "$roster" alph; then
  echo 'unmanaged prefix alph must not match alpha' >&2
  exit 1
fi
if hl_roster_has "$roster" unknown; then
  echo 'unmanaged name unknown must not match' >&2
  exit 1
fi

empty="$tmp/empty.txt"
printf '# only comments\n\n  # indented\n' >"$empty"
assert_eq 'empty/comment-only roster' "$(hl_roster_lines "$empty")" ''
if hl_roster_has "$empty" alpha; then
  echo 'comment-only roster must not contain alpha' >&2
  exit 1
fi

missing="$tmp/missing.txt"
set +e
hl_roster_lines "$missing" >/dev/null 2>"$tmp/missing.err"
missing_rc=$?
set -e
[[ "$missing_rc" -ne 0 ]] || {
  echo 'hl_roster_lines must fail on a missing file' >&2
  exit 1
}
[[ -s "$tmp/missing.err" ]] || {
  echo 'hl_roster_lines must report a missing file on stderr' >&2
  exit 1
}

invalid="$tmp/not-a-roster"
mkdir "$invalid"
set +e
hl_roster_lines "$invalid" >/dev/null 2>"$tmp/invalid.err"
invalid_rc=$?
set -e
[[ "$invalid_rc" -ne 0 ]] || {
  echo 'hl_roster_lines must fail on a directory' >&2
  exit 1
}
[[ -s "$tmp/invalid.err" ]] || {
  echo 'hl_roster_lines must report an invalid file on stderr' >&2
  exit 1
}

# Membership against a missing file does not throw set -e (process substitution);
# grep sees empty input and returns 1, matching the previous inline copies.
set +e
hl_roster_has "$missing" alpha 2>/dev/null
has_missing_rc=$?
set -e
[[ "$has_missing_rc" -ne 0 ]] || {
  echo 'hl_roster_has must be false for a missing roster' >&2
  exit 1
}

unset HL_RUNTIME_ROOT || true
assert_eq 'default runtime root' "$(hl_runtime_root)" /srv/homelab/runtime
assert_eq 'default record path' "$(hl_deployment_record myapp)" \
  /srv/homelab/runtime/deployments/myapp.json
assert_eq 'default snapshot path' "$(hl_deployment_snapshot myapp)" \
  /srv/homelab/runtime/deployments/myapp/compose.yaml

HL_RUNTIME_ROOT="$tmp/runtime"
assert_eq 'HL_RUNTIME_ROOT override' "$(hl_runtime_root)" "$tmp/runtime"
assert_eq 'override record path' "$(hl_deployment_record myapp)" \
  "$tmp/runtime/deployments/myapp.json"
assert_eq 'explicit runtime wins over env' "$(hl_deployment_snapshot myapp /other)" \
  /other/deployments/myapp/compose.yaml
assert_eq 'deployments dir' "$(hl_deployments_dir "$tmp/runtime")" \
  "$tmp/runtime/deployments"
unset HL_RUNTIME_ROOT

mkdir -p "$tmp/bin"
cat >"$tmp/bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >"${HL_SUDO_LOG:?}"
exit 0
EOF
chmod +x "$tmp/bin/sudo"

export HL_SUDO_LOG="$tmp/sudo.log"
PATH="$tmp/bin:$PATH" hl_compose /repo myapp ps --all --format json
assert_eq 'compose argv' "$(cat "$tmp/sudo.log")" \
  '-n docker compose --project-directory /repo/apps/myapp -f /repo/apps/myapp/compose.yaml ps --all --format json'

# Commands still honour HL_MANAGED_FILE and refuse unmanaged names.
set +e
status_out="$(HL_MANAGED_FILE="$roster" "$ROOT/scripts/status" unknown 2>&1)"
status_rc=$?
set -e
[[ "$status_rc" -eq 2 ]] || {
  echo "status unmanaged rc=$status_rc out=$status_out" >&2
  exit 1
}
grep -Fq 'Unknown or unmanaged app: unknown' <<<"$status_out"

set +e
status_missing="$(HL_MANAGED_FILE="$missing" "$ROOT/scripts/status" 2>&1)"
status_missing_rc=$?
set -e
[[ "$status_missing_rc" -eq 1 ]] || {
  echo "status missing-file rc=$status_missing_rc out=$status_missing" >&2
  exit 1
}
grep -Fq "Missing managed-app list: $missing" <<<"$status_missing"

set +e
diff_out="$(HL_MANAGED_FILE="$roster" "$ROOT/scripts/diff" unknown 2>&1)"
diff_rc=$?
set -e
[[ "$diff_rc" -eq 2 ]] || {
  echo "diff unmanaged rc=$diff_rc out=$diff_out" >&2
  exit 1
}
grep -Fq 'Unknown or unmanaged app: unknown' <<<"$diff_out"

echo "Core-apps helper tests passed."
