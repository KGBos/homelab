#!/usr/bin/env bash
# Offline behavioral coverage for the Core Kopia recovery-set staging payload.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PAYLOAD="$ROOT/backups/kopia-core-snapshot.sh"

fail() { echo "$*" >&2; exit 1; }

tmp="$(mktemp -d)"
[[ -n "$tmp" && -d "$tmp" ]] || fail "mktemp did not create the test directory"
trap 'rm -rf -- "$tmp"' EXIT

sim="$tmp/sim"
bin="$sim/bin"
backup_root="$sim/backups/automated"
staging="$sim/backups/kopia-core-latest"
mkdir -p "$bin" "$backup_root" "$sim/appdata"

sed -e "s#^KOPIA=.*#KOPIA=$bin/kopia#" \
  -e "s#^BACKUP_ROOT=.*#BACKUP_ROOT=$backup_root#" \
  -e "s#^STAGING=.*#STAGING=$staging#" \
  "$PAYLOAD" > "$sim/payload.sh"
grep -Fqx "KOPIA=$bin/kopia" "$sim/payload.sh" || fail "KOPIA path remap did not hold"
grep -Fqx "BACKUP_ROOT=$backup_root" "$sim/payload.sh" || fail "BACKUP_ROOT path remap did not hold"
grep -Fqx "STAGING=$staging" "$sim/payload.sh" || fail "STAGING path remap did not hold"

cat > "$bin/kopia" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$KOPIA_CALLS"
source_path="${@: -1}"
if [[ "$source_path" == "$STAGING_PATH" ]]; then
  (cd "$source_path" && find . -type f | sed 's|^\./||') | sort > "$STAGED_FILES"
fi
EOF
cat > "$bin/logger" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$bin/kopia" "$bin/logger"

new_stamp() {
  local stamp
  stamp="$backup_root/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$stamp/host-config/systemd"
  printf 'immich dump\n' > "$stamp/immich-postgres.dump"
  printf 'paperless dump\n' > "$stamp/paperless-postgres.dump"
  printf 'open webui db\n' > "$stamp/open-webui.db"
  printf 'beszel db\n' > "$stamp/beszel-data.db"
  mkdir -p "$stamp/vaultwarden" "$stamp/actual-budget/user-files"
  printf 'vaultwarden db\n' > "$stamp/vaultwarden/db.sqlite3"
  printf 'actual budget db\n' > "$stamp/actual-budget/user-files/group-a.sqlite"
  printf 'not a database\n' > "$stamp/vaultwarden-files.tar.gz"
  printf 'encrypted fixture bytes\n' > "$stamp/secrets.tar.age"
  printf 'git bundle fixture\n' > "$stamp/homelab-infra.bundle"
  printf '{"Services":[]}\n' > "$stamp/host-config/tailscale-serve.json"
  printf '[Unit]\nDescription=fixture\n' > "$stamp/host-config/systemd/example.service"
  printf 'fixture manifest\n' > "$stamp/MANIFEST.txt"
  printf 'metadata fixture\n' > "$stamp/deployment-metadata.tar.gz"
  write_checksums "$stamp"
  printf '%s\n' "$stamp"
}

write_checksums() {
  local stamp="$1" omitted="${2:-}"
  if [[ -n "$omitted" ]]; then
    (cd "$stamp" && find . -type f ! -name SHA256SUMS ! -path "./$omitted" | sed 's|^\./||' | sort | while IFS= read -r f; do sha256sum "$f"; done) > "$sim/SHA256SUMS.tmp"
  else
    (cd "$stamp" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | sort | while IFS= read -r f; do sha256sum "$f"; done) > "$sim/SHA256SUMS.tmp"
  fi
  mv "$sim/SHA256SUMS.tmp" "$stamp/SHA256SUMS"
  find "$stamp" -type f -exec chmod 0600 {} +
}

run_payload() {
  : > "$sim/kopia-calls"
  : > "$sim/staged-files"
  KOPIA_CALLS="$sim/kopia-calls" \
    STAGED_FILES="$sim/staged-files" \
    STAGING_PATH="$staging" \
    PATH="$bin:$PATH" \
    bash "$sim/payload.sh" > "$sim/stdout" 2> "$sim/stderr"
}

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

assert_staged_file() {
  grep -Fqx "$1" "$sim/staged-files" || fail "staging snapshot omitted $1"
  [[ -f "$staging/$1" ]] || fail "staging directory omitted $1"
}

assert_kopia_sources() {
  [[ "$(wc -l < "$sim/kopia-calls")" -eq 3 ]] || fail "expected exactly three Kopia calls"
  grep -Fq -- 'snapshot create /srv/homelab/appdata' "$sim/kopia-calls" || fail "appdata snapshot was not requested"
  grep -Fq -- "snapshot create $staging" "$sim/kopia-calls" || fail "staging snapshot was not requested"
  grep -Fq -- 'snapshot create /root/.config/porkbun.env' "$sim/kopia-calls" || fail "Porkbun snapshot was not requested"
}

