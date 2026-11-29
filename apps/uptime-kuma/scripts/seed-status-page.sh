#!/usr/bin/env bash
# Create/update the public Homelab status page and attach Core monitors.
# Idempotent by slug / group name.
set -euo pipefail

DB="${1:-/srv/homelab/appdata/uptime-kuma/kuma.db}"

if [[ ! -f "$DB" ]]; then
  echo "Missing DB: $DB" >&2
  exit 1
fi

sqlite3 "$DB" <<'SQL'
PRAGMA foreign_keys = ON;

INSERT INTO status_page (
  slug, title, description, icon, theme, published,
  search_engine_index, show_tags, show_powered_by,
  show_certificate_expiry, auto_refresh_interval, footer_text
)
SELECT
  'homelab',
  'Homelab',
  'Core application status',
  '/icon.svg',
  'auto',
  1,
  0,
  0,
  0,
  0,
  60,
  'Private tailnet status page'
WHERE NOT EXISTS (SELECT 1 FROM status_page WHERE slug = 'homelab');

UPDATE status_page
SET
  title = 'Homelab',
  description = 'Core application status',
  published = 1,
  search_engine_index = 0,
  show_powered_by = 0,
  auto_refresh_interval = 60,
  modified_date = CURRENT_TIMESTAMP
WHERE slug = 'homelab';

INSERT INTO "group" (name, public, active, weight, status_page_id)
SELECT 'Services', 1, 1, 1000, sp.id
FROM status_page sp
WHERE sp.slug = 'homelab'
  AND NOT EXISTS (
    SELECT 1 FROM "group" g
    WHERE g.status_page_id = sp.id AND g.name = 'Services'
  );

-- Attach core loopback monitors (skip duplicate public-* rows)
INSERT INTO monitor_group (monitor_id, group_id, weight, send_url)
SELECT m.id, g.id, (m.id * 100), 0
FROM monitor m
JOIN "group" g ON g.name = 'Services'
JOIN status_page sp ON sp.id = g.status_page_id AND sp.slug = 'homelab'
WHERE m.name IN (
  'Actual Budget',
  'Vaultwarden',
  'Paperless',
  'Stirling PDF',
  'Homebox',
  'Homebox Companion',
  'Mealie',
  'Home Assistant',
  'Homepage',
  'Beszel',
  'Scrutiny',
  'UpSnap',
  'Immich',
  'Photos',
  'Pi-hole',
  'Pi-hole DNS',
  'qBittorrent',
  'qBittorrent transfer status',
  'Uptime Kuma',
  'Cockpit Core'
)
AND NOT EXISTS (
  SELECT 1 FROM monitor_group mg
  WHERE mg.monitor_id = m.id AND mg.group_id = g.id
);

-- The replacement Push monitor supersedes the retired unauthenticated check.
-- Remove only the old monitor's Services-page membership; keep the monitor row
-- for historical data and leave any unrelated group memberships untouched.
DELETE FROM monitor_group
WHERE monitor_id IN (
  SELECT id FROM monitor WHERE name = 'qBittorrent seeding'
)
AND group_id IN (
  SELECT g.id FROM "group" g
  JOIN status_page sp ON sp.id = g.status_page_id
  WHERE sp.slug = 'homelab' AND g.name = 'Services'
);

SELECT sp.id AS status_page_id, sp.slug, sp.title, sp.published FROM status_page sp WHERE sp.slug = 'homelab';
SELECT g.id AS group_id, g.name, g.public FROM "group" g
JOIN status_page sp ON sp.id = g.status_page_id WHERE sp.slug = 'homelab';
SELECT m.name FROM monitor_group mg
JOIN monitor m ON m.id = mg.monitor_id
JOIN "group" g ON g.id = mg.group_id
JOIN status_page sp ON sp.id = g.status_page_id
WHERE sp.slug = 'homelab'
ORDER BY mg.weight;
SQL
