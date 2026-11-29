# Factual Compose/container health classifier for status, doctor, and
# reconcile --runtime. Presentation, exit codes, and verdict policy stay with
# each command. This file never talks to Docker except the two read-only
# gather helpers; it never starts, stops, restarts, or deploys anything.
#
# Chosen semantics (compared with the three previous classifiers; none was
# taken as automatically correct):
#
#   HEALTHY     every expected-to-run container is running, and none is
#               starting, unhealthy, or restarting. Completed one-shots
#               (restart policy "no", State exited, exit 0) are expected to
#               finish and do not prevent HEALTHY.
#   STARTING    at least one running container has Health "starting", and
#               nothing worse (unhealthy / restarting / unexpected-down) is
#               present. Transient; not a failed healthcheck.
#   UNHEALTHY   a running container is Health "unhealthy", a one-shot failed
#               (restart "no" and not a clean exit), or only some expected
#               services are running (partial).
#   RESTARTING  a container is State "restarting" and nothing classified as
#               UNHEALTHY is present.
#   STOPPED     containers exist, every expected-to-run container is down, and
#               none is a failed one-shot. Callers map classifier EMPTY the
#               same way when they consider the app deployed.
#   EMPTY       compose ps succeeded and returned no containers. Commands map
#               this using their own deployed/undeployed policy (#436):
#               status and doctor print STOPPED; reconcile prints STOPPED when
#               a deployment record exists and NOT_DEPLOYED otherwise.
#   UNKNOWN     compose ps failed, returned unreadable JSON, or Docker data
#               is otherwise unavailable. Distinct from EMPTY.
#
# Restart policy comes from `docker inspect` on the created container
# (fail-closed: missing policy is "unknown", treated as expected-to-run so a
# stopped service is never silently cleared). One-shot vs manual-stop cannot
# be told apart from compose ps alone.
#
# Inputs are stable fixtures: NDJSON or a JSON array of {Name,State,Health}
# plus a JSON object keyed by container name, {restart, exit}.

# Normalize compose-ps JSON (NDJSON or a JSON array) to a JSON array.
hl_container_health_rows() {
  jq -s 'if length == 0 then [] elif length == 1 and (.[0] | type) == "array" then .[0] else . end'
}

# Build {name: {restart, exit}} from `docker inspect` on the names in $1
# (compose-ps JSON). Empty or unreadable inspect data becomes {}.
hl_container_health_runtime_map() {
  local rows="$1" out="" name normalized
  local -a names=()
  if [[ -z "${rows//[$' \t\r\n']/}" ]]; then
    printf '{}'
    return 0
  fi
  if ! normalized="$(hl_container_health_rows <<<"$rows" 2>/dev/null)"; then
    printf '{}'
    return 0
  fi
  while IFS= read -r name; do
    [[ -n "$name" ]] && names+=("$name")
  done < <(jq -r '.[] | (.Name // "") | ltrimstr("/")' <<<"$normalized")
  if [[ "${#names[@]}" -eq 0 ]]; then
    printf '{}'
    return 0
  fi
  out="$(sudo -n docker inspect \
    --format '{{.Name}}|{{.State.ExitCode}}|{{.HostConfig.RestartPolicy.Name}}' \
    "${names[@]}" 2>/dev/null || true)"
  if [[ -z "$out" ]]; then
    printf '{}'
    return 0
  fi
  jq -nRc '[inputs | split("|") | {(.[0] | ltrimstr("/")): {restart: (.[2] // "unknown"), exit: ((.[1] // "") | tonumber? // null)}}] | add // {}' <<<"$out"
}

# Classify fixture or live compose-ps JSON. Prints one token listed above.
# $1 = compose ps JSON (NDJSON or array; empty string is EMPTY)
# $2 = inspect map JSON (default {})
hl_container_health_classify() {
  local ps_json="${1-}"
  local runtime_json="${2-}"
  local rows state
  [[ -n "$runtime_json" ]] || runtime_json='{}'
  if ! jq -e . >/dev/null 2>&1 <<<"$runtime_json"; then
    runtime_json='{}'
  fi
  if [[ -z "${ps_json//[$' \t\r\n']/}" ]]; then
    printf 'EMPTY'
    return 0
  fi
  if ! rows="$(hl_container_health_rows <<<"$ps_json" 2>/dev/null)"; then
    printf 'UNKNOWN'
    return 0
  fi
  state="$(jq -r --argjson runtime "$runtime_json" '
    def name: (.Name // "") | ltrimstr("/");
    def st: (.State // "");
    def health: (.Health // "");
    def rt: $runtime[name] // {restart: "unknown", exit: null};
    def restart: (rt.restart // "unknown");
    def exit_code: rt.exit;
    def is_running: st == "running";
    def is_restarting: st == "restarting";
    def is_oneshot: restart == "no";
    def is_oneshot_ok: (is_running | not) and is_oneshot and (st == "exited") and (exit_code == 0);
    def is_oneshot_failed: (is_running | not) and is_oneshot and (is_oneshot_ok | not);
    def expected_running: is_oneshot | not;
    def is_unhealthy_health: health == "unhealthy";
    if length == 0 then "EMPTY"
    elif any(.[]; is_unhealthy_health or is_oneshot_failed) then "UNHEALTHY"
    elif any(.[]; is_restarting) then "RESTARTING"
    elif any(.[]; expected_running and (is_running | not) and (is_restarting | not)) then
      (if any(.[]; is_running) then "UNHEALTHY" else "STOPPED" end)
    elif any(.[]; is_running and (health == "starting")) then "STARTING"
    else "HEALTHY" end
  ' <<<"$rows" 2>/dev/null || true)"
  [[ -n "$state" ]] || state=UNKNOWN
  printf '%s' "$state"
}

# Map classifier output to the app-level label a command prints.
# EMPTY becomes STOPPED, or NOT_DEPLOYED when $2 is 0 (reconcile only).
hl_container_health_present() {
  local state="$1" deployed="${2:-1}"
  case "$state" in
    EMPTY)
      if [[ "$deployed" == 0 ]]; then
        printf 'NOT_DEPLOYED'
      else
        printf 'STOPPED'
      fi
      ;;
    *) printf '%s' "$state" ;;
  esac
}

# Read-only live observation: compose ps --all plus inspect. Prints one of
# HEALTHY|STARTING|UNHEALTHY|RESTARTING|STOPPED|EMPTY|UNKNOWN.
# $1 = app name; $2 = repo root (default $ROOT).
hl_container_health_from_docker() {
  local app="$1"
  local root="${2:-$ROOT}"
  local rows runtime
  if ! rows="$(sudo -n docker compose --project-directory "$root/apps/$app" \
      -f "$root/apps/$app/compose.yaml" ps --all --format json 2>/dev/null)"; then
    printf 'UNKNOWN'
    return 0
  fi
  runtime="$(hl_container_health_runtime_map "$rows")"
  hl_container_health_classify "$rows" "$runtime"
}
