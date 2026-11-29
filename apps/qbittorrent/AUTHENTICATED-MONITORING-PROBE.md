# qBittorrent Authenticated Monitoring Probe & Zero-Bypass Security Architecture

Status: **Architecture Specification & Implementation Plan** (Issues [#264](https://github.com/KGBos/homelab-infra/issues/264), [#266](https://github.com/KGBos/homelab-infra/issues/266), PR [#334](https://github.com/KGBos/homelab-infra/pull/334)).  
Owner: Security & Policy Engineer  
Scope: qBittorrent WebUI authentication boundary, host loopback isolation, Uptime Kuma telemetry probe.

---

## 1. Problem Statement & Threat Model

In the default and earlier deployment configurations of qBittorrent on Core:
1. **The Shared Gateway Bypass Finding**: Previously, the shared Docker Compose bridge gateway was included in the IP bypass and trusted-proxy list, allowing other local containers or spoofed forwarders to reach the WebUI without credentials.
2. **The Host-Local Loopback Finding (Issue #264)**: Even after removing the gateway from trusted lists, setting `bypass_auth_subnet_whitelist_enabled: true` with `bypass_auth_subnet_whitelist: "127.0.0.1/32"` left an unauthenticated boundary on the host. Any process running locally on Core (e.g. an unprivileged user, background worker, or compromised container sharing the host network) could issue `GET /api/v2/app/preferences` to `127.0.0.1:8180` and receive sensitive configuration without credentials (HTTP 200).

The security objective is to **completely eliminate all unauthenticated WebUI API access across both Tailscale and loopback**, while preserving automated availability and transfer-status telemetry in Uptime Kuma.

---

## 2. Review of PR #334 Design

Draft PR [#334](https://github.com/KGBos/homelab-infra/pull/334) (`codex/266-beszel-srv-data`) establishes the core infrastructure for secure transfer monitoring:

1. **Root-Owned Probe**: Implements `hosts/core/operations/qbittorrent-transfer-monitor`, installed to `/usr/local/libexec/homelab/qbittorrent-transfer-monitor`.
2. **Systemd Automation**: Runs as a root-owned one-minute timer (`qbittorrent-transfer-monitor.timer`) triggering `qbittorrent-transfer-monitor.service`.
3. **Strict Secret Management**:
   - WebUI Credentials: `/srv/homelab/secrets/qbittorrent/webui-credentials` (owner `root`, mode `0400` or `0600`, max 4096 bytes, checked with `O_NOFOLLOW`).
   - Push Target: `/srv/homelab/secrets/qbittorrent/uptime-kuma-push-url` (owner `root`, mode `0400` or `0600`, strict format validation).
4. **Deterministic Deadlines**:
   - `TimeoutStartSec=20s` in systemd.
   - Sequential phases using `SIGALRM` and dynamic socket timeouts: 12 seconds maximum for qBittorrent authentication/query, 3 seconds maximum for Uptime Kuma push.
   - Fails closed: if qBittorrent is down, reports `down` to Kuma; if Push URL is absent or malformed, fails immediately without masking errors.
5. **Decoupled Telemetry**:
   - Retires the unauthenticated HTTP keyword monitor (`qBittorrent seeding`) targeting `/api/v2/transfer/info`.
   - Seeds a passive `push` monitor (`qBittorrent transfer status`) in Uptime Kuma.

---

## 3. Evaluation of Authentication Probe Options

| Criteria | Option A: HTTP Basic Auth in Uptime Kuma | Option B: Loopback Subnet Whitelist (`127.0.0.1/32`) | Option C: Root Authenticated Push Probe (PR #334) |
| :--- | :--- | :--- | :--- |
| **qBittorrent Compatibility** | ❌ **Incompatible**: Modern qBittorrent WebUI (v4.1+) uses form-encoded session cookie authentication (`POST /api/v2/auth/login` returning `SID`), not HTTP Basic Auth. | ⚠️ **Partial**: Works for local queries, but leaves API endpoints open to any host-local process. | ✅ **Fully Compatible**: Native API login, extracts `SID` cookie, calls transfer info endpoint. |
| **Authentication Boundary** | ❌ N/A | ❌ **Weak**: Any process on Core can read preferences and torrent metadata without auth. | ✅ **Zero Bypass**: Subnet whitelist is disabled; 100% of API endpoints require authentication. |
| **Secret Exposure** | ⚠️ Credentials stored inside Uptime Kuma database/UI. | ⚠️ No credentials, but unauthenticated endpoint exposed. | ✅ **Least Privilege**: Credentials stored in root-only `0400` files on Core filesystem; never visible in web UIs. |
| **Container Healthcheck** | N/A | Preserved | ✅ **Preserved**: `http://127.0.0.1:8180/` serves the WebUI HTML login page with HTTP 200 without auth. |
| **Recommendation** | Not viable | Deprecate | **Approved Target Architecture** |

---

## 4. Closing the Loopback Boundary: Tightened Preferences Contract

Once the authenticated probe is active, qBittorrent does not require loopback authentication bypass. The desired preferences can be tightened to:

```json
{
  "bypass_local_auth": false,
  "bypass_auth_subnet_whitelist_enabled": false,
  "bypass_auth_subnet_whitelist": "",
  "web_ui_reverse_proxy_enabled": true,
  "web_ui_reverse_proxies_list": "127.0.0.1",
  "web_ui_csrf_protection_enabled": true,
  "web_ui_host_header_validation_enabled": true,
  "web_ui_domain_list": "qbittorrent.tailebc581.ts.net;127.0.0.1;localhost"
}
```

### Impact Analysis
1. **Tailscale Access (`svc:qbittorrent`)**:
   - WebUI browser navigation displays login prompt.
   - Protected API queries without valid cookie return `403 Forbidden`.
2. **Host-Local Loopback Access (`127.0.0.1:8180`)**:
   - `GET /` returns `200 OK` (login page HTML). Container Docker healthcheck (`curl -fsS http://127.0.0.1:8180/`) remains **100% green**.
   - `GET /api/v2/app/preferences` returns `403 Forbidden` (host-local bypass eliminated!).
   - `GET /api/v2/transfer/info` returns `403 Forbidden` unless authenticated.
3. **Probe Execution**:
   - The probe issues `POST /api/v2/auth/login` with username and password from root-protected file.
   - Server returns `200 Ok.` and sets `SID` cookie.
   - Probe queries `/api/v2/transfer/info` with `Cookie: SID=...`, successfully parsing `connection_status`.
   - Probe pushes status to Uptime Kuma over localhost port 3002.
4. **Telemetry**:
   - Uptime Kuma receives heartbeats every 60 seconds; status page and alert notifications operate seamlessly.

---

## 5. Live Cutover & Operational Runbook

To apply this architecture safely without service disruption:

### Step 1: Create Uptime Kuma Push Monitor
In Uptime Kuma Web UI (`https://uptime-kuma.tailebc581.ts.net`):
1. Add new Monitor:
   - **Type**: `Push`
   - **Name**: `qBittorrent transfer status`
   - **Heartbeat Interval**: `60` seconds
   - **Heartbeat Retries**: `2`
   - **Resend Notification if Down X times**: `1`
2. Copy the generated Push URL (format: `http://127.0.0.1:3002/api/push/<TOKEN>`).

### Step 2: Provision Protected Secret Files on Core
On host `core`:
```bash
# Store Push target
sudo install -d -m 0700 /srv/homelab/secrets/qbittorrent
echo "http://127.0.0.1:3002/api/push/<TOKEN>" | sudo tee /srv/homelab/secrets/qbittorrent/uptime-kuma-push-url >/dev/null
sudo chown root:root /srv/homelab/secrets/qbittorrent/uptime-kuma-push-url
sudo chmod 0400 /srv/homelab/secrets/qbittorrent/uptime-kuma-push-url

# Verify webui credentials format
sudo chown root:root /srv/homelab/secrets/qbittorrent/webui-credentials
sudo chmod 0400 /srv/homelab/secrets/qbittorrent/webui-credentials
```

### Step 3: Install Probe and Enable Systemd Units
```bash
sudo install -d -m 0755 /usr/local/libexec/homelab
sudo install -m 0755 /srv/homelab/infra/hosts/core/operations/qbittorrent-transfer-monitor /usr/local/libexec/homelab/qbittorrent-transfer-monitor
sudo cp /srv/homelab/infra/hosts/core/systemd/qbittorrent-transfer-monitor.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now qbittorrent-transfer-monitor.timer

# Run immediate one-off verification
sudo /usr/local/libexec/homelab/qbittorrent-transfer-monitor --require-connected
```

### Step 4: Apply Strict Zero-Bypass Preferences
```bash
curl -fsS -X POST \
  --data-urlencode 'json={"bypass_local_auth":false,"bypass_auth_subnet_whitelist_enabled":false,"bypass_auth_subnet_whitelist":"","web_ui_reverse_proxy_enabled":true,"web_ui_reverse_proxies_list":"127.0.0.1","web_ui_csrf_protection_enabled":true,"web_ui_host_header_validation_enabled":true,"web_ui_domain_list":"qbittorrent.tailebc581.ts.net;127.0.0.1;localhost"}' \
  http://127.0.0.1:8180/api/v2/app/setPreferences
```

### Step 5: Reconcile Monitoring Seeds
Run the seed script to retire the old keyword monitor:
```bash
scripts/seed-kuma
```

---

## 6. Verifiable Evidence Template for Issue Closure

When live execution is completed with Leon's sign-off, close Issue #264 with:

```bash
# 1. Unauthenticated Tailscale preferences probe -> MUST BE 403
curl -sS -o /dev/null -w '%{http_code}\n' https://qbittorrent.tailebc581.ts.net/api/v2/app/preferences

# 2. Unauthenticated Loopback preferences probe -> MUST BE 403 (Zero Bypass Verified!)
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8180/api/v2/app/preferences

# 3. Loopback Login Page -> MUST BE 200 (Healthcheck verified)
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8180/

# 4. Probe execution output
sudo /usr/local/libexec/homelab/qbittorrent-transfer-monitor --require-connected
# Output: qBittorrent transfer monitor: reported transfer connected

# 5. Timer status
systemctl status qbittorrent-transfer-monitor.timer
```
