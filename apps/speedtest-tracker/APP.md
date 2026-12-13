<!-- hl-contract
service: svc:speedtest-tracker
listen: 127.0.0.1:8082
data: /srv/homelab/appdata/speedtest-tracker
secrets: /srv/homelab/secrets/speedtest-tracker/speedtest-tracker.env
backup: speedtest-tracker/database.sqlite, speedtest-tracker-appdata.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8082/
verified: 2026-08-16
-->

# speedtest-tracker contract

- Loopback listener: `127.0.0.1:8082`
- Deployment: `/srv/homelab/infra/apps/speedtest-tracker` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Data: `/srv/homelab/appdata/speedtest-tracker`
- Secrets: `/srv/homelab/secrets/speedtest-tracker/speedtest-tracker.env` (Laravel `APP_KEY`)
- Source image digest: `sha256:dc439a8bbadd3d0d4a4af4ee64bf30a6db9ced425c00ac12ea2ff04e15669ed1` (`lscr.io/linuxserver/speedtest-tracker`)
- Automated hourly ISP performance tracking.
- SQLite state (`/config/database.sqlite`) makes this app stateful. Deploys take no
  backup of their own; the nightly backup covers it.
