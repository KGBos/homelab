<!-- hl-contract
service: svc:upsnap
listen: 127.0.0.1:8095
data: /srv/homelab/appdata/upsnap
secrets: /srv/homelab/secrets/upsnap/upsnap.env, /srv/homelab/secrets/upsnap/id_ed25519
backup: upsnap-appdata.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8095/
verified: 2026-08-10
-->

# UpSnap contract

- Private URL: `https://upsnap.tailnet.example`
- Tailscale service: `svc:upsnap`
- Loopback listener: `127.0.0.1:8095`
- Serve backend: `http://127.0.0.1:3117` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/upsnap`
- Deployment: `/srv/homelab/infra/apps/upsnap` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Scan range: `10.0.0.0/22`

## Backup

Stateful app (`config/stateful-apps.txt`). `backups/homelab-backup.sh` produces `upsnap-appdata.tar.gz` (tar of `/srv/homelab/appdata/upsnap`). On a fresh host or before first deploy, the pre-deploy backup hook skips the archive cleanly (`not deployed yet`); once deployed, the snapshot fails closed if the appdata directory is missing or unreadable.

## Managed hosts

UpSnap wakes Mainframe and Colossus. Their LAN IPs, Ethernet MACs and
Tailscale shutdown targets live in UpSnap's own configuration on Core and in the
private host inventory, not in this repository.

Wake test status: Mainframe and Colossus both pass attended full-shutdown-to-Wake-on-LAN tests. Colossus passed after enabling `Power On By PCI-E` and disabling ErP/max-power-saving.

UpSnap uses host networking because Wake-on-LAN broadcasts must leave Core on the physical LAN. The web listener remains loopback-only, the container runs as UID/GID 1000, all capabilities are dropped except `NET_RAW`, and `no-new-privileges` is enabled.

## Reachability recovery rule

If Mainframe or Colossus does not answer an expected SSH, Tailscale, or application-health check, send the configured UpSnap Wake-on-LAN action first and wait for the host to rejoin the LAN and Tailscale before treating the workload as failed. Mainframe can be woken for routine managed-workload recovery. Colossus is shared and must not be woken unless the operator has authorized that use. A failed wake is investigated as a power or network problem before changing application configuration.

## Delegated user access

`sergey` is a standard UpSnap user, not a superuser. His account has only the following persisted permissions:

| Host | Read | Update | Delete | Power |
| --- | --- | --- | --- | --- |
| Colossus | yes | no | no | yes |
| Mainframe | no | no | no | no |
| Nexus | no | no | no | no |

He cannot create devices or edit device groups. The Power permission covers the Colossus actions exposed by UpSnap: wake, sleep, reboot, and shutdown. Credentials are intentionally not recorded in this repository.

## Shutdown safety contract

UpSnap executes each configured shutdown string as shell inside its container. Do not use `sshpass`, plaintext passwords, disabled host-key checking, a Docker socket mount, or an unrestricted SSH private key.

Shutdown is enabled only after each target has a dedicated key whose remote authorization is restricted to one exact poweroff action. Host keys are pinned. Each host is tested separately while the operator is present, and Colossus ownership/availability is checked before shutdown.

Mainframe's UpSnap shutdown command must explicitly use the pinned host-key file, dedicated key, and fixed Tailscale address:

```text
ssh -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/app/known_hosts -i /run/secrets/upsnap_shutdown_key operator@192.0.2.11 shutdown
```

Colossus uses the same options with `operator@192.0.2.12`. The shutdown path deliberately does not use `{{ DEVICE_IP }}` because the device records use LAN addresses for ping and Wake-on-LAN, while Windows SSH is reached privately over Tailscale.

The word `shutdown` is only a request marker. Each Windows `authorized_keys` entry must ignore the requested command and force one reviewed `Stop-Computer -Force` action. Do not install the key without that forced-command restriction.

The forced command runs `C:/ProgramData/ssh/upsnap-shutdown.ps1`. The script independently rejects any original SSH command other than the exact word `shutdown`, then invokes Windows `shutdown.exe`. The key also uses OpenSSH's `restrict` option.

## Sleep safety contract

UpSnap's Sleep action is separate from Shutdown and uses the SR-G Sleep-on-LAN agent on each Windows worker.

- Executable: `C:\ProgramData\SleepOnLan\sol.exe`
- Configuration: `C:\ProgramData\SleepOnLan\sol.json`
- Startup owner: Windows Scheduled Task `SleepOnLan`, running as SYSTEM with restart-on-failure
- Transport: authenticated HTTP on TCP port 8009
- Source image digest: `sha256:d00125c02c8565327c37bd92124b2bd804fe5e29d30b19be374f456262c11a27` (`docker.io/seriousm4x/upsnap`)
- Firewall: inbound TCP 8009 is allowed only from Core at `<core-lan-ip>` on the Private profile
- Authentication: unique credentials per host, retained in the target configuration and UpSnap device record but never committed to Git or copied into this runbook
- Disabled surface: the unauthenticated UDP/reversed-MAC listener is not enabled

Core successfully queried `/state/local?format=JSON` on both workers, and the UpSnap dashboard shows a separate Sleep button for Mainframe and Colossus. Attended Sleep, offline-state, and Wake-on-LAN tests passed on both hosts.
