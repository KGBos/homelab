<!-- hl-contract
listen: 127.0.0.1:9997
data: /srv/homelab/appdata/garm
backup: garm.db
verify: test "$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1:9997/api/v1/controller-info)" = 401
-->

# GARM (Core runner control plane)

GARM (`cloudbase/garm`) is the Core control plane that manages ephemeral GitHub Actions runners via GitHub's outbound Scale Set long-polling API (no inbound public webhook or Tailscale Funnel endpoint is required).

## Architecture & Boundaries

- **Loopback API & WebUI:** Bound strictly to `127.0.0.1:9997`. Reach it over Tailscale SSH port forwarding (`ssh -L 9997:127.0.0.1:9997 ...`), never by publishing port 9997 on a LAN or public interface.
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
5. Register GitHub credentials, repositories, and scale sets via `garm-cli` once the container is healthy.
