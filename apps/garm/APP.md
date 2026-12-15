<!-- hl-contract
listen: 127.0.0.1:9997
data: /srv/homelab/appdata/garm
backup: garm.db
verify: test "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:9997/api/v1/controller-info)" = 401
-->

# GARM (Core runner control plane)

GARM (`cloudbase/garm`) is the Core control plane that manages ephemeral GitHub Actions runners via GitHub's outbound Scale Set long-polling API. Job scheduling needs no inbound public endpoint; the only inbound public path is the Tailscale Funnel `/webhooks` route described below.

## Architecture & Boundaries

- **Loopback API:** The Compose service publishes the API strictly to `127.0.0.1:9997` on Core; port 9997 is never published on a LAN or public interface. Reach the API over Tailscale SSH port forwarding (`ssh -L 9997:127.0.0.1:9997 ...`) or from Core itself.
- **Private tailnet WebUI:** Browsers reach the WebUI privately over the tailnet through Tailscale Serve on port `8447` — not through Funnel, and not on the LAN. Serve only changes how tailnet devices reach the same loopback API.
- **Funnel `/webhooks` only:** Tailscale Funnel exposes exactly one path, `/webhooks`, to the loopback API. Every other path (API, WebUI, metrics) stays unfunnelled. GitHub deliveries to `/webhooks` are HMAC-signed; the signing secret lives only in the encrypted server-side state (`garm.db`, protected by `[database].passphrase`) and is never committed.
- **Host health watchdog:** Core runs `garm-host-watchdog`, which probes controller health every 15 seconds using the same unauthenticated `controller-info` check as the contract `verify:` above (a `401` there means the server is up and its auth middleware is answering). A failed probe is a host-health failure, not a runner problem.
- **Disk garbage collection:** Each runner host's private provider config sets `[host_gc]` limits for the provider's host disk probe. Upstream v0.2.16 defaults: disk probe every 15 minutes, cache volumes past a 30-minute grace and images past a 24-hour grace are reclaim candidates (keeping 1 previous image per lineage), soft pressure below `min(20%, 50 GiB)` free space and hard pressure below `min(10%, 20 GiB)`. In this provider release the GC round only logs its decisions; it deletes no cache volume and no image.
- **Pull-through mirror:** DinD sidecars pull Docker Hub base images through the Core LAN registry mirror ([`apps/registry-mirror`](../registry-mirror/APP.md), port 5000) via the provider config's `registry_mirrors` setting, so builds pull at LAN speed and stay clear of Docker Hub anonymous rate limits. Dockerd falls back to Docker Hub when the mirror is unreachable. The mirror is plain HTTP and stays on the trusted LAN/tailnet.
- **Runner image:** Pools run `ghcr.io/kgbos/garm-runner-noble`, rebuilt weekly by [`.github/workflows/build-garm-runner-image.yml`](../../.github/workflows/build-garm-runner-image.yml) from garm-provider-docker v0.2.16 on the latest `myoung34/github-runner:ubuntu-noble` base.
- **Runtime state:** `/srv/homelab/appdata/garm/config` stores `config.toml`, `garm.db` (SQLite encrypted at rest via `[database].passphrase`), and deployed per-host provider configs (`providers/*.toml`).
- **External providers:** `/srv/homelab/appdata/garm/providers.d` is mounted read-only (`/opt/garm/providers.d:ro`) and holds the external `garm-provider-docker` binary installed during host setup.
- **No secrets or private topology in Git:** Real secrets (`[jwt_auth].secret`, `[database].passphrase`), GitHub tokens/registrations, and private runner-host provider configs (`providers/*.toml`) live outside this public repository and are provisioned on Core at deploy time.

## Deployment & First-Time Setup

1. Create `/srv/homelab/appdata/garm/config/providers` and `/srv/homelab/appdata/garm/providers.d` on Core (restricted permissions, owned by the deployment user).
2. Install the `garm-provider-docker` binary into `/srv/homelab/appdata/garm/providers.d/garm-provider-docker`.
3. Copy `config.toml.example` to `/srv/homelab/appdata/garm/config/config.toml`, replace every `CHANGE_ME` secret with random values generated on Core, and place the host-specific `providers/*.toml` files in `/srv/homelab/appdata/garm/config/providers/`.
4. Preview and apply with Ansible from an up-to-date checkout:
   ```bash
   ansible-playbook -i "$I" ansible/apps.yml -e apps=garm --check --diff
   ansible-playbook -i "$I" ansible/apps.yml -e apps=garm
   ```
5. Apply the host-side exposure and settings that are deliberately not in this public repository: Tailscale Funnel for the `/webhooks` path only, Tailscale Serve for the private WebUI on `:8447`, and the `garm-host-watchdog` 15-second health probe on Core. In each runner host's private provider config, set `registry_mirrors` to the LAN mirror (`http://<core-lan-or-tailnet-host>:5000`) and the `[host_gc]` disk limits for that host.
6. Register GitHub credentials, repositories, and scale sets via `garm-cli` once the container is healthy.
