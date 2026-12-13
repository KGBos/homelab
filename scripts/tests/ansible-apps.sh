#!/usr/bin/env bash
# ansible/apps.yml parses, and refuses apps that merging still deploys, apps
# that are not managed, and an empty list, before it contacts Core.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
fail() { echo "ansible-apps: $*" >&2; exit 1; }

if ! command -v ansible-playbook >/dev/null; then
  [[ -z "${CI:-}" ]] || fail "ansible-playbook is missing in CI"
  echo "skipped: ansible-playbook is not installed"
  exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export ANSIBLE_LOCAL_TEMP="$TMP"
play() { ansible-playbook -i ansible/inventory.example.yml ansible/apps.yml "$@" 2>&1; }

play --syntax-check >/dev/null || fail "apps.yml does not parse"
# apps.yml includes the per-app steps only at run time, so parse them here.
printf -- '- hosts: core\n  tasks:\n    - import_tasks: %s/ansible/tasks/app.yml\n' "$ROOT" >"$TMP/app.yml"
ansible-playbook -i ansible/inventory.example.yml "$TMP/app.yml" --syntax-check >/dev/null || fail "tasks/app.yml does not parse"
automatic="$(grep -vE '^(#|$)' config/auto-deploy-apps.txt | head -1)"
for apps in ${automatic:+"$automatic"} "not-an-app" ""; do
  if out="$(play -e "apps=$apps")"; then fail "accepted apps='$apps'"; fi
  grep -q 'Pass -e apps=NAME' <<<"$out" || fail "apps='$apps' failed for another reason: $out"
done
echo "ansible apps tests passed"
