# Shared owner of which apps/<app>/ paths require deploy or restart.
# Presentation and mutation stay with deploy and reconcile. This file never
# talks to Docker; it only classifies repository inputs.
#
# Fail closed: missing Compose, invalid YAML, or an unreadable input set means
# the path is deployment-relevant. Never skip a change the running app reads.
#
# shellcheck shell=bash

_HL_DEPLOYMENT_RELEVANCE_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/deployment-relevance.py"

# True when $3 (path relative to apps/$app/) is a deployment input for $2 under $1.
# Unknown/unreadable metadata is relevant.
hl_path_is_deployment_relevant() {
  local root="$1" app="$2" relative="$3" rc=0
  python3 "$_HL_DEPLOYMENT_RELEVANCE_PY" relevant --root "$root" --app "$app" --path "$relative" \
    >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 0 ;;
  esac
}

# True when any repo-relative path in the remaining arguments is a deployment
# input for $2 under $1. Empty path lists are not relevant. Unknown metadata
# is relevant.
hl_any_path_is_deployment_relevant() {
  local root="$1" app="$2" rc=0
  shift 2
  (($#)) || return 1
  printf '%s\n' "$@" | python3 "$_HL_DEPLOYMENT_RELEVANCE_PY" filter \
    --root "$root" --app "$app" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 0 ;;
  esac
}

# List dirty (including untracked) repo-relative paths under apps/$app.
hl_app_dirty_paths() {
  local root="$1" app="$2" line path
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    path="${line:3}"
    if [[ "$path" == *" -> "* ]]; then
      path="${path##* -> }"
    fi
    printf '%s\n' "$path"
  done < <(git -C "$root" status --porcelain --untracked-files=normal -- "apps/$app" 2>/dev/null || true)
}

# List committed paths that changed between two refs under apps/$app.
hl_app_diff_paths() {
  local root="$1" app="$2" from_ref="$3" to_ref="$4"
  git -C "$root" diff --name-only --diff-filter=ACMRTD "$from_ref" "$to_ref" -- "apps/$app" \
    2>/dev/null || true
}

# True when app inputs changed since the recorded deployment, or the record
# cannot establish a baseline. Manual deploy also checks worktree changes.
hl_app_changed_since_deploy() {
  local root="$1" app="$2" record="$3" mode="${4:-}" deployed_commit path
  local -a paths=()
  [[ -f "$record" ]] || return 0
  deployed_commit="$(jq -r '.commit // empty' "$record" 2>/dev/null || true)"
  if [[ -z "$deployed_commit" ]] || ! git -C "$root" rev-parse --verify "$deployed_commit" &>/dev/null; then
    return 0
  fi

  while IFS= read -r path; do
    [[ -n "$path" ]] && paths+=("$path")
  done < <(
    if [[ "$mode" == --include-dirty ]]; then
      hl_app_dirty_paths "$root" "$app"
    fi
    hl_app_diff_paths "$root" "$app" "$deployed_commit" HEAD
  )
  ((${#paths[@]})) || return 1
  hl_any_path_is_deployment_relevant "$root" "$app" "${paths[@]}"
}
