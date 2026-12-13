<!-- hl-contract
service: svc:stirling-pdf
listen: 127.0.0.1:8088
data: none
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8088/
verified: 2026-08-29
-->

# stirling-pdf contract

- Loopback listener: `127.0.0.1:8088`
- Tailscale service: `svc:stirling-pdf` (`https://stirling-pdf.tailnet.example`)
- Deployment: `/srv/homelab/infra/apps/stirling-pdf` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Data: none (stateless in-memory/temp document processing toolbox)
- Secrets: none
- Backup: none
- Source image digest: `sha256:bc5dcc1c024f57ab698439ae0bdde2118c33dfb821d379b6de9bf57ffc96e38e` (`docker.io/stirlingtools/stirling-pdf:latest-ultra-lite`)
- Resource limit: `mem_limit: 1g`, `cpus: 1.0`

## Purpose

Stirling-PDF provides a private, locally hosted web UI and API for PDF manipulation
(merge, split, convert, watermark, redact, sign, and page reordering) directly
on Core. It complements Paperless by providing ad-hoc document manipulation without
ingesting files into the archive database.

## Ingress & Routing

- `svc:stirling-pdf` routes private tailnet traffic directly to Core loopback `http://127.0.0.1:8088`.
- Container maps internal port `8080` to loopback `127.0.0.1:8088`.
- No authentication is required for internal tailnet usage (`DOCKER_ENABLE_SECURITY=false`).

## Verification

```bash
# Loopback health check
curl -fsS -o /dev/null -w '%{http_code}
' http://127.0.0.1:8088/

# Tailscale service status
curl -sS -o /dev/null -w '%{http_code}\n' https://stirling-pdf.tailnet.example/
```
