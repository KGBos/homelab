#!/usr/bin/env bash
# Seed Core's GET-only Docker proxy into Uptime Kuma (Settings → Docker Hosts).
# Idempotent by name. The proxy is bound to Core loopback on port 2376.
set -euo pipefail

DB="${1:-/srv/homelab/appdata/uptime-kuma/kuma.db}"

if [[ ! -f "$DB" ]]; then
  echo "Missing DB: $DB" >&2
  exit 1
fi

sqlite3 "$DB" <<'SQL'
PRAGMA foreign_keys = ON;

INSERT INTO docker_host (user_id, docker_daemon, docker_type, name)
SELECT 1, 'tcp://127.0.0.1:2376', 'tcp', 'Core'
WHERE NOT EXISTS (
  SELECT 1 FROM docker_host WHERE name = 'Core'
);

UPDATE docker_host
SET docker_daemon = 'tcp://127.0.0.1:2376', docker_type = 'tcp'
WHERE name = 'Core';

SELECT id, name, docker_type, docker_daemon FROM docker_host ORDER BY id;
SQL
