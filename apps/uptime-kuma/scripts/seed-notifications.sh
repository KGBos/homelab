#!/usr/bin/env bash
# Seed the ntfy notification provider and attach it to always-on monitors only.
# Idempotent by notification name. Reads topic from secrets (never commit that file).
# Expects Uptime Kuma to be stopped so SQLite is not contested.
set -euo pipefail

DB="${1:-/srv/homelab/appdata/uptime-kuma/kuma.db}"
NTFY_ENV="${NTFY_ENV:-/srv/homelab/secrets/uptime-kuma/ntfy.env}"
NOTIF_NAME="ntfy homelab"

if [[ ! -f "$DB" ]]; then
  echo "Missing DB: $DB" >&2
  exit 1
fi
if [[ ! -f "$NTFY_ENV" ]]; then
  echo "Missing ntfy secrets: $NTFY_ENV" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$NTFY_ENV"

: "${NTFY_SERVER:?NTFY_SERVER required in $NTFY_ENV}"
: "${NTFY_TOPIC:?NTFY_TOPIC required in $NTFY_ENV}"
NTFY_AUTH_METHOD="${NTFY_AUTH_METHOD:-none}"

# Always-on loopback apps + Core/Nexus hosts. Sleeping GPU hosts and public
# duplicate monitors stay unlinked (status truth only — see KGBos/homelab-infra:platform/monitoring.md).
PAGE_MONITORS=$'
Actual Budget
Vaultwarden
Paperless
Homebox
Mealie
Home Assistant
Beszel
Scrutiny
Immich
Photos
Pi-hole
Pi-hole DNS
Homepage
UpSnap
qBittorrent
Uptime Kuma
Host Core
Host Nexus
Nexus storage watcher
Core homelab-backup
Core homelab-kopia-backup
Core kopia-core-snapshot
Core liteflix-kopia-backup
liteflix-server dumb-state-backup
liteflix-server playback-watchdog
liteflix-server torbox-429-watchdog
liteflix-server container-health-watchdog'

# Full notification object JSON — matches Uptime Kuma's Notification.save() shape.
CONFIG=$(
  NTFY_SERVER="$NTFY_SERVER" \
  NTFY_TOPIC="$NTFY_TOPIC" \
  NTFY_AUTH_METHOD="$NTFY_AUTH_METHOD" \
  NOTIF_NAME="$NOTIF_NAME" \
  python3 - <<'PY'
import json, os
print(json.dumps({
    "name": os.environ["NOTIF_NAME"],
    "type": "ntfy",
    "isDefault": False,
    "applyExisting": False,
    "ntfyserverurl": os.environ["NTFY_SERVER"],
    "ntfytopic": os.environ["NTFY_TOPIC"],
    "ntfyPriority": 4,
    "ntfyPriorityDown": 5,
    "ntfyAuthenticationMethod": os.environ["NTFY_AUTH_METHOD"],
    "ntfyusername": "",
    "ntfypassword": "",
    "ntfyaccesstoken": "",
    "ntfyIcon": "",
    "ntfyCall": False,
    "ntfyUseTemplate": False,
    "ntfyCustomTitle": "",
    "ntfyCustomMessage": "",
}))
PY
)

SEED_DB="$DB" CONFIG="$CONFIG" NOTIF_NAME="$NOTIF_NAME" PAGE_MONITORS="$PAGE_MONITORS" python3 - <<'PY'
import os
import sqlite3

db_path = os.environ["SEED_DB"]
name = os.environ["NOTIF_NAME"]
config = os.environ["CONFIG"]
page = [line for line in os.environ["PAGE_MONITORS"].split("\n") if line]

conn = sqlite3.connect(db_path)
conn.execute("PRAGMA foreign_keys = ON")
cur = conn.cursor()

row = cur.execute(
    "SELECT id FROM notification WHERE name = ? AND user_id = 1", (name,)
).fetchone()
if row:
    notif_id = row[0]
    cur.execute(
        "UPDATE notification SET active = 1, config = ?, is_default = 0 WHERE id = ?",
        (config, notif_id),
    )
    action = "updated"
else:
    cur.execute(
        "INSERT INTO notification (name, active, user_id, is_default, config) VALUES (?, 1, 1, 0, ?)",
        (name, config),
    )
    notif_id = cur.lastrowid
    action = "inserted"

cur.execute("DELETE FROM monitor_notification WHERE notification_id = ?", (notif_id,))

linked = 0
missing = []
next_id = cur.execute(
    "SELECT COALESCE(MAX(id), 0) + 1 FROM monitor_notification"
).fetchone()[0]
for mon_name in page:
    mon = cur.execute("SELECT id FROM monitor WHERE name = ?", (mon_name,)).fetchone()
    if not mon:
        missing.append(mon_name)
        continue
    cur.execute(
        "INSERT INTO monitor_notification (id, monitor_id, notification_id) VALUES (?, ?, ?)",
        (next_id, mon[0], notif_id),
    )
    next_id += 1
    linked += 1

conn.commit()
print(f"notification id={notif_id} {action}; linked={linked}")
if missing:
    print("missing monitors (skipped): " + ", ".join(missing))
conn.close()
PY
