# Core small-state inventory for off-host recovery

This inventory defines the current small-state backup boundary relevant to
issue [#226](https://github.com/KGBos/homelab-infra/issues/226). It describes
what the repository's local backup currently captures. The Nexus Kopia off-host
copy (`kopia-core-snapshot.sh`) stages the stamp's database dumps (including the
per-app SQLite copies in subdirectories), encrypted
secrets, Git bundle, host-config snapshot, optional deployment metadata, manifest
and checksums, but not the other app archives (their live appdata is snapshotted
separately). That copy's restore remains undrilled. The source of truth for the generated stamp is
[`homelab-backup.sh`](./homelab-backup.sh).

## Candidate recovery set

The candidate off-host recovery set is one **complete, successful stamp** from
`/srv/homelab/backups/automated/`, including its manifest and checksums. A
partial run under `automated/failed/` is not a recovery candidate. The candidate
off-host artifact boundary is one complete stamp; no off-site copy exists.

| Artifact class | Current contents | Recovery purpose and notes |
| --- | --- | --- |
| Relational databases | PostgreSQL custom-format dumps for Immich, LiteLLM, Dograh, Paperless, and conditionally deployed Photos | Application database state. Immich's dump does not include its original media library. |
| SQLite databases | Open WebUI, Beszel Hub, Uptime Kuma, Vaultwarden, Actual Budget, Home Assistant, Homebox, Mealie, and Speedtest Tracker | Consistent database copies validated by the backup process. |
| Application files and supporting state | Actual Budget, Uptime Kuma, Vaultwarden, Paperless, Home Assistant, Homebox and Companion, Mealie, Speedtest Tracker, Pi-hole, Dograh MinIO, and conditionally deployed UpSnap, 9Router, and OpenHands | App-specific files paired with the database or service state listed in the backup policy. Some archives contain credentials or encryption material. |
| qBittorrent seeding configuration | `qbittorrent-state.tar.gz`, including client configuration and `BT_backup` resume data | Credential-bearing: torrent state may contain private-tracker passkeys. The downloaded payload is excluded. |
| Deployment and host references | Deployment metadata, a Git bundle, and a small host-configuration snapshot | Supports reconstruction of repository state and records host settings. A copied Tailscale Serve configuration is only a reference; it is not live identity or a drop-in host restore. |
| Secret files | `secrets.tar.age`, encrypted to the configured public age recipients | Contains the `/srv/homelab/secrets` tree, excluding the private age identity. Private identities remain separately held as specified by [Decision 0004](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0004-age-secret-recovery.md). |
| Integrity metadata | `MANIFEST.txt` and `SHA256SUMS` | Identifies the stamp, records each required SQLite artifact (or its documented first-install/optional skip reason), and supports integrity/readability checks. `verify-backup.sh` also measures the stamp against [`required-artifacts.txt`](./required-artifacts.txt), a repository-owned expectation independent of the stamp's own manifest. A passing hash check alone does not prove restore sufficiency. |

The detailed local backup policy and verification commands remain in
[`README.md`](./README.md). This inventory must be reconciled with that policy
and the generator before the off-host payload is implemented.

## Explicit exclusions and separate recovery paths

| Excluded from the small-state stamp | Boundary |
| --- | --- |
| Immich original photos and videos | Separate media recovery path under [`IMMICH-RECOVERY.md`](./IMMICH-RECOVERY.md) and issue #103. Its restore is not established by this inventory. |
| Bulk media and download payloads | `/srv/data` and torrent payloads are outside small-state; their storage/recovery contracts are separate. |
| Generated virtual environments | Rebuildable from the app deployment procedure; they are not archived. |
| Beszel agent key/token pair | `/etc/beszel-agent/{key,token}` is host state outside the stamp. Re-enrollment is documented in [`RESTORE.md`](./RESTORE.md#re-enrol-the-core-beszel-agent). |
| Live host and network identity | Tailscale node identity, active Serve state, mounts, and system services must be reconstructed or re-established; reference files in a stamp do not restore them in place. |
| Incomplete or quarantined runs | Anything under `automated/failed/` is not a valid stamp and must not be copied as a successful recovery point. |

Retired application archives and historical stamp contents are not part of the
current generated set. Their disposition remains governed by the relevant
retirement and retention decisions.

## Protection requirement for any off-host copy

The complete stamp must be protected as sensitive data if copied off-host.
Encrypting only `secrets.tar.age` is insufficient: the other application
archives and databases can contain credentials, private-tracker passkeys,
personal data, or application-held encryption keys. The off-host design must
protect the entire recovery set at rest while preserving the existing
separately held age recovery path for `secrets.tar.age`.

This inventory does not choose a transfer protocol, remote account, host
authorization rule, retention policy, whole-stamp encryption mechanism, or
bootstrap credential path. Those details require their own reviewed design
and the applicable readiness and human-approval gates. No live host, network,
credential, or backup configuration is changed by this document.

## Acceptance status

This document satisfies only the inventory-and-exclusion documentation slice
of #226. The off-host destination decision is recorded in the issue, but the
copy, transfer scheduling, failure/freshness monitoring, representative
isolated restore, reconstruction adequacy, and dated RTO evidence remain open.
