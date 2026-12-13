#!/usr/bin/env bash
# ansible/tailscale.yml changes only the services that differ from
# services.tsv, and a preview changes nothing. Uses a stand-in `tailscale`.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fail() { echo "ansible-tailscale: $*" >&2; exit 1; }

# The playbook splits each row into exactly a name and a target.
sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$ROOT/hosts/core/tailscale/services.tsv" |
  awk 'NF != 2 || $2 !~ /^(http|tcp):\/\/127\.0\.0\.1:[0-9]+$/ || seen[$1]++ { print; bad = 1 } END { exit bad }' ||
  fail "bad row in services.tsv"

if ! command -v ansible-playbook >/dev/null; then
  [[ -z "${CI:-}" ]] || fail "ansible-playbook is missing in CI"
  echo "skipped: ansible-playbook is not installed"
  exit 0
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export ANSIBLE_LOCAL_TEMP="$TMP/local" CALLS="$TMP/calls"
mkdir -p "$TMP/ansible" "$TMP/hosts/core/tailscale" "$TMP/bin"
cp "$ROOT/ansible/tailscale.yml" "$TMP/ansible/"
cat >"$TMP/hosts/core/tailscale/services.tsv" <<'EOF'
# comment
same     http://127.0.0.1:1   # note
moved    tcp://127.0.0.1:2
drained  tcp://127.0.0.1:3
new      tcp://127.0.0.1:4
EOF
cat >"$TMP/bin/tailscale" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "serve get-config --all") cat <<'JSON'
{"version": "0.0.1", "services": {
  "svc:same": {"endpoints": {"tcp:443": "http://127.0.0.1:1"}},
  "svc:moved": {"endpoints": {"tcp:443": "tcp://127.0.0.1:9"}},
  "svc:drained": {"endpoints": {"tcp:443": "tcp://127.0.0.1:3"}, "advertised": false},
  "svc:extra": {"endpoints": {"tcp:443": "http://127.0.0.1:5"}}}}
JSON
    ;;
  "status --json") echo '{"MagicDNSSuffix": "tailnet.example"}' ;;
  *) echo "$*" >>"$CALLS" ;;
esac
EOF
chmod +x "$TMP/bin/tailscale"
: >"$CALLS"
play() {
  PATH="$TMP/bin:$PATH" ansible-playbook -i core, -c local "$TMP/ansible/tailscale.yml" \
    -e ansible_become=false -e 'ansible_python_interpreter={{ ansible_playbook_python }}' "$@" 2>&1
}

out="$(play --check)" || fail "preview failed: $out"
[[ ! -s "$CALLS" ]] || fail "preview changed something: $(cat "$CALLS")"
grep -q 'new: not offered -> tcp://127.0.0.1:4' <<<"$out" || fail "preview does not show the new service: $out"
grep -q '"extra"' <<<"$out" || fail "preview does not list the extra service: $out"

out="$(play)" || fail "run failed: $out"
diff - "$CALLS" <<'EOF' || fail "wrong tailscale commands"
serve --yes --service=svc:moved --tcp=443 tcp://127.0.0.1:2
serve --yes --service=svc:drained --tcp=443 tcp://127.0.0.1:3
serve --yes --service=svc:new --tcp=443 tcp://127.0.0.1:4
EOF
echo "ansible tailscale tests passed"
