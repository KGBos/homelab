<!-- hl-contract
service: none
listen: 127.0.0.1:9095
data: /srv/homelab/appdata/prometheus
secrets: /srv/homelab/secrets/prometheus/ntfy-url
backup: none
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:9095/-/healthy
verified: 2026-12-05
-->

# prometheus contract

- The homelab's one Prometheus, with its Alertmanager (`127.0.0.1:9096`). ntfy is the only pager.
- Deployment: `/srv/homelab/infra/apps/prometheus` ([Ansible](../../ansible/README.md#core-apps), not on merge); not deployed yet.
- Backup: none. Config is in Git; the metric history (90 days) is allowed to be lost.
- Alert `TorBoxDailyData`: more than 500 GB into liteflix-server's `enp0s6` in 24 h. This is all
  internet ingress, so an upper bound on TorBox data. It needs 24 h of history to be complete.
- Alert `TorBoxDataMissing`: no series for 15 minutes.
- Alert `DiskFullWithin7Days`: the last day's trend reaches empty within 7 days.
- Alert `DiskAlmostFull`: a filesystem is more than 90% full.
- Alert `DiskMetricsMissing`: no node_exporter data for 15 minutes.

## Before the first deploy

Both images run as UID 65534. The ntfy URL holds the topic, so it is never printed:

```bash
sudo install -d -m 0750 -o 65534 -g 65534 /srv/homelab/appdata/prometheus /srv/homelab/appdata/alertmanager
sudo install -d -m 0755 /srv/homelab/secrets/prometheus
sudo sh -c 'umask 077; . /srv/homelab/secrets/uptime-kuma/ntfy.env &&
  printf %s "${NTFY_SERVER%/}/$NTFY_TOPIC?template=alertmanager" > /srv/homelab/secrets/prometheus/ntfy-url &&
  chown 65534:65534 /srv/homelab/secrets/prometheus/ntfy-url'
```

## node_exporter on the hosts (live step, separate go-ahead)

Install the distro package on Core and liteflix-server, and enable its service. Core's
exporter listens on loopback only; liteflix-server's listens on its tailnet address only
(port 9100), never a public interface. The forecast needs a day of history before it can fire.
