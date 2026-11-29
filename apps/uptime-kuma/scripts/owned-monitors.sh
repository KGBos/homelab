# Shared loader for apps/uptime-kuma/owned-monitors.txt.
# Sourced by seed-monitors.sh and scripts/reconcile. Do not execute directly.
# Bash 3.2 compatible: no associative arrays or namerefs.

kuma_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Load name|status rows into KUMA_DESIRED_MONITORS, KUMA_RETIRED_MONITORS, and
# KUMA_MANAGED_MONITORS (newline-separated). Returns 1 when the file is missing,
# unreadable, or malformed. Never invents names.
kuma_load_owned_monitors() {
  local file="$1" line name status extra
  KUMA_DESIRED_MONITORS=""
  KUMA_RETIRED_MONITORS=""
  KUMA_MANAGED_MONITORS=""
  KUMA_MONITORS_ERROR="missing or unreadable monitor ownership inventory"
  [[ -n "$file" && -r "$file" ]] || return 1

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="$(kuma_trim "$line")"
    [[ -n "$line" ]] || continue
    IFS='|' read -r name status extra <<<"$line"
    name="$(kuma_trim "$name")"
    status="$(kuma_trim "$status")"
    extra="$(kuma_trim "$extra")"
    if [[ -z "$name" || -z "$status" || -n "$extra" ]]; then
      KUMA_MONITORS_ERROR="malformed monitor ownership inventory"
      return 1
    fi
    case "$status" in
      desired|retired) ;;
      *)
        KUMA_MONITORS_ERROR="malformed monitor ownership inventory"
        return 1
        ;;
    esac
    if [[ "$name" == *"'"* || "$name" == *$'\n'* ]]; then
      KUMA_MONITORS_ERROR="malformed monitor ownership inventory"
      return 1
    fi
    if [[ -n "$KUMA_MANAGED_MONITORS" ]] && grep -Fqx "$name" <<<"$KUMA_MANAGED_MONITORS"; then
      KUMA_MONITORS_ERROR="malformed monitor ownership inventory"
      return 1
    fi
    KUMA_MANAGED_MONITORS="${KUMA_MANAGED_MONITORS:+$KUMA_MANAGED_MONITORS$'\n'}$name"
    if [[ "$status" == "desired" ]]; then
      KUMA_DESIRED_MONITORS="${KUMA_DESIRED_MONITORS:+$KUMA_DESIRED_MONITORS$'\n'}$name"
    else
      KUMA_RETIRED_MONITORS="${KUMA_RETIRED_MONITORS:+$KUMA_RETIRED_MONITORS$'\n'}$name"
    fi
  done <"$file"

  KUMA_MONITORS_ERROR=""
  return 0
}

# Turn newline-separated names into a SQL IN-list: 'a', 'b'. Empty input prints nothing.
kuma_sql_name_list() {
  local names="$1" name out="" first=1
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if [[ "$first" -eq 1 ]]; then
      out="'$name'"
      first=0
    else
      out="$out, '$name'"
    fi
  done <<<"$names"
  printf '%s' "$out"
}
