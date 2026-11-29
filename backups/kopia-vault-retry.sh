#!/bin/bash
# Retry one vault source whose snapshot unit failed (#725 decision 4).
#
# kopia-vault-snapshot@<source>.service carries
#   OnFailure=... kopia-vault-retry@%i.timer
# so a run that fails because the USB vault is missing — the unit is failed at
# RequiresMountsFor=/srv/vault before the payload runs — schedules a retry half
# an hour later instead of waiting for the next weekly OnCalendar elapse, which
# is what let `personal` sit unretried from 2026-11-10.
#
# Three retries are attempted. The fourth failure is left to
# homelab-kopia-freshness, which already pages a source that stops advancing, so
# a permanently missing device cannot retry forever unnoticed. The counter is
# removed by kopia-vault-snapshot.sh after a completed snapshot.
set -euo pipefail

UNIT="${1:-}"
if [[ -z "$UNIT" ]]; then
  printf 'usage: %s <source>\n' "$0" >&2
  exit 2
fi
STATE_DIR="${HL_KOPIA_STATE_DIR:-/var/lib/kopia}"
COUNTER="${STATE_DIR}/retry.${UNIT}"
MAX_RETRIES=3
SNAPSHOT_UNIT="kopia-vault-snapshot@${UNIT}.service"

log() {
  if command -v logger >/dev/null 2>&1; then
    logger -t kopia-vault-retry -- "$*"
  else
    printf '%s\n' "$*" >&2
  fi
}

install -d -m 0700 "$STATE_DIR"
attempts="$(cat "$COUNTER" 2>/dev/null || printf 0)"
[[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
if (( attempts >= MAX_RETRIES )); then
  log "giving up retries for ${UNIT} after ${attempts} attempts; homelab-kopia-freshness pages the stale source"
  exit 0
fi
attempts=$((attempts + 1))
printf '%s\n' "$attempts" >"$COUNTER"
log "retry ${attempts}/${MAX_RETRIES} for ${UNIT}: starting ${SNAPSHOT_UNIT}"
# --no-block: a real snapshot can run for hours, far past this oneshot's
# timeout, and the retry only has to schedule it.
systemctl start --no-block "$SNAPSHOT_UNIT"
