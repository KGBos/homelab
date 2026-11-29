#!/usr/bin/env bash
# Offline state-machine tests for scripts/serve.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
FIX="$ROOT/scripts/tests/fixtures/serve"
SERVE="$ROOT/scripts/serve"

bash -n "$SERVE"

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

cat >"$tmpdir/services.tsv" <<'EOF'
# test inventory
alpha   http://127.0.0.1:5001
beta    http://127.0.0.1:5002
gamma   http://127.0.0.1:5003
delta   http://127.0.0.1:5004
epsilon http://127.0.0.1:5005
zeta    http://127.0.0.1:5006
EOF

# Minimal CapMap / Serve fixtures covering each AGENTS.md state.
cat >"$tmpdir/status.json" <<'EOF'
{
  "Self": {
    "DNSName": "core.tailebc581.ts.net.",
    "CapMap": {
      "services/beta": [{"Name": "svc:beta", "Ports": ["tcp:443"]}],
      "services/gamma": [{"Name": "svc:gamma", "Ports": ["tcp:443"]}],
      "services/delta": [{"Name": "svc:delta", "Ports": ["tcp:443"]}],
      "services/epsilon": [{"Name": "svc:epsilon", "Ports": ["tcp:443"]}],
      "services/zeta": [{"Name": "svc:zeta", "Ports": ["tcp:443"]}],
      "service-host": [{
        "svc:delta": ["100.1.1.1"],
        "svc:epsilon": ["100.1.1.2"],
        "svc:zeta": ["100.1.1.3"]
      }]
    }
  }
}
EOF

cat >"$tmpdir/serve.json" <<'EOF'
{
  "Services": {
    "svc:gamma": {
      "Web": {
        "gamma.tailebc581.ts.net:443": {
          "Handlers": { "/": { "Proxy": "http://127.0.0.1:5003" } }
        }
      }
    },
    "svc:delta": {
      "Web": {
        "delta.tailebc581.ts.net:443": {
          "Handlers": { "/": { "Proxy": "http://127.0.0.1:5004" } }
        }
      }
    },
    "svc:epsilon": {
      "Web": {
        "epsilon.tailebc581.ts.net:443": {
          "Handlers": { "/": { "Proxy": "http://127.0.0.1:5005" } }
        }
      }
    },
    "svc:zeta": {
      "Web": {
        "zeta.tailebc581.ts.net:443": {
          "Handlers": { "/": { "Proxy": "http://127.0.0.1:5006" } }
        }
      }
    }
  }
}
EOF

export HL_SERVICES_TSV="$tmpdir/services.tsv"
export HL_TS_STATUS_JSON="$tmpdir/status.json"
export HL_TS_SERVE_JSON="$tmpdir/serve.json"
export HL_SKIP_LIVE_PROBES=1
export HL_PROBE_BACKEND_5004=down
export HL_PROBE_HTTPS_zeta=down

out="$("$SERVE" status --json)"
echo "$out" | jq -e '.services | length == 6' >/dev/null

expect_state() {
  local name="$1" want="$2"
  local got
  got="$(jq -r --arg n "$name" '.services[] | select(.name == $n) | .state' <<<"$out")"
  [[ "$got" == "$want" ]] || {
    echo "expected $name=$want, got $got" >&2
    echo "$out" | jq .
    exit 1
  }
}

expect_state alpha UNDEFINED
expect_state beta DEFINED_ZERO_HOSTS
expect_state gamma PENDING_APPROVAL
expect_state delta BACKEND_DOWN
expect_state epsilon ONLINE
expect_state zeta UNREACHABLE

# Single-service filter
one="$("$SERVE" status --json epsilon)"
jq -e '.services | length == 1 and .[0].name == "epsilon" and .[0].state == "ONLINE"' <<<"$one" >/dev/null

# Unknown name
set +e
err="$("$SERVE" status nosuch 2>&1)"
code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'Unknown service' <<<"$err"

# --- define action -----------------------------------------------------------
# Fake curl shim: logs argv, serves a canned body + status code. Keeps the
# whole define flow offline while still exercising env sourcing, payload,
# URL, and error handling.
FAKE_BIN="$tmpdir/bin"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/curl" <<'EOF'
#!/usr/bin/env bash
# Log argv but NOT config file contents to keep API key out of logs
args_to_log=()
i=0
for arg in "$@"; do
  case "$arg" in
    -K) 
      # Skip -K flag and its argument (config file path)
      shift  
      ;;
    *)
      args_to_log+=("$arg")
      ;;
  esac
done
printf '%s\n' "${args_to_log[*]}" >>"$FAKE_CURL_LOG"
out=""; want_code=0
args=("$@")
i=0
while (( i < $# )); do
  case "${args[$i]}" in
    -K) (( i += 2 )) ;;
    -o) out="${args[$((i+1))]}"; (( i += 2 )) ;;
    -w) want_code=1; (( i += 2 )) ;;
    *) (( i += 1 )) ;;
  esac