reset_fixture() {
  rm -rf -- "$backup_root" "$staging"
  mkdir -p "$backup_root"
  : > "$sim/kopia-calls"
  : > "$sim/staged-files"
}

# (a) The full newest recovery set reaches the Kopia source.
stamp="$(new_stamp)"
run_payload || fail "happy-path snapshot failed: $(cat "$sim/stderr")"
for path in immich-postgres.dump paperless-postgres.dump open-webui.db beszel-data.db \
  vaultwarden/db.sqlite3 actual-budget/user-files/group-a.sqlite \
  secrets.tar.age homelab-infra.bundle host-config/tailscale-serve.json \
  host-config/systemd/example.service deployment-metadata.tar.gz MANIFEST.txt SHA256SUMS; do
  assert_staged_file "$path"
done
assert_kopia_sources
[[ ! -e "$staging/vaultwarden-files.tar.gz" ]] || fail "staging copied a non-database app archive"
(cd "$staging" && sha256sum --check --strict --ignore-missing SHA256SUMS >/dev/null) || \
  fail "staged recovery set did not pass checksum verification"
[[ "$(file_mode "$staging/secrets.tar.age")" == 600 && \
  "$(file_mode "$staging/host-config/tailscale-serve.json")" == 600 ]] || \
  fail "staging did not preserve recovery-file modes"

# (b) Rebuild removes stale dumps, metadata and host-config members.
reset_fixture
stamp="$(new_stamp)"
rm "$stamp/deployment-metadata.tar.gz"
write_checksums "$stamp"
mkdir -p "$staging/host-config"
printf stale > "$staging/stale.dump"
printf stale > "$staging/deployment-metadata.tar.gz"
printf stale > "$staging/host-config/old.json"
run_payload || fail "optional metadata case failed: $(cat "$sim/stderr")"
[[ ! -e "$staging/stale.dump" && ! -e "$staging/deployment-metadata.tar.gz" && \
  ! -e "$staging/host-config/old.json" ]] || fail "stale staging entries survived rebuild"
assert_kopia_sources

assert_fail_closed() {
  local expected="$1"
  if run_payload; then fail "expected failure mentioning $expected"; fi
  grep -Fq "$expected" "$sim/stdout" "$sim/stderr" || \
    fail "failure did not mention $expected: $(cat "$sim/stdout" "$sim/stderr")"
  [[ ! -s "$sim/kopia-calls" ]] || fail "Kopia was called before validation failed"
  [[ -f "$staging/keep.txt" && "$(cat "$staging/keep.txt")" == untouched ]] || \
    fail "failed validation changed existing staging"
}

# (c) Missing required Git bundle fails before staging or Kopia calls.
reset_fixture
stamp="$(new_stamp)"
rm "$stamp/homelab-infra.bundle"
write_checksums "$stamp"
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed homelab-infra.bundle

# (d) Missing mandatory Serve reference fails closed.
reset_fixture
stamp="$(new_stamp)"
rm "$stamp/host-config/tailscale-serve.json"
write_checksums "$stamp"
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed host-config/tailscale-serve.json

# The host-config root itself is mandatory, even if other required files exist.
reset_fixture
stamp="$(new_stamp)"
mv "$stamp/host-config" "$stamp/host-config.saved"
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed 'host-config directory'

# (e) Every regular host-config file must be checksum-listed.
reset_fixture
stamp="$(new_stamp)"
printf 'unlisted\n' > "$stamp/host-config/unlisted.json"
write_checksums "$stamp" host-config/unlisted.json
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed host-config/unlisted.json

# (e2) A nested per-app database copy must be checksum-listed too.
reset_fixture
stamp="$(new_stamp)"
write_checksums "$stamp" actual-budget/user-files/group-a.sqlite
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed actual-budget/user-files/group-a.sqlite

# (e3) The Vaultwarden database is a required member of the off-site set.
reset_fixture
stamp="$(new_stamp)"
rm "$stamp/vaultwarden/db.sqlite3"
write_checksums "$stamp"
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed vaultwarden/db.sqlite3

# (f) The existing mandatory secrets check remains fail closed.
reset_fixture
stamp="$(new_stamp)"
rm "$stamp/secrets.tar.age"
write_checksums "$stamp"
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed secrets.tar.age

# (g) The freshness cutoff still rejects an otherwise complete stale stamp.
reset_fixture
stamp="$(new_stamp)"
stale_stamp="$backup_root/20000101-000000"
mv "$stamp" "$stale_stamp"
mkdir -p "$staging"
printf untouched > "$staging/keep.txt"
assert_fail_closed 'older than 26h'

echo "kopia-core-recovery-set: PASS"
