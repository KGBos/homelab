#!/usr/bin/env bash
# Every tracked Core unit's `Environment=` lines must parse to the assignments
# their author intended, and the Btrfs scrub set must stay self-consistent.
#
# Why this suite exists: `btrfs-scrub-failure@.service` carried
#
#   Environment=SMARTD_MESSAGE=CRITICAL: BTRFS scrub detected checksum or I/O
#   errors on /srv/%I! Run 'sudo btrfs scrub status /srv/%I' to inspect.
#
# unquoted. systemd splits an unquoted value on whitespace, so `SMARTD_MESSAGE`
# was exactly `CRITICAL:` and every following word was discarded as an invalid
# assignment (visible as `systemd-analyze verify` warnings, silent at runtime).
# The alert fired, paged, and said `Message: CRITICAL:` with no device, no
# symptom and no remedy. `scripts/smartd-notify.sh` then forwarded that value
# verbatim to the log, the journal, `wall` and ntfy, so nothing downstream
# could recover the text.
#
# The suite parses the unit files the way systemd does rather than grepping for
# a phrase: the key is stripped before the `=`, so `Environment =` is the same
# key as `Environment=`; whitespace separates assignments; single and double
# quotes group one assignment; a backslash starts a C escape, and an escape
# systemd does not recognise makes it drop the assignment; and the value is
# specifier-expanded, so a bare `%` drops it as well. Any unit that
# reintroduces a value systemd would split, mis-escape or discard fails here.
# Negative controls below prove each check can actually fail.
#
# Reads only the repository: no live hosts, no systemd, no network.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SYSTEMD_DIR="$ROOT/hosts/core/systemd"
NOTIFIER_BASENAME=smartd-notify.sh

fail() { echo "systemd-units: $*" >&2; exit 1; }

[[ -d "$SYSTEMD_DIR" ]] || fail "missing unit directory: hosts/core/systemd"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# systemd's Environment= parser, reduced to what a unit file can express:
# whitespace in an unquoted run separates assignments, '...' and "..." group
# one assignment, and a backslash starts a C escape. A token with no `=` is an
# assignment systemd rejects and ignores - exactly the truncation that made the
# scrub alert mute - and so is a token whose escape or specifier systemd cannot
# resolve.
cat >"$tmp/parse.py" <<'PY'
import re
import sys

NAME_CHARS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
OCTAL_CHARS = set("01234567")
HEX_CHARS = set("0123456789abcdefABCDEF")
# Specifiers systemd expands in a unit value. `%%` is a literal percent; every
# other `%X` must name one of these, or the assignment is discarded.
SPECIFIER_CHARS = set("aAbBCdDEfFgGhHiIjJkKlLmMnNoOpPqQrRsStTuUvVwWxXyYzZ")
SIMPLE_ESCAPES = {
    "\\": "\\",
    '"': '"',
    "'": "'",
    "a": "\a",
    "b": "\b",
    "f": "\f",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\v",
}


def logical_lines(path):
    """Yield (lineno, text) with unit-file backslash continuations joined."""
    with open(path, encoding="utf-8", errors="replace") as handle:
        pending, start = "", 0
        for number, raw in enumerate(handle, 1):
            line = raw.rstrip("\n")
            if not pending:
                start = number
            stripped = line.rstrip()
            trailing = len(stripped) - len(stripped.rstrip("\\"))
            if trailing % 2 == 1:
                pending += stripped[:-1]
                continue
            yield start, pending + line
            pending = ""
        if pending:
            yield start, pending


def decode_escape(value, index):
    """Decode the C escape starting at value[index] == '\\'.

    Returns (decoded, next_index, None) on success, or
    (None, next_index, reason) for an escape systemd rejects. systemd parses
    these with EXTRACT_CUNESCAPE, which fails the whole assignment on an
    unknown escape rather than keeping the backslash literally.
    """
    if index + 1 >= len(value):
        return None, index + 1, "a trailing backslash"
    char = value[index + 1]
    if char in SIMPLE_ESCAPES:
        return SIMPLE_ESCAPES[char], index + 2, None
    if char in OCTAL_CHARS:
        digits, position = "", index + 1
        while position < len(value) and len(digits) < 3 and value[position] in OCTAL_CHARS:
            digits += value[position]
            position += 1
        if int(digits, 8) > 255:
            return None, position, "octal escape out of range: \\" + digits
        return chr(int(digits, 8)), position, None
    if char in "xX":
        digits, position = "", index + 2
        while position < len(value) and len(digits) < 2 and value[position] in HEX_CHARS:
            digits += value[position]
            position += 1
        if not digits:
            return None, position, "\\x without a hex digit"
        return chr(int(digits, 16)), position, None
    return None, index + 2, "invalid escape: \\" + char


