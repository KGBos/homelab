<!-- hl-contract
service: svc:actual-budget
listen: 127.0.0.1:5006
data: /srv/homelab/appdata/actual-budget
secrets: none
backup: actual-budget
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:5006/
verified: 2026-08-10
-->

# Actual Budget contract

- Private URL: `https://actual-budget.tailnet.example`
- Tailscale service: `svc:actual-budget`
- Loopback listener: `127.0.0.1:5006`
- Serve backend: `http://127.0.0.1:3106` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/actual-budget`
- Deployment: `/srv/homelab/infra/apps/actual-budget` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image digest: `sha256:24645e971da6bb1a1f953d6859e307a0b29be1e8b4130a35b3220c209b5b860c` (`actualbudget/actual-server:26.10.0`)
- Off-host source backup: `/Volumes/Onyx/homelab-migrations/actual-budget/`

## Source-of-truth findings

The authoritative Nexus deployment was `~/docker/actual-budget`. Compose mounted that directory as `/data`. Authoritative state is:

```text
server-files/account.sqlite
user-files/*.blob
user-files/*.sqlite
.migrate
```

The desktop app under `/Applications/Actual.app` and `~/Library/Application Support/Actual` is a client shell only; its bundled `actual-server/user-files` was empty. `~/Documents/Actual` was empty. Actual is not yet present under other `lab/homelab/apps` trees.

## Storage contract

All server state lives on Core local disk under `/srv/homelab/appdata/actual-budget`. The container runs as UID/GID `1000:1000`, binds only `127.0.0.1:5006`, drops all capabilities, and enables `no-new-privileges`.

## Backup and rollback gate

Frozen Nexus source on Onyx:

```text
/Volumes/Onyx/homelab-migrations/actual-budget/20260802-130727
```

```text
d9ad7efc0926f05d03be8950b15ed038ae1a0f1279db5af1593f08ffcba3d0a3  .migrate
db1d9c88f759c43347cc3b4463c16b83d47a7c0fa98115022c2fbde5c4400574  server-files/account.sqlite
618ca4dd37ee493ed5ff23b747b849c29b2df4dbe81106ecf78d8fb6c57a5215  user-files/file-8a32a3c6-4715-4e42-86f5-b44c98a53eb3.blob
47be15690d2455e6eed94b9d7495df4ff5c942b46582afa57e1fce64bdf7dac2  user-files/file-eb89145c-adda-4f61-b21f-669fc466605d.blob
ae389c10fec86b37c776ad63a996708bfe0d53e7f550985ef90a67f7a9e09b3f  user-files/group-44bbc179-3fd7-4e7f-a8b8-94c328d4a32e.sqlite
f4805dea3847a66f1d50ebad4e8f82ce88eac6940e63799f7b431413d64da5f1  user-files/group-bea00ccd-1797-4aa5-9104-9d509e7c4564.sqlite
```

Core also holds the same SHA256SUMS under `/srv/homelab/backups/actual-budget/`. The Nexus directory and stopped container remain intact for rollback.

## Restore acceptance gates

- Container is healthy and `/health` returns success on `127.0.0.1:5006`.
- `server-files/account.sqlite` and both budget blobs are present with matching SHA-256 vs the Onyx freeze.
- The only host listener is `127.0.0.1:5006`.
- `svc:actual-budget` serves the private HTTPS URL after Tailscale approval.
- Nexus container remains stopped after cutover.

## Current status

Migrated 2026-08-02. Core `actual-server` is healthy on `127.0.0.1:5006` with checksum-matched state. Canonical HTTPS `https://actual-budget.tailnet.example` is live via `svc:actual-budget`. The temporary `core:5006` Serve route was removed after cutover. Nexus container `actual-budget-actual_server-1` remains stopped; `~/docker/actual-budget` is retained for rollback.

## Cutover and rollback

1. Confirm Nexus container is stopped.
2. Restore/rsync the frozen data into `/srv/homelab/appdata/actual-budget`.
3. Deploy pinned Compose from `/srv/homelab/infra/apps/actual-budget`.
4. Verify loopback health and file checksums.
5. Advertise `svc:actual-budget` → `http://127.0.0.1:3106` (service-gateway → app `:5006`).
6. Point the Actual desktop/mobile clients at the new HTTPS URL.
7. After `svc:actual-budget` is approved, remove the temporary `core:5006` Tailscale Serve route.

If Core validation fails, stop the Core stack and leave Nexus data untouched; restart the Nexus compose only if a temporary local server is required.
