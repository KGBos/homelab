<!-- hl-contract
service: svc:librespeed
listen: 127.0.0.1:3006
data: none
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:3006/
verified: 2026-08-16
-->

# librespeed contract

- Loopback listener: `127.0.0.1:3006`
- Deployment: `/srv/homelab/infra/apps/librespeed` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Secrets: none.
- Lightweight open-source speedtest suite.