def specifier_problems(name, parsed):
    """Report every `%` that systemd's expansion cannot resolve.

    systemd expands specifiers in the value before it installs the assignment,
    so a bare `%` or an unknown `%X` fails the expansion and the assignment is
    dropped - the same silent loss as an unquoted value. `%%` is a literal and
    is left as written here; this only judges validity, never the expansion.
    """
    problems, index = [], 0
    while index < len(parsed):
        if parsed[index] != "%":
            index += 1
            continue
        if index + 1 >= len(parsed):
            problems.append(f"{name}: a trailing '%' is not a specifier, so systemd drops the assignment")
            break
        following = parsed[index + 1]
        if following in SPECIFIER_CHARS or following == "%":
            index += 2
            continue
        problems.append(f"{name}: '%{following}' is not a specifier, so systemd drops the assignment")
        index += 2
    return problems


def split_assignments(value):
    """Split an Environment= value into assignments the way systemd does.

    Returns (assignments, problems). An assignment is (name, value); a problem
    is text naming what systemd would reject, which loses that assignment.
    """
    assignments, problems = [], []
    token, quote, index = "", None, 0

    def flush():
        nonlocal token
        if not token:
            return
        name, sep, rest = token.partition("=")
        if not sep or not name or any(c not in NAME_CHARS for c in name) or name[0].isdigit():
            problems.append("`" + token + "` is not an assignment systemd accepts")
        else:
            assignments.append((name, rest))
        token = ""

    while index < len(value):
        char = value[index]
        # Single quotes are literal in systemd's extract_first_word: a backslash
        # inside them stays a backslash. Outside them it starts a C escape.
        if char == "\\" and quote != "'":
            decoded, next_index, reason = decode_escape(value, index)
            if reason is not None:
                problems.append("an escape systemd rejects (" + reason + ") in: " + value.strip())
                index = next_index
                continue
            token += decoded
            index = next_index
            continue
        if quote:
            if char == quote:
                quote = None
            else:
                token += char
            index += 1
            continue
        if char in ("'", '"'):
            quote = char
            index += 1
            continue
        if char.isspace():
            flush()
            index += 1
            continue
        token += char
        index += 1
    if quote:
        problems.append("unbalanced quote in: " + value.strip())
        return assignments, problems
    flush()
    return assignments, problems


def environment_lines(path):
    """Yield (lineno, value) for every Environment= line.

    systemd strips the key before comparing it, so `Environment =...` is the
    same setting as `Environment=...`; matching only the literal prefix would
    skip a spaced line and let a truncated value through unseen.
    """
    for number, line in logical_lines(path):
        stripped = line.lstrip()
        if not stripped or stripped[0] in "#;":
            continue
        match = re.match(r"Environment\s*=\s*", stripped)
        if not match:
            continue
        yield number, stripped[match.end():]


def cmd_check(directory):
    import os

    files = []
    for base, _, names in os.walk(directory):
        for name in names:
            if name.endswith((".service", ".timer", ".socket", ".conf")):
                files.append(os.path.join(base, name))
    files.sort()
    if not files:
        print(f"{directory}: no unit files found", file=sys.stderr)
        return 1
    status = 0
    for path in files:
        for number, value in environment_lines(path):
            if not value.strip():
                continue
            assignments, problems = split_assignments(value)
            for problem in problems:
                print(
                    f"{os.path.relpath(path)}:{number}: invalid environment "
                    f"assignment, systemd ignores it: {problem}",
                    file=sys.stderr,
                )
                status = 1
            for name, parsed in assignments:
                for problem in specifier_problems(name, parsed):
                    print(
                        f"{os.path.relpath(path)}:{number}: invalid environment "
                        f"assignment, systemd ignores it: {problem}",
                        file=sys.stderr,
                    )
                    status = 1
    return status


