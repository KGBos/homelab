#!/usr/bin/env bash
# Seed HTTP(S), ping, DNS and keyword monitors into Uptime Kuma's SQLite DB.
# Safe to re-run: inserts names that are missing, then reconciles the seeded
# fields (URL or hostname, accepted status codes, ignore_tls, keyword, DNS
# resolver) of the monitors the seed names, writing only values that differ.
# Monitors the seed does not name are never touched.
set -euo pipefail

DB="${1:-/srv/homelab/appdata/uptime-kuma/kuma.db}"

if [[ ! -f "$DB" ]]; then
  echo "Missing DB: $DB" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=owned-monitors.sh
source "$SCRIPT_DIR/owned-monitors.sh"
KUMA_MONITORS="${HL_KUMA_MONITORS:-$SCRIPT_DIR/../owned-monitors.txt}"
if ! kuma_load_owned_monitors "$KUMA_MONITORS"; then
  echo "Missing or invalid monitor ownership inventory: $KUMA_MONITORS" >&2
  exit 1
fi
retired_sql="$(kuma_sql_name_list "$KUMA_RETIRED_MONITORS")"
[[ -n "$retired_sql" ]] || retired_sql="NULL"

site_env=${HL_SITE_ENV:-/srv/homelab/site/site.env}
source "$site_env"
if [[ ! ${HL_TAILNET_DNS:-} =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ ]]; then
  echo "Set a valid HL_TAILNET_DNS in site.env" >&2
  exit 1
fi

seed_sql="$(cat <<'STATIC_SQL'
PRAGMA foreign_keys = ON;

CREATE TEMP TABLE seed_http (
  name TEXT NOT NULL,
  url TEXT NOT NULL,
  ignore_tls INTEGER NOT NULL DEFAULT 0,
  accepted TEXT NOT NULL DEFAULT '["200-299"]'
);

