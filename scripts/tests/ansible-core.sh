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

# core.yml drives the host package install from packages.txt, installs both
# vendor signing keys to the keyring paths their shop files name, and enables
# nothing. The package list itself is pinned: a change must be deliberate.
grep -qF "src ~ '/packages.txt'" ansible/core.yml || fail "core.yml does not read packages.txt"
grep -qF 'ansible.builtin.apt:' ansible/core.yml || fail "core.yml has no apt package task"
grep -qF 'state: present' ansible/core.yml || fail "core.yml apt task does not pin state: present"
grep -qF '{ src: docker.asc, dest: /etc/apt/keyrings/docker.asc }' ansible/core.yml ||
  fail "core.yml does not install the Docker signing key"
grep -qF '{ src: tailscale.gpg, dest: /usr/share/keyrings/tailscale-archive-keyring.gpg }' ansible/core.yml ||
  fail "core.yml does not install the Tailscale signing key"
# The homelab folder layout is pinned path, mode and group (RESTORE step 2
# plus the hosts/core site folder). The data/vault mounts are a later slice:
# no core.yml task may name those mountpoints yet.
for folder in \
  '- { path: /srv/homelab, mode: "0755", group: root }' \
  '- { path: /srv/homelab/appdata, mode: "0750", group: root }' \
  '- { path: /srv/homelab/backups, mode: "0750", group: root }' \
  '- { path: /srv/homelab/cache, mode: "0750", group: root }' \
  '- { path: /srv/homelab/scratch, mode: "0750", group: root }' \
  '- { path: /srv/homelab/runtime, mode: "0750", group: root }' \
  '- { path: /srv/homelab/secrets, mode: "0700", group: root }' \
  '- { path: /srv/homelab/site, mode: "0750", group: "1000" }'; do
  grep -qF -- "$folder" ansible/core.yml || fail "core.yml does not create pinned folder: $folder"
done
if grep -Eq '/srv/(data|vault)(/|[[:space:]]|$)' ansible/core.yml; then
  fail "core.yml names a data/vault mountpoint; mounts are a later slice"
fi
if grep -Eq '^[[:space:]]+enabled:' ansible/core.yml; then
  fail "core.yml enables a unit; the package slice must enable nothing"
fi
[[ -s hosts/core/apt/docker.asc && -s hosts/core/apt/tailscale.gpg ]] ||
  fail "a tracked apt signing key is missing or empty"
actual_packages="$(grep -vE '^[[:space:]]*(#|$)' hosts/core/packages.txt | sort)"
expected_packages="$(sort <<'EOF'
age
btrfs-progs
ca-certificates
chrony
cifs-utils
cockpit
containerd.io
curl
docker-buildx-plugin
docker-ce
docker-ce-cli
docker-ce-rootless-extras
docker-compose-plugin
earlyoom
ethtool
gh
git
gnupg
gnupg2
hdparm
jq
lm-sensors
lsof
nvme-cli
openssh-server
postgresql-client
python3-yaml
rsync
samba
sdparm
shellcheck
smartmontools
sqlite3
strace
sudo
tailscale
tmux
ufw
unattended-upgrades
zram-tools
EOF
)"
[[ "$actual_packages" == "$expected_packages" ]] ||
  fail "packages.txt drifted from the confirmed list (actual: $actual_packages)"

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
