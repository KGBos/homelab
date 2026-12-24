<!-- hl-contract
service: svc:scrutiny
listen: 127.0.0.1:8084
data: /srv/homelab/appdata/scrutiny
secrets: none
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8084/
verified: pending
-->

# Scrutiny contract

- Private URL: `https://scrutiny.tailnet.example`
- Tailscale service: `svc:scrutiny`
- Loopback listener: `127.0.0.1:8084`
- Serve backend: `http://127.0.0.1:8084`
- State: `/srv/homelab/appdata/scrutiny`
- Deployment: `/srv/homelab/infra/apps/scrutiny` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Source image: `ghcr.io/analogj/scrutiny@sha256:18689773150d6b8b53c94a435f40f7b6e946fd4a6d40b44c64fa2154a5b38941`

## Purpose

Scrutiny is the Core-local hard-drive health dashboard. The omnibus container
collects S.M.A.R.T. data from host block devices and keeps historical drive
health and temperature data for operator inspection.

## Storage contract

- `/srv/homelab/appdata/scrutiny/config` is mounted at `/opt/scrutiny/config`.
- `/srv/homelab/appdata/scrutiny/influxdb` is mounted at `/opt/scrutiny/influxdb`.
- [`collector.yaml`](collector.yaml) adds the two Glyph drives, which the scan
  misses. The collector reads all drives every 5 minutes.
- The history is operational telemetry rather than irreplaceable user data, so
  this app declares `backup: none`.
- `/run/udev` is mounted read-only so the collector can discover device metadata.
- The container receives read/write device-cgroup permission for block devices
  plus `SYS_RAWIO`; `/dev` itself is mounted read-only. This permits `smartctl`
  ioctls without granting Docker `privileged` mode.

## Deploy

Deploy with [Ansible](../../ansible/README.md#core-apps), then check:

```bash
sudo docker ps -a --filter label=com.docker.compose.project=scrutiny
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8084/
```

## Advertise (Core)

Define `svc:scrutiny` first, then configure the Core service host:

```bash
sudo tailscale serve --yes --service=svc:scrutiny --https=443 http://127.0.0.1:8084
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8084/   # expect 200
curl -fsS -o /dev/null -w '%{http_code}\n' https://scrutiny.tailnet.example/
```

Repository onboarding does not establish live service state. Record a real
`verified:` date only after deployment, service definition/approval, and
end-to-end verification on Core.
