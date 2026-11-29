# Complete-stamp contract (issue #527).
#
# backups/required-artifacts.txt is the repository-owned list of artifacts every
# finished stamp must hold. verify-backup.sh and scripts/deploy both call
# stamp_contract_has_required_artifacts so reuse cannot invent a weaker
# completeness check than verify-backup.
#
# Test helpers below materialize those artifacts so a fixture that is meant to
# verify is not rejected by the independent contract check for the wrong reason.
#
# Usage in a suite:
#
#   ROOT=<repo root>
#   source "$ROOT/scripts/lib/stamp-contract.sh"
#   STAMP_CONTRACT_REPO="$(stamp_contract_build_bundle "$fixture")"
#   export INFRA_ROOT="$STAMP_CONTRACT_REPO"   # verify-backup's git bundle check
#   stamp_contract_materialize "$ROOT" "$fixture" "$stamp_dir"
#
# The artifact set is read from backups/required-artifacts.txt, not duplicated
# here, so the helper follows the contract instead of drifting from it. Content
# is chosen by artifact kind: a real (tiny) tar for *.tar.gz, a verifiable git
# bundle for *.bundle, and placeholder text for dumps/manifest/checksums, which
# the suites stub pg_restore and re-seal SHA256SUMS around.

stamp_contract_file() { printf '%s\n' "$1/backups/required-artifacts.txt"; }

# Print the newest timestamped stamp with a secrets archive across the given
# roots. Inspect only direct child directories so quarantined stamps are skipped.
# Restore and verify perform their own checks after selecting a candidate.
stamp_contract_latest_recovery_candidate() {
  local root name
  for root in "$@"; do
    [[ -n "$root" && -d "$root" ]] || continue
    find "$root" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; 2>/dev/null \
      | grep -E '^[0-9]{8}-[0-9]{6}$' \
      | while IFS= read -r name; do
          [[ -f "$root/$name/secrets.tar.age" ]] || continue
          printf '%s\t%s\n' "$name" "$root/$name"
        done
  done | sort | tail -1 | cut -f2-
}

# Same unsafe-path rule verify-backup.sh uses for contract and manifest entries.
stamp_contract_is_unsafe_relative_path() {
  case "$1" in
    ''|/*|..|../*|*/../*|*/..) return 0 ;;
    *) return 1 ;;
  esac
}

# stamp_contract_collect_missing_artifacts <stamp-dir> <contract-file>
#
# Read-only. Fills STAMP_CONTRACT_MISSING with every non-comment path in
# required-artifacts.txt that is absent or empty in the stamp, and
# STAMP_CONTRACT_REQUIRED_COUNT with the number of paths checked. Returns 0
# only when the whole contract is present and non-empty. Unsafe paths, an
# unreadable contract or an empty contract print the same errors as
# stamp_contract_has_required_artifacts and return 1.
stamp_contract_collect_missing_artifacts() {
  local stamp_dir="$1" contract="$2" required_artifact
  STAMP_CONTRACT_MISSING=()
  STAMP_CONTRACT_REQUIRED_COUNT=0
  [[ -n "$stamp_dir" && -n "$contract" ]] || return 1
  [[ -r "$contract" ]] || {
    echo "Missing contract-required-artifacts file: $contract" >&2
    return 1
  }
  while IFS= read -r required_artifact || [[ -n "$required_artifact" ]]; do
    required_artifact="${required_artifact#"${required_artifact%%[![:space:]]*}"}"
    required_artifact="${required_artifact%"${required_artifact##*[![:space:]]}"}"
    [[ -z "$required_artifact" || "$required_artifact" == '#'* ]] && continue
    if stamp_contract_is_unsafe_relative_path "$required_artifact"; then
      echo "Unsafe path in $contract: $required_artifact" >&2
      return 1
    fi
    [[ -s "$stamp_dir/$required_artifact" ]] || STAMP_CONTRACT_MISSING+=("$required_artifact")
    STAMP_CONTRACT_REQUIRED_COUNT=$((STAMP_CONTRACT_REQUIRED_COUNT + 1))
  done <"$contract"
  (( STAMP_CONTRACT_REQUIRED_COUNT > 0 )) || {
    echo "Contract-required-artifacts file lists no artifacts: $contract" >&2
    return 1
  }
  (( ${#STAMP_CONTRACT_MISSING[@]} == 0 ))
}

# stamp_contract_has_required_artifacts <stamp-dir> <contract-file>
#
# Read-only: every non-comment path in required-artifacts.txt must exist and be
# non-empty in the stamp (`[[ -s ]]`). Sets STAMP_CONTRACT_REQUIRED_COUNT to the
# number of artifacts checked. Errors go to stderr with the same wording
# verify-backup.sh used when this check lived inline.
stamp_contract_has_required_artifacts() {
  local missing
  stamp_contract_collect_missing_artifacts "$1" "$2" || {
    for missing in ${STAMP_CONTRACT_MISSING[@]+"${STAMP_CONTRACT_MISSING[@]}"}; do
      echo "Backup stamp is missing a contract-required artifact: $missing (required by backups/required-artifacts.txt, independent of MANIFEST.txt)" >&2
    done
    return 1
  }
}

# stamp_contract_build_bundle <fixture-dir>: build a throwaway git repo and a
# bundle from it; echoes the repo path (assign it to INFRA_ROOT).
stamp_contract_build_bundle() {
  local fixture="$1"
  # Separate statement: in `local a="$1" b="$a/..."` bash expands both
  # right-hand sides in the caller's scope, so `b` would not see this `a`.
  local repo="$fixture/stamp-contract-repo"
  rm -rf "$repo"
  mkdir -p "$repo"
  git -C "$repo" init -q
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" config user.name fixture
  printf 'fixture\n' >"$repo/README"
  git -C "$repo" add README
  git -C "$repo" commit -qm fixture
  git -C "$repo" bundle create "$fixture/stamp-contract.bundle" --all >/dev/null 2>&1
  printf '%s\n' "$repo"
}

# stamp_contract_materialize <repo-root> <fixture-dir> <stamp-dir>
stamp_contract_materialize() {
  local root="$1" fixture="$2" dir="$3"
  local contract entry tarpack="$fixture/stamp-contract-tarpack"
  contract="$(stamp_contract_file "$root")"
  mkdir -p "$tarpack" "$dir"
  printf 'fixture\n' >"$tarpack/member"
  while IFS= read -r entry || [[ -n "$entry" ]]; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ -z "$entry" || "$entry" == '#'* ]] && continue
    mkdir -p "$(dirname "$dir/$entry")"
    case "$entry" in
      *.bundle) cp "$fixture/stamp-contract.bundle" "$dir/$entry" ;;
      *.tar.gz) tar -czf "$dir/$entry" -C "$tarpack" member ;;
      *.image) printf 'postgres:18-alpine\n' >"$dir/$entry" ;;
      *.dump) printf 'postgres dump fixture\n' >"$dir/$entry" ;;
      *.json) printf '{}\n' >"$dir/$entry" ;;
      *) printf 'fixture\n' >"$dir/$entry" ;;
    esac
    # The backup chmods every stamp file to 0600; verify-backup enforces 0600 on
    # every .tar.gz, so a materialized archive must match.
    chmod 0600 "$dir/$entry"
  done <"$contract"
}
