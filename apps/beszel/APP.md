<!-- hl-contract
service: svc:beszel
listen: 127.0.0.1:8090
data: /srv/homelab/appdata/beszel
secrets: /srv/homelab/secrets/beszel/beszel.env
backup: beszel-data.db
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:8090/
verified: 2026-08-10
-->

# Beszel Hub contract

- Private URL: `https://beszel.tailnet.example`
- Tailscale service: `svc:beszel`
- Loopback listener: `127.0.0.1:8090`
- Serve backend: `http://127.0.0.1:3110` via `infra/apps/service-gateway`
- State: `/srv/homelab/appdata/beszel`
- Deployment: `/srv/homelab/infra/apps/beszel` ([Ansible](../../ansible/README.md#core-apps), not on merge)
- Off-host source backup: `/Volumes/Onyx/homelab-migrations/beszel/20260729-1422`
- Source image digest: `sha256:897e807a065adf8e89e30ae0cd79d1f5e38fe84ccaffbc418bde9d3cdca4eacc`

## Restore source checksums

```text
9a4c9e42aed142fb4536e2b11a53add56836ffb51f869cdec0100bf7a50151ba  beszel-volume.tar.gz
89c68abe232129ba33570619dab4ae93615017a8d1f8d854e2436bd26f040521  docker-compose.monolith.yml
1315d3678bfb6949e3397e3abcbdb5d124aa91e43ac3f582fb623ad5ea1078ee  beszel.env
```

The `beszel.env` file is retained only as rollback evidence and must remain mode `0600`. It is not copied into the new deployment.

## Initial restore

1. Stop the Core Hub if running.
2. Move the existing appdata directory to a timestamped rollback path; do not overwrite it.
3. Create an empty `/srv/homelab/appdata/beszel` owned by the application runtime user.
4. Extract `beszel-volume.tar.gz` into that directory.
5. Start the pinned Compose deployment and verify its health endpoint and record counts.

The first deployment intentionally restores only the Hub. Core agent enrollment is a separate credential change after the Hub passes its migration gates.

## Nexus agent

Nexus uses the native Homebrew `beszel-agent` service rather than depending on Colima. Its protected environment file is `~/.config/beszel/beszel-agent.env`, and `HUB_URL` targets `https://beszel.tailnet.example` for an outbound authenticated WebSocket connection.

On 2026-07-29 the native agent was repointed from the retired local Hub (when this host was still named Monolith) to Core and verified healthy with fresh telemetry. The obsolete `Monolith Docker` record used the old `/beszel_socket/beszel.sock` path and was removed with its dependent telemetry after creating this consistent database backup:

```text
/srv/homelab/backups/beszel/pre-remove-monolith-docker-20260729-1750.db
SHA-256 c059afaff3a1b2e4a7a9a5df3bf9dcff5d1a2c1240e7756cd241dbd57ff8ff4b
```

SQLite `integrity_check` returned `ok` after cleanup.

## Core agent

Core uses the native `/opt/beszel-agent/beszel-agent` binary under the enabled `beszel-agent.service`. It connects outbound to `https://beszel.tailnet.example` and updates the existing `core` system record at `<core-lan-ip>`.

The systemd unit references protected credential files rather than embedding enrollment values:

```text
/etc/beszel-agent/key    root:beszel 0640
/etc/beszel-agent/token  root:beszel 0640
```

The service runs as the dedicated `beszel` user with `NoNewPrivileges=yes` and
uses `DOCKER_HOST=tcp://127.0.0.1:2376`, the GET-only socket proxy retained for
monitoring. The `beszel` account must not belong to the `docker` group.

## Mainframe agent

Mainframe runs `beszel-agent` as an automatic Windows service through NSSM. The service retained the original key and token but still targeted the retired Monolith-era Hub route, causing repeated WebSocket disconnects and leaving the Core Hub record down.

On 2026-07-29 the full service registry configuration was exported before changing only `HUB_URL`:

```text
C:\ProgramData\beszel-agent\backups\beszel-agent-before-aux-hub.reg
```

The agent now targets `https://beszel.tailnet.example`. After the service restart, its log recorded a successful WebSocket connection to the named Hub and the Core database changed Mainframe at `<lan-host-ip>` to `up` with fresh telemetry.

## Deferred fleet host

Colossus remains recorded as down. It was intentionally left asleep and untouched at the operator’s request; its agent audit and any required Hub URL repair are deferred. Obelisk and Ivan's MacBook Pro remain intentionally retained as offline laptop records.
