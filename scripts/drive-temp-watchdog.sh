#!/usr/bin/env bash
# drive-temp-watchdog.sh v2 — monitors Vault (ProBox) and data (Glyph) drive
# temperatures on core.
#  - >= WARN_TEMP : Discord warning (once per episode; retried if post fails)
#  - >= CRIT_TEMP : Discord critical alert (deduped; retried if post fails),
#                   re-check after RECHECK_DELAY, then safe shutdown if still
#                   critical.
# Never shuts down on unreadable sensors. Logs everything to the journal.
# Vault member drives are resolved from btrfs every run (USB /dev/sdX
# letters are NOT stable across reboots). The data drive is resolved from its
# mount on every run.
# Env overrides for testing: WARN_TEMP, CRIT_TEMP, RECHECK_DELAY, DRY_RUN=1,
# STATE_DIR, WEBHOOK_FILE, DRIVES, VAULT_LABEL.
# Installed on Core as /usr/local/bin/drive-temp-watchdog.sh by ansible/core.yml;
# the Discord webhook stays in WEBHOOK_FILE on Core, never in Git.
set -u

# The vault is found by its Btrfs label, which `btrfs filesystem show` accepts
# whether or not it is mounted, so a vault that failed to mount is still watched.
VAULT_LABEL="${VAULT_LABEL:-ProBox}"                # btrfs 'ProBox' @ /srv/vault
DATA_MOUNT="/srv/data"                              # btrfs 'Glyph' media/torrents
WARN_TEMP="${WARN_TEMP:-50}"
CRIT_TEMP="${CRIT_TEMP:-55}"
RECHECK_DELAY="${RECHECK_DELAY:-120}"   # seconds between critical alert and re-check
DRY_RUN="${DRY_RUN:-0}"
STATE_DIR="${STATE_DIR:-/var/lib/drive-temp-watchdog}"
WEBHOOK_FILE="${WEBHOOK_FILE:-/etc/drive-temp-watchdog/webhook.env}"
FLAG_MAX_AGE_MIN=90

for v in WARN_TEMP CRIT_TEMP RECHECK_DELAY; do
  [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "FATAL: $v must be numeric, got '${!v}'"; exit 1; }
done
(( WARN_TEMP < CRIT_TEMP )) || { echo "FATAL: WARN_TEMP must be < CRIT_TEMP"; exit 1; }

mkdir -p "$STATE_DIR" || { echo "FATAL: cannot create $STATE_DIR"; exit 1; }

# single-instance lock (timer fires every 5 min; a critical run sleeps)
exec 9>"$STATE_DIR/lock"
if command -v flock >/dev/null 2>&1; then
  flock -n 9 || { echo "INFO: another instance is running; exiting"; exit 0; }
fi

# expire stale flags so a reboot can't suppress a fresh episode's warnings
find "$STATE_DIR" -maxdepth 1 \( -name 'warned_*' -o -name 'crit_*' \) -mmin +$FLAG_MAX_AGE_MIN -delete 2>/dev/null

# ---- webhook (tolerant parsing + format validation) ----
WEBHOOK_URL=""
if [[ -f "$WEBHOOK_FILE" ]]; then
  WEBHOOK_URL="$(sed -En 's/^[[:space:]]*(export[[:space:]]+)?DISCORD_WEBHOOK_URL=[[:space:]]*//p' "$WEBHOOK_FILE" | head -1 | sed -e "s/^['\"]//" -e "s/['\"]$//")"
