#!/usr/bin/env bash
# Offline regression: a stamp without the encrypted secret recovery archive must
# never be produced or verified as success (issue #155).
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/backups/homelab-backup.sh"
VERIFY="$ROOT/backups/verify-backup.sh"
FRESHNESS="$ROOT/hosts/core/systemd/homelab-backup-freshness"

fixture="$(mktemp -d)"
cleanup_fixture() { rm -rf "$fixture"; }
trap cleanup_fixture EXIT

# A stamp that is meant to verify must hold the repository's contract artifacts
# (issue #527). Build the throwaway bundle repo once and point verify-backup's
# git-bundle check at it; the helper reads backups/required-artifacts.txt so the
# fixtures follow the contract instead of duplicating it.
# shellcheck source=../lib/stamp-contract.sh
source "$ROOT/scripts/lib/stamp-contract.sh"
command -v git >/dev/null || { echo "ERROR: missing git binary" >&2; exit 1; }
STAMP_CONTRACT_REPO="$(stamp_contract_build_bundle "$fixture")"
export INFRA_ROOT="$STAMP_CONTRACT_REPO"

# Guard the helper against the single-statement `local a="$1" b="$a/…"` trap:
# bash expands both right-hand sides in the caller's scope, so a differently
# named caller variable must still resolve against the helper's own argument.
contract_probe_dir="$fixture/contract-arg-probe"
mkdir -p "$contract_probe_dir"
contract_probe_repo="$(stamp_contract_build_bundle "$contract_probe_dir")"
[[ "$contract_probe_repo" == "$contract_probe_dir/stamp-contract-repo" ]] || {
  echo 'stamp_contract_build_bundle ignored its argument (bash local scoping)' >&2
  exit 1
}

bash -n "$BACKUP"
bash -n "$VERIFY"
bash -n "$FRESHNESS"

command -v age >/dev/null || { echo "ERROR: missing age binary" >&2; exit 1; }
command -v age-keygen >/dev/null || { echo "ERROR: missing age-keygen binary" >&2; exit 1; }
command -v sha256sum >/dev/null || { echo "ERROR: missing sha256sum binary" >&2; exit 1; }

# Fail-open removal: the old WARN+return 0 branch must not return.
if grep -Fq 'skipped_no_age_recipient' "$BACKUP" || \
  grep -Fq 'WARN encrypted secrets skipped' "$BACKUP"; then
  echo 'homelab-backup.sh still degrades instead of failing closed' >&2
  exit 1
fi
grep -Fq 'AGE_RECIPIENTS/AGE_RECIPIENT is required' "$BACKUP"
# Both backup paths hard-fail on missing recipients.
# verify/freshness must never accept a stamp lacking secrets.tar.age.
grep -Fq 'missing secrets.tar.age' "$VERIFY"
grep -Fq 'missing secrets.tar.age' "$FRESHNESS"
echo "ok - fail-open removal static assertions"

# Exercise the real snapshot_secrets() and cleanup() bodies without executing
# the script's root/docker preflight. tar is stubbed because the production path
# archives /srv/homelab/secrets, which does not exist off Core.
snapshot_secrets_src="$(sed -n '/^snapshot_secrets()/,/^}/p' "$BACKUP")"
cleanup_src="$(sed -n '/^cleanup()/,/^}/p' "$BACKUP")"
is_stamp_name_src="$(sed -n '/^is_stamp_name()/,/^}/p' "$BACKUP")"
is_complete_stamp_dir_src="$(sed -n '/^is_complete_stamp_dir()/,/^}/p' "$BACKUP")"
prune_quarantined_src="$(sed -n '/^prune_quarantined_stamps()/,/^}/p' "$BACKUP")"
[[ -n "$snapshot_secrets_src" && -n "$cleanup_src" && -n "$is_stamp_name_src" && -n "$is_complete_stamp_dir_src" && -n "$prune_quarantined_src" ]]
grep -Fq 'AGE_RECIPIENTS/AGE_RECIPIENT is required' <<<"$snapshot_secrets_src"
grep -Fq 'quarantined incomplete stamp' <<<"$cleanup_src"

