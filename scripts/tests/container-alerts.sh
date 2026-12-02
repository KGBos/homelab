#!/usr/bin/env bash
# Offline regression for the restart/OOM pager (homelab-container-alerts).
#
# photos-server's worker was OOM-killed nightly for a week with no page: the
# container never restarted, so only the kernel log showed it. This suite runs
# the real script against stub journalctl/docker/curl/logger and proves:
# the first run is a silent baseline; a kernel OOM kill is named by container;
# earlyoom kills and restart-count increases page; one run sends one message;
# the topic never appears in curl's arguments; a failed page keeps state so the
# next run retries; and a recreated container (new id) does not page.
#
# No live hosts, Docker socket, journal or network.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
D="$ROOT/hosts/core/systemd"
SCRIPT="$D/homelab-container-alerts"

fail() { echo "container-alerts: $*" >&2; exit 1; }

bash -n "$SCRIPT"
[[ -x "$SCRIPT" ]] || fail "script must be executable"
grep -Fq 'ExecStart=/srv/homelab/infra/hosts/core/systemd/homelab-container-alerts' "$D/homelab-container-alerts.service" ||
  fail "service must run the script"
grep -Fq 'StateDirectory=homelab-container-alerts' "$D/homelab-container-alerts.service" ||
  fail "service must provide the state directory"
grep -Fq 'OnFailure=homelab-backup-onfailure@%n.service' "$D/homelab-container-alerts.service" ||
  fail "service must page its own failures"
grep -Eq '^TimeoutStartSec=' "$D/homelab-container-alerts.service" ||
  fail "service must bound a hung docker call"
grep -Fq 'homelab-container-alerts)' "$D/homelab-backup-onfailure" ||
  fail "OnFailure handler must label this unit, not report a backup failure"
grep -Fq 'Unit=homelab-container-alerts.service' "$D/homelab-container-alerts.timer" ||
  fail "timer must activate the service"
grep -Fq 'homelab-container-alerts.timer' "$D/README.md" || fail "systemd README must list and enable the timer"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bin="$tmp/bin"
mkdir -p "$bin" "$tmp/state"
export STATE_DIRECTORY="$tmp/state" NTFY_ENV="$tmp/ntfy.env" FIX="$tmp/fix"
mkdir -p "$FIX"
printf 'NTFY_SERVER=https://ntfy.example\nexport NTFY_TOPIC=secret-topic-123\n' >"$NTFY_ENV"

PHOTOS=$(printf 'a%.0s' {1..64})
MEALIE=$(printf 'b%.0s' {1..64})

cat >"$bin/journalctl" <<'S'
#!/usr/bin/env bash
# Like the real journalctl, --cursor-file is written only when an entry is shown.
cursor=""; lines=""
for a in "$@"; do
  case "$a" in --cursor-file=*) cursor="${a#*=}" ;; esac
  [[ "${prev:-}" == -n ]] && lines="$a"
  prev="$a"
done
out="$(cat "$FIX/journal" 2>/dev/null || true)"
[[ -n "$lines" ]] && out="$(tail -n "$lines" <<<"$out")"
[[ -z "$out" ]] && exit 0
printf '%s\n' "$out"
if [[ -n "$lines" ]]; then echo end >"$cursor"; else echo "after-$(wc -l <<<"$out" | tr -d ' ')" >"$cursor"; fi
S
cat >"$bin/docker" <<'S'
#!/usr/bin/env bash
[[ -n "${DOCKER_FAIL:-}" ]] && exit 1
[[ -n "${DOCKER_HANG:-}" ]] && exec sleep 10
case "$1 $2" in
  "ps -aq") cut -f1 "$FIX/containers" ;;
  "inspect -f")
    if [[ "$3" == '{{.Name}}' ]]; then
      awk -F'\t' -v id="$4" '$1 == id { print $3; f = 1 } END { exit !f }' "$FIX/containers"
    else
      cat "$FIX/containers"
    fi ;;