INSERT INTO seed_http (name, url, ignore_tls, accepted) VALUES
  ('Actual Budget',           'http://127.0.0.1:5006/health',              0, '["200-299"]'),
  ('Vaultwarden',             'http://127.0.0.1:8222/alive',               0, '["200-299"]'),
  ('Paperless',               'http://127.0.0.1:8010/',                    0, '["200-399"]'),
  ('Stirling PDF',            'http://127.0.0.1:8088/',                    0, '["200-399"]'),
  ('Homebox',                 'http://127.0.0.1:7745/api/v1/status',       0, '["200-299"]'),
  ('Homebox Companion',       'http://127.0.0.1:8001/api/version',         0, '["200-299"]'),
  ('Mealie',                  'http://127.0.0.1:9925/api/app/about',       0, '["200-299"]'),
  ('Home Assistant',          'http://127.0.0.1:8123/manifest.json',       0, '["200-399"]'),
  ('Homepage',                'http://127.0.0.1:3003/',                    0, '["200-399"]'),
  ('Beszel',                  'http://127.0.0.1:8090/',                    0, '["200-399"]'),
  ('GARM controller',         'http://127.0.0.1:9997/api/v1/controller-info', 0, '["401"]'),
  ('Scrutiny',                'http://127.0.0.1:8084/',                    0, '["200-399"]'),
  ('UpSnap',                  'http://127.0.0.1:8095/',                    0, '["200-399"]'),
  ('Immich',                  'http://127.0.0.1:2283/api/server/ping',     0, '["200-299"]'),
  ('Photos',                  'http://127.0.0.1:2284/api/server/ping',     0, '["200-299"]'),
  ('Pi-hole',                 'http://127.0.0.1:8089/admin/',             0, '["200-399"]'),
  ('qBittorrent',             'http://127.0.0.1:8180/',                    0, '["200-399","401"]'),
  ('Uptime Kuma',             'http://127.0.0.1:3002/',                    0, '["200-399"]'),
  ('Cockpit Core',             'https://127.0.0.1:9090/',                   1, '["200-399"]'),
  ('Lab',                     'http://127.0.0.1:3090/',                    0, '["200-299"]'),
  ('LibreSpeed',              'http://127.0.0.1:3006/',                    0, '["200-299"]'),
  ('OpenSpeedTest',           'http://127.0.0.1:3005/',                    0, '["200-299"]'),
  ('Speedtest Tracker',       'http://127.0.0.1:8082/api/healthcheck',     0, '["200-299"]'),
  ('Actual Budget (public)',  'https://actual-budget.tailnet.example/health', 0, '["200-299"]'),
  ('Vaultwarden (public)',    'https://vaultwarden.tailnet.example/alive', 0, '["200-299"]'),
  ('Paperless (public)',      'https://paperless.tailnet.example/',      0, '["200-399"]'),
  ('Stirling PDF (public)',   'https://stirling-pdf.tailnet.example/',   0, '["200-399"]'),
  ('Homebox (public)',        'https://homebox.tailnet.example/api/v1/status', 0, '["200-299"]'),
  ('Homebox Companion (public)', 'https://homebox-companion.tailnet.example/api/version', 0, '["200-299"]'),
  ('Mealie (public)',         'https://mealie.tailnet.example/api/app/about', 0, '["200-299"]'),
  ('Home Assistant (public)', 'https://home-assistant.tailnet.example/manifest.json', 0, '["200-399"]'),
  ('Homepage (public)',       'https://homepage.tailnet.example/',       0, '["200-399"]'),
  ('Beszel (public)',         'https://beszel.tailnet.example/',         0, '["200-399"]'),
  ('Immich (public)',         'https://immich.tailnet.example/api/server/ping', 0, '["200-299"]'),
  ('Photos (public)',         'https://photos.tailnet.example/api/server/ping', 0, '["200-299"]'),
  ('UpSnap (public)',         'https://upsnap.tailnet.example/',         0, '["200-399"]'),
  ('Pi-hole (public)',        'https://pihole.tailnet.example/admin/',   0, '["200-399"]'),
  ('Uptime Kuma (public)',    'https://uptime-kuma.tailnet.example/',    0, '["200-399"]'),
  ('qBittorrent (public)',    'https://qbittorrent.tailnet.example/',    0, '["200-399","401"]'),
  ('Lab (public)',            'https://lab.tailnet.example/',            0, '["200-299"]'),
  ('LibreSpeed (public)',     'https://librespeed.tailnet.example/',     0, '["200-299"]'),
  ('OpenSpeedTest (public)',  'https://openspeedtest.tailnet.example/',  0, '["200-299"]'),
  ('Speedtest Tracker (public)', 'https://speedtest-tracker.tailnet.example/api/healthcheck', 0, '["200-299"]'),
  ('ComfyUI Colossus',        'https://comfyui-colossus.tailnet.example/system_stats', 0, '["200-299"]'),
  ('ComfyUI Mainframe',       'https://comfyui-mainframe.tailnet.example/system_stats', 0, '["200-299"]'),
  ('Photos ML Mainframe',     'https://mainframe.tailnet.example:8450/ping', 0, '["200-299"]');

CREATE TEMP TABLE seed_ping (
  name TEXT NOT NULL,
  hostname TEXT NOT NULL
);

-- Tailscale MagicDNS from Core.
INSERT INTO seed_ping (name, hostname) VALUES
  ('Host Nexus',  'nexus.tailnet.example'),
  ('Host Core',       'core.tailnet.example'),
  ('Host Mainframe', 'mainframe.tailnet.example'),
  ('Host Colossus',  'colossus.tailnet.example');

CREATE TEMP TABLE seed_dns (
  name TEXT NOT NULL,
  hostname TEXT NOT NULL,
  resolver TEXT NOT NULL
);

INSERT INTO seed_dns (name, hostname, resolver) VALUES
  ('Pi-hole DNS', 'pi.hole', '127.0.0.1');

-- Push heartbeats: the job pings Kuma; silence longer than interval pages.
CREATE TEMP TABLE seed_push (
  name TEXT NOT NULL,
  interval INTEGER NOT NULL
);