run_stamp() {
  local root="$1"
  (
    set -Eeuo pipefail
    AGE_RECIPIENTS="${AGE_RECIPIENTS:-}"
    AGE_RECIPIENT="${AGE_RECIPIENT:-}"
    BACKUP_ROOT="$root/automated"
    FAILED_ROOT="$BACKUP_ROOT/failed"
    STAMP="${STAMP:-20260920-000000}"
    DEST="$BACKUP_ROOT/$STAMP"
    MANIFEST="$DEST/MANIFEST.txt"
    BACKUP_MAX_FAILED_STAMPS="${BACKUP_MAX_FAILED_STAMPS:-3}"
    MINIO_PAUSED_BY_US=0
    mkdir -p "$BACKUP_ROOT" "$FAILED_ROOT" "$DEST"
    tar() { printf 'offline fixture secrets tree\n'; }
    docker() { :; }
    manifest() { printf '%s\n' "$*" >>"$MANIFEST"; }
    log() { printf '[backup-fragment] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$is_stamp_name_src"
    eval "$is_complete_stamp_dir_src"
    eval "$prune_quarantined_src"
    eval "$cleanup_src"
    eval "$snapshot_secrets_src"
    trap cleanup EXIT
    manifest "stamp=$STAMP"
    printf 'prior snapshot output\n' >"$DEST/dummy.txt"
    snapshot_secrets
    : >"$DEST/SHA256SUMS"
    printf 'success-stamp\n'
  )
}

# (a) Empty AGE_RECIPIENTS must fail non-zero and quarantine the stamp instead
# of leaving a SHA256SUMS-bearing "success" tree behind.
degraded_root="$fixture/degraded"
set +e
degraded_out="$(AGE_RECIPIENTS='' AGE_RECIPIENT='' run_stamp "$degraded_root" 2>&1)"
degraded_code=$?
set -e
[[ "$degraded_code" -ne 0 ]] || {
  echo "empty AGE_RECIPIENTS produced a success stamp (rc=$degraded_code)" >&2
  exit 1
}
grep -Fq 'AGE_RECIPIENTS/AGE_RECIPIENT is required' <<<"$degraded_out"
[[ ! -e "$degraded_root/automated/20260920-000000" ]]
[[ -d "$degraded_root/automated/failed/20260920-000000" ]]
[[ ! -f "$degraded_root/automated/failed/20260920-000000/secrets.tar.age" ]]
if grep -Fq 'encrypted_secrets=age' \
  "$degraded_root/automated/failed/20260920-000000/MANIFEST.txt"; then
  echo 'degraded stamp claimed an encrypted secrets archive' >&2
  exit 1
fi
echo "ok - empty AGE_RECIPIENTS quarantines degraded stamp"

# (a2) Cleanup prunes quarantined failed/ stamps down to BACKUP_MAX_FAILED_STAMPS on failure
prune_failed_root="$fixture/prune-failed"
mkdir -p "$prune_failed_root/automated/failed/20260918-000000" "$prune_failed_root/automated/failed/20260919-000000"
set +e
AGE_RECIPIENTS='' AGE_RECIPIENT='' BACKUP_MAX_FAILED_STAMPS=2 STAMP="20260920-000000" run_stamp "$prune_failed_root" >/dev/null 2>&1
set -e
[[ ! -d "$prune_failed_root/automated/failed/20260918-000000" ]] || {
  echo "cleanup did not prune oldest quarantined stamp 20260918-000000" >&2
  exit 1
}
[[ -d "$prune_failed_root/automated/failed/20260919-000000" ]] || {
  echo "cleanup pruned too many quarantined stamps" >&2
  exit 1
}
[[ -d "$prune_failed_root/automated/failed/20260920-000000" ]] || {
  echo "cleanup lost current quarantined stamp 20260920-000000" >&2
  exit 1
}
echo "ok - failure cleanup bounds quarantined stamps to BACKUP_MAX_FAILED_STAMPS (#616)"

# (b) The normal path with a configured recipient still writes the archive and
# keeps the stamp.
identity="$fixture/age-identity.txt"
age-keygen -o "$identity" >/dev/null 2>&1
recipient="$(age-keygen -y "$identity")"
healthy_root="$fixture/healthy"
set +e
healthy_out="$(AGE_RECIPIENTS="$recipient" AGE_RECIPIENT='' run_stamp "$healthy_root" 2>&1)"
healthy_code=$?
set -e
[[ "$healthy_code" -eq 0 ]] || {
  echo "valid AGE_RECIPIENTS run failed (rc=$healthy_code)" >&2
  echo "$healthy_out" >&2
  exit 1
}
grep -Fq 'success-stamp' <<<"$healthy_out"
[[ -s "$healthy_root/automated/20260920-000000/secrets.tar.age" ]]
[[ -f "$healthy_root/automated/20260920-000000/SHA256SUMS" ]]
[[ ! -e "$healthy_root/automated/failed/20260920-000000" ]]
grep -Fq 'encrypted_secrets=age recipients=1' \
  "$healthy_root/automated/20260920-000000/MANIFEST.txt"
perms="$(stat -c '%a' "$healthy_root/automated/20260920-000000/secrets.tar.age" 2>/dev/null || \
  stat -f '%Lp' "$healthy_root/automated/20260920-000000/secrets.tar.age")"
[[ "$perms" == '600' ]]
echo "ok - valid AGE_RECIPIENTS produces complete stamp"

# verify-backup.sh must reject a degraded stamp passed explicitly, and must keep
# selecting the newest complete stamp when a newer degraded one exists.
stub_bin="$fixture/bin"
mkdir -p "$stub_bin"
cat >"$stub_bin/pg_restore" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
if ! command -v sqlite3 >/dev/null 2>&1; then
  cat >"$stub_bin/sqlite3" <<'EOF'
#!/usr/bin/env bash
echo "ok"
EOF
fi
chmod +x "$stub_bin"/*

verify_root="$fixture/verify"
mkdir -p "$verify_root/20260920-010000" "$verify_root/20260919-010000"
: >"$verify_root/20260920-010000/SHA256SUMS"
stamp_contract_materialize "$ROOT" "$fixture" "$verify_root/20260919-010000"
printf 'complete\n' >"$verify_root/20260919-010000/dummy.txt"
( cd "$verify_root/20260919-010000" && find . -type f ! -name SHA256SUMS -exec sha256sum {} \; |
    sed 's#  \./#  #' | sort >SHA256SUMS )

set +e
degraded_verify="$(
  PATH="$stub_bin:$PATH" BACKUP_ROOT="$verify_root" "$VERIFY" \
    "$verify_root/20260920-010000" 2>&1
)"
degraded_verify_code=$?
set -e
[[ "$degraded_verify_code" -ne 0 ]]
grep -Fq 'missing secrets.tar.age' <<<"$degraded_verify"
echo "ok - verify-backup rejects degraded stamp"

# Auto-selection uses GNU find -printf; exercise it where available (Linux/Core)
# and fall back to a static assertion on BSD find hosts.
if find "$verify_root" -mindepth 1 -maxdepth 1 -printf '' >/dev/null 2>&1; then
  set +e
  auto_verify="$(PATH="$stub_bin:$PATH" BACKUP_ROOT="$verify_root" HL_LEGACY_BACKUP_ROOT="$fixture/no-legacy" "$VERIFY" 2>&1)"
  auto_verify_code=$?
  set -e
  [[ "$auto_verify_code" -eq 0 ]]
  grep -Fq 'Backup verification passed.' <<<"$auto_verify"
  if grep -Fq '20260920-010000' <<<"$auto_verify"; then
    echo 'verify-backup.sh selected a degraded newest stamp' >&2
    exit 1
  fi
  echo "ok - auto_verify selects valid newest stamp"
else
  grep -Fq 'secrets.tar.age' "$VERIFY"
  echo "ok - static secrets.tar.age verification check (non-GNU find)"
fi

# ==============================================================================
# has_compose_container & Photos PostgreSQL fail-closed tests (issue #200)
# ==============================================================================
has_compose_container_src="$(sed -n '/^has_compose_container()/,/^}/p' "$BACKUP")"
has_running_compose_container_src="$(sed -n '/^has_running_compose_container()/,/^}/p' "$BACKUP")"
[[ -n "$has_compose_container_src" && -n "$has_running_compose_container_src" ]]

# (1) Test has_compose_container unit behavior
test_has_compose_container() {
  local mock_mode="$1" expected_rc="$2"
  (
    set -Eeuo pipefail
    log() { :; }
    case "$mock_mode" in
      single)
        docker() { echo "container-id-1"; }
        ;;
      zero)
        docker() { echo ""; }
        ;;
      multiple)
        docker() { echo "container-id-1 container-id-2"; }
        ;;
      error)
        docker() { return 1; }
        ;;
    esac
    eval "$has_compose_container_src"
    eval "$has_running_compose_container_src"
    set +e
    has_compose_container test-app test-svc
    local rc=$?
    has_running_compose_container test-app test-svc
    local rc_running=$?
    set -e
    [[ "$rc" -eq "$expected_rc" ]]
    [[ "$rc_running" -eq "$expected_rc" ]]
  )
}

test_has_compose_container single 0
test_has_compose_container zero 1
test_has_compose_container multiple 2
test_has_compose_container error 2
echo "ok - has_compose_container unit behavior"

# (2) Test AI Routing, Dograh, Photos, and Paperclip PostgreSQL call sites fail closed on rc=2
ai_routing_guard_src="$(sed -n '/if has_running_compose_container ai-routing litellm-db;/,/fi/p' "$BACKUP")"
dograh_guard_src="$(sed -n '/if has_running_compose_container dograh postgres;/,/fi/p' "$BACKUP")"
photos_guard_src="$(sed -n '/if has_running_compose_container photos database;/,/fi/p' "$BACKUP")"
dump_paperclip_postgres_src="$(sed -n '/^dump_paperclip_postgres()/,/^}/p' "$BACKUP")"
[[ -n "$ai_routing_guard_src" && -n "$dograh_guard_src" && -n "$photos_guard_src" && -n "$dump_paperclip_postgres_src" ]]
grep -Fq 'has_compose_container paperclip db' <<<"$dump_paperclip_postgres_src"
grep -Fq 'exists but is not running' <<<"$dump_paperclip_postgres_src"

run_db_guard() {
  local guard_src="$1" deployed_rc="$2"
  (
    set -Eeuo pipefail
    DEST="$fixture/db-stamp"
    mkdir -p "$DEST"
    DUMP_CALLED=0
    dump_postgres() { DUMP_CALLED=1; }
    log() { printf '[db-guard] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    has_running_compose_container() { return "$deployed_rc"; }
    eval "$guard_src"
    if [[ "$DUMP_CALLED" -eq 1 ]]; then
      echo "dump_called"
    else
      echo "dump_skipped"
    fi
  )
}

# AI Routing: deployed (rc=0) -> dump called
ai_deployed_out="$(run_db_guard "$ai_routing_guard_src" 0)"
[[ "$ai_deployed_out" == "dump_called" ]]

# AI Routing: not deployed (rc=1) -> dump skipped cleanly (exit 0)
set +e
ai_not_deployed_out="$(run_db_guard "$ai_routing_guard_src" 1 2>&1)"
ai_not_deployed_code=$?
set -e
[[ "$ai_not_deployed_code" -eq 0 ]]
grep -Fq 'SKIP AI Routing PostgreSQL: not deployed yet' <<<"$ai_not_deployed_out"

# AI Routing: inventory error (rc=2) -> must fail closed (die with non-zero exit)
set +e
ai_err_out="$(run_db_guard "$ai_routing_guard_src" 2 2>&1)"
ai_err_code=$?
set -e
[[ "$ai_err_code" -ne 0 ]]
grep -Fq 'could not safely determine AI Routing PostgreSQL deployment state' <<<"$ai_err_out"

# Dograh: deployed (rc=0) -> dump called
dograh_deployed_out="$(run_db_guard "$dograh_guard_src" 0)"
[[ "$dograh_deployed_out" == "dump_called" ]]

# Dograh: not deployed (rc=1) -> dump skipped cleanly (exit 0)
set +e
dograh_not_deployed_out="$(run_db_guard "$dograh_guard_src" 1 2>&1)"
dograh_not_deployed_code=$?
set -e
[[ "$dograh_not_deployed_code" -eq 0 ]]
grep -Fq 'SKIP Dograh PostgreSQL: not deployed yet' <<<"$dograh_not_deployed_out"

# Dograh: inventory error (rc=2) -> must fail closed (die with non-zero exit)
set +e
dograh_err_out="$(run_db_guard "$dograh_guard_src" 2 2>&1)"
dograh_err_code=$?
set -e
[[ "$dograh_err_code" -ne 0 ]]
grep -Fq 'could not safely determine Dograh PostgreSQL deployment state' <<<"$dograh_err_out"

# Photos: deployed (rc=0) -> dump called
photos_deployed_out="$(run_db_guard "$photos_guard_src" 0)"
[[ "$photos_deployed_out" == "dump_called" ]]

# Photos: not deployed (rc=1) -> dump skipped cleanly (exit 0)
set +e
photos_not_deployed_out="$(run_db_guard "$photos_guard_src" 1 2>&1)"
photos_not_deployed_code=$?
set -e
[[ "$photos_not_deployed_code" -eq 0 ]]
grep -Fq 'SKIP Photos PostgreSQL: not deployed yet' <<<"$photos_not_deployed_out"

# Photos: inventory error (rc=2) -> must fail closed (die with non-zero exit)
set +e
photos_err_out="$(run_db_guard "$photos_guard_src" 2 2>&1)"
photos_err_code=$?
set -e
[[ "$photos_err_code" -ne 0 ]]
grep -Fq 'could not safely determine Photos PostgreSQL deployment state' <<<"$photos_err_out"

# Documenso (#469): the guard lets the first `scripts/deploy documenso` take its
# pre-deploy backup before the db container exists, then dumps once it runs.
documenso_guard_src="$(sed -n '/if has_running_compose_container documenso db;/,/fi/p' "$BACKUP")"
[[ -n "$documenso_guard_src" ]]
documenso_args="$(
  DEST=/stamp
  dump_postgres() { printf '%s|' "$@"; }
  log() { :; }
  die() { exit 1; }
  has_running_compose_container() { return 0; }
  eval "$documenso_guard_src"
)"
[[ "$documenso_args" == 'documenso|db|documenso|documenso|/stamp/documenso-postgres.dump|' ]]

documenso_deployed_out="$(run_db_guard "$documenso_guard_src" 0)"
[[ "$documenso_deployed_out" == "dump_called" ]]

set +e
documenso_not_deployed_out="$(run_db_guard "$documenso_guard_src" 1 2>&1)"
documenso_not_deployed_code=$?
set -e
[[ "$documenso_not_deployed_code" -eq 0 ]]
grep -Fq 'SKIP Documenso PostgreSQL: not deployed yet' <<<"$documenso_not_deployed_out"
grep -Fq 'dump_skipped' <<<"$documenso_not_deployed_out"

set +e
documenso_err_out="$(run_db_guard "$documenso_guard_src" 2 2>&1)"
documenso_err_code=$?
set -e
[[ "$documenso_err_code" -ne 0 ]]
grep -Fq 'could not safely determine Documenso PostgreSQL deployment state' <<<"$documenso_err_out"

echo "ok - AI Routing, Dograh, Photos, and Documenso PostgreSQL call sites fail closed"

# Paperclip: exercise dump_paperclip_postgres and the real inventory helpers
# with a stubbed `docker` on PATH. Do not stub has_* return codes; the stopped
# case is `ps -a` finding the db while `ps` (running only) does not.
paperclip_docker_bin="$fixture/paperclip-docker-bin"
mkdir -p "$paperclip_docker_bin"
cat >"$paperclip_docker_bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
mode="${PAPERCLIP_DOCKER_MODE:?}"
all=0
quiet=0
for arg in "$@"; do
  case "$arg" in
    -a) all=1 ;;
    -q) quiet=1 ;;
    -aq|-qa) all=1; quiet=1 ;;
  esac
done
case "$mode" in
  error)
    exit 1
    ;;
  missing)
    exit 0
    ;;
  persisted)
    exit 0
    ;;
  running)
    [[ "$quiet" -eq 1 ]] || exit 0
    printf 'paperclip-db-id\n'
    exit 0
    ;;
  stopped)
    [[ "$quiet" -eq 1 && "$all" -eq 1 ]] || exit 0
    printf 'paperclip-db-id\n'
    exit 0
    ;;
  *)
    echo "unknown PAPERCLIP_DOCKER_MODE=$mode" >&2
    exit 99
    ;;
esac
EOF
chmod +x "$paperclip_docker_bin/docker"

run_paperclip_dump() {
  local mode="$1"
  local repo_mode="${2:-non-retired}"
  local fixture_dir="$fixture/paperclip-$mode-$repo_mode"
  local repo_dir="$fixture_dir/repo"
  local dump_source
  mkdir -p "$fixture_dir"
  if [[ "$repo_mode" == retired ]]; then
    mkdir -p "$repo_dir/config"
    printf 'paperclip|2026-11-20|apps/paperclip/RETIREMENT.md|preserve recovery material\n' >"$repo_dir/config/retired-apps.txt"
  fi
  if [[ "$mode" == persisted ]]; then
    mkdir -p "$fixture_dir/postgres"
    printf '16\n' >"$fixture_dir/postgres/PG_VERSION"
  fi
  dump_source="$(sed "s|/srv/homelab/appdata/paperclip/postgres|$fixture_dir/postgres|g" <<<"$dump_paperclip_postgres_src")"
  (
    set -Eeuo pipefail
    PATH="$paperclip_docker_bin:$PATH"
    DEST="$fixture/paperclip-stamp-$mode-$repo_mode"
    mkdir -p "$DEST"
    DUMP_CALLED=0
    dump_postgres() { DUMP_CALLED=1; printf 'dump_called\n'; }
    log() { printf '[paperclip-dump] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$has_compose_container_src"
    eval "$has_running_compose_container_src"
    eval "$dump_source"
    REPO_DIR="$repo_dir" PAPERCLIP_DOCKER_MODE="$mode" dump_paperclip_postgres
    if [[ "$DUMP_CALLED" -eq 1 ]]; then
      echo "dump_called"
    else
      echo "dump_skipped"
    fi
  )
}

paperclip_running_out="$(run_paperclip_dump running)"
[[ "$paperclip_running_out" == *"dump_called"* ]]

set +e
paperclip_missing_out="$(run_paperclip_dump missing 2>&1)"
paperclip_missing_code=$?
set -e
[[ "$paperclip_missing_code" -eq 0 ]]
grep -Fq 'SKIP Paperclip PostgreSQL: not deployed yet' <<<"$paperclip_missing_out"
grep -Fq 'dump_skipped' <<<"$paperclip_missing_out"

set +e
paperclip_persisted_out="$(run_paperclip_dump persisted 2>&1)"
paperclip_persisted_code=$?
set -e
[[ "$paperclip_persisted_code" -ne 0 ]]
grep -Fq 'Paperclip PostgreSQL data remains but no database container exists' <<<"$paperclip_persisted_out"
if grep -Fq 'not deployed yet' <<<"$paperclip_persisted_out"; then
  echo 'Paperclip PostgreSQL data without a container was treated as not deployed' >&2
  printf '%s\n' "$paperclip_persisted_out" >&2
  exit 1
fi

set +e
paperclip_stopped_out="$(run_paperclip_dump stopped 2>&1)"
paperclip_stopped_code=$?
set -e
[[ "$paperclip_stopped_code" -ne 0 ]]
grep -Fq 'Paperclip PostgreSQL container exists but is not running' <<<"$paperclip_stopped_out"
if grep -Fq 'not deployed yet' <<<"$paperclip_stopped_out"; then
  echo 'stopped Paperclip db was treated as not deployed' >&2
  printf '%s\n' "$paperclip_stopped_out" >&2
  exit 1
fi

set +e
paperclip_inv_out="$(run_paperclip_dump error 2>&1)"
paperclip_inv_code=$?
set -e
[[ "$paperclip_inv_code" -ne 0 ]]
grep -Fq 'could not safely determine Paperclip PostgreSQL deployment state' <<<"$paperclip_inv_out"
echo "ok - Paperclip PostgreSQL dump fails closed for a stopped db via stubbed docker"
echo "ok - Paperclip PostgreSQL dump fails closed when data remains without a container"

set +e
paperclip_retired_out="$(run_paperclip_dump persisted retired 2>&1)"
paperclip_retired_code=$?
set -e
[[ "$paperclip_retired_code" -eq 0 ]]
grep -Fq 'SKIP Paperclip PostgreSQL: retired' <<<"$paperclip_retired_out"
grep -Fq 'dump_skipped' <<<"$paperclip_retired_out"
echo "ok - Paperclip PostgreSQL dump skips cleanly when retired with preserved state"

# (3) Test MinIO snapshot pause verification and safe_tar fail-closed behavior
safe_tar_src="$(sed -n '/^safe_tar()/,/^}/p' "$BACKUP")"
snapshot_minio_src="$(sed -n '/^snapshot_minio()/,/^}/p' "$BACKUP")"
[[ -n "$safe_tar_src" && -n "$snapshot_minio_src" ]]

run_minio_test() {
  local func_name="$1"
  local func_src="$2"
  local app_name="$3"
  local container_name="$4"
  local compose_rc="$5"
  local inspect_state="$6"
  local pause_fail="$7"
  local post_paused="$8"
  local tar_rc="$9"

  (
    set -Eeuo pipefail
    DEST="$fixture/minio-dest-$func_name"
    mkdir -p "$DEST"
    MINIO_PAUSED_BY_US=0
    PAUSE_CALLED=0
    UNPAUSE_CALLED=0
    TAR_CALLED=0

    # Source directory
    source_dir="/srv/homelab/appdata/$app_name/minio"
    mkdir -p "$fixture/srv/appdata/$app_name/minio"
    # Intercept source path inside the subshell
    eval "$(echo "$func_src" | sed "s|/srv/homelab/appdata/$app_name/minio|$fixture/srv/appdata/$app_name/minio|g")"
    eval "$safe_tar_src"

    has_compose_container() { return "$compose_rc"; }
    docker() {
      local cmd="$1"; shift
      case "$cmd" in
        inspect)
          if [[ "$*" == *'State.Running'* ]]; then
            printf '%s\n' "$inspect_state"
          elif [[ "$*" == *'State.Paused'* ]]; then
            printf '%s\n' "$post_paused"
          fi
          ;;
        pause)
          PAUSE_CALLED=1
          if [[ "$pause_fail" -eq 1 ]]; then
            return 1
          fi
          ;;
        unpause)
          UNPAUSE_CALLED=1
          ;;
      esac
      return 0
    }
    tar() {
      TAR_CALLED=1
      if [[ "$tar_rc" -ne 0 ]]; then
        return "$tar_rc"
      fi
      # create dummy archive
      local out="${!#}"
      for arg in "$@"; do
        if [[ "$arg" == *.tar.gz ]]; then
          touch "$arg"
          break
        fi
      done
      return 0
    }
    log() { printf '[minio-test] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }

    "$func_name"
    echo "PAUSE_CALLED=$PAUSE_CALLED UNPAUSE_CALLED=$UNPAUSE_CALLED TAR_CALLED=$TAR_CALLED"
  )
}

# Dograh MinIO: normal running container -> pauses, verifies, tars, unpauses
dograh_ok="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 0 "true false" 0 "true" 0)"
[[ "$dograh_ok" == *"PAUSE_CALLED=1 UNPAUSE_CALLED=1 TAR_CALLED=1"* ]]

# Dograh MinIO: not deployed -> skips cleanly without pause or tar
dograh_not_deployed="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 1 "" 0 "" 0)"
[[ "$dograh_not_deployed" == *"PAUSE_CALLED=0 UNPAUSE_CALLED=0 TAR_CALLED=0"* ]]

# Dograh MinIO: inventory error -> fails closed
set +e
dograh_inv_err="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 2 "" 0 "" 0 2>&1)"
dograh_inv_rc=$?
set -e
[[ "$dograh_inv_rc" -ne 0 ]]
grep -Fq 'could not safely determine Dograh MinIO deployment state' <<<"$dograh_inv_err"

# Dograh MinIO: pause fails -> dies before tar
set +e
dograh_pause_err="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 0 "true false" 1 "true" 0 2>&1)"
dograh_pause_rc=$?
set -e
[[ "$dograh_pause_rc" -ne 0 ]]
grep -Fq 'failed to pause dograh-minio' <<<"$dograh_pause_err"

# Dograh MinIO: post-pause verification fails -> dies before tar
set +e
dograh_post_err="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 0 "true false" 0 "false" 0 2>&1)"
dograh_post_rc=$?
set -e
[[ "$dograh_post_rc" -ne 0 ]]
grep -Fq 'dograh-minio was not paused successfully' <<<"$dograh_post_err"

# Dograh MinIO: safe_tar rc=1 warning -> succeeds
dograh_warn="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 0 "true false" 0 "true" 1)"
[[ "$dograh_warn" == *"PAUSE_CALLED=1 UNPAUSE_CALLED=1 TAR_CALLED=1"* ]]

# Dograh MinIO: safe_tar rc=2 fatal -> fails and unpauses
set +e
dograh_fatal="$(run_minio_test snapshot_minio "$snapshot_minio_src" dograh dograh-minio 0 "true false" 0 "true" 2 2>&1)"
dograh_fatal_rc=$?
set -e
[[ "$dograh_fatal_rc" -ne 0 ]]
grep -Fq 'Dograh MinIO snapshot failed' <<<"$dograh_fatal"

# Dograh MinIO: deployed but missing source directory -> fails closed
set +e
dograh_missing_dir="$(
  (
    set -Eeuo pipefail
    DEST="$fixture/minio-missing-dir"
    mkdir -p "$DEST"
    MINIO_PAUSED_BY_US=0
    eval "$(echo "$snapshot_minio_src" | sed "s|/srv/homelab/appdata/dograh/minio|$fixture/missing-dograh-minio|g")"
    eval "$safe_tar_src"
    has_compose_container() { return 0; }
    log() { printf '[minio-test] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    snapshot_minio
  ) 2>&1
)"
dograh_missing_rc=$?
set -e
[[ "$dograh_missing_rc" -ne 0 ]]
grep -Fq 'Dograh MinIO snapshot: missing directory' <<<"$dograh_missing_dir"

echo "ok - MinIO snapshot pause and safe_tar behavior"

# (4) Test UpSnap snapshot fail-closed and first-deploy behavior
snapshot_upsnap_src="$(sed -n '/^snapshot_upsnap()/,/^}/p' "$BACKUP")"
[[ -n "$snapshot_upsnap_src" ]]

run_upsnap_test() {
  local compose_rc="$1"
  local create_dir="$2"
  (
    set -Eeuo pipefail
    DEST="$fixture/upsnap-dest"
    mkdir -p "$DEST"
    TAR_CALLED=0
    rm -rf "$fixture/srv/appdata/upsnap"
    if [[ "$create_dir" -eq 1 ]]; then
      mkdir -p "$fixture/srv/appdata/upsnap"
    fi
    eval "$(echo "$snapshot_upsnap_src" | sed "s|/srv/homelab/appdata/upsnap|$fixture/srv/appdata/upsnap|g")"
    eval "$safe_tar_src"
    has_compose_container() { return "$compose_rc"; }
    safe_tar() {
      TAR_CALLED=1
      for arg in "$@"; do
        if [[ "$arg" == *.tar.gz ]]; then
          touch "$arg"
          break
        fi
      done
      return 0
    }
    log() { printf '[upsnap-test] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    snapshot_upsnap
    echo "TAR_CALLED=$TAR_CALLED"
  )
}

# UpSnap: deployed with dir -> succeeds
upsnap_ok="$(run_upsnap_test 0 1)"
[[ "$upsnap_ok" == *"TAR_CALLED=1"* ]]

# UpSnap: not deployed -> skips cleanly
upsnap_not_deployed="$(run_upsnap_test 1 0)"
[[ "$upsnap_not_deployed" == *"TAR_CALLED=0"* ]]

# UpSnap: deployed but missing dir -> fails closed
set +e
upsnap_missing_err="$(run_upsnap_test 0 0 2>&1)"
upsnap_missing_rc=$?
set -e
[[ "$upsnap_missing_rc" -ne 0 ]]
grep -Fq 'UpSnap snapshot: missing appdata directory' <<<"$upsnap_missing_err"

# UpSnap: inventory error -> fails closed
set +e
upsnap_inv_err="$(run_upsnap_test 2 1 2>&1)"
upsnap_inv_rc=$?
set -e
[[ "$upsnap_inv_rc" -ne 0 ]]
grep -Fq 'could not safely determine UpSnap deployment state' <<<"$upsnap_inv_err"
echo "ok - UpSnap snapshot fail-closed behavior"

# ==============================================================================
# Required SQLite artifact policy (issue #434)
#
# A stamp must not record success while a deployed app's mandatory SQLite
# database is absent: dump_sqlite() used to log SKIP and return 0, so a
# Vaultwarden appdata directory without db.sqlite3 produced a "successful"
# stamp whose only recovery material was missing.
# ==============================================================================
command -v sqlite3 >/dev/null || { echo 'ERROR: missing sqlite3 binary' >&2; exit 1; }

dump_sqlite_src="$(sed -n '/^dump_sqlite()/,/^}/p' "$BACKUP")"
app_deployment_state_src="$(sed -n '/^app_deployment_state()/,/^}/p' "$BACKUP")"
dump_required_sqlite_src="$(sed -n '/^dump_required_sqlite()/,/^}/p' "$BACKUP")"
dump_optional_sqlite_src="$(sed -n '/^dump_optional_sqlite()/,/^}/p' "$BACKUP")"
safe_tar_src="$(sed -n '/^safe_tar()/,/^}/p' "$BACKUP")"
[[ -n "$dump_sqlite_src" && -n "$app_deployment_state_src" &&
  -n "$dump_required_sqlite_src" && -n "$dump_optional_sqlite_src" && -n "$safe_tar_src" ]] || {
  echo 'homelab-backup.sh is missing the SQLite artifact policy helpers' >&2
  exit 1
}

# Fail-open removal: the silent skip inside dump_sqlite() must not return.
if grep -Fq 'SKIP $label: missing' <<<"$dump_sqlite_src"; then
  echo 'dump_sqlite() still treats a missing source database as success' >&2
  exit 1
fi
grep -Fq 'SQLite source missing for' <<<"$dump_sqlite_src"
if grep -Fq 'SKIP Vaultwarden: missing' "$BACKUP" ||
  grep -Fq 'SKIP Uptime Kuma: missing' "$BACKUP"; then
  echo 'an SQLite app still skips on a missing appdata directory alone' >&2
  exit 1
fi

# Every SQLite consumer declares its Compose project/service, so an absent
# database is judged from deployment state and not from directory existence.
assert_sqlite_policy() {
  local func="$1" expected="$2" body
  body="$(sed -n "/^${func}()/,/^}/p" "$BACKUP")"
  [[ -n "$body" ]] || { echo "missing function $func" >&2; exit 1; }
  grep -Fq "$expected" <<<"$body" || {
    echo "$func no longer guards its database with: $expected" >&2
    exit 1
  }
}
assert_sqlite_policy snapshot_vaultwarden 'dump_required_sqlite vaultwarden vaultwarden'
assert_sqlite_policy snapshot_uptime_kuma 'dump_required_sqlite uptime-kuma uptime-kuma'
assert_sqlite_policy snapshot_actual_budget 'dump_required_sqlite actual-budget actual_server'
assert_sqlite_policy snapshot_speedtest_tracker 'dump_required_sqlite speedtest-tracker speedtest-tracker'
assert_sqlite_policy snapshot_homebox 'dump_required_sqlite homebox homebox'
assert_sqlite_policy snapshot_mealie 'dump_required_sqlite mealie mealie'
assert_sqlite_policy snapshot_home_assistant 'dump_optional_sqlite'
grep -Fq 'dump_required_sqlite open-webui open-webui' "$BACKUP"
grep -Fq 'dump_required_sqlite beszel hub' "$BACKUP"
grep -Fq 'manifest "sqlite_skipped=' "$BACKUP"
grep -Fq 'manifest "sqlite_required=' "$BACKUP"
echo "ok - SQLite consumers declare Compose identity and manifest policy"

# (6a) app_deployment_state(): deployed / persisted / absent / inventory error.
run_state_test() {
  local container_rc="$1" mode="$2"
  (
    set -Eeuo pipefail
    local appdata="$fixture/state-appdata"
    rm -rf "$appdata"
    case "$mode" in
      dir) mkdir -p "$appdata" ;;
      dangling) ln -s "$fixture/state-appdata-gone" "$appdata" ;;
      none) : ;;
    esac
    APP_DEPLOYMENT_STATE=""
    log() { printf '[state-test] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    has_compose_container() { return "$container_rc"; }
    eval "$app_deployment_state_src"
    app_deployment_state testapp testapp "$appdata"
    printf 'STATE=%s\n' "$APP_DEPLOYMENT_STATE"
  )
}

[[ "$(run_state_test 0 none)" == "STATE=deployed" ]]
[[ "$(run_state_test 0 dir)" == "STATE=deployed" ]]
[[ "$(run_state_test 1 dir)" == "STATE=persisted" ]]
[[ "$(run_state_test 1 dangling)" == "STATE=persisted" ]]
[[ "$(run_state_test 1 none)" == "STATE=absent" ]]

set +e
state_err_out="$(run_state_test 2 none 2>&1)"
state_err_code=$?
set -e
[[ "$state_err_code" -ne 0 ]]
grep -Fq 'could not safely determine testapp/testapp deployment state' <<<"$state_err_out"
echo "ok - app_deployment_state distinguishes deployed/persisted/absent and fails closed on inventory error"

# (6b) dump_required_sqlite(): a present database always dumps; a missing one
# only skips for a true first install.
run_required_dump() {
  local container_rc="$1" mode="$2"
  (
    set -Eeuo pipefail
    local appdata="$fixture/required-appdata"
    local dest="$fixture/required-dest"
    rm -rf "$appdata" "$dest"
    mkdir -p "$dest"
    case "$mode" in
      db)
        mkdir -p "$appdata"
        sqlite3 "$appdata/app.db" \
          'CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t(v) VALUES ("fixture");'
        ;;
      appdata) mkdir -p "$appdata" ;;
      none) : ;;
    esac
    DEST="$dest"
    MANIFEST="$dest/MANIFEST.txt"
    : >"$MANIFEST"
    APP_DEPLOYMENT_STATE=""
    log() { printf '[required-dump] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    manifest() { printf '%s\n' "$*" >>"$MANIFEST"; }
    has_compose_container() { return "$container_rc"; }
    eval "$dump_sqlite_src"
    eval "$app_deployment_state_src"
    eval "$dump_required_sqlite_src"
    dump_required_sqlite testapp testapp "$appdata" app.db "$dest/testapp/app.db" testapp
    printf 'DUMP_RC=0\n'
  )
}

# present database -> dumped, integrity-checked, recorded as required
required_ok="$(run_required_dump 0 db)"
grep -Fq 'DUMP_RC=0' <<<"$required_ok"
[[ -s "$fixture/required-dest/testapp/app.db" ]]
[[ "$(sqlite3 "$fixture/required-dest/testapp/app.db" 'PRAGMA quick_check;')" == ok ]]
grep -Fqx 'sqlite_required=testapp|testapp/app.db' "$fixture/required-dest/MANIFEST.txt"

# deployed, appdata present, database missing -> fail closed
set +e
required_missing_out="$(run_required_dump 0 appdata 2>&1)"
required_missing_code=$?
set -e
[[ "$required_missing_code" -ne 0 ]]
grep -Fq 'mandatory SQLite database missing at' <<<"$required_missing_out"
[[ ! -e "$fixture/required-dest/testapp/app.db" ]]
if grep -Fq 'sqlite_required=' "$fixture/required-dest/MANIFEST.txt"; then
  echo 'a failed mandatory dump still recorded a required artifact' >&2
  exit 1
fi

# deployed, appdata gone entirely -> still fail closed
set +e
required_nodir_out="$(run_required_dump 0 none 2>&1)"
required_nodir_code=$?
set -e
[[ "$required_nodir_code" -ne 0 ]]
grep -Fq 'mandatory SQLite database missing at' <<<"$required_nodir_out"

# no container, no appdata -> documented first-install skip
required_skip="$(run_required_dump 1 none)"
grep -Fq 'DUMP_RC=0' <<<"$required_skip"
grep -Fq 'not deployed yet (first install)' <<<"$required_skip"
grep -Fqx 'sqlite_skipped=testapp|not_deployed' "$fixture/required-dest/MANIFEST.txt"
[[ ! -e "$fixture/required-dest/testapp/app.db" ]]

# no container, but appdata persists -> fail closed (removed container)
set +e
required_persisted_out="$(run_required_dump 1 appdata 2>&1)"
required_persisted_code=$?
set -e
[[ "$required_persisted_code" -ne 0 ]]
grep -Fq 'deployment state: persisted' <<<"$required_persisted_out"

# inventory error -> fail closed
set +e
required_inv_out="$(run_required_dump 2 none 2>&1)"
required_inv_code=$?
set -e
[[ "$required_inv_code" -ne 0 ]]
grep -Fq 'could not safely determine testapp/testapp deployment state' <<<"$required_inv_out"

# A healthy database is dumped even when Docker inventory is unavailable: the
# policy consult must not make a normal run depend on Docker.
required_no_docker="$(run_required_dump 2 db)"
grep -Fq 'DUMP_RC=0' <<<"$required_no_docker"
echo "ok - dump_required_sqlite fails closed for deployed/persisted apps and skips a first install"

# (6c) dump_optional_sqlite(): archived when present, recorded when absent.
run_optional_dump() {
  local mode="$1"
  (
    set -Eeuo pipefail
    local appdata="$fixture/optional-appdata"
    local dest="$fixture/optional-dest"
    rm -rf "$appdata" "$dest"
    mkdir -p "$dest"
    if [[ "$mode" == db ]]; then
      mkdir -p "$appdata"
      sqlite3 "$appdata/app.db" \
        'CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t(v) VALUES ("fixture");'
    fi
    DEST="$dest"
    MANIFEST="$dest/MANIFEST.txt"
    : >"$MANIFEST"
    log() { printf '[optional-dump] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    manifest() { printf '%s\n' "$*" >>"$MANIFEST"; }
    eval "$dump_sqlite_src"
    eval "$dump_optional_sqlite_src"
    dump_optional_sqlite "$appdata" app.db "$dest/testapp/app.db" testapp
  )
}

run_optional_dump db >/dev/null
[[ -s "$fixture/optional-dest/testapp/app.db" ]]
grep -Fqx 'sqlite_optional=testapp|testapp/app.db' "$fixture/optional-dest/MANIFEST.txt"
run_optional_dump none >/dev/null
grep -Fqx 'sqlite_skipped=testapp|optional_absent' "$fixture/optional-dest/MANIFEST.txt"
[[ ! -e "$fixture/optional-dest/testapp/app.db" ]]
echo "ok - dump_optional_sqlite records an explicit absence"

# (6d) Real snapshot_* bodies: deployed app + missing DB fails, valid DB is
# backed up and passes integrity checks, first install follows the skip policy.
run_snapshot_func() {
  local func="$1" appdata="$2" db="$3" container_rc="$4" mode="$5" extra="${6:-}"
  (
    set -Eeuo pipefail
    rm -rf "$appdata"
    DEST="$fixture/snapshot-dest"
    rm -rf "$DEST"
    mkdir -p "$DEST"
    case "$mode" in
      db)
        mkdir -p "$(dirname "$appdata/$db")"
        sqlite3 "$appdata/$db" \
          'CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t(v) VALUES ("fixture");'
        printf 'companion\n' >"$(dirname "$appdata/$db")/companion.txt"
        ;;
      nodb)
        mkdir -p "$(dirname "$appdata/$db")"
        printf 'companion\n' >"$(dirname "$appdata/$db")/companion.txt"
        ;;
      corrupt)
        mkdir -p "$(dirname "$appdata/$db")"
        printf 'this is not a sqlite database\n' >"$appdata/$db"
        ;;
      absent) : ;;
    esac
    if [[ "$extra" == userfiles ]]; then
      mkdir -p "$appdata/user-files"
      sqlite3 "$appdata/user-files/group-fixture.sqlite" \
        'CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT); INSERT INTO t(v) VALUES ("fixture");'
      printf 'blob-fixture\n' >"$appdata/user-files/file-fixture.blob"
    fi
    MANIFEST="$DEST/MANIFEST.txt"
    : >"$MANIFEST"
    APP_DEPLOYMENT_STATE=""
    log() { printf '[snapshot] %s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    manifest() { printf '%s\n' "$*" >>"$MANIFEST"; }
    has_compose_container() { return "$container_rc"; }
    eval "$dump_sqlite_src"
    eval "$safe_tar_src"
    eval "$app_deployment_state_src"
    eval "$dump_required_sqlite_src"
    eval "$dump_optional_sqlite_src"
    eval "$(sed -n "/^${func}()/,/^}/p" "$BACKUP" |
      sed "s#/srv/homelab/appdata/[a-z0-9-]*#$appdata#g")"
    "$func"
    printf 'SNAPSHOT_RC=0\n'
  )
}

snapshot_dest="$fixture/snapshot-dest"

# Vaultwarden (named in #434): valid database -> dump + files archive
[[ "$(run_snapshot_func snapshot_vaultwarden "$fixture/appdata/vaultwarden" db.sqlite3 0 db)" == *"SNAPSHOT_RC=0"* ]]
[[ "$(sqlite3 "$snapshot_dest/vaultwarden/db.sqlite3" 'PRAGMA quick_check;')" == ok ]]
[[ -s "$snapshot_dest/vaultwarden-files.tar.gz" ]]
grep -Fqx 'sqlite_required=vaultwarden|vaultwarden/db.sqlite3' "$snapshot_dest/MANIFEST.txt"
perms="$(stat -c '%a' "$snapshot_dest/vaultwarden-files.tar.gz" 2>/dev/null || \
  stat -f '%Lp' "$snapshot_dest/vaultwarden-files.tar.gz")"
[[ "$perms" == '600' ]]
grep -Fq 'companion.txt' <(tar -tzf "$snapshot_dest/vaultwarden-files.tar.gz")

# Vaultwarden: deployed with the appdata directory but no database -> fail
set +e
vw_missing_out="$(run_snapshot_func snapshot_vaultwarden "$fixture/appdata/vaultwarden" db.sqlite3 0 nodb 2>&1)"
vw_missing_code=$?
set -e
[[ "$vw_missing_code" -ne 0 ]]
grep -Fq 'vaultwarden: mandatory SQLite database missing at' <<<"$vw_missing_out"
[[ ! -e "$snapshot_dest/vaultwarden-files.tar.gz" ]]

# Vaultwarden: no container but persisted appdata without the database -> fail
set +e
vw_persisted_out="$(run_snapshot_func snapshot_vaultwarden "$fixture/appdata/vaultwarden" db.sqlite3 1 nodb 2>&1)"
vw_persisted_code=$?
set -e
[[ "$vw_persisted_code" -ne 0 ]]
grep -Fq 'deployment state: persisted' <<<"$vw_persisted_out"

# Vaultwarden: deployed but the whole appdata tree is gone -> fail
set +e
vw_gone_out="$(run_snapshot_func snapshot_vaultwarden "$fixture/appdata/vaultwarden" db.sqlite3 0 absent 2>&1)"
vw_gone_code=$?
set -e
[[ "$vw_gone_code" -ne 0 ]]
grep -Fq 'vaultwarden: mandatory SQLite database missing at' <<<"$vw_gone_out"

# Vaultwarden: genuine first install -> documented skip, no archive
vw_first="$(run_snapshot_func snapshot_vaultwarden "$fixture/appdata/vaultwarden" db.sqlite3 1 absent)"
grep -Fq 'SNAPSHOT_RC=0' <<<"$vw_first"
grep -Fq 'not deployed yet (first install)' <<<"$vw_first"
grep -Fqx 'sqlite_skipped=vaultwarden|not_deployed' "$snapshot_dest/MANIFEST.txt"
[[ ! -e "$snapshot_dest/vaultwarden-files.tar.gz" ]]
[[ ! -e "$snapshot_dest/vaultwarden" ]]
echo "ok - Vaultwarden fails closed without db.sqlite3 and skips only a first install"

# Actual Budget: the server account database is mandatory and every budget
# (*.sqlite) alongside it must be dumped; blobs are copied by rsync.
ab_ok="$(run_snapshot_func snapshot_actual_budget "$fixture/appdata/actual-budget" server-files/account.sqlite 0 db userfiles)"
grep -Fq 'SNAPSHOT_RC=0' <<<"$ab_ok"
[[ "$(sqlite3 "$snapshot_dest/actual-budget/server-files/account.sqlite" 'PRAGMA quick_check;')" == ok ]]
[[ "$(sqlite3 "$snapshot_dest/actual-budget/user-files/group-fixture.sqlite" 'PRAGMA quick_check;')" == ok ]]
[[ -s "$snapshot_dest/actual-budget/user-files/file-fixture.blob" ]]
grep -Fqx 'sqlite_required=actual-budget/server-files/account.sqlite|actual-budget/server-files/account.sqlite' \
  "$snapshot_dest/MANIFEST.txt"
grep -Fqx 'sqlite_required=actual-budget/user-files/group-fixture.sqlite|actual-budget/user-files/group-fixture.sqlite' \
  "$snapshot_dest/MANIFEST.txt"
set +e
ab_missing_out="$(run_snapshot_func snapshot_actual_budget "$fixture/appdata/actual-budget" server-files/account.sqlite 0 appdata 2>&1)"
ab_missing_code=$?
set -e
[[ "$ab_missing_code" -ne 0 ]]
grep -Fq 'actual-budget/server-files/account.sqlite: mandatory SQLite database missing at' <<<"$ab_missing_out"
echo "ok - Actual Budget requires the server account database and dumps every budget file"

# Uptime Kuma (named in #434)
[[ "$(run_snapshot_func snapshot_uptime_kuma "$fixture/appdata/uptime-kuma" kuma.db 0 db)" == *"SNAPSHOT_RC=0"* ]]
[[ "$(sqlite3 "$snapshot_dest/uptime-kuma/kuma.db" 'PRAGMA quick_check;')" == ok ]]
[[ -s "$snapshot_dest/uptime-kuma-files.tar.gz" ]]
grep -Fqx 'sqlite_required=uptime-kuma|uptime-kuma/kuma.db' "$snapshot_dest/MANIFEST.txt"
set +e
kuma_missing_out="$(run_snapshot_func snapshot_uptime_kuma "$fixture/appdata/uptime-kuma" kuma.db 0 nodb 2>&1)"
kuma_missing_code=$?
set -e
[[ "$kuma_missing_code" -ne 0 ]]
grep -Fq 'uptime-kuma: mandatory SQLite database missing at' <<<"$kuma_missing_out"
[[ ! -e "$snapshot_dest/uptime-kuma-files.tar.gz" ]]
kuma_first="$(run_snapshot_func snapshot_uptime_kuma "$fixture/appdata/uptime-kuma" kuma.db 1 absent)"
grep -Fq 'not deployed yet (first install)' <<<"$kuma_first"
grep -Fqx 'sqlite_skipped=uptime-kuma|not_deployed' "$snapshot_dest/MANIFEST.txt"
[[ ! -e "$snapshot_dest/uptime-kuma-files.tar.gz" ]]
echo "ok - Uptime Kuma fails closed without kuma.db and skips only a first install"

# Home Assistant: the recorder database is optional, but the config archive is
# mandatory once the app is deployed or its appdata persists.
ha_nodb="$(run_snapshot_func snapshot_home_assistant "$fixture/appdata/home-assistant" home-assistant_v2.db 0 nodb)"
grep -Fq 'SNAPSHOT_RC=0' <<<"$ha_nodb"
grep -Fqx 'sqlite_skipped=home-assistant|optional_absent' "$snapshot_dest/MANIFEST.txt"
[[ -s "$snapshot_dest/home-assistant-config.tar.gz" ]]
[[ ! -e "$snapshot_dest/home-assistant-v2.db" ]]
ha_db="$(run_snapshot_func snapshot_home_assistant "$fixture/appdata/home-assistant" home-assistant_v2.db 0 db)"
grep -Fq 'SNAPSHOT_RC=0' <<<"$ha_db"
[[ "$(sqlite3 "$snapshot_dest/home-assistant-v2.db" 'PRAGMA quick_check;')" == ok ]]
grep -Fqx 'sqlite_optional=home-assistant|home-assistant-v2.db' "$snapshot_dest/MANIFEST.txt"
set +e
ha_missing_out="$(run_snapshot_func snapshot_home_assistant "$fixture/appdata/home-assistant" home-assistant_v2.db 0 absent 2>&1)"
ha_missing_code=$?
set -e
[[ "$ha_missing_code" -ne 0 ]]
grep -Fq 'missing appdata directory' <<<"$ha_missing_out"
ha_first="$(run_snapshot_func snapshot_home_assistant "$fixture/appdata/home-assistant" home-assistant_v2.db 1 absent)"
grep -Fq 'SNAPSHOT_RC=0' <<<"$ha_first"
grep -Fqx 'sqlite_skipped=home-assistant|not_deployed' "$snapshot_dest/MANIFEST.txt"
[[ ! -e "$snapshot_dest/home-assistant-config.tar.gz" ]]
echo "ok - Home Assistant keeps an optional recorder database and a required config archive"

# (6e) verify-backup.sh must catch an omitted required artifact.
policy_root="$fixture/verify-required"
mkdir -p "$policy_root"
make_policy_stamp() {
  local dir="$1"
  mkdir -p "$dir"
  stamp_contract_materialize "$ROOT" "$fixture" "$dir"
}
seal_policy_stamp() {
  local dir="$1"
  ( cd "$dir" && find . -type f ! -name SHA256SUMS -exec sha256sum {} \; |
      sed 's#  \./#  #' | sort >SHA256SUMS )
}
policy_archive_files="$fixture/policy-archive-files"
mkdir -p "$policy_archive_files"
printf 'attachments\n' >"$policy_archive_files/attachments.txt"

run_policy_verify() {
  PATH="$stub_bin:$PATH" BACKUP_ROOT="$policy_root" "$VERIFY" "$1" 2>&1
}

# (i) manifest declares a required artifact the stamp does not hold
stamp_missing="$policy_root/20260923-010000"
make_policy_stamp "$stamp_missing"
printf 'stamp=20260923-010000\nsqlite_required=vaultwarden|vaultwarden/db.sqlite3\n' \
  >"$stamp_missing/MANIFEST.txt"
seal_policy_stamp "$stamp_missing"
set +e
out="$(run_policy_verify "$stamp_missing")"
code=$?
set -e
[[ "$code" -ne 0 ]]
grep -Fq 'missing a required artifact declared in MANIFEST.txt: vaultwarden/db.sqlite3' <<<"$out"

# (ii) an app's files archive without its mandatory database
stamp_pairing="$policy_root/20260923-020000"
make_policy_stamp "$stamp_pairing"
tar -czf "$stamp_pairing/vaultwarden-files.tar.gz" -C "$policy_archive_files" .
chmod 0600 "$stamp_pairing/vaultwarden-files.tar.gz"
printf 'stamp=20260923-020000\n' >"$stamp_pairing/MANIFEST.txt"
seal_policy_stamp "$stamp_pairing"
set +e
out="$(run_policy_verify "$stamp_pairing")"
code=$?
set -e
[[ "$code" -ne 0 ]]
grep -Fq 'has vaultwarden-files.tar.gz but is missing the Vaultwarden database' <<<"$out"

# (iii) complete stamp: required database present and intact -> verifies
stamp_complete="$policy_root/20260923-030000"
make_policy_stamp "$stamp_complete"
mkdir -p "$stamp_complete/vaultwarden"
sqlite3 "$stamp_complete/vaultwarden/db.sqlite3" \
  'CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t(id) VALUES (1);'
tar -czf "$stamp_complete/vaultwarden-files.tar.gz" -C "$policy_archive_files" .
chmod 0600 "$stamp_complete/vaultwarden-files.tar.gz"
printf 'stamp=20260923-030000\nsqlite_required=vaultwarden|vaultwarden/db.sqlite3\n' \
  >"$stamp_complete/MANIFEST.txt"
seal_policy_stamp "$stamp_complete"
set +e
out="$(run_policy_verify "$stamp_complete")"
code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'Backup verification passed.' <<<"$out"

# (iv) declared artifact present but not a readable database
stamp_corrupt="$policy_root/20260923-040000"
make_policy_stamp "$stamp_corrupt"
mkdir -p "$stamp_corrupt/vaultwarden"
printf 'not a sqlite database\n' >"$stamp_corrupt/vaultwarden/db.sqlite3"
printf 'stamp=20260923-040000\nsqlite_required=vaultwarden|vaultwarden/db.sqlite3\n' \
  >"$stamp_corrupt/MANIFEST.txt"
seal_policy_stamp "$stamp_corrupt"
set +e
run_policy_verify "$stamp_corrupt" >/dev/null 2>&1
code=$?
set -e
[[ "$code" -ne 0 ]]

# (iv-b) the generic SQLite scan must cover *.sqlite3 too (Vaultwarden's dump
# name), so a stamp with no manifest policy lines still fails on a corrupt one
stamp_corrupt_legacy="$policy_root/20260923-041000"
make_policy_stamp "$stamp_corrupt_legacy"
mkdir -p "$stamp_corrupt_legacy/vaultwarden"
printf 'not a sqlite database\n' >"$stamp_corrupt_legacy/vaultwarden/db.sqlite3"
printf 'stamp=20260923-041000\n' >"$stamp_corrupt_legacy/MANIFEST.txt"
seal_policy_stamp "$stamp_corrupt_legacy"
set +e
run_policy_verify "$stamp_corrupt_legacy" >/dev/null 2>&1
code=$?
set -e
[[ "$code" -ne 0 ]]

# (v) a documented first-install skip is not an omission
stamp_skip="$policy_root/20260923-050000"
make_policy_stamp "$stamp_skip"
printf 'stamp=20260923-050000\nsqlite_skipped=vaultwarden|not_deployed\n' \
  >"$stamp_skip/MANIFEST.txt"
seal_policy_stamp "$stamp_skip"
set +e
out="$(run_policy_verify "$stamp_skip")"
code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'Backup verification passed.' <<<"$out"

# (vi) a legacy stamp with no manifest policy lines still verifies, and the
# generic scan accepts a valid *.sqlite3 (Vaultwarden's dump name)
stamp_legacy="$policy_root/20260923-060000"
make_policy_stamp "$stamp_legacy"
mkdir -p "$stamp_legacy/vaultwarden"
sqlite3 "$stamp_legacy/vaultwarden/db.sqlite3" \
  'CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t(id) VALUES (1);'
printf 'stamp=20260923-060000\n' >"$stamp_legacy/MANIFEST.txt"
seal_policy_stamp "$stamp_legacy"
set +e
out="$(run_policy_verify "$stamp_legacy")"
code=$?
set -e
[[ "$code" -eq 0 ]]
grep -Fq 'Backup verification passed.' <<<"$out"
echo "ok - verify-backup.sh catches required SQLite artifacts that are missing or unreadable"

# (6f) Independent contract check (issue #527). A stamp that is internally
# consistent but omits a contract-required artifact must fail: its own
# MANIFEST.txt never names the omission and its SHA256SUMS is re-sealed to agree
# with exactly what the stamp holds, so the old manifest-driven check cannot see
# it. This is the whole point of the independent expectation.
contract_stamp="$policy_root/20260923-070000"
make_policy_stamp "$contract_stamp"
rm -f "$contract_stamp/immich-postgres.dump" "$contract_stamp/immich-postgres.dump.image"
seal_policy_stamp "$contract_stamp"
set +e
out="$(run_policy_verify "$contract_stamp")"
code=$?
set -e
[[ "$code" -ne 0 ]] || {
  echo 'verify-backup accepted a self-consistent stamp missing a contract artifact' >&2
  exit 1
}
grep -Fq 'missing a contract-required artifact: immich-postgres.dump' <<<"$out" || {
  printf '%s\n' "$out" >&2
  exit 1
}
echo "ok - verify-backup rejects a self-consistent stamp missing a contract artifact"

# (6g) The contract check must not replace the existing integrity checks: a
# contract-required archive that is present but corrupt still fails, even though
# the re-sealed SHA256SUMS is self-consistent.
contract_corrupt="$policy_root/20260923-080000"
make_policy_stamp "$contract_corrupt"
printf 'not a gzip archive\n' >"$contract_corrupt/qbittorrent-state.tar.gz"
seal_policy_stamp "$contract_corrupt"
set +e
run_policy_verify "$contract_corrupt" >/dev/null 2>&1
code=$?
set -e
[[ "$code" -ne 0 ]] || {
  echo 'verify-backup accepted a corrupt contract-required archive' >&2
  exit 1
}
echo "ok - verify-backup still fails a corrupt contract-required artifact"

# (6h) Positive control for 6f/6g: a complete contract stamp verifies and the
# output states both dimensions (internal consistency and contract coverage).
contract_complete="$policy_root/20260923-090000"
make_policy_stamp "$contract_complete"
printf 'stamp=20260923-090000\n' >"$contract_complete/MANIFEST.txt"
seal_policy_stamp "$contract_complete"
set +e
out="$(run_policy_verify "$contract_complete")"
code=$?
set -e
[[ "$code" -eq 0 ]] || { printf '%s\n' "$out" >&2; exit 1; }
grep -Fq 'Contract coverage:' <<<"$out" || {
  printf '%s\n' "$out" >&2
  exit 1
}
echo "ok - verify-backup verifies a complete contract stamp and reports coverage"

# (6i) Static guard: the expectation is repository-owned, not read from the
# stamp, and the checker still refuses a degraded stamp.
[[ -s "$ROOT/backups/required-artifacts.txt" ]] || {
  echo 'missing backups/required-artifacts.txt' >&2
  exit 1
}
grep -Fq 'required-artifacts.txt' "$VERIFY"
grep -Fq 'stamp-contract.sh' "$VERIFY"
grep -Fq 'missing a contract-required artifact' "$ROOT/scripts/lib/stamp-contract.sh"
grep -Fq 'missing secrets.tar.age' "$VERIFY"
echo "ok - verify-backup consults the repository contract file"

# ==============================================================================
# Retired remote replication must fail closed (#467)
#
# `replicate_remote` is invoked as an `elif` condition, where bash suppresses
# errexit for the whole function body; before the fix a failed rsync was
# followed by later steps and a zero return, so the caller logged
# "backup complete ... remote=..." (or satisfied REQUIRE_REMOTE=1) despite no
# transfer. The function now reports the real status of every step, and the
# call-site success branch only runs on true success.
# ==============================================================================
replicate_src="$(sed -n '/^replicate_remote()/,/^}/p' "$BACKUP")"
site_src="$(sed -n '/^if \[\[ "\$REPLICATE_REMOTE" == 0 \]\]; then/,/^fi$/p' "$BACKUP")"
[[ -n "$replicate_src" && -n "$site_src" ]] || {
  echo 'homelab-backup.sh is missing replicate_remote() or its call site' >&2
  exit 1
}
# Static: every transfer step reports its own status instead of relying on the
# suppressed errexit (mkdir, rsync, prune).
[[ "$(grep -Fo '|| return $?' <<<"$replicate_src" | wc -l | tr -d ' ')" -ge 3 ]] || {
  echo 'replicate_remote no longer returns the real status of every step (#467)' >&2
  exit 1
}

run_replication() { # <rsync_rc> <require_remote>
  local rsync_rc="$1" require_remote="$2"
  (
    set -Eeuo pipefail
    REPLICATE_REMOTE=1
    REQUIRE_REMOTE="$require_remote"
    SSH_OPTS=(-o BatchMode=yes)
    REMOTE='fixture@example.invalid'
    REMOTE_DEST='/srv/fixture/remote'
    DEST="$fixture/replication-dest"
    mkdir -p "$DEST"
    PRUNED=0
    log() { printf '%s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    list_remote_stamps() { :; }
    prune_remote_stamps() { PRUNED=1; }
    ssh() { return 0; }
    rsync() { return "$rsync_rc"; }
    eval "$replicate_src"
    eval "$site_src"
    printf 'PRUNED=%s\n' "$PRUNED"
  )
}

# (a) Failed transfer with REQUIRE_REMOTE=1: nonzero, no success claim, and the
# steps after rsync must not run.
set +e
rep_required_out="$(run_replication 1 1 2>&1)"
rep_required_rc=$?
set -e
[[ "$rep_required_rc" -ne 0 ]]
grep -Fq 'required remote replication failed' <<<"$rep_required_out"
if grep -Fq 'backup complete: local=' <<<"$rep_required_out"; then
  echo 'failed required replication still reported completion' >&2
  printf '%s\n' "$rep_required_out" >&2
  exit 1
fi
if grep -Fq 'PRUNED=1' <<<"$rep_required_out"; then
  echo 'steps continued after a failed rsync' >&2
  printf '%s\n' "$rep_required_out" >&2
  exit 1
fi

# (b) Failed transfer with REQUIRE_REMOTE=0: explicit WARN, still no success log.
set +e
rep_optional_out="$(run_replication 1 0 2>&1)"
rep_optional_rc=$?
set -e
[[ "$rep_optional_rc" -eq 0 ]]
grep -Fq 'WARN local backup complete; remote replication unavailable' <<<"$rep_optional_out"
if grep -Fq 'backup complete: local=' <<<"$rep_optional_out"; then
  echo 'failed optional replication still reported remote completion' >&2
  printf '%s\n' "$rep_optional_out" >&2
  exit 1
fi

# (c) Successful transfer: the success branch runs, with the post-transfer
# prune having executed.
rep_success_out="$(run_replication 0 0)"
grep -Fq 'backup complete: local=' <<<"$rep_success_out"
grep -Fq "remote=fixture@example.invalid:/srv/fixture/remote" <<<"$rep_success_out"
grep -Fq 'PRUNED=1' <<<"$rep_success_out"
echo "ok - retired remote replication fails closed on a failed transfer (#467)"

# ==============================================================================
# Retention prunes must fail closed (#519)
#
# The age prunes resolved a cutoff from unvalidated retention values and had no
# minimum-stamp floor, so a retention of 0 (or a skewed clock) deleted every
# local stamp — the only recovery material for Core small-state. These tests
# exercise the real prune bodies with a stubbed `date` (GNU `date -d` is not
# portable) and assert a bad value deletes nothing, the floor holds, and a
# genuine prune still removes stamps outside retention.
#
# Ordering note: the behavioural prune tests come first, before any static
# contract assertion, so this suite fails against an unmodified script at a
# behavioural assertion (e.g. "LOCAL_RETENTION_DAYS=0 deleted stamp ..."), not
# merely at a missing-symbol guard.
# ==============================================================================
command -v mapfile >/dev/null 2>&1 || {
  echo 'mapfile (bash 4+) is required to exercise prune_remote_stamps' >&2
  exit 1
}

prune_local_src="$(sed -n '/^prune_local_stamps()/,/^}/p' "$BACKUP")"
prune_remote_src="$(sed -n '/^prune_remote_stamps()/,/^}/p' "$BACKUP")"
prune_quarantined_src="$(sed -n '/^prune_quarantined_stamps()/,/^}/p' "$BACKUP")"
[[ -n "$prune_local_src" && -n "$prune_remote_src" && -n "$prune_quarantined_src" ]] || {
  echo 'homelab-backup.sh is missing prune_local_stamps(), prune_remote_stamps(), or prune_quarantined_stamps()' >&2
  exit 1
}

# Mirrors of the one-line helpers the prune bodies call; asserted against the
# script below so drift between this harness and the script is caught.
is_stamp_name() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ ]]; }
is_complete_stamp_dir() { [[ -s "$1/secrets.tar.age" && -s "$1/SHA256SUMS" ]]; }

make_complete_stamp() { # <dir>
  mkdir -p "$1"
  printf 'encrypted\n' >"$1/secrets.tar.age"
  printf 'hash secrets.tar.age\n' >"$1/SHA256SUMS"
}

run_local_prune() { # <root> <retention_days> <min_stamps> [max_stamps] [max_failed_stamps]
  (
    set -Eeuo pipefail
    BACKUP_ROOT="$1/automated"
    FAILED_ROOT="$BACKUP_ROOT/failed"
    STAMP="20261018-120000"
    LOCAL_RETENTION_DAYS="$2"
    BACKUP_MIN_STAMPS="$3"
    BACKUP_MAX_STAMPS="${4:-7}"
    BACKUP_MAX_FAILED_STAMPS="${5:-3}"
    log() { printf '%s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    # Deterministic stand-in for `date -d "<N> days ago" +%Y%m%d-%H%M%S`.
    date() {
      case "$*" in
        *"0 days ago"*) printf '20261018-120000\n' ;;
        *"3 days ago"*) printf '20261015-120000\n' ;;
        *"7 days ago"*) printf '20261011-120000\n' ;;
        *) printf '20261018-120000\n' ;;
      esac
    }
    eval "$prune_quarantined_src"
    eval "$prune_local_src"
    prune_local_stamps
  )
}

# --- behavioural: LOCAL_RETENTION_DAYS=0 refuses and deletes nothing ---------
retention_zero_root="$fixture/retention-zero"
mkdir -p "$retention_zero_root/automated/failed"
for s in 20260901-000000 20260902-000000 20260903-000000 20260904-000000; do
  make_complete_stamp "$retention_zero_root/automated/$s"
done
retention_zero_out="$(run_local_prune "$retention_zero_root" 0 3)"
for s in 20260901-000000 20260902-000000 20260903-000000 20260904-000000; do
  [[ -d "$retention_zero_root/automated/$s" ]] || {
    echo "LOCAL_RETENTION_DAYS=0 deleted stamp $s" >&2
    exit 1
  }
done
grep -Fq 'ERROR refusing to prune local stamps' <<<"$retention_zero_out" || {
  echo 'LOCAL_RETENTION_DAYS=0 did not log a refusal' >&2
  exit 1
}
echo "ok - LOCAL_RETENTION_DAYS=0 refuses to prune and deletes no local stamp (#519)"

# --- behavioural: floor respected -------------------------------------------
floor_root="$fixture/floor"
mkdir -p "$floor_root/automated/failed"
for s in 20260801-000000 20260802-000000 20260803-000000 20260804-000000 20260805-000000 20260806-000000; do
  make_complete_stamp "$floor_root/automated/$s"
done
floor_out="$(run_local_prune "$floor_root" 3 3)"
floor_remaining=0
for d in "$floor_root/automated"/*; do
  [[ -d "$d" ]] || continue
  is_stamp_name "$(basename "$d")" || continue
  floor_remaining=$((floor_remaining + 1))
done
[[ "$floor_remaining" -eq 3 ]] || {
  echo "local floor not respected: $floor_remaining stamp(s) remain, expected 3" >&2
  exit 1
}
grep -Fq 'retention floor' <<<"$floor_out"
echo "ok - local age prune keeps at least BACKUP_MIN_STAMPS complete stamps (#519)"

# --- behavioural: count cap trims a burst inside retention -------------------
cap_root="$fixture/count-cap"
mkdir -p "$cap_root/automated/failed"
for s in 20261016-000000 20261017-000000 20261018-000000 20261019-000000 20261020-000000 20261021-000000; do
  make_complete_stamp "$cap_root/automated/$s" # all inside the 3d age window
done
cap_out="$(run_local_prune "$cap_root" 3 3 4)"
cap_remaining=0
for d in "$cap_root/automated"/*; do
  [[ -d "$d" ]] || continue
  is_stamp_name "$(basename "$d")" || continue
  cap_remaining=$((cap_remaining + 1))
done
[[ "$cap_remaining" -eq 4 ]] || {
  echo "count cap not enforced: $cap_remaining stamp(s) remain, expected 4" >&2
  exit 1
}
for s in 20261016-000000 20261017-000000; do
  [[ ! -d "$cap_root/automated/$s" ]] || {
    echo "count cap left the oldest stamp $s" >&2
    exit 1
  }
done
grep -Fq 'count cap BACKUP_MAX_STAMPS=4' <<<"$cap_out" || {
  echo 'count cap did not log its prune reason' >&2
  exit 1
}
echo "ok - BACKUP_MAX_STAMPS trims a burst inside the age window (#519/#552)"

# --- behavioural: the current stamp is never deleted by the cap --------------
stamp_root="$fixture/current-stamp"
mkdir -p "$stamp_root/automated/failed"
for s in 20261018-120000 20261019-000000 20261020-000000 20261021-000000 20261022-000000; do
  make_complete_stamp "$stamp_root/automated/$s"
done
run_local_prune "$stamp_root" 3 3 3 >/dev/null
[[ -d "$stamp_root/automated/20261018-120000" ]] || {
  echo 'count cap deleted the current stamp' >&2
  exit 1
}
stamp_remaining=0
for d in "$stamp_root/automated"/*; do
  [[ -d "$d" ]] || continue
  is_stamp_name "$(basename "$d")" || continue
  stamp_remaining=$((stamp_remaining + 1))
done
[[ "$stamp_remaining" -eq 3 ]] || {
  echo "current-stamp case left $stamp_remaining stamps, expected 3" >&2
  exit 1
}
echo "ok - count cap never deletes the current stamp"

# --- behavioural: quarantine bursts do not evict restorable stamps (#616) ----
mixed_root="$fixture/count-cap-failed"
mkdir -p "$mixed_root/automated/failed"
make_complete_stamp "$mixed_root/automated/20261020-000000"
make_complete_stamp "$mixed_root/automated/20261021-000000"
for s in 20261016-000000 20261017-000000 20261018-000000 20261019-000000; do
  mkdir -p "$mixed_root/automated/failed/$s"
  printf 'partial\n' >"$mixed_root/automated/failed/$s/secrets.tar.age"
done
run_local_prune "$mixed_root" 3 3 3 2 >/dev/null
# Both restorable stamps in automated/ must survive even though there were 4 quarantined stamps
for s in 20261020-000000 20261021-000000; do
  [[ -d "$mixed_root/automated/$s" ]] || {
    echo "quarantine burst evicted good stamp $s" >&2
    exit 1
  }
done
# Quarantined stamps in failed/ must be bounded to BACKUP_MAX_FAILED_STAMPS=2
failed_remaining=0
for d in "$mixed_root/automated/failed"/*; do
  [[ -d "$d" ]] || continue
  is_stamp_name "$(basename "$d")" || continue
  failed_remaining=$((failed_remaining + 1))
done
[[ "$failed_remaining" -eq 2 ]] || {
  echo "quarantined stamps not bounded: $failed_remaining remain, expected 2" >&2
  exit 1
}
for s in 20261016-000000 20261017-000000; do
  [[ ! -d "$mixed_root/automated/failed/$s" ]] || {
    echo "quarantine prune left oldest stamp $s" >&2
    exit 1
  }
done
echo "ok - quarantine bursts bounded separately and do not evict restorable stamps (#616)"

# --- behavioural: a genuine prune still removes outside retention ------------
genuine_root="$fixture/genuine-prune"
mkdir -p "$genuine_root/automated/failed"
for s in 20260801-000000 20260802-000000 20260803-000000 20260804-000000; do
  make_complete_stamp "$genuine_root/automated/$s" # older than the 3d cutoff
done
for s in 20261016-000000 20261017-000000 20261018-000000; do
  make_complete_stamp "$genuine_root/automated/$s" # within retention
done
genuine_out="$(run_local_prune "$genuine_root" 3 3)"
for s in 20260801-000000 20260802-000000 20260803-000000 20260804-000000; do
  [[ ! -d "$genuine_root/automated/$s" ]] || {
    echo "genuine prune left an outside-retention stamp $s" >&2
    exit 1
  }
  grep -Fq "pruned local stamp $s" <<<"$genuine_out"
done
for s in 20261016-000000 20261017-000000 20261018-000000; do
  [[ -d "$genuine_root/automated/$s" ]] || {
    echo "genuine prune deleted a within-retention stamp $s" >&2
    exit 1
  }
done
echo "ok - a genuine local age prune still removes stamps outside retention (#519)"

run_remote_prune() { # <stamp-list-file> <retention_days> <min_stamps> <deletions-file>
  (
    set -Eeuo pipefail
    stamp_list_file="$1"
    deletions_file="$4"
    REMOTE_PATH='/srv/fixture/remote'
    STAMP="20261018-120000"
    REMOTE_RETENTION_DAYS="$2"
    REMOTE_BUDGET_MIB=2048
    BACKUP_MIN_STAMPS="$3"
    SSH_OPTS=(-o BatchMode=yes)
    REMOTE='fixture@example.invalid'
    log() { printf '%s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    list_remote_stamps() { cat "$stamp_list_file"; }
    # Records age-prune deletions; the budget probe returns nothing so the
    # budget loop exits immediately (kib=0 <= budget).
    ssh() {
      local cmd="$*"
      case "$cmd" in
        *"rm -rf -- "*) printf '%s\n' "${cmd##*rm -rf -- }" >>"$deletions_file" ;;
      esac
      return 0
    }
    date() {
      case "$*" in
        *"0 days ago"*) printf '20261018-120000\n' ;;
        *"7 days ago"*) printf '20261011-120000\n' ;;
        *) printf '20261018-120000\n' ;;
      esac
    }
    eval "$prune_remote_src"
    prune_remote_stamps
  )
}

# --- behavioural: remote retention=0 refuses and deletes nothing -------------
printf '%s\n' 20260901-000000 20260902-000000 20260903-000000 >"$fixture/remote-zero.stamps"
: >"$fixture/remote-zero.deletions"
remote_zero_out="$(run_remote_prune "$fixture/remote-zero.stamps" 0 3 "$fixture/remote-zero.deletions")"
[[ ! -s "$fixture/remote-zero.deletions" ]] || {
  echo 'remote retention=0 deleted a stamp' >&2
  exit 1
}
grep -Fq 'ERROR refusing to prune remote stamps' <<<"$remote_zero_out" || {
  echo 'remote retention=0 did not log a refusal' >&2
  exit 1
}
echo "ok - remote retention=0 refuses to prune and deletes nothing (#519)"

# --- behavioural: remote floor ----------------------------------------------
printf '%s\n' 20260801-000000 20260802-000000 20260803-000000 20260804-000000 20260805-000000 20260806-000000 \
  >"$fixture/remote-floor.stamps"
: >"$fixture/remote-floor.deletions"
remote_floor_out="$(run_remote_prune "$fixture/remote-floor.stamps" 7 3 "$fixture/remote-floor.deletions")"
remote_floor_deleted="$(wc -l <"$fixture/remote-floor.deletions" | tr -d ' ')"
[[ "$remote_floor_deleted" -eq 3 ]] || {
  echo "remote floor not respected: $remote_floor_deleted deletion(s), expected 3" >&2
  exit 1
}
grep -Fq 'retention floor' <<<"$remote_floor_out"
echo "ok - remote age prune keeps at least BACKUP_MIN_STAMPS stamps (#519)"

# --- behavioural: remote genuine prune --------------------------------------
printf '%s\n' 20260801-000000 20260802-000000 20260803-000000 20260804-000000 20261016-000000 20261017-000000 20261018-000000 \
  >"$fixture/remote-genuine.stamps"
: >"$fixture/remote-genuine.deletions"
run_remote_prune "$fixture/remote-genuine.stamps" 7 3 "$fixture/remote-genuine.deletions" >/dev/null
remote_genuine_deleted="$(wc -l <"$fixture/remote-genuine.deletions" | tr -d ' ')"
[[ "$remote_genuine_deleted" -eq 4 ]] || {
  echo "remote genuine prune removed $remote_genuine_deleted stamp(s), expected 4" >&2
  exit 1
}
for s in 20260801-000000 20260802-000000 20260803-000000 20260804-000000; do
  grep -Fq "'/srv/fixture/remote/$s'" "$fixture/remote-genuine.deletions" || {
    echo "remote genuine prune did not remove $s" >&2
    exit 1
  }
done
if grep -Fq '2026101' "$fixture/remote-genuine.deletions"; then
  echo 'remote genuine prune deleted a within-retention stamp' >&2
  exit 1
fi
echo "ok - a genuine remote age prune still removes stamps outside retention (#519)"

# ==============================================================================
# Retention inputs must be validated AND canonicalised (#519)
#
# A leading-zero value like `08` is an octal parse error in bash arithmetic: the
# failing floor comparison evaluates false, so the floor never fires and every
# out-of-retention stamp is deleted. The validator must reject any non-canonical
# decimal, and the values must be canonicalised so arithmetic cannot disagree
# with the validation.
# ==============================================================================
require_src="$(sed -n '/^require_positive_int()/,/^}/p' "$BACKUP")"
[[ -n "$require_src" ]] || {
  echo 'homelab-backup.sh is missing require_positive_int()' >&2
  exit 1
}

# Static contract assertions: inputs validated, one documented floor, no
# hardcoded budget floor, base-10 floor arithmetic, and the one-line helpers.
grep -Fq 'require_positive_int LOCAL_RETENTION_DAYS "$LOCAL_RETENTION_DAYS"' "$BACKUP"
grep -Fq 'require_positive_int REMOTE_RETENTION_DAYS "$REMOTE_RETENTION_DAYS"' "$BACKUP"
grep -Fq 'require_positive_int REMOTE_BUDGET_MIB "$REMOTE_BUDGET_MIB"' "$BACKUP"
grep -Fq 'require_positive_int BACKUP_MIN_STAMPS "$BACKUP_MIN_STAMPS"' "$BACKUP"
grep -Fq 'BACKUP_MIN_STAMPS="${BACKUP_MIN_STAMPS:-3}"' "$BACKUP"
grep -Fq 'require_positive_int BACKUP_MAX_STAMPS "$BACKUP_MAX_STAMPS"' "$BACKUP"
grep -Fq 'BACKUP_MAX_STAMPS="${BACKUP_MAX_STAMPS:-7}"' "$BACKUP"
grep -Fq 'require_positive_int BACKUP_MAX_FAILED_STAMPS "$BACKUP_MAX_FAILED_STAMPS"' "$BACKUP"
grep -Fq 'BACKUP_MAX_FAILED_STAMPS="${BACKUP_MAX_FAILED_STAMPS:-3}"' "$BACKUP"
grep -Fq '10#$BACKUP_MAX_STAMPS >= 10#$BACKUP_MIN_STAMPS' "$BACKUP"
grep -Fq 'BACKUP_MAX_STAMPS' <<<"$prune_local_src"
grep -Fq '10#$BACKUP_MAX_STAMPS' <<<"$prune_local_src"
grep -Fq 'prune_quarantined_stamps' <<<"$prune_local_src"
grep -Fq '[[ "$name" == "$STAMP" ]] && continue' <<<"$prune_local_src"
grep -Fq '^[1-9][0-9]*$' <<<"$require_src"
grep -Fq '10#$value' <<<"$require_src"
grep -Fq 'BACKUP_MIN_STAMPS' <<<"$prune_local_src"
grep -Fq 'BACKUP_MIN_STAMPS' <<<"$prune_remote_src"
# Structural guard: the floor comparisons and the budget arithmetic must be
# explicitly base-10, so a leading-zero value can never be read as octal.
grep -Fq 'remaining <= 10#$BACKUP_MIN_STAMPS' <<<"$prune_local_src"
grep -Fq 'count <= 10#$BACKUP_MIN_STAMPS' <<<"$prune_remote_src"
grep -Fq '10#$REMOTE_BUDGET_MIB * 1024' <<<"$prune_remote_src"
if grep -Fq 'count <= 2' "$BACKUP"; then
  echo 'remote budget loop still hardcodes a floor of 2 instead of BACKUP_MIN_STAMPS' >&2
  exit 1
fi
grep -Fq 'is_stamp_name() { [[ "$1" =~ ^[0-9]{8}-[0-9]{6}$ ]]; }' "$BACKUP"
grep -Fq 'is_complete_stamp_dir() { [[ -s "$1/secrets.tar.age" && -s "$1/SHA256SUMS" ]]; }' "$BACKUP"

run_require() { # <value>  -> prints CANON=<value> on success
  (
    set -Eeuo pipefail
    log() { printf '%s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$require_src"
    require_positive_int TARGET "$1"
    printf 'CANON=%s\n' "$TARGET"
  )
}

# --- validation: canonical decimals accepted, everything else refused --------
v_ok_rc=0
v_ok_out="$(run_require 3)" || v_ok_rc=$?
[[ "$v_ok_rc" -eq 0 && "$v_ok_out" == 'CANON=3' ]] || {
  echo "a plain positive integer was not accepted/canonicalised: rc=$v_ok_rc out='$v_ok_out'" >&2
  exit 1
}
v_2048_out="$(run_require 2048)"
[[ "$v_2048_out" == 'CANON=2048' ]]
for bad in 0 00 08 09 008 018 088 -3 +3 3d 0x10 '' 9999999999; do
  rc=0
  out="$(run_require "$bad" 2>&1)" || rc=$?
  [[ "$rc" -ne 0 ]] || { echo "require_positive_int accepted '$bad'" >&2; exit 1; }
  grep -Fq "(got '$bad')" <<<"$out" || {
    echo "refusal for '$bad' did not name the offending value" >&2
    exit 1
  }
done
echo "ok - retention inputs require a canonical positive decimal and are canonicalised (#519)"

# --- validation refusal happens before the prune, so nothing is deleted ------
run_local_prune_guarded() { # <root> <retention> <min> [max] [max_failed]
  (
    set -Eeuo pipefail
    BACKUP_ROOT="$1/automated"
    FAILED_ROOT="$BACKUP_ROOT/failed"
    STAMP="20261018-120000"
    LOCAL_RETENTION_DAYS="$2"
    BACKUP_MIN_STAMPS="$3"
    BACKUP_MAX_STAMPS="${4:-7}"
    BACKUP_MAX_FAILED_STAMPS="${5:-3}"
    log() { printf '%s\n' "$*"; }
    die() { log "ERROR: $*"; exit 1; }
    eval "$require_src"
    require_positive_int LOCAL_RETENTION_DAYS "$LOCAL_RETENTION_DAYS"
    require_positive_int BACKUP_MIN_STAMPS "$BACKUP_MIN_STAMPS"
    require_positive_int BACKUP_MAX_STAMPS "$BACKUP_MAX_STAMPS"
    require_positive_int BACKUP_MAX_FAILED_STAMPS "$BACKUP_MAX_FAILED_STAMPS"
    date() {
      case "$*" in
        *"3 days ago"*) printf '20261015-120000\n' ;;
        *) printf '20261018-120000\n' ;;
      esac
    }
    eval "$prune_quarantined_src"
    eval "$prune_local_src"
    prune_local_stamps
  )
}

guarded_root="$fixture/guarded-min"
mkdir -p "$guarded_root/automated/failed"
for s in 20260901-000000 20260902-000000 20260903-000000 20260904-000000; do
  make_complete_stamp "$guarded_root/automated/$s"
done
for bad_min in 08 09 008 018 088; do
  set +e
  guarded_out="$(run_local_prune_guarded "$guarded_root" 3 "$bad_min" 2>&1)"
  guarded_rc=$?
  set -e
  [[ "$guarded_rc" -ne 0 ]] || {
    echo "BACKUP_MIN_STAMPS=$bad_min was not refused before the prune" >&2
    exit 1
  }
  grep -Fq "BACKUP_MIN_STAMPS must be a positive decimal integer with no leading zero (got '$bad_min')" <<<"$guarded_out"
  for s in 20260901-000000 20260902-000000 20260903-000000 20260904-000000; do
    [[ -d "$guarded_root/automated/$s" ]] || {
      echo "BACKUP_MIN_STAMPS=$bad_min deleted stamp $s" >&2
      exit 1
    }
  done
done
echo "ok - a leading-zero BACKUP_MIN_STAMPS is refused before the prune and deletes nothing (#519)"

# --- floor is not inert for an accepted value --------------------------------
guarded_ok_root="$fixture/guarded-ok"
mkdir -p "$guarded_ok_root/automated/failed"
for s in 20260801-000000 20260802-000000 20260803-000000 20260804-000000 20260805-000000 20260806-000000; do
  make_complete_stamp "$guarded_ok_root/automated/$s"
done
run_local_prune_guarded "$guarded_ok_root" 3 3 >/dev/null
guarded_ok_remaining=0
for d in "$guarded_ok_root/automated"/*; do
  [[ -d "$d" ]] || continue
  is_stamp_name "$(basename "$d")" || continue
  guarded_ok_remaining=$((guarded_ok_remaining + 1))
done
[[ "$guarded_ok_remaining" -eq 3 ]] || {
  echo "guarded floor not respected for an accepted value: $guarded_ok_remaining remain, expected 3" >&2
  exit 1
}
echo "ok - an accepted BACKUP_MIN_STAMPS still floors the prune at 3 (#519)"

echo 'Backup fail-closed tests passed.'
