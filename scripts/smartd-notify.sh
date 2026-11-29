#!/usr/bin/env bash
# smartd-notify.sh - Alert handler for SMART health, temperature, and BTRFS events

TIMESTAMP="$(date '+%Y-%m-%d %H:%M:%S')"
LOG_FILE="/var/log/smartd_alerts.log"
NTFY_ENV="/srv/homelab/secrets/uptime-kuma/ntfy.env"

DEVICE="${SMARTD_DEVICE:-Unknown}"
FAILTYPE="${SMARTD_FAILTYPE:-Unknown}"
MESSAGE="${SMARTD_MESSAGE:-No details}"

ALERT_TEXT="[SMART ALERT] ${TIMESTAMP} | Device: ${DEVICE} | Type: ${FAILTYPE} | Message: ${MESSAGE}"

# 1. Append to persistent log file
echo "${ALERT_TEXT}" >> "${LOG_FILE}"

# 2. Log to systemd journal with critical priority
logger -p daemon.crit -t smartd-alert "${ALERT_TEXT}"

# 3. Broadcast clean text banner to active terminal sessions
printf '\n*** [SMART ALERT] ***\n%s\n\n' "${ALERT_TEXT}" | wall 2>/dev/null || true

# 4. Push alert to ntfy if configuration exists
if [[ -f "${NTFY_ENV}" ]]; then
  # Source secrets
  NTFY_SERVER="$(grep -E '^NTFY_SERVER=' "${NTFY_ENV}" | cut -d= -f2- | tr -d '"' | tr -d "'")"
  NTFY_TOPIC="$(grep -E '^NTFY_TOPIC=' "${NTFY_ENV}" | cut -d= -f2- | tr -d '"' | tr -d "'")"

  if [[ -n "${NTFY_SERVER}" && -n "${NTFY_TOPIC}" ]]; then
    # Determine priority and tags based on event type
    PRIORITY="high"
    TAGS="warning,floppy_disk"

    if [[ "${FAILTYPE}" =~ [Tt]emp ]]; then
      TAGS="warning,thermometer"
    elif [[ "${FAILTYPE}" =~ [Ss]ector ]]; then
      PRIORITY="urgent"
      TAGS="skull,rotating_light,floppy_disk"
    fi

    curl -s -m 10       -H "Title: Storage Alert: ${FAILTYPE}"       -H "Priority: ${PRIORITY}"       -H "Tags: ${TAGS}"       -d "${MESSAGE}"       "${NTFY_SERVER}/${NTFY_TOPIC}" >/dev/null 2>&1 || true
  fi
fi