def cmd_dump(path):
    for _, value in environment_lines(path):
        assignments, problems = split_assignments(value)
        for name, parsed in assignments:
            problems.extend(specifier_problems(name, parsed))
        if problems:
            print("PARSE-FAILED: " + "; ".join(problems))
            return 1
        for name, parsed in assignments:
            print(f"{name}={parsed}")
    return 0


if sys.argv[1] == "check":
    sys.exit(cmd_check(sys.argv[2]))
if sys.argv[1] == "dump":
    sys.exit(cmd_dump(sys.argv[2]))
print(f"unknown mode {sys.argv[1]}", file=sys.stderr)
sys.exit(2)
PY

# unit_section_value <file> <section> <key>: the first value in that section.
unit_section_value() {
  awk -v section="$2" -v key="$3" '
    BEGIN { in_section = 0 }
    /^[[:space:]]*\[/ {
      name = $0
      sub(/^[[:space:]]*\[/, "", name)
      sub(/\][[:space:]]*$/, "", name)
      in_section = (name == section)
      next
    }
    in_section && index($0, key "=") == 1 { print substr($0, length(key) + 2); exit }
  ' "$1"
}

# env_check <unit-dir>: every Environment= line must parse into assignments
# systemd accepts. This is the assertion the original unquoted line fails.
env_check() {
  python3 "$tmp/parse.py" check "$1"
}

# expect_env_rejected <dir> <label> <needle>: env_check must fail on that tree
# and say why, so a check that silently stops looking cannot pass as green.
expect_env_rejected() {
  local dir="$1" label="$2" needle="$3" output rc
  set +e
  output="$(env_check "$dir" 2>&1)"
  rc=$?
  set -e
  (( rc != 0 )) || fail "$label was accepted; the parser does not bite"
  grep -Fq "$needle" <<<"$output" || \
    fail "$label must be reported as '$needle': $output"
}

# expect_env_accepted <dir> <label>: the control fixture must stay valid, so a
# negative control cannot pass merely because the parser rejects everything.
expect_env_accepted() {
  local dir="$1" label="$2" output rc
  set +e
  output="$(env_check "$dir" 2>&1)"
  rc=$?
  set -e
  (( rc == 0 )) || fail "$label was rejected: $output"
}

# scrub_refs <root>: the scrub template, its failure handler, the handler's
# notifier and the timers must reference files that exist in the same tree.
scrub_refs() {
  local root="$1"
  local unitdir="$root/hosts/core/systemd"
  local scrub="$unitdir/btrfs-scrub@.service"
  local failure="$unitdir/btrfs-scrub-failure@.service"
  local onfailure execstart notifier timer unit instances

  [[ -f "$scrub" ]] || fail "missing tracked unit: hosts/core/systemd/btrfs-scrub@.service"
  [[ -f "$failure" ]] || fail "missing tracked unit: hosts/core/systemd/btrfs-scrub-failure@.service"

  onfailure="$(unit_section_value "$scrub" Unit OnFailure)"
  [[ "$onfailure" == 'btrfs-scrub-failure@%i.service' ]] || \
    fail "btrfs-scrub@.service must pass the scrub instance to its failure handler (got '${onfailure:-none}')"
  [[ -f "$unitdir/${onfailure%@%i.service}@.service" ]] || \
    fail "btrfs-scrub@.service OnFailure target ${onfailure} has no tracked template"

  execstart="$(unit_section_value "$failure" Service ExecStart)"
  [[ -n "$execstart" ]] || fail "btrfs-scrub-failure@.service must define ExecStart"
  [[ "$execstart" == /usr/local/bin/"$NOTIFIER_BASENAME" ]] || \
    fail "btrfs-scrub-failure@.service must run /usr/local/bin/$NOTIFIER_BASENAME (got '$execstart')"
  notifier="$root/scripts/$NOTIFIER_BASENAME"
  [[ -f "$notifier" ]] || \
    fail "missing tracked notifier source: scripts/$NOTIFIER_BASENAME (the unit runs an installed copy of it)"
  [[ -x "$notifier" ]] || fail "scripts/$NOTIFIER_BASENAME must be executable"

  instances=0
  for timer in "$unitdir"/btrfs-scrub-*.timer; do
    [[ -e "$timer" ]] || continue
    instances=$((instances + 1))
    unit="$(unit_section_value "$timer" Timer Unit)"
    [[ "$unit" =~ ^btrfs-scrub@.+\.service$ ]] || \
      fail "$(basename "$timer") must set Unit=btrfs-scrub@<instance>.service inside [Timer] (got '${unit:-none}')"
    [[ -f "$unitdir/${unit%%@*}@.service" ]] || \
      fail "$(basename "$timer") runs $unit, which has no tracked template"
  done
  (( instances > 0 )) || fail "no btrfs-scrub-*.timer is tracked; the schedule is not reconstructable"
}

# --- the repository as it stands -------------------------------------------
env_check "$SYSTEMD_DIR" || fail "a tracked unit has an Environment= line systemd would truncate"
scrub_refs "$ROOT"

# The scrub alert must carry the whole message, not the first token. Guard the
# exact text so a "tidy" edit cannot silently shorten what the page says.
MESSAGE="$(python3 "$tmp/parse.py" dump "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  | grep '^SMARTD_MESSAGE=' || true)"
EXPECTED="SMARTD_MESSAGE=CRITICAL: BTRFS scrub detected checksum or I/O errors on /srv/%I! Run 'sudo btrfs scrub status /srv/%I' to inspect."
[[ "$MESSAGE" == "$EXPECTED" ]] || \
  fail "btrfs-scrub-failure@.service must page the full message; parsed: ${MESSAGE:-<nothing>}"
