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

# Each storage disk has a udev mount trigger, and each mount holds up the unit
# that starts its containers.
for pair in 'ProBox vault' 'Glyph data'; do
  read -r label name <<<"$pair"
  grep -qF "ENV{ID_FS_LABEL}==\"$label\", ENV{SYSTEMD_READY}!=\"0\", ENV{SYSTEMD_WANTS}+=\"srv-$name.mount\"" \
    hosts/core/udev/99-homelab-storage.rules || fail "no mount trigger for $label"
  grep -qxF "Upholds=homelab-$name-apps.service" "hosts/core/systemd/srv-$name.mount.d/apps.conf" ||
    fail "srv-$name.mount does not start its apps"
  grep -qxF "BindsTo=srv-$name.mount" "hosts/core/systemd/homelab-$name-apps.service" ||
    fail "homelab-$name-apps.service is not bound to its mount"
done
grep -qF 'udev/99-homelab-storage.rules' ansible/core.yml || fail "core.yml does not install the mount triggers"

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

# Run the real prerequisite tasks against fake Debian account lookups and
# create commands. No real account database or remote host is involved.
mkdir "$TMP/bin"
cat >"$TMP/bin/getent" <<'STUB'
#!/bin/sh
case "$IDENTITY_CASE:$2:$3" in
  existing:passwd:example|existing:passwd:1000)
    echo 'example:x:1000:1000::/home/example:/bin/bash' ;;
  existing:group:example|existing:group:1000|group-only:group:example|group-only:group:1000)
    echo 'example:x:1000:supplementary-member' ;;
  uid-conflict:passwd:1000)
    echo 'other:x:1000:1000::/home/other:/bin/bash' ;;
  gid-conflict:group:1000)
    echo 'other:x:1000:' ;;
  name-conflict:passwd:example)
    echo 'example:x:1001:1001::/home/example:/bin/bash' ;;
  *) exit 2 ;;
esac
STUB
cat >"$TMP/bin/groupadd" <<'STUB'
#!/bin/sh
[ "$*" = '--gid 1000 -- example' ] || exit 1
echo group >>"$IDENTITY_LOG"
STUB
cat >"$TMP/bin/useradd" <<'STUB'
#!/bin/sh
[ "$*" = '--create-home --uid 1000 --gid example -- example' ] || exit 1
case "$IDENTITY_CASE" in
  blank) [ "$(cat "$IDENTITY_LOG")" = group ] || exit 1 ;;
  group-only) [ ! -s "$IDENTITY_LOG" ] || exit 1 ;;
  *) exit 1 ;;
esac
echo account >>"$IDENTITY_LOG"
STUB
chmod +x "$TMP/bin/"*
cat >"$TMP/identity.yml" <<EOF_PLAY
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    core_operator: example
    ansible_python_interpreter: "{{ ansible_playbook_python }}"
  environment:
    PATH: "$TMP/bin:$PATH"
    IDENTITY_LOG: "$TMP/created"
    IDENTITY_CASE: "{{ identity_case }}"
  tasks:
    - ansible.builtin.import_tasks: "$ROOT/ansible/tasks/core-operator.yml"
EOF_PLAY
run_identity() {
  local scenario="$1"
  shift
  : >"$TMP/created"
  ANSIBLE_LOCAL_TEMP="$TMP" ansible-playbook -i localhost, "$TMP/identity.yml" \
    -e "identity_case=$scenario" "$@" >"$TMP/output" 2>&1
}

run_identity blank || { cat "$TMP/output"; fail "blank identity"; }
[[ "$(cat "$TMP/created")" == $'group\naccount' ]] || fail "expected group before account"
run_identity blank --check || { cat "$TMP/output"; fail "blank identity preview"; }
[[ ! -s "$TMP/created" ]] || fail "preview invoked a create command"
grep -q 'Would create group' "$TMP/output" || fail "preview did not report group"
grep -q 'Would create account' "$TMP/output" || fail "preview did not report account"
run_identity existing || { cat "$TMP/output"; fail "matching existing identity"; }
[[ ! -s "$TMP/created" ]] || fail "matching identity invoked a create command"
run_identity group-only || { cat "$TMP/output"; fail "retry with an existing group"; }
[[ "$(cat "$TMP/created")" == account ]] || fail "retry should create only the account"
for conflict in uid-conflict gid-conflict name-conflict; do
  if run_identity "$conflict"; then fail "accepted $conflict"; fi
  grep -q 'Core operator identity conflict' "$TMP/output" ||
    { cat "$TMP/output"; fail "$conflict stopped for the wrong reason"; }
  [[ ! -s "$TMP/created" ]] || fail "$conflict invoked a create command"
done

echo "ansible core tests passed"
