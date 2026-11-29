#!/usr/bin/env bash
# Consistent SQLite backup for Uptime Kuma state.
# Stops the container briefly, copies kuma.db, records SHA-256, verifies integrity.
set -euo pipefail

DB="${1:-/srv/homelab/appdata/uptime-kuma/kuma.db}"
BACKUP_DIR="${2:-/srv/homelab/backups/uptime-kuma}"
# Default to this script's own app directory in the Core-local worktree. A path
# that lacks compose.yaml silently downgrades this to a hot copy of a live
# SQLite file, so the default must be the real Compose location.
DEPLOY_DIR="${3:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
TS="$(date -u +%Y%m%d-%H%M%S)"
OUT="${BACKUP_DIR}/${TS}-kuma.db"

if [[ ! -f "$DB" ]]; then
  echo "Missing DB: $DB" >&2
  exit 1
fi

if [[ ! -f "${DEPLOY_DIR}/compose.yaml" ]]; then
  echo "Missing ${DEPLOY_DIR}/compose.yaml; refusing to take an inconsistent hot copy." >&2
  exit 1
fi

mkdir -p "$BACKUP_DIR"

echo "Stopping uptime-kuma for consistent backup..."
(cd "$DEPLOY_DIR" && sudo docker compose stop)

cleanup() {
  echo "Starting uptime-kuma..."
  (cd "$DEPLOY_DIR" && sudo docker compose up -d)
}
trap cleanup EXIT

cp "$DB" "$OUT"
sha256sum "$OUT" | tee "${OUT}.sha256"
sqlite3 "$OUT" 'PRAGMA integrity_check;' | tee "${OUT}.integrity"

echo "Backup written: $OUT"