fi
if [[ -n "$WEBHOOK_URL" && "$WEBHOOK_URL" != https://discord.com/api/webhooks/* ]]; then
  echo "WARN: webhook URL has unexpected format; ignoring"
  WEBHOOK_URL=""
fi

send_alert() { # $1 = message; returns 0 if delivered (or no webhook configured)
  local msg="$1"
  echo "ALERT: $msg"
  if [[ -z "$WEBHOOK_URL" ]]; then
    echo "INFO: no webhook configured; alert logged only"
    return 0
  fi
  local clean payload
  clean="$(printf '%s' "$msg" | sed 's/["\\]//g')"
  payload="$(printf '{"content":"%s"}' "$clean")"
  # --fail: an HTTP error (401, 404, 429) is a failed delivery to retry, not a sent alert.
  if curl -fsS -m 15 -X POST -H 'Content-Type: application/json' -d "$payload" "$WEBHOOK_URL" >/dev/null 2>&1; then
    return 0
  fi
  echo "WARN: discord post failed; will retry next run"
  return 1
}

# ---- resolve Vault member drives from btrfs (never trust USB letters) ----
DATA_DEVICE=""
if [[ -z "${DRIVES:-}" ]]; then
  DRIVES="$(btrfs filesystem show "$VAULT_LABEL" 2>/dev/null | sed -n 's/.*path \([^ ]*\)/\1/p')"
  if [[ -z "$DRIVES" ]]; then
    send_alert "WATCHDOG BLIND: cannot resolve Vault member drives from btrfs; temperature monitoring is DOWN."
    echo "FATAL: no Vault devices resolved"
    exit 1
  fi
  if mountpoint -q "$DATA_MOUNT" 2>/dev/null; then
    DATA_DEVICE="$(findmnt -no SOURCE "$DATA_MOUNT" 2>/dev/null | sed -e 's/\[.*\]$//' | head -1)"
  fi
  if [[ -n "$DATA_DEVICE" ]]; then
    DRIVES="$DRIVES
$DATA_DEVICE"
  fi
  DRIVES="$(printf '%s\n' "$DRIVES" | awk 'NF && !seen[$0]++')"
fi
echo "INFO: monitoring Vault devices: $(printf '%s' "$DRIVES" | tr '\n' ' '); data=${DATA_DEVICE:-none}"

get_temp() { # $1 = /dev/sdX -> integer Celsius or nothing
  local out t
  out="$(timeout 30 smartctl -A -d sat "$1" 2>/dev/null)" || { echo "WARN: smartctl timed out/failed for $1"; return 0; }
  t="$(printf '%s' "$out" | awk '/Temperature_Celsius/{print $10; f=1; exit} END{if(!f) exit 1}' | grep -E '^[0-9]+$' | head -1)"
  if [[ -z "$t" ]]; then  # fallback: attribute 190 (some Seagate layouts)
    t="$(printf '%s' "$out" | awk '/Airflow_Temperature_Cel/{print $10; exit}' | grep -E '^[0-9]+$' | head -1)"
  fi
  [[ -n "$t" ]] && printf '%d' "$((10#$t))"   # 10# defeats octal interpretation
}

if (( RECHECK_DELAY >= 60 )); then
  RECHECK_MSG="$((RECHECK_DELAY/60)) min"
else
  RECHECK_MSG="${RECHECK_DELAY}s"
fi

readable=0
for dev in $DRIVES; do
  t="$(get_temp "$dev")"
  if [[ -z "$t" ]]; then
    echo "WARN: no temperature reading for $dev; skipping (never shuts down on sensor failure)"
    continue
  fi
  readable=$((readable+1))
  short="${dev##*/}"
  wflag="$STATE_DIR/warned_$short"
  cflag="$STATE_DIR/crit_$short"

  if (( t >= CRIT_TEMP )); then
    if [[ ! -f "$cflag" ]]; then
      if send_alert "CRITICAL: $dev at ${t}C (>= ${CRIT_TEMP}C). Re-checking in $RECHECK_MSG before shutdown."; then
        touch "$cflag" || echo "WARN: cannot write $cflag"
      fi
    else
      echo "INFO: $dev still critical at ${t}C (already alerted)"
    fi
    sleep "$RECHECK_DELAY"
    t2="$(get_temp "$dev")"
    if [[ -n "$t2" ]] && (( t2 >= CRIT_TEMP )); then
      send_alert "CRITICAL sustained: $dev still ${t2}C. Shutting down core NOW to protect the Vault and data drives."
      rm -f "$wflag" "$cflag"
      if [[ "$DRY_RUN" == "1" ]]; then
        echo "DRY_RUN: would run 'systemctl poweroff' here"
      else
        systemctl poweroff || /sbin/poweroff -f
      fi
      exit 0
    else
      echo "INFO: $dev dropped to ${t2:-unknown}C on re-check; no shutdown."
    fi
  elif (( t >= WARN_TEMP )); then
    rm -f "$cflag"
    if [[ ! -f "$wflag" ]]; then
      if send_alert "WARNING: $dev at ${t}C (>= ${WARN_TEMP}C). Check the ProBox and Glyph fans."; then
        touch "$wflag" || echo "WARN: cannot write $wflag"
      fi
    else
      echo "INFO: $dev still warm at ${t}C (already warned)"
    fi
  else
    if [[ -f "$wflag" ]] && (( t <= WARN_TEMP - 5 )); then
      rm -f "$wflag"
      send_alert "RECOVERED: $dev back to ${t}C."
    fi
    rm -f "$cflag"
    echo "OK: $dev ${t}C"
  fi
done

if (( readable == 0 )); then
  send_alert "WATCHDOG BLIND: temperature unreadable on ALL monitored drives; monitoring is DOWN and no shutdown will trigger."
  echo "FATAL: all drives unreadable"
  exit 1
fi