esac
S
cat >"$bin/curl" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FIX/curl.args"
cat >"$FIX/curl.stdin"
for a in "$@"; do [[ "$a" == @* ]] && cp "${a#@}" "$FIX/curl.body"; done
echo call >>"$FIX/curl.calls"
exit "${CURL_RC:-0}"
S
printf '#!/usr/bin/env bash\nexit 0\n' >"$bin/logger"
chmod +x "$bin"/*
export PATH="$bin:$PATH"

calls() { [[ -f "$FIX/curl.calls" ]] && wc -l <"$FIX/curl.calls" | tr -d ' ' || echo 0; }

# 1. First run: baseline only, no page, state written.
printf '%s\t0\t/photos-server\n%s\t0\t/mealie\n' "$PHOTOS" "$MEALIE" >"$FIX/containers"
echo "oom-kill:old,task_memcg=/system.slice/docker-$PHOTOS.scope,task=immich,pid=1" >"$FIX/journal"
bash "$SCRIPT" || fail "baseline run failed"
[[ "$(calls)" == 0 ]] || fail "baseline run must not page"
[[ "$(cat "$tmp/state/journal.cursor" 2>/dev/null)" == end ]] || fail "baseline must save a cursor at the end of the journal"
[[ -s "$tmp/state/restart-counts.tsv" ]] || fail "baseline must record restart counts"

# 2. Nothing new: no page.
: >"$FIX/journal"
bash "$SCRIPT" || fail "quiet run failed"
[[ "$(calls)" == 0 ]] || fail "quiet run must not page"

# 3. Two kernel OOM kills, one earlyoom kill, one restart -> one page.
cat >"$FIX/journal" <<J
audit: type=1334 audit(1): prog-id=1 op=LOAD
oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),cpuset=docker-$PHOTOS.scope,mems_allowed=0,oom_memcg=/system.slice/docker-$PHOTOS.scope,task_memcg=/system.slice/docker-$PHOTOS.scope,task=immich,pid=3273947,uid=0
Memory cgroup out of memory: Killed process 3273947 (immich)
oom-kill:constraint=CONSTRAINT_MEMCG,nodemask=(null),cpuset=docker-$PHOTOS.scope,mems_allowed=0,oom_memcg=/system.slice/docker-$PHOTOS.scope,task_memcg=/system.slice/docker-$PHOTOS.scope,task=immich,pid=3275258,uid=0
oom-kill:constraint=CONSTRAINT_NONE,nodemask=(null),cpuset=/,mems_allowed=0,global_oom,task_memcg=/system.slice/smbd.service,task=smbd,pid=9,uid=0
sending SIGTERM when mem avail <=  5.00% and swap free <= 10.00%,
sending SIGTERM to process 4242 uid 1000 "ffmpeg": badness 900, VmRSS 2100 MiB
sending SIGKILL to process 4242 uid 1000 "ffmpeg": badness 900, VmRSS 2100 MiB
J
printf '%s\t0\t/photos-server\n%s\t2\t/mealie\n' "$PHOTOS" "$MEALIE" >"$FIX/containers"
bash "$SCRIPT" || fail "alert run failed"
[[ "$(calls)" == 1 ]] || fail "one run must send exactly one page, got $(calls)"
body="$(cat "$FIX/curl.body")"
grep -Fxq 'OOM kill: immich in container photos-server (x2)' <<<"$body" || fail "kernel OOM not named by container: $body"
grep -Fxq 'OOM kill: smbd in smbd.service' <<<"$body" || fail "host OOM not named by unit: $body"
grep -Fxq 'earlyoom: killed process 4242 uid 1000 "ffmpeg" (x2)' <<<"$body" || fail "earlyoom SIGTERM+SIGKILL must be one kill: $body"
grep -Fxq 'Restart: mealie restarted 2x (total 2)' <<<"$body" || fail "restart missing: $body"
grep -Fq 'mem avail' <<<"$body" && fail "earlyoom startup banner must not page"
grep -Fq 'secret-topic-123' "$FIX/curl.args" && fail "topic must not appear in curl arguments"
grep -Fq 'secret-topic-123' "$FIX/curl.stdin" || fail "topic must reach curl on stdin"

# 4. Failed page: exit non-zero, state unchanged, next run retries.
before_cursor="$(cat "$tmp/state/journal.cursor")"
before_counts="$(cat "$tmp/state/restart-counts.tsv")"
echo "oom-kill:x,task_memcg=/system.slice/docker-$MEALIE.scope,task=python,pid=5" >"$FIX/journal"
if CURL_RC=22 bash "$SCRIPT"; then fail "failed page must fail the unit"; fi
[[ "$(cat "$tmp/state/journal.cursor")" == "$before_cursor" ]] || fail "failed page must not advance the cursor"
[[ "$(cat "$tmp/state/restart-counts.tsv")" == "$before_counts" ]] || fail "failed page must not advance counts"
bash "$SCRIPT" || fail "retry run failed"
grep -Fxq 'OOM kill: python in container mealie' "$FIX/curl.body" || fail "retry must resend the missed kill"

# 5. Recreated container: a new id at zero does not page; a new id that has
#    already restarted does.
: >"$FIX/journal"
n="$(calls)"
NEW=$(printf 'c%.0s' {1..64})
printf '%s\t0\t/photos-server\n%s\t0\t/mealie\n' "$PHOTOS" "$NEW" >"$FIX/containers"
bash "$SCRIPT" || fail "recreate run failed"
[[ "$(calls)" == "$n" ]] || fail "a recreated container must not page"
NEWER=$(printf 'd%.0s' {1..64})
OLD=$(printf 'e%.0s' {1..64})
printf '%s\t0\t/photos-server\n%s\t3\t/mealie\t2099-01-01T00:00:00.5Z\n%s\t12\t/old\t2000-01-01T00:00:00Z\n' \
  "$PHOTOS" "$NEWER" "$OLD" >"$FIX/containers"
bash "$SCRIPT" || fail "crash-looping new container run failed"
grep -Fxq 'Restart: mealie restarted 3x (total 3)' "$FIX/curl.body" || fail "a new container that already restarted must page"
grep -Fq '/old' "$FIX/curl.body" && fail "an old container reappearing in the counts must not page its history"
grep -Fq 'old restarted' "$FIX/curl.body" && fail "an old container reappearing in the counts must not page its history"

# 5b. Docker unavailable: memory kills still page, counts are kept, unit fails.
before_counts="$(cat "$tmp/state/restart-counts.tsv")"
echo "oom-kill:x,task_memcg=/system.slice/docker-$PHOTOS.scope,task=immich,pid=7" >"$FIX/journal"
if DOCKER_FAIL=1 bash "$SCRIPT"; then fail "docker failure must fail the unit"; fi
grep -Fq 'OOM kill: immich in container' "$FIX/curl.body" || fail "docker failure must still page memory kills"
[[ "$(cat "$tmp/state/restart-counts.tsv")" == "$before_counts" ]] || fail "docker failure must keep restart counts"

# 5c. Docker still failing: no second failure; recovery clears the marker.
n="$(calls)"
: >"$FIX/journal"
DOCKER_FAIL=1 bash "$SCRIPT" || fail "a repeated docker failure must not fail (and page) again"
[[ "$(calls)" == "$n" ]] || fail "a repeated docker failure with nothing new must not page"
bash "$SCRIPT" || fail "run after docker recovery failed"
[[ ! -e "$tmp/state/docker-down" ]] || fail "docker recovery must clear the outage marker"

# 5d. Docker hung: calls time out, the OOM kill still pages with the short id.
echo "oom-kill:x,task_memcg=/system.slice/docker-$PHOTOS.scope,task=immich,pid=9" >"$FIX/journal"
if DOCKER_HANG=1 DOCKER_TIMEOUT=1 bash "$SCRIPT"; then fail "hung docker must fail the unit"; fi
grep -Fxq "OOM kill: immich in container ${PHOTOS:0:12}" "$FIX/curl.body" || fail "hung docker must still page: $(cat "$FIX/curl.body")"
: >"$FIX/journal"
bash "$SCRIPT" || fail "run after docker hang failed"

# 6a. Empty journal at baseline: no cursor, no failure; the next run reads it all.
mkdir -p "$tmp/state2"
: >"$FIX/journal"
STATE_DIRECTORY="$tmp/state2" bash "$SCRIPT" || fail "baseline with an empty journal must not fail"
echo "oom-kill:x,task_memcg=/system.slice/smbd.service,task=smbd,pid=8" >"$FIX/journal"
STATE_DIRECTORY="$tmp/state2" bash "$SCRIPT" || fail "run after an empty-journal baseline failed"
grep -Fxq 'OOM kill: smbd in smbd.service' "$FIX/curl.body" || fail "kill after an empty-journal baseline must page"

# 6b. An oom-kill line without task_memcg/task= is not garbled.
echo "oom-kill:constraint=CONSTRAINT_NONE,global_oom" >"$FIX/journal"
bash "$SCRIPT" || fail "bare oom-kill run failed"
grep -Fxq 'OOM kill: ? in host' "$FIX/curl.body" || fail "bare oom-kill must fall back: $(cat "$FIX/curl.body")"

# 6c. Deleting the cursor re-baselines; it does not replay journal history.
n="$(calls)"
rm "$tmp/state/journal.cursor"
echo "oom-kill:x,task_memcg=/system.slice/smbd.service,task=old,pid=10" >"$FIX/journal"
bash "$SCRIPT" || fail "re-baseline run failed"
[[ "$(calls)" == "$n" ]] || fail "a deleted cursor must re-baseline, not page history"
[[ -s "$tmp/state/journal.cursor" ]] || fail "re-baseline must save a cursor"

# 6d. More than 40 alerts: the page says how many were cut.
for i in $(seq 1 45); do echo "oom-kill:x,task_memcg=/system.slice/s$i.service,task=t$i,pid=$i"; done >"$FIX/journal"
bash "$SCRIPT" || fail "truncation run failed"
[[ "$(wc -l <"$FIX/curl.body" | tr -d ' ')" == 41 ]] || fail "page must hold 40 alerts and a note"
tail -n 1 "$FIX/curl.body" | grep -Fq 'and 5 more' || fail "page must say how many alerts were cut: $(tail -n 1 "$FIX/curl.body")"

# 6. Missing ntfy env: fail without advancing.
rm "$NTFY_ENV"
echo "oom-kill:x,task_memcg=/,task=init,pid=1" >"$FIX/journal"
before_cursor="$(cat "$tmp/state/journal.cursor")"
if bash "$SCRIPT"; then fail "missing ntfy env must fail"; fi
[[ "$(cat "$tmp/state/journal.cursor")" == "$before_cursor" ]] || fail "missing env must not advance the cursor"

echo "container-alerts: ok"
