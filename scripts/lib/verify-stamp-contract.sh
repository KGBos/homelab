#!/usr/bin/env bash
# Read-only, privileged completeness check for one backup stamp.
#
# Why this exists: backups/homelab-backup.sh runs under `sudo -n` and creates
# automated/ as 0750 root:root, each stamp as 0700 root:root, and every
# artifact as 0600 root:root. The pre-deploy recovery-point gate in
# scripts/deploy runs as the deploy user (homelab-git-pull, user leon), so it
# cannot traverse a stamp it just asked root to create: a complete stamp then
# looks "missing or incomplete", and every hookless stateful deploy fails
# closed after taking a full backup.
#
# Widening the stamp permissions is not acceptable — secrets.tar.age and the
# database dumps must stay unreadable by the deploy user. Instead scripts/deploy
# asks this helper, through `sudo -n`, to stat exactly the paths in the
# repository-owned contract (backups/required-artifacts.txt). The helper never
# opens, lists or prints the content of an artifact, and it writes nothing.
#
# Usage: sudo -n scripts/lib/verify-stamp-contract.sh <stamp-dir>
# Exit:  0 = complete stamp; 2 = bad invocation; 3 = not a complete candidate.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=stamp-contract.sh
source "$ROOT/scripts/lib/stamp-contract.sh"

usage() {
  echo "usage: $0 <automated/YYYYMMDD-HHMMSS stamp-dir>" >&2
  exit 2
}

[[ $# -eq 1 ]] || usage
stamp_dir="$1"
# Same shape scripts/deploy already binds a batch recovery point to: an
# absolute automated/<stamp-id> tree. Reject dot components so the argument
# cannot walk out of the backup root.
[[ "$stamp_dir" == /* ]] || usage
[[ "$stamp_dir" =~ /automated/[0-9]{8}-[0-9]{6}$ ]] || usage
case "/$stamp_dir/" in
  */../*|*/./*) usage ;;
esac

[[ -d "$stamp_dir" ]] || {
  echo "Backup stamp not found: $stamp_dir" >&2
  exit 3
}

if stamp_contract_collect_missing_artifacts "$stamp_dir" "$(stamp_contract_file "$ROOT")"; then
  exit 0
fi
for artifact in ${STAMP_CONTRACT_MISSING[@]+"${STAMP_CONTRACT_MISSING[@]}"}; do
  echo "Backup stamp is missing a contract-required artifact: $artifact (required by backups/required-artifacts.txt, independent of MANIFEST.txt)" >&2
done
exit 3
