#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 "$ROOT/scripts/tests/core-role-ssh.py"
python3 "$ROOT/scripts/tests/core-role-login.py"
python3 "$ROOT/scripts/tests/steward-force.py"
python3 "$ROOT/scripts/tests/core-role-release.py"
python3 "$ROOT/scripts/tests/core-role-declaration.py"
python3 "$ROOT/scripts/tests/core-role-grant.py"
python3 "$ROOT/scripts/tests/deploy-force.py"
python3 "$ROOT/scripts/tests/core-role-access-adapter.py"
