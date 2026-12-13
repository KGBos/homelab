#!/usr/bin/env bash
# ansible/core.yml parses, installs every tracked override, and replaces every
# "operator" placeholder that would otherwise reach Core as an account name.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
fail() { echo "ansible-core: $*" >&2; exit 1; }

while IFS= read -r conf; do
  grep -qF "src: ${conf#hosts/core/}" ansible/core.yml || fail "core.yml does not install $conf"
done < <(find hosts/core/systemd hosts/core/samba -name '*.conf' ! -name smb.conf)

# core.yml replaces exactly these two forms.
left="$(grep -rnE '(=[[:space:]]*|/home/)operator([^[:alnum:]]|$)' hosts/core/systemd hosts/core/samba \
  --include='*.service' --include='*.timer' --include='*.path' --include='*.conf' |
  grep -vE ':(User|Group)=operator$|:[[:space:]]*valid users = operator$' || true)"
[[ -z "$left" ]] || fail "placeholder core.yml would not replace: $left"

if ! command -v ansible-playbook >/dev/null; then
  [[ -z "${CI:-}" ]] || fail "ansible-playbook is missing in CI"
  echo "skipped: ansible-playbook is not installed"
  exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
ANSIBLE_LOCAL_TEMP="$TMP" ansible-playbook -i ansible/inventory.example.yml ansible/core.yml --syntax-check >/dev/null
echo "ansible core tests passed"
