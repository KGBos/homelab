# Advisory mutex shared by Core-local mutators. Direct lock owners are
# deploy, rollback, stop, seed-kuma, update (write mode), new (write mode),
# retire (--apply), and serve's mutating actions.
# Reconcile and git-pull rely on nested deploy acquiring this lock; git-pull
# holds it across fetch/reconcile when auto-deploy is enabled. Read-only and
# dry-run paths do not acquire it.
# Core/Linux takes an flock(2) lock on a lock file via fd 9;
# the kernel releases it automatically when the process exits. Where the
# flock binary is missing (macOS dev machines running scripts/test) the
# lock degrades to an atomic mkdir with a PID marker and dead-owner
# stealing, which is enough for local dry-runs and tests.
#
# It never blocks. Exit codes: 0 acquired (or reentrant no-op); 75
# contention (another mutator holds it - waiting may help); 73
# permission/path error (waiting will never help - callers fail fast).
#
# The lock is reentrant within a process tree. A holder exports
# HL_MUTATOR_HELD=1, and nested hl_acquire_mutator_lock calls (e.g.
# homelab-git-pull -> scripts/reconcile -> scripts/deploy) become no-ops
# instead of refusing against the parent's own lock: a fresh flock(2) on a
# reopened fd, or a mkdir against the parent's live PID marker, would
# otherwise deadlock the very auto-deploy the lock is meant to serialize.

# Core's shared lock lives in /srv/homelab/runtime, which the git-pull service
# also uses, so a deploy run by hand serializes with the timer without any
# setting. Elsewhere (dev machines, CI) it falls back to TMPDIR.
HL_CORE_RUNTIME_DIR="${HL_CORE_RUNTIME_DIR:-/srv/homelab/runtime}"

hl_mutator_lock_path() {
  if [[ -n "${HL_MUTATOR_LOCK:-}" ]]; then
    printf '%s\n' "$HL_MUTATOR_LOCK"
  elif [[ -d "$HL_CORE_RUNTIME_DIR" ]]; then
    printf '%s\n' "$HL_CORE_RUNTIME_DIR/hl-mutator.lock"
  else
    printf '%s\n' "${TMPDIR:-/tmp}/hl-mutator.lock"
  fi
}

hl_report_mutator_lock_failure() {
  local rc="$1"
  if [[ "$rc" -eq 75 ]]; then
    printf '%s\n' "Another hl mutator holds $(hl_mutator_lock_path); refusing concurrent mutation." >&2
  fi
  # Code 73 already has a specific permission/path diagnostic from the
  # acquisition function. Preserve it rather than describing it as contention.
}

hl_acquire_mutator_lock() {
  local lock_file lock_dir lock_parent probe pid
  # Reentrant: children of a holder inherit HL_MUTATOR_HELD=1 through the
  # environment and must not attempt to re-acquire.
  if [[ "${HL_MUTATOR_HELD:-0}" == "1" ]]; then
    return 0
  fi
  lock_file="$(hl_mutator_lock_path)"
  if [[ -z "${HL_LOCK_FORCE_FALLBACK:-}" ]] && command -v flock >/dev/null 2>&1; then
    # A failed open is a lock-PATH problem (permissions, read-only dir), not
    # contention: say so explicitly and return 73, since callers report a
    # plain failure as "held by another mutator". Probe with a real append;
    # [[ -w ]] (access(2)) can lie under sandboxed sessions. The probe runs
    # in a subshell: a bare 2>/dev/null does not silence the redirection
    # failure itself, and the raw bash error would print before the clean
    # message below.
    if ! ( : >>"$lock_file" ) 2>/dev/null; then
      printf "%s\n" "hl_mutator_lock: cannot write $lock_file: permission/path error, not lock contention" >&2
      return 73
    fi
    exec 9>"$lock_file" || return 73
    flock -n 9 || return 75
    export HL_MUTATOR_HELD=1
    return 0
  fi
  lock_dir="${lock_file}.d"
  lock_parent="$(dirname "$lock_file")"
  # Without this, a permission error on the parent makes the mkdir retry
  # below spin forever; fail fast with a distinct message instead.
  probe="$lock_parent/.hl-mutator-writetest-$$"
  if ! ( : >"$probe" ) 2>/dev/null; then
    printf "%s\n" "hl_mutator_lock: cannot write to $lock_parent: permission/path error, not lock contention" >&2
    return 73
  fi
  rm -f "$probe"
  # The flock branch probes the lock file itself; do the same here so a
  # read-only lock file fails identically on both mechanisms (macOS has no
  # flock, and scripts/tests/core-local.sh test 7b covers exactly this).
  # Only probe when the file exists: creating it is the mkdir branch's job.
  if [[ -e "$lock_file" ]] && ! ( : >>"$lock_file" ) 2>/dev/null; then
    printf "%s\n" "hl_mutator_lock: cannot write $lock_file: permission/path error, not lock contention" >&2
    return 73
  fi
  until mkdir "$lock_dir" 2>/dev/null; do
    pid="$(cat "$lock_dir/pid" 2>/dev/null || true)"
    if [[ -z "$pid" ]]; then
      sleep 0.05
      pid="$(cat "$lock_dir/pid" 2>/dev/null || true)"
    fi
    if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
      rm -rf "$lock_dir"
      continue
    fi
    return 75
  done
  printf '%s\n' "$$" >"$lock_dir/pid"
  export HL_MUTATOR_HELD=1
  return 0
}
