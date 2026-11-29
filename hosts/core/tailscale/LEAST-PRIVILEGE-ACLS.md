# Tailscale Named Services Least-Privilege ACL Policy Proposal

Status: **Proposal only** (Issue [#108](https://github.com/KGBos/homelab-infra/issues/108)).  
Owner: Security & Policy Engineer  
Scope: Tailnet ACL policy, Named Services (`svc:<name>`), and client access control.  
Guardrail: **Do NOT apply to live tailnet without explicit sign-off from the operator.**

---

## 1. Executive Summary & Objective

The homelab infrastructure exposes internal web services on Core via Tailscale Serve named services (`svc:<name>`). Each service terminates TLS on port 443 with MagicDNS hostnames.

An audit of the live tailnet policy (NET-02, 2026-08-30 and 2026-09-20) confirmed that access to all named services and nodes is currently governed by wildcard rules:
- Legacy ACL rule: `{"action": "accept", "src": ["*"], "dst": ["*:*"]}`
- Grants rule: `{"src": ["*"], "dst": ["*"], "ip": ["*"]}`

Because `src: ["*"]` matches every node and user on the tailnet (including untrusted, guest, or ephemeral nodes), named services lack least-privilege protection.

This document proposes a concrete, production-ready Tailscale ACL policy in HuJSON format that:
1. Replaces wildcard service reachability with explicit least-privilege grants restricting `tag:homelab-service` to authorized client identities: `tag:client`, `tag:admin`, and `group:operators`.
2. Preserves automated service registration and host binding via `autoApprovers`.
3. Defines explicit rules for administrative SSH and operations/backup traffic.
4. Includes an automated policy test suite (`tests`) to prevent regression.
5. Outlines a non-disruptive migration, pre-flight validation, and rollback procedure.

---

## 2. Audit of `hosts/core/tailscale/services.tsv`

The canonical service inventory (`hosts/core/tailscale/services.tsv`) defines 22 named Tailscale Services hosted on Core:

| Service Name (`svc:<name>`) | Backend Endpoint | Category | Sensitivity & Purpose |
| :--- | :--- | :--- | :--- |
| `svc:9router` | `127.0.0.1:3127` | AI & Routing | AI model router & proxy |
| `svc:actual-budget` | `127.0.0.1:3106` | Personal Finance | Financial data & account budgeting |
| `svc:beszel` | `127.0.0.1:3110` | Observability | System metrics hub & agent coordination |
| `svc:homepage` | `127.0.0.1:3119` | Portal | Main homelab dashboard |
| `svc:homebox` | `127.0.0.1:3122` | Asset Management | Home inventory & asset records |
| `svc:homebox-companion` | `127.0.0.1:3123` | Asset Management | Companion utility for Homebox |
| `svc:immich` | `127.0.0.1:3112` | Media / Personal | Personal photo and video library |
| `svc:paperless` | `127.0.0.1:3121` | Documents | Document indexing & OCR archive |
| `svc:pihole` | `127.0.0.1:3124` | Network / DNS | DNS sinkhole management console |
| `svc:qbittorrent` | `127.0.0.1:3115` | Transfer / Staging | IPTorrents seeding client (via gateway) |
| `svc:upsnap` | `127.0.0.1:3117` | Hardware Control | Wake-on-LAN and sleep management |
| `svc:uptime-kuma` | `127.0.0.1:3118` | Observability | Availability monitoring & status pages |
| `svc:vaultwarden` | `127.0.0.1:3120` | Security / Identity | Password vault (Bitwarden compatible) |
| `svc:home-assistant` | `127.0.0.1:3125` | Home Automation | IoT, sensors, and home automation hub |
| `svc:openhands` | `127.0.0.1:3130` | AI & Dev | Autonomous coding agent environment |
| `svc:lab` | `127.0.0.1:3090` | Launchpad | Core launchpad & recovery links |
| `svc:openspeedtest` | `127.0.0.1:3005` | Diagnostics | Bandwidth & latency diagnostics |
| `svc:librespeed` | `127.0.0.1:3006` | Diagnostics | Network speed testing |
| `svc:scrutiny` | `127.0.0.1:8084` | Storage Health | SMART drive monitoring & disk health |
| `svc:speedtest-tracker` | `127.0.0.1:8082` | Diagnostics | Scheduled speedtest history |
| `svc:stirling-pdf` | `127.0.0.1:8088` | Productivity | PDF manipulation suite |
| `svc:mealie` | `127.0.0.1:9925` | Personal / Recipes | Recipe database and meal planner |

All 22 services are bound to port `443/tcp` on their respective MagicDNS FQDNs. Highly sensitive services (`vaultwarden`, `actual-budget`, `immich`, `paperless`, `home-assistant`, `qbittorrent`) must never be accessible to unauthorized devices.

---

## 3. Concrete Tailscale ACL Policy Specification

Below is the proposed policy in Tailscale HuJSON format.

```jsonc
{
  // Declarative groups for human operators
  "groups": {
    "group:operators": [
      "operator@example.invalid" // Primary homelab administrator
    ]
  },

  // Tag ownership: defines which identities may tag devices
  "tagOwners": {
    "tag:admin": ["autogroup:admin"],
    "tag:ops": ["autogroup:admin"],
    "tag:client": ["autogroup:admin", "group:operators"],
    "tag:app": ["autogroup:admin"],
    "tag:gpu": ["autogroup:admin"],
    "tag:homelab-service": ["autogroup:admin"]
  },

  // Service host auto-approvers: authorized nodes can register VIP service names
  "autoApprovers": {
    "services": {
      "svc:*": ["tag:app", "tag:gpu"]
    }
  },

  // Least-privilege Grants replacing wildcard grants
  "grants": [
    // 1. Authorized client, operator, and workload telemetry access to Homelab Named Services
    // Allows clients, operators, and Core/GPU nodes to reach svc:<name> on port 443.
    // Core (tag:app) and GPU nodes (tag:gpu) require this grant so:
    //   - Uptime Kuma (on Core) can probe the 20 public HTTPS monitors via MagicDNS
    //   - Beszel agents on Core, Colossus, and Mainframe can push metrics to svc:beszel:443
    {
      "src": [
        "tag:client",
        "tag:admin",
        "group:operators",
        "tag:app",
        "tag:gpu"
      ],
      "dst": [
        "tag:homelab-service"
      ],
      "app": {
        "tailscale.com/cap/services": [
          {
            "ports": ["tcp:443"]
          }
        ]
      }
    },

    // 2. Kopia off-host backup grant: Core (tag:app) connects to Kopia Server on Nexus
    {
      "src": ["tag:app"],
      "dst": ["tag:ops"],
      "ip": ["tcp:51516"]
    }
  ],

  // Traditional ACL rules for node-to-node management (SSH, SMB)
  "acls": [
    // Administrative SSH: operators and admin devices to infrastructure nodes
    {
      "action": "accept",
      "src": ["tag:admin", "group:operators"],
      "dst": [
        "tag:app:22",
        "tag:gpu:22",
        "tag:ops:22"
      ]
    },

    // Dedicated Samba access to Core (operator operator only)
    {
      "action": "accept",
      "src": ["tag:admin", "group:operators"],
      "dst": ["tag:app:445"]
    }
  ],

  // Tailscale SSH policy
  "ssh": [
    {
      "action": "accept",
      "src": ["group:operators", "tag:admin"],
      "dst": ["tag:app", "tag:gpu", "tag:ops"],
      "users": ["operator", "root"]
    }
  ],

  // Automated policy assertion tests to ensure no regressions
  "tests": [
    {
      "src": "operator@example.invalid",
      "accept": [
        "tag:homelab-service:443",
        "tag:app:22",
        "tag:app:445"
      ]
    },
    {
      "src": "tag:client",
      "accept": [
        "tag:homelab-service:443"
      ],
      "deny": [
        "tag:app:22",
        "tag:app:445",
        "tag:app:8180",
        "tag:app:3115"
      ]
    },
    {
      "src": "tag:app",
      "accept": [
        "tag:homelab-service:443",
        "tag:ops:51516"
      ],
      "deny": [
        "tag:app:22"
      ]
    },
    {
      "src": "tag:gpu",
      "accept": [
        "tag:homelab-service:443"
      ],
      "deny": [
        "tag:app:22",
        "tag:app:445"
      ]
    }
  ]
}
```

---

## 4. Key Security Invariants & Benefits

1. **Elimination of Wildcard Reachability**:
   Untagged guest devices, third-party shared nodes, or unauthenticated nodes can no longer access `tag:homelab-service` or internal backend ports.
2. **Strict Port Scope (`tcp:443`)**:
   Clients are restricted strictly to port 443 via Tailscale Service VIPs. Internal container ports (e.g. `8180` for qBittorrent WebUI, `3115` for gateway backend, `3120` for Vaultwarden internal) cannot be directly reached by client devices over Tailscale.
3. **Decoupled Roles**:
   - `tag:client`: Client devices (laptops, phones, tablets) permitted to consume homelab applications.
   - `tag:admin`: Operator administrative workstations.
   - `group:operators`: Authenticated Tailscale user identities.
   - `tag:app`: Workload hosts (e.g., Core).
   - `tag:gpu`: GPU compute workers (e.g., Colossus).
   - `tag:ops`: Monitoring, backup, and automation controllers (e.g., Nexus).
4. **Regression Protection**:
   The `tests` section ensures that Tailscale's policy compiler rejects any future modification that accidentally exposes management ports or denies legitimate client service access.
5. **Telemetry & Service Monitoring Preservation**:
   - Workload nodes (`tag:app` and `tag:gpu`) are explicitly granted access to `tag:homelab-service:443`.
   - This ensures Uptime Kuma (running on Core) can probe all 20 public HTTPS monitors on their respective MagicDNS service endpoints (`https://<service>.tailnet.example`).
   - Beszel agents running on Core, Colossus, and Mainframe can stream system metrics outbound to Beszel Hub via WebSocket ingress (`https://beszel.tailnet.example:443`). Legacy inbound collection on port 45876 is completely retired in favor of modern outbound WSS ingress.

---

## 5. Rollback & Migration Procedure

### Pre-flight Safety Gate (Operator-Executed)
1. **Export Live Policy to Timestamped File**:
   ```bash
   BACKUP_FILE="/srv/homelab/backups/tailscale-acl-pre-108-$(date +%Y%m%d%H%M%S).json"
   sudo bash -c "set -a; source /srv/homelab/secrets/tailscale/api.env; \
     curl -fsS -u \"\$TAILSCALE_API_KEY:\" https://api.tailscale.com/api/v2/tailnet/-/acl" \
     > "$BACKUP_FILE"
   ```
2. **Validate Syntax and Tests via API Preview**:
   ```bash
   sudo bash -c 'set -a; source /srv/homelab/secrets/tailscale/api.env; \
     curl -fsS -X POST -H "Content-Type: application/json" -u "$TAILSCALE_API_KEY:" \
     -d @proposed-acl.json https://api.tailscale.com/api/v2/tailnet/-/acl/validate'
   ```
3. **Verify Client Tagging**:
   Ensure all active client devices (the operator’s MacBook, iPhone, etc.) are assigned `tag:client` or owned by `operator@example.invalid` before applying.

### Application Gate
Only apply after explicit authorization from the operator:
```bash
sudo bash -c 'set -a; source /srv/homelab/secrets/tailscale/api.env; \
  curl -fsS -X POST -H "Content-Type: application/json" -u "$TAILSCALE_API_KEY:" \
  -d @proposed-acl.json https://api.tailscale.com/api/v2/tailnet/-/acl'
```

### Rollback
If any legitimate client or service is impacted, immediately restore the pre-change backup:
```bash
# Resolve the exact most recent pre-change backup file
RESTORE_FILE="$(ls -t /srv/homelab/backups/tailscale-acl-pre-108-*.json 2>/dev/null | head -n 1)"
if [[ -z "$RESTORE_FILE" || ! -f "$RESTORE_FILE" ]]; then
  echo "Error: Pre-change backup file not found!" >&2
  exit 1
fi

sudo bash -c "set -a; source /srv/homelab/secrets/tailscale/api.env; \
  curl -fsS -X POST -H 'Content-Type: application/json' -u \"\$TAILSCALE_API_KEY:\" \
  -d @\"$RESTORE_FILE\" https://api.tailscale.com/api/v2/tailnet/-/acl"
```

---

## 6. Decision Options for the operator

- **Option A (Recommended - Structured Least Privilege)**:
  Adopt the proposed ACL policy. Restrict `tag:homelab-service` to `tag:client`, `tag:admin`, and `group:operators`. Tag operator devices as `tag:client`.
- **Option B (User-Identity Bound)**:
  Restrict service grants strictly to `group:operators` (no device tags required for personal devices, but all devices must be authenticated under `operator@example.invalid`).
- **Option C (Defer / Keep Wildcard)**:
  Retain current tailnet-wide open access and accept the finding until additional client tag classification is completed.