# %I is expanded by systemd at unit-load time, so the alert names the volume.
grep -Fq '/srv/%I' <<<"$MESSAGE" || fail "the scrub alert must keep the %I specifier for the volume name"

device="$(python3 "$tmp/parse.py" dump "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  | grep '^SMARTD_DEVICE=' || true)"
failtype="$(python3 "$tmp/parse.py" dump "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  | grep '^SMARTD_FAILTYPE=' || true)"
[[ "$device" == 'SMARTD_DEVICE=/srv/%I' ]] || fail "SMARTD_DEVICE must name the scrubbed volume (got '${device:-none}')"
[[ "$failtype" == 'SMARTD_FAILTYPE=BTRFS_Scrub_Error' ]] || \
  fail "SMARTD_FAILTYPE must keep its BTRFS_Scrub_Error marker (got '${failtype:-none}')"

# The notifier branches on FAILTYPE and forwards MESSAGE; keep both contracts
# observable so the handler and the notifier cannot drift apart silently.
grep -Fq 'SMARTD_MESSAGE' "$ROOT/scripts/$NOTIFIER_BASENAME" || \
  fail "scripts/$NOTIFIER_BASENAME must read SMARTD_MESSAGE"
grep -Fq 'SMARTD_FAILTYPE' "$ROOT/scripts/$NOTIFIER_BASENAME" || \
  fail "scripts/$NOTIFIER_BASENAME must read SMARTD_FAILTYPE"

# Tracked, not just present in the working tree: a host-only copy is the gap
# this suite exists to close.
for tracked in \
  hosts/core/systemd/btrfs-scrub@.service \
  hosts/core/systemd/btrfs-scrub-failure@.service \
  hosts/core/systemd/btrfs-scrub-data.timer \
  hosts/core/systemd/btrfs-scrub-vault.timer \
  scripts/"$NOTIFIER_BASENAME"; do
  git -C "$ROOT" ls-files --error-unmatch "$tracked" >/dev/null 2>&1 || \
    fail "$tracked is not tracked by git"
done

# --- negative controls: prove every check above can fail -------------------
# (a) The original defect. Removing the quotes must be rejected, and the
#     rejection must be the truncation to `CRITICAL:` that muted the alert.
mkdir -p "$tmp/unquoted"
sed 's/^Environment="SMARTD_MESSAGE=\(.*\)"$/Environment=SMARTD_MESSAGE=\1/' \
  "$SYSTEMD_DIR/btrfs-scrub-failure@.service" >"$tmp/unquoted/btrfs-scrub-failure@.service"
grep -q '^Environment=SMARTD_MESSAGE=CRITICAL: BTRFS' "$tmp/unquoted/btrfs-scrub-failure@.service" || \
  fail "the unquoted control fixture was not built; the bite proof would be hollow"
