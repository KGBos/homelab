#!/usr/bin/env bash
# scripts/update deploys exactly the approved commit: it fast-forwards Core's
# checkout to <sha> and reconciles <from>..<sha>, and refuses anything else
# (not on master, Core already past it, divergent, dirty). Fixture repos only;
# scripts/reconcile is a stub that records its arguments.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
export HL_MUTATOR_LOCK="${HL_MUTATOR_LOCK:-$fixture/hl-mutator.lock}"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
g() { git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=master "$@"; }

bash -n "$ROOT/scripts/update"
fail() { echo "FAIL: $*" >&2; exit 1; }

# origin with three commits; the update script and a reconcile stub live in all.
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
echo v1 >"$seed/apps/alpha/compose.yaml"
g -C "$seed" init -q
g -C "$seed" add -A && g -C "$seed" commit -qm c1
c1="$(g -C "$seed" rev-parse HEAD)"
echo v2 >"$seed/apps/alpha/compose.yaml"; g -C "$seed" commit -qam c2
c2="$(g -C "$seed" rev-parse HEAD)"
echo v3 >"$seed/apps/alpha/compose.yaml"; g -C "$seed" commit -qam c3
c3="$(g -C "$seed" rev-parse HEAD)"
g clone -q --bare "$seed" "$fixture/origin.git"

core="$fixture/core"
g clone -q "$fixture/origin.git" "$core"
g -C "$core" reset -q --hard "$c1"
export RECONCILE_LOG="$fixture/reconcile.log"
: >"$RECONCILE_LOG"
run() { "$core/scripts/update" "$@" >"$fixture/out" 2>&1; }

# Usage: bad sha and wrong arity exit 2.
rc=0; run abc || rc=$?; [[ "$rc" -eq 2 ]] || fail "short sha: exit $rc"
rc=0; run "$c2" "$c1" extra || rc=$?; [[ "$rc" -eq 2 ]] || fail "three args: exit $rc"

# A commit not on origin/master is refused before touching the checkout.
stray="$(g -C "$core" commit-tree "$c1^{tree}" -m stray)"
rc=0; run "$stray" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "not on origin/master" "$fixture/out" || fail "stray commit accepted: $(cat "$fixture/out")"
[[ "$(g -C "$core" rev-parse HEAD)" == "$c1" ]] || fail "stray commit moved HEAD"

# Approving c2 deploys c2, not the newer c3, and reconciles c1..c2.
run "$c2" "$c1" || fail "update to c2: $(cat "$fixture/out")"
[[ "$(g -C "$core" rev-parse HEAD)" == "$c2" ]] || fail "HEAD not at c2"
[[ "$(tail -1 "$RECONCILE_LOG")" == "--auto --from $c1 --to $c2" ]] || fail "reconcile args: $(tail -1 "$RECONCILE_LOG")"

# Already at c2 with the last deploy at c1 (a failed reconcile): retry the range.
run "$c2" "$c1" || fail "retry at c2: $(cat "$fixture/out")"
[[ "$(tail -1 "$RECONCILE_LOG")" == "--auto --from $c1 --to $c2" ]] || fail "retry did not reconcile"

# Already at c2 and recorded as deployed: nothing to do, no reconcile.
lines="$(wc -l <"$RECONCILE_LOG")"
run "$c2" "$c2" || fail "no-op at c2: $(cat "$fixture/out")"
grep -q "nothing to deploy" "$fixture/out" || fail "no-op message missing"
[[ "$(wc -l <"$RECONCILE_LOG")" -eq "$lines" ]] || fail "no-op ran reconcile"

# A failing reconcile fails the update.
rc=0; RECONCILE_RC=1 run "$c3" "$c2" || rc=$?
[[ "$rc" -eq 1 ]] || fail "reconcile failure not propagated: exit $rc"

# Core already past the approved commit (timer pulled ahead): refuse.
rc=0; run "$c2" "$c1" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "already past" "$fixture/out" || fail "older commit accepted: $(cat "$fixture/out")"
[[ "$(g -C "$core" rev-parse HEAD)" == "$c3" ]] || fail "older commit moved HEAD"

# A dirty checkout is refused and left as it was.
g -C "$core" reset -q --hard "$c2"
echo local >"$core/apps/alpha/compose.yaml"
rc=0; run "$c3" "$c2" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "local changes" "$fixture/out" || fail "dirty checkout accepted: $(cat "$fixture/out")"
[[ "$(g -C "$core" rev-parse HEAD)" == "$c2" ]] || fail "dirty checkout moved HEAD"
g -C "$core" checkout -q -- apps/alpha/compose.yaml

# A divergent local commit is refused.
echo diverged >"$core/apps/alpha/compose.yaml"; g -C "$core" commit -qam local
rc=0; run "$c3" "$c2" || rc=$?
[[ "$rc" -eq 1 ]] && grep -q "not on master's history" "$fixture/out" || fail "divergent checkout accepted: $(cat "$fixture/out")"

# A held mutator lock is contention (75), not a failure.
g -C "$core" reset -q --hard "$c2"
if command -v flock >/dev/null 2>&1; then
  exec 8>"$HL_MUTATOR_LOCK"; flock -n 8
  rc=0; run "$c3" "$c2" || rc=$?
  exec 8>&-
  [[ "$rc" -eq 75 ]] || fail "held lock: exit $rc"
fi

echo "update: ok"
