<!-- hl-contract
service: svc:mealie
listen: 127.0.0.1:9925
data: /srv/homelab/appdata/mealie
secrets: none
backup: mealie/mealie.db, mealie-appdata.tar.gz
verify: curl -fsS -o /dev/null -w '%{http_code}' http://127.0.0.1:9925/api/app/about
verified: 2026-11-28
-->

# Mealie contract

- Private URL: `https://mealie.tailebc581.ts.net`
- Tailscale service: `svc:mealie`
- Loopback listener: `127.0.0.1:9925`
- Serve backend: `http://127.0.0.1:9925` (direct service route)
- State: `/srv/homelab/appdata/mealie` (SQLite database, recipe images, and
  Mealie's own backup archives, mapped to `/app/data`)
- Deployment: `/srv/homelab/infra/apps/mealie` (`scripts/deploy mealie`)
- Secrets: none. Mealie uses its built-in password login; credentials are never
  stored in Git.
- Source image digest: `sha256:6066c29eca95a6cac640ecadf734799522f3b646ee4a714e0d13ce795d989ba2`
  (`ghcr.io/mealie-recipes/mealie:v3.25.1`, linux/amd64)

## Purpose

Private family recipe management, meal planning, shopping lists, and recipe
imports. This is a single-container SQLite deployment sized for the household
use case; it stays on Core-local storage so SQLite is not placed on NFS or SMB.

## Configuration

- `BASE_URL` is the named private URL used for notifications and callbacks.
- `ALLOW_SIGNUP` is disabled. On first deployment, use the documented initial
-  credentials from Mealie's [installation checklist](https://docs.mealie.io/documentation/getting-started/installation/installation-checklist/#step-4-startup), change the password immediately, and keep registration disabled.
- `DEFAULT_GROUP` and `DEFAULT_HOUSEHOLD` start at `Home` and `Family`; adjust
  them in Mealie after the first login if the household naming should differ.
- SMTP and AI integrations are intentionally not configured by this scaffold;
  add credentials under `/srv/homelab/secrets/mealie/` only with a separate
  reviewed change.

## Backup and restore

The Core backup creates `mealie/mealie.db` with SQLite's online backup command
and archives the remaining `/app/data` contents as `mealie-appdata.tar.gz`,
excluding the live database and WAL sidecars. This preserves database
consistency while retaining recipe images and Mealie-generated backup files.

Run the isolated database check with:

```bash
scripts/backup restore-test mealie
```

The backup archive is staged under `/srv/homelab/backups/automated` and follows
the normal off-host replication policy. Mealie's own UI backup/restore remains
available at `/admin/backups` for an application-level export or import.

## Advertise (Core)

Requires the service definition to exist first (`Self.CapMap["services/mealie"]`).
Then configure the service-scoped route:

```bash
sudo tailscale serve --yes --service=svc:mealie --https=443 http://127.0.0.1:9925
```

## Verify

```bash
curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9925/api/app/about
scripts/serve status mealie
curl -fsS -o /dev/null -w '%{http_code}\n' https://mealie.tailebc581.ts.net/api/app/about
```

Verified 2026-11-28: deployed on Core, `svc:mealie` defined and advertised
(`scripts/serve status mealie` ONLINE, HTTPS 200), and the default first-account
password changed. Auto-deploys from master since then.