set +e
unquoted_output="$(env_check "$tmp/unquoted" 2>&1)"
unquoted_rc=$?
set -e
(( unquoted_rc != 0 )) || fail "an unquoted multi-word Environment= value was accepted; the parser does not bite"
grep -Fq 'invalid environment assignment' <<<"$unquoted_output" || \
  fail "the unquoted value must be reported as an invalid assignment: $unquoted_output"
grep -Fq 'BTRFS' <<<"$unquoted_output" || \
  fail "the rejection must name the discarded word: $unquoted_output"
# And the truncation itself is visible: the quoted form parses to far more.
unquoted_message="$(python3 "$tmp/parse.py" dump "$tmp/unquoted/btrfs-scrub-failure@.service" 2>/dev/null || true)"
[[ "$unquoted_message" != *"$EXPECTED"* ]] || \
  fail "the control fixture must not parse to the full message"
set +e
python3 "$tmp/parse.py" dump "$tmp/unquoted/btrfs-scrub-failure@.service" >/dev/null 2>&1
dump_rc=$?
set -e
(( dump_rc != 0 )) || fail "dumping the unquoted fixture must fail, not silently yield a partial value"

# (b) A dangling OnFailure= target must be rejected.
mkdir -p "$tmp/dangling/hosts/core/systemd" "$tmp/dangling/scripts"
cp "$SYSTEMD_DIR/btrfs-scrub@.service" "$SYSTEMD_DIR/btrfs-scrub-data.timer" \
  "$tmp/dangling/hosts/core/systemd/"
cp "$ROOT/scripts/$NOTIFIER_BASENAME" "$tmp/dangling/scripts/"
set +e
dangling_output="$(scrub_refs "$tmp/dangling" 2>&1)"
dangling_rc=$?
set -e
(( dangling_rc != 0 )) || fail "a missing OnFailure= template was accepted"
grep -Fq 'btrfs-scrub-failure' <<<"$dangling_output" || \
  fail "the dangling-handler failure must name the missing template: $dangling_output"

# (c) A missing tracked notifier must be rejected.
mkdir -p "$tmp/no-notifier/hosts/core/systemd" "$tmp/no-notifier/scripts"
cp "$SYSTEMD_DIR"/btrfs-scrub@.service "$SYSTEMD_DIR"/btrfs-scrub-failure@.service \
  "$SYSTEMD_DIR"/btrfs-scrub-data.timer "$tmp/no-notifier/hosts/core/systemd/"
set +e
no_notifier_output="$(scrub_refs "$tmp/no-notifier" 2>&1)"
no_notifier_rc=$?
set -e
(( no_notifier_rc != 0 )) || fail "a missing notifier was accepted"
grep -Fq "$NOTIFIER_BASENAME" <<<"$no_notifier_output" || \
  fail "the missing-notifier failure must name the file: $no_notifier_output"

# (d) A timer that forgets Unit= must be rejected.
mkdir -p "$tmp/no-unit/hosts/core/systemd" "$tmp/no-unit/scripts"
cp "$SYSTEMD_DIR"/btrfs-scrub@.service "$SYSTEMD_DIR"/btrfs-scrub-failure@.service \
  "$SYSTEMD_DIR"/btrfs-scrub-data.timer "$tmp/no-unit/hosts/core/systemd/"
cp "$ROOT/scripts/$NOTIFIER_BASENAME" "$tmp/no-unit/scripts/"
sed -i.bak '/^Unit=/d' "$tmp/no-unit/hosts/core/systemd/btrfs-scrub-data.timer"
rm -f "$tmp/no-unit/hosts/core/systemd/btrfs-scrub-data.timer.bak"
set +e
no_unit_output="$(scrub_refs "$tmp/no-unit" 2>&1)"
no_unit_rc=$?
set -e
(( no_unit_rc != 0 )) || fail "a scrub timer without Unit= was accepted"
grep -Fq 'must set Unit=' <<<"$no_unit_output" || \
  fail "the missing-Unit failure must name the directive: $no_unit_output"

