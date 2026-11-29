# Shared Core-local helpers for roster reading, membership, Compose argv,
# and runtime metadata paths. Callers: deploy, stop, status, doctor,
# reconcile, diff, new, rollback, and update.
#
# Command policy stays in each command: allowlist refusals, dry-run
# formatting, missing-file messages, exit codes, and HL_* fixture paths.
# This file does not acquire locks, classify health, decide deployment
# relevance, or run backups.
#
# shellcheck shell=bash

# Print non-comment, non-blank lines from a roster or comment-stripping
# inventory (managed-apps.txt, stateful-apps.txt, auto-deploy-apps.txt,
# and the same comment syntax on hosts/core/tailscale/services.tsv).
hl_roster_lines() {
  if [[ ! -f "$1" ]]; then
    printf 'hl_roster_lines: not a regular file: %s\n' "$1" >&2
    return 1
  fi
  sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$1"
}

# True when $2 is an exact remaining line in roster file $1.
hl_roster_has() {
  grep -Fqx "$2" <(hl_roster_lines "$1")
}

# Default runtime directory. Honours HL_RUNTIME_ROOT.
hl_runtime_root() {
  printf '%s\n' "${HL_RUNTIME_ROOT:-/srv/homelab/runtime}"
}

# Directory that holds deployment records and Compose snapshots.
hl_deployments_dir() {
  local runtime="${1:-$(hl_runtime_root)}"
  printf '%s\n' "$runtime/deployments"
}

# Published deployment record for $1 under runtime root $2
# (default: hl_runtime_root).
hl_deployment_record() {
  local app="$1"
  local runtime="${2:-$(hl_runtime_root)}"
  printf '%s\n' "$(hl_deployments_dir "$runtime")/${app}.json"
}

# Published Compose snapshot for $1 under runtime root $2
# (default: hl_runtime_root).
hl_deployment_snapshot() {
  local app="$1"
  local runtime="${2:-$(hl_runtime_root)}"
  printf '%s\n' "$(hl_deployments_dir "$runtime")/${app}/compose.yaml"
}

# Invoke docker compose for apps/$app/compose.yaml under repo root $1.
# Preserves sudo -n. Does not implement dry-run or rollback's temp-file -f.
hl_compose() {
  local root="$1" app="$2"
  shift 2
  sudo -n docker compose --project-directory "$root/apps/$app" -f "$root/apps/$app/compose.yaml" "$@"
}