done
[[ -n "$out" ]] && printf '%s' "$FAKE_CURL_BODY" >"$out"
(( want_code )) && printf '%s' "${FAKE_CURL_CODE:-200}"
exit "${FAKE_CURL_RC:-0}"
EOF
chmod +x "$FAKE_BIN/curl"

cat >"$tmpdir/api.env" <<'EOF'
TAILSCALE_API_KEY=tskey-fake-do-not-leak-0123456789
EOF
cp "$tmpdir/api.env" "$FIX/api.env.sample"

export PATH="$FAKE_BIN:$PATH"
export FAKE_CURL_LOG="$tmpdir/curl.log"
export HL_TS_API_ENV="$tmpdir/api.env"
export FAKE_CURL_BODY='{"name":"svc:demo","ports":["tcp:443"],"tags":["tag:homelab-service","tag:app"]}'
ORIG_PATH="$PATH"

: >"$FAKE_CURL_LOG"

# Dry-run: no network, prints URL and payload.
out="$("$SERVE" define --dry-run demo)"
grep -Fq 'PUT https://api.tailscale.com/api/v2/tailnet/-/vip-services/svc:demo' <<<"$out"
grep -Fq '"tag:homelab-service"' <<<"$out"
[[ ! -s "$FAKE_CURL_LOG" ]]

# Dry-run JSON parses.
"$SERVE" define --dry-run --json demo | jq -e '.dry_run and .method == "PUT"' >/dev/null

# Happy path: PUT with the AGENTS.md contract, key never leaked.
out="$("$SERVE" define demo)"
code=$?
[[ "$code" -eq 0 ]]
grep -Fq -- '-X PUT' "$FAKE_CURL_LOG"
grep -Fq 'https://api.tailscale.com/api/v2/tailnet/-/vip-services/svc:demo' "$FAKE_CURL_LOG"
grep -Fq '"ports":["tcp:443"]' "$FAKE_CURL_LOG"
grep -Fq '"tags":["tag:homelab-service","tag:app"]' "$FAKE_CURL_LOG"
grep -Fq 'HTTP 200' <<<"$out"
# Verify key is not in output
if grep -Fq 'tskey-fake-do-not-leak' <<<"$out"; then
  echo "ERROR: API key leaked into output" >&2
  exit 1
fi
# Verify key is not in curl log
if grep -Fq 'tskey-fake-do-not-leak' "$FAKE_CURL_LOG"; then
  echo "ERROR: API key leaked into curl log" >&2
  exit 1
fi

# JSON output carries the API response as evidence.
"$SERVE" define --json demo | jq -e '.http_code == 200 and .response.name == "svc:demo"' >/dev/null

# API failure surfaces the HTTP code and fails.
set +e
err="$(FAKE_CURL_CODE=403 "$SERVE" define demo 2>&1)"
code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'HTTP 403' <<<"$err"

# Invalid names are rejected before any request.
set +e
err="$("$SERVE" define Bad_Name 2>&1)"
code=$?
set -e
[[ "$code" -eq 2 ]]
grep -Fq 'Invalid service name' <<<"$err"
[[ "$(wc -l <"$FAKE_CURL_LOG")" -eq 3 ]]  # only the two happy-path calls logged

# Missing credentials file fails closed.
set +e
err="$(HL_TS_API_ENV="$tmpdir/nope.env" "$SERVE" define demo 2>&1)"
code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'Missing/unreadable API credentials' <<<"$err"

# Empty API key is rejected.
set +e
echo "TAILSCALE_API_KEY=" >"$tmpdir/empty.env"
err="$(HL_TS_API_ENV="$tmpdir/empty.env" "$SERVE" define demo 2>&1)"
code=$?
set -e
[[ "$code" -eq 1 ]]
grep -Fq 'empty' <<<"$err"
[[ "$(wc -l <"$FAKE_CURL_LOG")" -eq 3 ]]  # no extra curl calls for empty key

# --- apply action ------------------------------------------------------------
MOCK_SERVE_LOG="$tmpdir/mock_serve.log"
export HL_MOCK_TAILSCALE_SERVE="$MOCK_SERVE_LOG"

# 1. Dry run apply for alpha (UNDEFINED)
dry_out="$("$SERVE" apply --dry-run alpha)"
grep -Fq 'svc:alpha' <<<"$dry_out"
grep -Fq 'dry_run_define' <<<"$dry_out"
grep -Fq 'dry_run_advertise' <<<"$dry_out"
[[ ! -f "$MOCK_SERVE_LOG" ]]