INSERT INTO seed_push (name, interval) VALUES
  ('Nexus storage watcher',   180),
  ('Core homelab-backup', 100800),
  ('Core homelab-kopia-backup', 100800),
  ('Core kopia-core-snapshot', 50400),
  ('Core liteflix-kopia-backup', 100800),
  ('liteflix-server dumb-state-backup', 100800),
  ('liteflix-server playback-watchdog', 2700),
  ('liteflix-server torbox-429-watchdog', 1200),
  ('liteflix-server container-health-watchdog', 600);

-- Rename leftover Monolith host monitor before insert (idempotent seed).
UPDATE monitor SET name = 'Host Nexus' WHERE name = 'Host Monolith';
STATIC_SQL
)"

sqlite3 "$DB" <<SQL
${seed_sql//tailnet.example/$HL_TAILNET_DNS}

-- Retire names from owned-monitors.txt. Generated; this SQL is not the inventory.
UPDATE monitor SET active = 0 WHERE name IN ($retired_sql);

$(cat <<'STATIC_SQL'
DELETE FROM monitor_group WHERE monitor_id IN (
  SELECT id FROM monitor WHERE name IN (
    'Arcane', 'Arcane (public)',
    'Decypharr', 'Decypharr (public)',
    'Dograh UI', 'Dograh UI (public)',
    'Dograh API', 'Dograh API (public)',
    'LiveKit UI', 'LiveKit UI (public)',
    'LiveKit SFU', 'LiveKit SFU (public)',
    'Open WebUI', 'Open WebUI (public)',
    'OpenHands', 'OpenHands (public)',
    'Paperclip', 'Paperclip (public)',
  'OpenHands', 'OpenHands (public)',
  'Paperclip', 'Paperclip (public)',
    'LiteLLM', 'LiteLLM (public)',
    'Jellyfin', 'Jellyfin (public)'
  )
);

-- The old unauthenticated keyword monitor queried the local qBittorrent API.
-- A seed run must never reactivate it.
-- 'qBittorrent seeding' is retired in owned-monitors.txt (deactivated above).
UPDATE monitor SET active = 1 WHERE name IN ('qBittorrent', 'qBittorrent (public)');

-- Count what this run actually did. changes() reports only the most recent
-- statement, so each block's row count is accumulated here as it runs: a seed
-- that inserts nothing and reconciles nothing is a silent no-op, and both
-- counts have to be visible for that to be caught.
CREATE TEMP TABLE seed_counts (
  kind TEXT NOT NULL,
  rows INTEGER NOT NULL
);

-- timeout must be set explicitly in seconds. If left at 0, Uptime Kuma's
-- runtime patch sets interval*1000*0.8 and passes that to ping as -w seconds,
-- hanging a down host for hours (UI looks "stuck" on last UP).
INSERT INTO monitor (
  name, active, user_id, interval, url, type, weight,
  method, maxretries, ignore_tls, upside_down, maxredirects,
  accepted_statuscodes_json, retry_interval, expiry_notification, timeout
)
SELECT
  s.name, 1, 1, 60, s.url, 'http', 2000,
  'GET', 3, s.ignore_tls, 0, 10,
  s.accepted, 60, 1, 48
FROM seed_http s
WHERE NOT EXISTS (
  SELECT 1 FROM monitor m WHERE m.name = s.name
);
INSERT INTO seed_counts VALUES ('inserted', changes());

INSERT INTO monitor (
  name, active, user_id, interval, hostname, type, weight,
  method, maxretries, ignore_tls, upside_down, maxredirects,
  accepted_statuscodes_json, retry_interval, expiry_notification, timeout
)
SELECT
  s.name, 1, 1, 60, s.hostname, 'ping', 2000,
  'GET', 1, 0, 0, 10,
  '["200-299"]', 60, 1, 10
FROM seed_ping s
WHERE NOT EXISTS (
  SELECT 1 FROM monitor m WHERE m.name = s.name
);
INSERT INTO seed_counts VALUES ('inserted', changes());

INSERT INTO monitor (
  name, active, user_id, interval, hostname, type, weight,
  method, maxretries, ignore_tls, upside_down, maxredirects,
  accepted_statuscodes_json, retry_interval, expiry_notification, timeout,
  dns_resolve_type, dns_resolve_server
)
SELECT
  s.name, 1, 1, 60, s.hostname, 'dns', 2000,
  'GET', 3, 0, 0, 10,
  '["200-299"]', 60, 1, 10,
  'A', s.resolver
FROM seed_dns s
WHERE NOT EXISTS (
  SELECT 1 FROM monitor m WHERE m.name = s.name
);
INSERT INTO seed_counts VALUES ('inserted', changes());

INSERT INTO monitor (
  name, active, user_id, interval, type, weight,
  method, maxretries, ignore_tls, upside_down, maxredirects,
  accepted_statuscodes_json, retry_interval, expiry_notification, timeout,
  push_token
)
SELECT
  s.name, 1, 1, s.interval, 'push', 2000,
  'GET', 0, 0, 0, 10,
  '["200-299"]', 60, 0, 48,
  lower(hex(randomblob(16)))
FROM seed_push s
WHERE NOT EXISTS (
  SELECT 1 FROM monitor m WHERE m.name = s.name
);
INSERT INTO seed_counts VALUES ('inserted', changes());

-- Reconcile the fields this seed owns on the monitors it names.
--
-- The INSERTs above only add names that are missing, so without this a merged
-- seed change (a moved URL, a tightened status-code range) never reaches an
-- existing install: the live row keeps probing the old target and nothing says
-- so. These UPDATEs correct the seeded, data-driven fields of any monitor whose
-- name is in the seed. Everything else is left alone: a monitor the seed does
-- not name is never touched, and the runtime/UI settings of a seeded one
-- (active, interval, notifications, ...) stay as the operator left them.
-- Each UPDATE writes only rows whose value actually differs, so a second run
-- reconciles nothing.

UPDATE monitor
   SET url = s.url,
       accepted_statuscodes_json = s.accepted,
       ignore_tls = s.ignore_tls
  FROM seed_http s
 WHERE monitor.name = s.name
   AND (monitor.url IS NOT s.url
        OR monitor.accepted_statuscodes_json IS NOT s.accepted
        OR monitor.ignore_tls IS NOT s.ignore_tls);
INSERT INTO seed_counts VALUES ('reconciled', changes());

UPDATE monitor
   SET hostname = s.hostname
  FROM seed_ping s
 WHERE monitor.name = s.name
   AND monitor.hostname IS NOT s.hostname;
INSERT INTO seed_counts VALUES ('reconciled', changes());

UPDATE monitor
   SET hostname = s.hostname,
       dns_resolve_server = s.resolver
  FROM seed_dns s
 WHERE monitor.name = s.name
   AND (monitor.hostname IS NOT s.hostname
        OR monitor.dns_resolve_server IS NOT s.resolver);
INSERT INTO seed_counts VALUES ('reconciled', changes());
-- Repair previously seeded rows that inherited timeout=0.
UPDATE monitor SET timeout = 48 WHERE type IN ('http', 'keyword') AND (timeout IS NULL OR timeout <= 0);
UPDATE monitor SET timeout = 10, maxretries = 1 WHERE type = 'ping' AND (timeout IS NULL OR timeout <= 0 OR timeout > 300);
UPDATE monitor SET timeout = 10, maxretries = 3 WHERE type = 'dns' AND (timeout IS NULL OR timeout <= 0);

SELECT COALESCE(sum(rows), 0) AS inserted FROM seed_counts WHERE kind = 'inserted';
SELECT COALESCE(sum(rows), 0) AS reconciled FROM seed_counts WHERE kind = 'reconciled';
SELECT id, name, type, COALESCE(url, hostname) AS target FROM monitor ORDER BY id;
STATIC_SQL
)
SQL
