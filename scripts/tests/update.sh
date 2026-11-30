#!/usr/bin/env bash
# scripts/update deploys exactly the approved commit: it records the pending
# range, fast-forwards Core's checkout to <sha>, reconciles the range and only
# then clears it. It refuses anything else (pull timer active, not on master,
# Core already past it, divergent, dirty, unwritable pending file). Fixture
# repos only; scripts/reconcile, systemctl and sudo are stubs.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fixture="$(mktemp -d)"
trap 'chmod -R u+w "$fixture" 2>/dev/null; rm -rf "$fixture"' EXIT
export HL_MUTATOR_LOCK="${HL_MUTATOR_LOCK:-$fixture/hl-mutator.lock}"
export HL_RUNTIME_ROOT="$fixture/runtime"
mkdir -p "$HL_RUNTIME_ROOT"
pending="$HL_RUNTIME_ROOT/git-pull-reconcile-pending"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
g() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=master "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

bash -n "$ROOT/scripts/update"

# Stubs: the timer state is a file; sudo always fails (no privilege in tests).
mkdir -p "$fixture/bin"
cat >"$fixture/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == "is-active --quiet homelab-git-pull.timer" && -e "$TIMER_ACTIVE" ]]
EOF
printf '#!/usr/bin/env bash\nexit 1\n' >"$fixture/bin/sudo"
chmod +x "$fixture/bin/systemctl" "$fixture/bin/sudo"
export PATH="$fixture/bin:$PATH" HL_SYSTEMCTL="$fixture/bin/systemctl"
export TIMER_ACTIVE="$fixture/timer-active"

# origin with four commits; the update script and a reconcile stub live in all.
seed="$fixture/seed"
mkdir -p "$seed/scripts/lib" "$seed/apps/alpha"
cp "$ROOT/scripts/update" "$seed/scripts/update"
cp "$ROOT/scripts/lib/lock.sh" "$ROOT/scripts/lib/core-apps.sh" "$seed/scripts/lib/"
cat >"$seed/scripts/reconcile" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RECONCILE_LOG"
exit "${RECONCILE_RC:-0}"
EOF
chmod +x "$seed/scripts/update" "$seed/scripts/reconcile"
c=()
for n in 1 2 3 4; do
  echo "v$n" >"$seed/apps/alpha/compose.yaml"
  if [[ "$n" -eq 1 ]]; then g -C "$seed" init -q; fi
  g -C "$seed" add -A && g -C "$seed" commit -qm "c$n"
  c[n]="$(g -C "$seed" rev-parse HEAD)"
done
g clone -q --bare "$seed" "$fixture/origin.git"

core="$fixture/core"
g clone -q "$fixture/origin.git" "$core"
g -C "$core" reset -q --hard "${c[1]}"
export RECONCILE_LOG="$fixture/reconcile.log"
: >"$RECONCILE_LOG"
run() { "$core/scripts/update" "$@" >"$fixture/out" 2>&1; }
head_is() { [[ "$(g -C "$core" rev-parse HEAD)" == "$1" ]]; }
last_reconcile() { tail -1 "$RECONCILE_LOG"; }

# Usage: bad sha and wrong arity exit 2.
rc=0; run abc || rc=$?; [[ "$rc" -eq 2 ]] || fail "short sha: exit $rc"
rc=0; run "${c[2]}" "${c[1]}" extra || rc=$?; [[ "$rc" -eq 2 ]] || fail "three args: exit $rc"

# The pull timer still active: refuse before touching anything.
touch "$TIMER_ACTIVE"
rc=0; run "${c[2]}" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "timer is active" "$fixture/out" || fail "active timer accepted: $(cat "$fixture/out")"
head_is "${c[1]}" || fail "active timer moved HEAD"
rm -f "$TIMER_ACTIVE"

# A commit not on origin/master is refused before touching the checkout.
stray="$(g -C "$core" commit-tree "${c[1]}^{tree}" -m stray)"
rc=0; run "$stray" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "not on origin/master" "$fixture/out" || fail "stray commit accepted: $(cat "$fixture/out")"
head_is "${c[1]}" || fail "stray commit moved HEAD"

# An unwritable pending file refuses before HEAD moves.
chmod a-w "$HL_RUNTIME_ROOT"
rc=0; run "${c[2]}" || rc=$?
chmod u+w "$HL_RUNTIME_ROOT"
[[ "$rc" -eq 1 ]] && grep -q "cannot record the pending range" "$fixture/out" || fail "unwritable pending accepted: $(cat "$fixture/out")"
head_is "${c[1]}" || fail "unwritable pending moved HEAD"

# First deploy, reconcile fails (review P1): HEAD at c2, range c1..c2 kept.
rc=0; RECONCILE_RC=1 run "${c[2]}" || rc=$?
[[ "$rc" -ne 0 ]] || fail "failed reconcile reported success"
head_is "${c[2]}" || fail "HEAD not at c2 after failed reconcile"
[[ "$(cat "$pending")" == "${c[1]} ${c[2]}" ]] || fail "pending not kept: $(cat "$pending" 2>&1)"

