<!-- hl-contract
service: none
listen: 127.0.0.1:26730
data: /srv/homelab/appdata/potionui
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:26730/health
verified: 2026-12-15
-->

# potionui contract

- Pilot under Leon's recorded Decision 0005 waiver (2026-12-15), this pilot only: main studio on Core dispatching to one worker on Mainframe (next phase). No high-availability claim.
- Loopback only until Leon claims the owner account himself over a private SSH tunnel. No Tailscale service row yet; add `svc:potionui` only after the claim.
- State: `/srv/homelab/appdata/potionui` (`storage/` runtime state including accounts and, until claimed, the setup claim token; `models/` model library), mapped to `/app/storage` and `/app/models`.
- Deployment: `/srv/homelab/infra/apps/potionui` (Ansible core-apps on the live host; pilot definition currently unmerged in the Core checkout, tracked-modified until the PR path lands it).
- Secrets: none yet. The worker token (next phase) goes in the normal secret stores on Core and Mainframe and is entered in Admin > Backends by the owner; never in chat or Git.
- Backup: none for the pilot (fresh empty state; a host backup run was taken before first deploy). Revisit before real use: `storage/` will hold accounts and history.
- Source image: `ghcr.io/potionui/potionui:v0.4.0@sha256:1644cdc511fb99f4c110759ef7f366c44941394c0f50655eb69136edef84f878` (15.5 GB; CUDA stack unused on Core, generations dispatch to the worker).
- Resource limit: `mem_limit: 4g`, `cpus: 2.0`. Idle memory observed about 1 GiB in the GPU-less smoke test.
- Smoke test 2026-12-15: pinned image booted with no NVIDIA device on Core, container healthy, `GET /health` 200 `{"status":"healthy"}`, `GET /` 200. Only no-GPU/NVML warnings in the log.

## Claim (owner only, before any exposure)

1. From Nexus: `ssh -N -L 26730:127.0.0.1:26730 core`
2. Open `http://localhost:26730` and create the owner account. When asked for a claim code, read it yourself from the Core service log (`docker logs potionui`, line `Claim code:`) or from `/srv/homelab/appdata/potionui/storage/setup_claim_token` on Core over SSH. The code stops working once the owner exists.

## Rollback

```bash
cd /srv/homelab/infra/apps/potionui && docker compose down
```

Then remove the app folder and its `config/managed-apps.txt` line (via PR), stop any worker, delete the worker token on both hosts, and keep `/srv/homelab/appdata/potionui` until Leon says delete.