# (e) A spaced key is the same setting. systemd strips the key before it
#     compares it, so `Environment =` must still be read: quoted it passes and
#     parses to the full message, and unquoted it must be rejected exactly like
#     `Environment=`. A literal-prefix matcher would skip both and go green.
mkdir -p "$tmp/spaced-key-quoted"
sed 's/^Environment=/Environment = /' \
  "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  >"$tmp/spaced-key-quoted/btrfs-scrub-failure@.service"
grep -q '^Environment = "SMARTD_MESSAGE=CRITICAL: BTRFS' \
  "$tmp/spaced-key-quoted/btrfs-scrub-failure@.service" || \
  fail "the spaced-key control fixture was not built; the bite proof would be hollow"
expect_env_accepted "$tmp/spaced-key-quoted" "a quoted value under a spaced Environment key"
spaced_message="$(python3 "$tmp/parse.py" dump \
  "$tmp/spaced-key-quoted/btrfs-scrub-failure@.service" 2>/dev/null \
  | grep '^SMARTD_MESSAGE=' || true)"
[[ "$spaced_message" == "$EXPECTED" ]] || \
  fail "a spaced Environment key must parse like the unspaced one (parsed: ${spaced_message:-<nothing>})"

mkdir -p "$tmp/spaced-key-unquoted"
sed -e 's/^Environment=/Environment = /' \
    -e 's/^Environment = "SMARTD_MESSAGE=\(.*\)"$/Environment = SMARTD_MESSAGE=\1/' \
  "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  >"$tmp/spaced-key-unquoted/btrfs-scrub-failure@.service"
grep -q '^Environment = SMARTD_MESSAGE=CRITICAL: BTRFS' \
  "$tmp/spaced-key-unquoted/btrfs-scrub-failure@.service" || \
  fail "the spaced-key unquoted control fixture was not built"
expect_env_rejected "$tmp/spaced-key-unquoted" \
  "an unquoted multi-word value under a spaced Environment key" \
  'invalid environment assignment'

# (f) A backslash is a C escape, not a generic escape. systemd's
#     EXTRACT_CUNESCAPE fails on `\z` and discards the assignment, so a value
#     that merely looks intact must not pass here.
mkdir -p "$tmp/invalid-escape"
sed 's|^Environment="SMARTD_MESSAGE=.*"$|Environment="SMARTD_MESSAGE=escape \\z here"|' \
  "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  >"$tmp/invalid-escape/btrfs-scrub-failure@.service"
grep -Fq 'escape \z here' "$tmp/invalid-escape/btrfs-scrub-failure@.service" || \
  fail "the invalid-escape control fixture was not built"
expect_env_rejected "$tmp/invalid-escape" \
  "an escape systemd rejects (\\z)" 'invalid escape'

# (g) Specifiers. `%I` and `%%` are legal; a bare `%` is not, and systemd drops
#     the whole assignment when expansion fails - the same mute as the original
#     defect, arriving through a value that is correctly quoted.
mkdir -p "$tmp/bare-percent"
sed 's|^Environment="SMARTD_MESSAGE=.*"$|Environment="SMARTD_MESSAGE=scrub 100% done on /srv/%I"|' \
  "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  >"$tmp/bare-percent/btrfs-scrub-failure@.service"
grep -q 'scrub 100% done' "$tmp/bare-percent/btrfs-scrub-failure@.service" || \
  fail "the bare-percent control fixture was not built"
expect_env_rejected "$tmp/bare-percent" "a bare % in a quoted Environment= value" \
  'is not a specifier'

# ...and the legal specifier forms stay accepted, so the check above is not
# simply rejecting every value that contains a percent sign.
mkdir -p "$tmp/legal-specifiers"
sed 's|^Environment="SMARTD_MESSAGE=.*"$|Environment="SMARTD_MESSAGE=scrub 100%% done on /srv/%I by %n"|' \
  "$SYSTEMD_DIR/btrfs-scrub-failure@.service" \
  >"$tmp/legal-specifiers/btrfs-scrub-failure@.service"
grep -q 'scrub 100%% done' "$tmp/legal-specifiers/btrfs-scrub-failure@.service" || \
  fail "the legal-specifier control fixture was not built"
expect_env_accepted "$tmp/legal-specifiers" "a quoted value using %% and %I and %n"

echo "systemd unit tests passed: Environment= parses intact and the scrub alert is wired end to end."
