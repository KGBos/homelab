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
grep -Fq 'Unit=homelab-container-alerts.service' "$D/homelab-container-alerts.timer" ||
  fail "timer must activate the service"
grep -Fq 'homelab-container-alerts.timer' "$D/README.md" || fail "systemd README must list and enable the timer"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bin="$tmp/bin"
mkdir -p "$bin" "$tmp/state"
export STATE_DIRECTORY="$tmp/state" NTFY_ENV="$tmp/ntfy.env" FIX="$tmp/fix"
mkdir -p "$FIX"
printf 'NTFY_SERVER=https://ntfy.example\nNTFY_TOPIC=secret-topic-123\n' >"$NTFY_ENV"

PHOTOS=$(printf 'a%.0s' {1..64})
MEALIE=$(printf 'b%.0s' {1..64})

cat >"$bin/journalctl" <<'S'
#!/usr/bin/env bash
cursor=""; tail0=0
for a in "$@"; do
  case "$a" in --cursor-file=*) cursor="${a#*=}" ;; esac
  [[ "$a" == 0 && "$prev" == -n ]] && tail0=1
  prev="$a"
done
if ((tail0)); then echo end >"$cursor"; exit 0; fi
cat "$FIX/journal" 2>/dev/null || true
echo "after-$(wc -l <"$FIX/journal" 2>/dev/null || echo 0)" >"$cursor"
S
cat >"$bin/docker" <<'S'
#!/usr/bin/env bash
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
[[ "$(cat "$tmp/state/journal.cursor")" == end ]] || fail "baseline must start at the end of the journal"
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
J
printf '%s\t0\t/photos-server\n%s\t2\t/mealie\n' "$PHOTOS" "$MEALIE" >"$FIX/containers"
bash "$SCRIPT" || fail "alert run failed"
[[ "$(calls)" == 1 ]] || fail "one run must send exactly one page, got $(calls)"
body="$(cat "$FIX/curl.body")"
grep -Fxq 'OOM kill: immich in container photos-server (x2)' <<<"$body" || fail "kernel OOM not named by container: $body"
grep -Fxq 'OOM kill: smbd in smbd.service' <<<"$body" || fail "host OOM not named by unit: $body"
grep -Fq 'earlyoom: SIGTERM to process 4242 uid 1000 "ffmpeg"' <<<"$body" || fail "earlyoom kill missing: $body"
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

# 5. Recreated container: new id with its own count does not page.
: >"$FIX/journal"
n="$(calls)"
NEW=$(printf 'c%.0s' {1..64})
printf '%s\t0\t/photos-server\n%s\t3\t/mealie\n' "$PHOTOS" "$NEW" >"$FIX/containers"
bash "$SCRIPT" || fail "recreate run failed"
[[ "$(calls)" == "$n" ]] || fail "a recreated container must not page"

# 6. Missing ntfy env: fail without advancing.
rm "$NTFY_ENV"
echo "oom-kill:x,task_memcg=/,task=init,pid=1" >"$FIX/journal"
before_cursor="$(cat "$tmp/state/journal.cursor")"
if bash "$SCRIPT"; then fail "missing ntfy env must fail"; fi
[[ "$(cat "$tmp/state/journal.cursor")" == "$before_cursor" ]] || fail "missing env must not advance the cursor"

echo "container-alerts: ok"
