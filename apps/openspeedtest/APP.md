<!-- hl-contract
service: svc:openspeedtest
listen: 127.0.0.1:3005
data: none
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:3005/
verified: 2026-08-16
-->

# openspeedtest contract

- Loopback listener: `127.0.0.1:3005`
- Deployment: `/srv/homelab/infra/apps/openspeedtest` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Secrets: none.
- Source image digest: `sha256:1745e913f596fe98882b286a67751efdae74774e9caa742a4934bb056e8748d2` (`docker.io/openspeedtest/latest`)
- In-memory HTML5 speed test for client-to-server throughput testing.