# 2. Dry run apply for epsilon (already ONLINE)
dry_eps="$("$SERVE" apply --dry-run epsilon)"
grep -Fq 'already configured' <<<"$dry_eps"

# A held mutator lock must leave dry-runs available while refusing a real
# apply before either the Tailscale API or Serve can be changed.
: >"$MOCK_SERVE_LOG"
MUTATOR_LOCK="$tmpdir/serve-mutator.lock"
mkdir -p "$MUTATOR_LOCK.d"
printf '%s\n' "$$" >"$MUTATOR_LOCK.d/pid"
dry_locked="$(HL_MUTATOR_LOCK="$MUTATOR_LOCK" HL_LOCK_FORCE_FALLBACK=1 "$SERVE" apply --dry-run alpha)"
grep -Fq 'dry_run_define' <<<"$dry_locked"
curl_lines_before="$(wc -l <"$FAKE_CURL_LOG")"
serve_lines_before="$(wc -l <"$MOCK_SERVE_LOG")"
set +e
locked_err="$(HL_MUTATOR_LOCK="$MUTATOR_LOCK" HL_LOCK_FORCE_FALLBACK=1 "$SERVE" apply alpha 2>&1)"
locked_code=$?
set -e
[[ "$locked_code" -eq 75 ]]
grep -Fq 'Another hl mutator holds' <<<"$locked_err"
[[ "$(wc -l <"$FAKE_CURL_LOG")" -eq "$curl_lines_before" ]]
[[ "$(wc -l <"$MOCK_SERVE_LOG")" -eq "$serve_lines_before" ]]
rm -rf "$MUTATOR_LOCK.d"

# 3. Real apply for alpha (will call mock curl to define and mock tailscale serve to advertise)
apply_alpha="$("$SERVE" apply alpha)"
grep -Fq 'svc:alpha' <<<"$apply_alpha"
grep -Fq 'define=defined' <<<"$apply_alpha"
grep -Fq 'advertise=advertised' <<<"$apply_alpha"
grep -Fq 'tailscale serve --service=svc:alpha --https=443 http://127.0.0.1:5001' "$MOCK_SERVE_LOG"

# 4. Real apply for beta (already defined, only advertises)
apply_beta="$("$SERVE" apply beta)"
grep -Fq 'define=none' <<<"$apply_beta"
grep -Fq 'advertise=advertised' <<<"$apply_beta"
grep -Fq 'tailscale serve --service=svc:beta --https=443 http://127.0.0.1:5002' "$MOCK_SERVE_LOG"

# 5. Real apply for epsilon (already online, no new advertise or define)
prev_lines="$(wc -l <"$MOCK_SERVE_LOG")"
apply_eps="$("$SERVE" apply epsilon)"
grep -Fq 'already configured' <<<"$apply_eps"
[[ "$(wc -l <"$MOCK_SERVE_LOG")" -eq "$prev_lines" ]]

# --- off action --------------------------------------------------------------
# 1. Dry run off
dry_off="$("$SERVE" off --dry-run gamma)"
grep -Fq 'tailscale serve --service=svc:gamma off' <<<"$dry_off"

# 2. Real off
"$SERVE" off gamma
grep -Fq 'tailscale serve --service=svc:gamma off' "$MOCK_SERVE_LOG"

# --- drain lifecycle and retarget refusal -----------------------------------
dry_drain="$("$SERVE" drain --dry-run gamma)"
grep -Fq 'tailscale serve drain svc:gamma' <<<"$dry_drain"
"$SERVE" drain gamma
grep -Fq 'tailscale serve drain svc:gamma' "$MOCK_SERVE_LOG"

# A generic apply must not silently retarget an advertised service. The
# coordinated cutover needs an explicit drain, application verification, and
# rollback plan instead of treating `--service ... off` as a drain.
cat >"$tmpdir/retarget.tsv" <<'EOF'
gamma   http://127.0.0.1:9999
EOF
prev_lines="$(wc -l <"$MOCK_SERVE_LOG")"
set +e
retarget_err="$(HL_SERVICES_TSV="$tmpdir/retarget.tsv" "$SERVE" apply gamma 2>&1)"
retarget_code=$?
set -e
[[ "$retarget_code" -eq 1 ]]
grep -Fq 'refusing automatic retarget' <<<"$retarget_err"
grep -Fq 'tailscale serve drain svc:gamma' <<<"$retarget_err"
[[ "$(wc -l <"$MOCK_SERVE_LOG")" -eq "$prev_lines" ]]

export PATH="$ORIG_PATH"

# Keep a copy of fixtures for humans (optional documentation)
mkdir -p "$FIX"
cp "$tmpdir/status.json" "$FIX/status-states.json"
cp "$tmpdir/serve.json" "$FIX/serve-states.json"
cp "$tmpdir/services.tsv" "$FIX/services.tsv"

echo "Serve status fixture tests passed."
