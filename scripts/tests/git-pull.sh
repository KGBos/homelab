#!/usr/bin/env bash
# homelab-git-pull follows master, runs nothing from the checkout, and refuses
# dirty, diverged and unwritable trees.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "git-pull: $*" >&2; cat "$TMP/log" >&2; exit 1; }

export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.com
git config --global init.defaultBranch master
git init -q --bare "$TMP/origin"
git clone -q "$TMP/origin" "$TMP/dev" 2>/dev/null
merge() { git -C "$TMP/dev" commit -q --allow-empty -m "$1"; git -C "$TMP/dev" push -q origin master; }
merge seed
git clone -q "$TMP/origin" "$TMP/core"

# Core's old override still sets this variable until Ansible removes it.
tick() { # <expected exit code>
  local rc=0
  HL_AUTO_DEPLOY=1 HL_GIT_PULL_REPO="$TMP/core" HL_GIT_PULL_MAX_DIRTY_SKIPS=2 \
    "$ROOT/hosts/core/systemd/homelab-git-pull" >"$TMP/log" 2>&1 || rc=$?
  [[ "$rc" -eq "$1" ]] || fail "exit $rc, expected $1"
}
head_of() { git -C "$TMP/$1" rev-parse HEAD; }
in_sync() { [[ "$(head_of core)" == "$(head_of dev)" ]]; }

tick 0
[[ ! -s "$TMP/log" ]] || fail "not quiet when up to date"

# A merge that brings executables must not run them.
mkdir "$TMP/dev/scripts"
printf '#!/bin/sh\ntouch "%s/ran"\n' "$TMP" | tee "$TMP/dev/scripts/reconcile" >"$TMP/dev/scripts/deploy"
chmod +x "$TMP/dev/scripts/"*
git -C "$TMP/dev" add scripts
merge scripts
tick 0
in_sync || fail "did not follow master"
[[ ! -e "$TMP/ran" ]] || fail "ran a script from the checkout"

# Edits on Core block the pull, then page; they are never overwritten.
merge two
echo edit >"$TMP/core/edit"
tick 0
grep -q 'tick 1/2' "$TMP/log" || fail "no skip notice"
tick 1
grep -q CRITICAL "$TMP/log" || fail "no page after repeated skips"
[[ "$(cat "$TMP/core/edit")" == edit ]] || fail "touched an edit"
rm "$TMP/core/edit"
tick 0
in_sync || fail "did not resume after the edit was removed"
merge three
echo edit >"$TMP/core/edit"
tick 0
grep -q 'tick 1/2' "$TMP/log" || fail "the count did not restart"
rm "$TMP/core/edit"
tick 0

git -C "$TMP/core" switch -qc other
merge four
tick 0
! in_sync || fail "pulled onto another branch"
git -C "$TMP/core" switch -q master
tick 0

# Local commits alone are left as they are; diverged histories fail.
git -C "$TMP/core" commit -q --allow-empty -m local
before="$(head_of core)"
tick 0
merge five
tick 1
[[ "$(head_of core)" == "$before" ]] || fail "changed a diverged checkout"
git -C "$TMP/core" reset -q --hard origin/master

touch "$TMP/core/locked"
chmod 400 "$TMP/core/locked"
tick 1
grep -q 'unwritable files' "$TMP/log" || fail "failed for another reason"
python3 -I "$ROOT/scripts/tests/core-release.py"
echo "git-pull tests passed"