# Retry at the same commit reconciles c1..c2 again, then clears the range.
run "${c[2]}" || fail "retry: $(cat "$fixture/out")"
[[ "$(last_reconcile)" == "--auto --from ${c[1]} --to ${c[2]}" ]] || fail "retry args: $(last_reconcile)"
[[ ! -e "$pending" ]] || fail "pending not cleared after success"

# Already at c2 with nothing pending: require a known baseline.
rc=0; run "${c[2]}" || rc=$?
[[ "$rc" -eq 1 ]] || fail "unknown baseline reported success"
grep -q "deployment baseline" "$fixture/out" || fail "unknown baseline diagnostic missing"

# Setup may have put the checkout at the target before any apps deployed.
: >"$RECONCILE_LOG"
run "${c[2]}" "${c[1]}" || fail "bootstrap deploy: $(cat "$fixture/out")"
[[ "$(cat "$RECONCILE_LOG")" == "--auto --from ${c[1]} --to ${c[2]}" ]] || fail "bootstrap skipped reconcile"

# A baseline matching the target is a confirmed no-op.
lines="$(wc -l <"$RECONCILE_LOG")"
run "${c[2]}" "${c[2]}" || fail "no-op: $(cat "$fixture/out")"
grep -q "nothing to deploy" "$fixture/out" || fail "no-op message missing"
[[ "$(wc -l <"$RECONCILE_LOG")" -eq "$lines" ]] || fail "no-op ran reconcile"

# Failed c2..c3, then approving c4: the unreconciled range folds in (c2..c4).
rc=0; RECONCILE_RC=1 run "${c[3]}" || rc=$?
[[ "$rc" -ne 0 ]] || fail "failed reconcile to c3 reported success"
run "${c[4]}" || fail "update to c4: $(cat "$fixture/out")"
head_is "${c[4]}" || fail "HEAD not at c4"
[[ "$(last_reconcile)" == "--auto --from ${c[2]} --to ${c[4]}" ]] || fail "folded range: $(last_reconcile)"
[[ ! -e "$pending" ]] || fail "pending not cleared after c4"

# Core already past the approved commit: refuse, HEAD unchanged.
rc=0; run "${c[3]}" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "already past" "$fixture/out" || fail "older commit accepted: $(cat "$fixture/out")"
head_is "${c[4]}" || fail "older commit moved HEAD"

# Recover if the interruption happened after writing the marker but before
# the fast-forward. Only a target covering that range can resume it.
g -C "$core" reset -q --hard "${c[2]}"
printf '%s %s\n' "${c[1]}" "${c[3]}" >"$pending"
rc=0; run "${c[2]}" || rc=$?
[[ "$rc" -eq 1 ]] || fail "target earlier than pending target accepted"
grep -q "cannot recover the pending reconcile range" "$fixture/out" || fail "pending-range diagnostic missing"
head_is "${c[2]}" || fail "mismatched pending moved HEAD"
run "${c[3]}" || fail "retry after interruption: $(cat "$fixture/out")"
head_is "${c[3]}" || fail "interrupted retry did not move HEAD"
[[ "$(last_reconcile)" == "--auto --from ${c[1]} --to ${c[3]}" ]] || fail "interrupted retry range: $(last_reconcile)"
[[ ! -e "$pending" ]] || fail "interrupted retry did not clear pending range"

# A pending range the timer left at cutover is picked up (c1..c2 -> c1..c3).
g -C "$core" reset -q --hard "${c[2]}"
printf '%s %s\n' "${c[1]}" "${c[2]}" >"$pending"
run "${c[3]}" "${c[2]}" || fail "timer pending: $(cat "$fixture/out")"
[[ "$(last_reconcile)" == "--auto --from ${c[1]} --to ${c[3]}" ]] || fail "timer pending range: $(last_reconcile)"

# A dirty checkout is refused and left as it was.
g -C "$core" reset -q --hard "${c[2]}"
echo local >"$core/apps/alpha/compose.yaml"
rc=0; run "${c[3]}" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "local changes" "$fixture/out" || fail "dirty checkout accepted: $(cat "$fixture/out")"
head_is "${c[2]}" || fail "dirty checkout moved HEAD"
g -C "$core" checkout -q -- apps/alpha/compose.yaml

# A divergent local commit is refused.
echo diverged >"$core/apps/alpha/compose.yaml"; g -C "$core" commit -qam local
rc=0; run "${c[3]}" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "not on master's history" "$fixture/out" || fail "divergent checkout accepted: $(cat "$fixture/out")"

# A held mutator lock is contention (75), not a failure.
g -C "$core" reset -q --hard "${c[2]}"
if command -v flock >/dev/null 2>&1; then
  exec 8>"$HL_MUTATOR_LOCK"; flock -n 8
  rc=0; run "${c[3]}" || rc=$?
  exec 8>&-
  [[ "$rc" -eq 75 ]] || fail "held lock: exit $rc"
fi

echo "update: ok"
