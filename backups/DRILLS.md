# Restore and acceptance drill log

Dated evidence that recovery actually works. Append an entry every time you
restore, decrypt, or verify something — newest first.

Before this file existed, drill evidence was scattered across `APP.md` files and
historical migration notes (including session closes moved out of
[STATUS.md](https://github.com/KGBos/homelab-infra/blob/master/STATUS.md)). That made "when did we last prove we could restore
Immich?" unanswerable. STATUS is short current truth only; dated recovery proof
lives here.

Record, for each entry: the date, what was restored, from which artifact, where
it was restored to, what proved it worked, and who ran it. An entry with no
verifiable outcome is not a drill.

A passing `verify-backup.sh` / `scripts/backup verify` is a structural check of a
stamp, not restore evidence. It establishes internal consistency (checksums and
SQLite integrity) and that the stamp holds the artifacts the repository contract
requires ([`required-artifacts.txt`](./required-artifacts.txt)); it does not
prove that any of it has been restored. Only a dated drill below is restore
evidence.

## Standing gaps

These are known and deliberate; do not treat them as passed.

| Gap | Status |
| --- | --- |
| Full bare-metal Core rebuild | **Never drilled.** [RESTORE.md](./RESTORE.md) is written but unexercised end to end. |
| Media library / torrent payloads | Core `/srv/data` holds the preserved payload of the retired Servarr stack ([Decision 0007](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0007-retire-core-servarr.md)). Small-state drills do not restore these payloads; the former Nexus/Helix path is historical migration context. |
| Immich Kopia media recovery | Monthly isolated DB/representative-media drill passed 2026-10-17; full upload-root application recovery remains the quarterly drill. See the [recovery contract](./IMMICH-RECOVERY.md). |
| `/etc/beszel-agent/{key,token}` | Outside the secrets archive; recreate by re-enrolling the agent. See [secrets inventory](https://github.com/KGBos/homelab-infra/blob/master/platform/secrets-inventory.md). |

## 2026-11-30 — Vaultwarden restore from the Nexus Kopia appdata snapshot (passed)

- **Artifact:** Kopia snapshot `k3c3579e…` of `leon@core:/srv/homelab/appdata`
  (2026-11-30 12:01 PST), path `vaultwarden/`. Restored over the Kopia API
  server on Nexus, so this is off-Core evidence, not a local stamp.
- **Method:** `kopia snapshot restore` into a disposable drill directory, then
  booted the running Vaultwarden image as a separate container
  (`vaultwarden-drill`, loopback `:18222`, `restart: no`, signups off).
- **Result:** 442 files restored (`db.sqlite3` with its WAL, `rsa_key.pem`,
  icon cache). SQLite `integrity_check` ok. Counts: 1 user, 1294 live
  ciphers, against 1296 in production, which had 2 later edits. The container
  reached `healthy`; `/alive`, `/api/config` and `prelogin` returned `200`.
  Production stayed healthy. Teardown removed the container and the restored
  copy. Interactive login was not tested (agent must not handle the master
  password).
- **Found:** the off-site stamp set (`kopia-core-latest`) staged only
  top-level dumps, so `vaultwarden/db.sqlite3` and the other per-app SQLite
  copies were off-site only as live, possibly torn copies. Fixed in the same
  change as this entry.
- **Run by:** Claude Code, on Core.

## 2026-11-04 — Core automated recovery set isolated restore drill (passed)

- **What was restored:** Core automated recovery set members restored and verified in isolated disposable scratch space:
  - PostgreSQL custom-format dumps: `immich-postgres.dump` (89 MB) and `paperless-postgres.dump` (1.3 MB)
  - SQLite databases: `open-webui.db` (12 MB) and `beszel-data.db` (6.5 MB)
  - Homelab Git repository bundle: `homelab-infra.bundle` (4.4 MB)
  - Host configuration: `host-config/tailscale-serve.json` and 70 systemd units/timers under `host-config/systemd/`
  - Deployment metadata: `deployment-metadata.tar.gz` (619 KB)
  - Verification manifests: `MANIFEST.txt` and `SHA256SUMS`
- **Artifact:** Staged recovery set under `/srv/homelab/backups/kopia-core-latest/` derived from automated backup stamp `20261104-074715` (matching Core Kopia snapshot `k916d9195c40c53517ebd69bad167c159`).
- **Disposable destination:** `/tmp/core-restore-drill-20261104193735` on Core tmpfs; 100% removed and confirmed clean after validation.
- **Checksums:** All 75 restored files matched their recorded hashes in `SHA256SUMS` byte-for-byte (`sha256sum -c` reported 75/75 `OK`).
- **Database integrity:**
  - `open-webui.db`: SQLite `PRAGMA quick_check` returned `ok`; `PRAGMA integrity_check` returned `ok`; 2 user records present.
  - `beszel-data.db`: SQLite `PRAGMA quick_check` returned `ok`; `PRAGMA integrity_check` returned `ok`; 7 registered systems present.
  - `immich-postgres.dump`: PostgreSQL custom-format TOC header verified (`pg_restore -l`); archive created 2026-11-04 07:47:16 PST, 559 TOC entries, format `CUSTOM`, dumped from PostgreSQL 14.19.
  - `paperless-postgres.dump`: PostgreSQL custom-format TOC header verified (`pg_restore -l`); archive created 2026-11-04 15:56:24 PST, 747 TOC entries, format `CUSTOM`, dumped from PostgreSQL 18.6.
- **Git bundle verification:** `git bundle verify` confirmed complete repository history across 125 refs (`homelab-infra.bundle is okay`). Independent clone (`git clone homelab-infra.bundle`) executed in scratch space, verifying clean working tree and valid commit history.
- **Configuration & metadata verification:** `tailscale-serve.json` validated as valid JSON with 4 Web proxy handlers; `deployment-metadata.tar.gz` verified readable and intact.
- **Result:** passed — automated recovery set members restore cleanly in complete isolation without affecting production workloads, matching byte-for-byte checksums and structural database contracts.
- **Run by:** Antigravity Reliability Engineer, on Core.

## 2026-10-17 — Immich Kopia off-Core restore of the paired dump from the Nexus repository (passed)

- **Recovery point:** pair `20261017T040850Z` — the same paired point as the Core-side monthly drill below.
- **Artifact:** the paired PostgreSQL dump snapshot `658015f75f4fe7bc669c9511d92c3bdd` — `immich-postgres.dump` (93,270,090 B), `PAIRING.txt`, and `SHA256SUMS` — restored from the Nexus Kopia repository.
- **Method:** a Kopia restore run **on Nexus** against Nexus's own local repository config (`~/Library/Application Support/kopia/repository.config`, password from the OS keyring), with no Core involvement and no Core-hosted Kopia service or API. It restored to a Nexus-local disposable path (`…/T/opencode/nexus-restore-drill-oKNjZT/dump`); `kopia` reported `Restored 3 files, 1 directories and 0 symbolic links (93.3 MB)`.
- **Evidence:** the restore is recorded in the Nexus CLI log `~/Library/Logs/kopia/cli-logs/kopia-20261017-051716-28237-snapshot-restore.0.log` (2026-10-17T05:17:16–05:17:24Z), which shows the restore source config, the three restored members, and the 93,270,090-byte dump; the log itself performs no hash check. The restored `immich-postgres.dump` sha256 equality with the recorded `PAIRING.txt` value (`5198c34d…`) is asserted on issue [#103](https://github.com/KGBos/homelab-infra/issues/103).
- **Result:** passed — the paired dump is independently restorable from the Nexus repository without relying on the failed Core host (activation-gate condition 5). The disposable target was removed after validation.
- **Run by:** opencode-kgbos[bot] (OpenCode agent), on Nexus.

## 2026-10-17 — Immich Kopia paired recovery point: isolated database + representative media drill (passed)

- **Recovery point:** pair `20261017T040850Z`, created by the first real systemd run of `homelab-kopia-backup.service` (Core, commit `2a0724a`).
- **Media snapshot:** `7e7f2a42260cd00877aaa8c9cd2ca6bd` — source `operator@core:/srv/vault/private/photos`, 16,562,073,048 B, tags `backup=immich-kopia,pair=20261017T040850Z`.
- **Dump snapshot:** `658015f75f4fe7bc669c9511d92c3bdd` — PostgreSQL custom-format dump, 93,270,090 B, sha256 `5198c34d9018deeeae8e3bcd56e49065f011c4947ff4ece9d664ae799d02b543` (matches the restored `PAIRING.txt`).
- **Disposable destination:** `/var/tmp/immich-restore-db-20261017T044614Z` (dump) and `/var/tmp/immich-restore-drill-20261017T042017Z` (media); root-only, removed after validation.
- **Database:** restored the dump with `pg_restore --no-owner --no-privileges` into a throwaway `ghcr.io/immich-app/postgres@sha256:bcf63357…` container (fresh `immich_restore`), with no production network or appdata mounts. `pg_restore` rc=0. Counts matched production exactly: `asset` 11,490, `album` 26, `person` 309, `asset_exif` 11,490, `kysely_migrations` 96.
- **Pairing metadata:** the restored dump snapshot contained `PAIRING.txt` (`pair_id=20261017T040850Z`, `dump_sha256=5198c34d…`) and the restored dump hash matched it.
- **Representative media + DB references:** the media snapshot was restored to the disposable target and stopped at 4.4 GB / 24,513 files because the full 16.6 GB tree is IOPS-bound on the Nexus repository (throughput ≈ 1.5 MB/s); the **complete upload root is the quarterly drill**, not this monthly one. From the restored media tree, 3 images and 2 videos selected by their restored-DB `originalPath` all resolved to `<target>/media/<path>` and each restored sha256 matched the live `/srv/vault/private/photos` source exactly (for example `library/admin/2026/2026-07-30/RealismIllustrious_CFG5_Steps28_Seed528712301779383_00001_.png` = `78c387f0e9a2…`).
- **Result:** passed for the monthly isolated database/media drill. Full upload-root + isolated Immich application recovery remains the quarterly drill.
- **Run by:** opencode-kgbos[bot] (OpenCode agent), on Core.

## 2026-09-01 — Clonarr intentional retirement drill (passed)

- **Target:** `clonarr` (unmanaged container and `svc:clonarr` Tailscale Serve advertisement)
- **Method:** executed `scripts/retire clonarr --dry-run` to validate ownership, preserved contract, and tombstone, followed by `scripts/retire clonarr --apply`.
- **Result:**
  - Contract validation passed.
  - Tailscale service `svc:clonarr` drained and cleared from Serve state.
  - Container `clonarr` stopped and removed.
  - Appdata (`/srv/homelab/appdata/clonarr`) and rollback Compose material (`/srv/homelab/runtime/deployments/clonarr/compose.yaml`) preserved 100% untouched.
  - `hl unmanaged` (since retired) reported 0 unmanaged containers.
  - Dated evidence appended to [`apps/clonarr/RETIREMENT.md`](https://github.com/KGBos/homelab-infra/blob/master/apps/clonarr/RETIREMENT.md).
- **Covers:** Level 5 application lifecycle retirement contract and safe runtime reconciliation.
- **Run by:** Codex, on Core.

## 2026-08-23 — Vaultwarden isolated restore from stamp `20260823-195504` (passed)

- **Artifact:** deploy-hook stamp `20260823-195504` — `vaultwarden/db.sqlite3`
  plus `vaultwarden-files.tar.gz` (the stamp taken by the new stateful gate
  during the speedtest-tracker key rotation).
- **Method:** restored both artifacts into a disposable path
  (`/srv/homelab/drills/2026-08-23-vaultwarden/appdata`, never touching
  `/srv/homelab/appdata/vaultwarden`), then booted the same digest-pinned
  image (`ebdfe707…`, 1.37.1) as a separate Compose project
  `vaultwarden-drill` on loopback `:18222` with `restart: "no"`.
- **Result:** restored DB SHA256 matched the stamp's `SHA256SUMS`
  byte-for-byte; 229 file entries extracted (icon cache, `rsa_key.pem`);
  SQLite `quick_check` ok; payload present (**1 user, 1262 ciphers**, counts
  only). Container reached `healthy`; `/alive` → `200`, `/api/config` →
  `200`. Production vaultwarden stayed healthy and untouched throughout.
  Teardown removed the container, network, and the scratch copy of the
  password database. Interactive login with the operator’s master password was not
  part of the drill (agent must not handle vault credentials); the API-level
  evidence above stands in per the Arcane 2026-07-29 precedent.
- **Covers:** Level 5 evidence "representative SQLite restores pass in
  isolation" and "at least one restored private application path works end to
  end" ([platform/automation.md](https://github.com/KGBos/homelab-infra/blob/master/platform/automation.md)).
- **Run by:** agent, on Core.

## 2026-08-16 — Immich encrypted restic backup & restore drill (passed)

- **Artifact:** encrypted restic snapshot `9094dc31` on Helix (`/srv/media/helix/backups/immich-restic`)
- **Method:** `verify-immich-backup.sh` executed `restic check --read-data-subset=5%`, listed the latest snapshot, restored a sample asset (`14f3e49a-0ccb-4b11-be1f-41591237a76c_thumbnail.webp`) into `/tmp/immich-restic-restore-drill-...`, and verified byte-for-byte SHA256 integrity against the live original on disk.
- **Result:** Restic check passed with 0 errors across 22 packs; restored sample SHA256 (`6afa8e1f077712d2663aca07067809fbef32efb385e81f20c91b4b5c780c4c0b`) matched the live asset byte-for-byte. Temporary drill directory removed. STATUS gate #3 closed.
- **Run by:** agent, on Core.

## 2026-08-11 — Postgres deep restore of stamp `20260811-224229` (passed)

- **Artifact:** deploy-hook stamp `20260811-224229` (also on remote-m1)
- **Method:** `verify-backup.sh --restore-postgres` after fixing throwaway
  containers to `--tmpfs /var/lib/postgresql` (Postgres 18+ paperless image
  rejects a direct mount on `/var/lib/postgresql/data`).
- **Result:** SHA256SUMS OK; deep restore passed for dograh, immich, litellm,
  and paperless dumps. Secrets decrypt for this stamp not re-run (A/B proved
  earlier the same day on `20260811-115704`).
- **Run by:** agent, on Core.

## 2026-08-11 — ntfy smoke test after Homebox/UpSnap paging attach (sent)

- **Method:** curl to the shared ntfy topic with title `homelab ntfy smoke test`
  (topic not logged). Homebox and UpSnap loopback monitors linked via
  `seed-notifications.sh` (18 monitors total).
- **Result:** HTTP publish succeeded. Phone receipt is for the operator to confirm.
- **Run by:** agent (publish); the operator (subscribe confirm).

## 2026-08-11 — Decrypt stamp `20260811-115704` with durable identities (passed)

- **Artifact:** `20260811-115704/secrets.tar.age` (local stamp; also on remote-m1)
- **Method:** the operator copied a staged readable archive to Obelisk; decrypted with
  private identity A (Apple Passwords), then separately with B (offline), via
  `age -d`; listed `tar -tf` (paths under `secrets/`); removed plaintext and
  identity files with `rm -P`.
- **Result:** Both succeeded. Dual-recipient header confirmed (`2` X25519
  stanzas) before the A run.
- **Run by:** the operator.

## 2026-08-10 — Decrypt stamp `20260810-102549` with durable identities (passed)

- **Artifact:** `20260810-102549/secrets.tar.age` (first dual-recipient production
  stamp)
- **Method:** the operator decrypted with private identity A (Apple Passwords) and
  separately with B (offline), assisted by an agent. Outcome was not written
  down at the time; recorded here from the operator’s confirmation the same day.
- **Result:** Both succeeded. STATUS gate #7 closed.
- **Run by:** the operator.

## 2026-08-10 — Full backup and verification after the script fixes (passed)

- **Stamp:** `20260810-102549`, produced by `scripts/backup run`
- **`scripts/backup verify`:** every `SHA256SUMS` line OK, SQLite `quick_check` ok on
  all databases, every `.tar.gz` readable, Git bundle verified.
- **Deep restore** (`verify-backup.sh --restore-postgres`): all three dumps —
  `dograh`, `immich`, `litellm` — restored into throwaway, network-isolated
  containers using the exact image recorded at backup time. Passed.
- **Secrets:** `secrets.tar.age` present with **2** X25519 recipient stanzas,
  logged as `OK age-encrypted secret recovery archive (2 recipients)`. This is
  the first archive encrypted to both durable recipients. Decryptability with A
  and B is recorded in the entry above.
- **Size:** 119 MiB, down from 305 MiB, after excluding the generated venv from
  `deployment-metadata.tar.gz` (194 MiB → 7 KiB). The remote budget is 1024 MiB,
  so roughly 8 stamps now fit where 3 did, and the configured 7-day retention is
  achievable for the first time.
- **Host snapshot:** all 17 installed units captured, including
  `srv-media-library-shared-media.mount`, which the previous hand-maintained list
  had silently omitted. The new drift check logged the three untracked units
  (`statsd.service`, `1panel-agent.service`, `1panel-core.service`) as designed.
- **Replication:** completed to `remote-m1` at 12:07:27, 1h42m after the 10:25:49
  start, versus 2h42m for the 305 MiB stamp earlier the same day. The off-host
  copy is 123 MiB and its `secrets.tar.age` was confirmed to carry **2**
  recipient stanzas. `remote-m1` now holds three stamps totalling 730 MiB against
  the 1024 MiB budget; at roughly 120 MiB per stamp about eight now fit.
- **Run by:** agent, on Core.

## 2026-08-10 — Git bundle restore (passed)

- **Artifact:** `20260810-031606/homelab-infra.bundle` (local stamp)
- **Method:** `git clone --branch master <bundle> /tmp/bundle-drill`
- **Result:** Clean clone, `HEAD` at `862800c`, 279 tracked files. Working tree
  populated and readable. Temporary clone removed.
- **Note:** `git bundle verify` must be run from inside an existing repository;
  outside one it fails with "need a repository to verify a bundle". Cloning is
  the correct standalone check, and it is what [RESTORE.md](./RESTORE.md) step 4
  documents.
- **Run by:** agent, on Core.

## 2026-08-10 — Age recovery custody (passed)

- **Artifact:** dual-recipient test archive
- **Method:** the operator decrypted with private identity A (Apple Passwords) and
  separately with B (offline).
- **Result:** Both succeeded. Transitional private identities were then removed
  from Core and `remote-m1`; Core retains public recipients only.
- **Run by:** the operator. See [Decision 0004](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0004-age-secret-recovery.md).

## 2026-08-10 — Secrets archive coverage (failed, then remediated)

- **Finding:** No retained stamp held a `secrets.tar.age` decryptable by the two
  durable recipients. Every local stamp had lost the file, and the only remaining
  copy — `remote-m1:20260810-031606` — carried a **single** X25519 recipient
  stanza because it predated the dual-recipient cutover that same morning.
- **Impact:** For part of 2026-08-10 there was no verified path from an off-host
  backup to Core's secrets using the keys the operator actually holds.
- **Remediation:** a full backup was run the same day, producing
  `20260810-102549` with a genuine dual-recipient archive. See the first entry.
- **Lesson:** removing archives encrypted to a superseded key is correct, but it
  must be paired with producing a replacement in the same session. Do not leave
  the window open.

## Earlier evidence (retained from prior records)

Kept for continuity. These predate this log and were recorded in narrative form
rather than as structured drills.

| Date | Drill | Outcome |
| --- | --- | --- |
| 2026-08-10 | Small-state backup: isolated restore of SQLite plus all three PostgreSQL dumps via `verify-backup.sh --restore-postgres` | Passed |
| 2026-07-29 | Arcane `appdata` snapshot restored under `/srv/homelab/scratch` | Passed: SQLite `integrity_check` ok, one user and two role assignments retained, healthy `UP` response |
| 2026-07-29 | Arcane snapshot copied to the separate Onyx disk | Passed: SHA-256 matched across both copies |
| 2026-07-29 | Beszel restore check | Passed; historical detail is preserved in Git history |
