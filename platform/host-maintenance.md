# Host maintenance contract

This contract implements [Decision 0008](https://github.com/KGBos/homelab-infra/blob/master/docs/architecture/decisions/0008-host-maintenance-contract.md)
for Colossus, Mainframe, Nexus, Core, and liteflix-server. It standardizes
maintenance state and evidence without forcing the platforms into one updater.

liteflix-server joined by Decision 0018 as the first host outside the lab: it is
the only always-on machine, which is why it can carry the second DNS resolver.
Its workload (the LiteFlix stack) stays `workload-managed` and outside this
contract; only the resolver is owned here.

## Repository location

Since 2026-12-02 the canonical copy of this contract, the policy, the result
schema, the Core controller/notifier and Core's units live in
[`KGBos/homelab`](https://github.com/KGBos/homelab). The copies in
`KGBos/homelab-infra` are archive-only and must not be edited.

`policy_revision` is the commit that most recently changed
`config/host-maintenance.json` **in the deployed homelab revision**; the move
therefore re-baselines it once. Runs recorded under an older revision are not
resumable or authorizable (the controller fails closed) and require a fresh
check and plan.

### Stage 2

Nexus has moved: its executor is in
[`hosts/nexus/maintenance/`](../hosts/nexus/maintenance/README.md) with the
Nexus, controller, verify and notify suites in `scripts/tests/`. A Nexus plan and apply may be authorized from this repository.

The rest of Stage 2 has not moved. `workers/windows-maintenance/`,
`hosts/liteflix-server/maintenance/` and the cross-platform
`host-maintenance-contract.sh` suite remain in `KGBos/homelab-infra`. Paths in
the policy that name those files are provenance for those executors, not inputs
read by the Core controller. A Windows (Mainframe, Colossus) or liteflix-server plan or apply must not be
authorized from this repository. This is an operator rule: the Core controller
does not refuse those hosts by itself.

The protocol is:

```text
check -> plan -> apply -> verify
```

A timer or controller invocation is only a reason to evaluate state. It is not
authority to wake, mutate, or reboot a host.

The versioned policy is
[`config/host-maintenance.json`](../config/host-maintenance.json). Machine-readable
run results conform to
[`config/host-maintenance-result.schema.json`](../config/host-maintenance-result.schema.json).
Each result's `policy_revision` is the full Git commit object ID that most
recently changed `config/host-maintenance.json` in the immutable repository
revision selected for the run. Resolve it at plan time with
`git log -1 --format=%H -- config/host-maintenance.json`; record that 40- to
64-character hexadecimal object ID in every phase result. The configured
`policy_revision_source` names this resolution rule and is metadata, never a
run-result value. Executors must reject planning if the policy file has
uncommitted changes and retain the resolved revision for the full run.

## Authority boundaries

### Core role access (`core-role-access`)

`core-role-access` (`scripts/core-role-access`) implements `check -> plan -> apply -> verify`
for Core's forced-command role accounts (`steward` and `deployer`). Steward's
charter excludes key changes, so role keys and `apply` remain owner-only:
only Leon (with root on Core and a recorded, single-use Core/window grant) may
run `apply`. A merge does not authorize deployment or `apply`.

- `check`: verifies `steward` and `deployer` accounts, wrapper/libexec SHA-256
  hashes, `visudo -c` syntax and `0440` modes on `/etc/sudoers.d/homelab-steward`
  and `homelab-deployer` (one line per role, never `ALL`), and role
  `authorized_keys` forced-command prefixes and seat-named comments.
- `plan`: produces a deterministic diff and `plan_sha256` without mutating.
- `apply`: requires a single-use grant matching `plan_sha256` and Core window,
  creates dated backups of touched sudoers and every role `authorized_keys`
  under `/var/backups/homelab-role-access/`, and applies only declared items
  additively. Never touches `leon-nopasswd`, `root`/`leon` keys, `sshd_config`,
  packages, or reboots.
- `verify`: validates the installed `core-role-ssh` forced-command parser
  for allowed verbs (`steward`: `check`, `plan <uuid>`, `status`, `latest`;
  `deployer`: `status`, `install <40-hex sha>`, `enable-audit`,
  `disable-audit`), refusal of `id` and cross-role verbs, and `visudo -c`
  validation that each role's sudoers drop-in grants only its respective
  wrapper. Live SSH and `sudo -l` acceptance are run separately after apply.

The installer (`scripts/deploy-force`) authenticates staged checkouts and the
four systemd unit SHA-256 digests against a root-protected release manifest
before swapping `current` or reloading systemd, rolling back on failure. Both
`steward-force` and `deploy-force` require `/srv/homelab/host-maintenance`
(`releases`, `staged`, `current`) and `/etc/homelab/host-maintenance`
(`steward-pin`, `release-manifest.json`) to be root-owned and non-writable
(`0755`/`0644`); rollout must establish those prerequisites before enabling
the wrappers. The existing shared `leon` NOPASSWD access remains outside this
change, so additive roles alone do not enforce isolation until `leon-nopasswd`
is removed in a separate owner-authorized step.

Changing this policy changes its revision. Before authorizing a Core run after
deployment, resolve the policy revision independently from the deployed
`KGBos/homelab` release and from the producer of the check and plan; require an
exact match, discard old evidence, and create a fresh check and plan. The
Steward seat owns its daily maintenance routine, which still names the archived
`homelab-infra` policy; its separate correction must be verified before using
that routine for Core authorization. Windows and liteflix-server executors
remain subject to the Stage 2 limitation above.

- Core owns policy, freshness evaluation, orchestration, rollout waves, and
  collected maintenance evidence.
- Platform-native executors own privileged work on the target host.
- Core's existing `unattended-upgrades` policy remains authoritative for Debian
  security updates. Host maintenance audits it and may plan non-security host
  updates, but never creates a competing security updater.
- Container/workload deployment mechanisms remain authoritative for artifacts
  marked `workload-managed`.
- Uptime Kuma remains authoritative for normal runtime availability. Maintenance
  verification proves only that a maintenance run did not leave declared host
  services broken.
- ntfy is the maintenance notification path for actionable failures/staleness.
  Routine success and policy-driven offline/in-use deferrals are quiet.
  [`scripts/host-maintenance-notify`](../scripts/host-maintenance-notify) evaluates
  persisted Core state and freshness against `monitoring` in
  [`config/host-maintenance.json`](../config/host-maintenance.json). It does not inspect GPU-wave markers,
  replace Uptime Kuma, or send from the audit unit.

## State model

The controller exposes these stable states:

| State | Meaning |
| --- | --- |
| `HEALTHY` | Audit is fresh and no approved maintenance is pending. |
| `UPDATE_AVAILABLE` | One or more owned artifacts have an available change. |
| `APPROVAL_REQUIRED` | A plan exists but policy or artifact risk requires explicit approval. |
| `REBOOT_PENDING` | Apply succeeded but post-apply verification requiring reboot is deferred. |
| `DEFERRED_OFFLINE` | Host is unavailable and policy does not authorize waking it. |
| `DEFERRED_IN_USE` | Host is online but an in-use/eligibility gate blocks mutation. |
| `STALE_AUDIT` | Last successful audit exceeded the configured freshness threshold. |
| `FAILED` | Check, plan, apply, or control operation failed before successful patch verification. |
| `PATCHED_VERIFY_FAILED` | Mutation occurred, but one or more declared verification checks failed. |

Freshness, maintenance, reboot, and runtime health are independent dimensions.
For example, an offline worker can be `DEFERRED_OFFLINE` without being failed,
and an otherwise successful apply can end in `REBOOT_PENDING`. A successful
audit older than `stale_after_hours` produces `STALE_AUDIT`; once its age also
exceeds `critical_after_hours`, the state remains `STALE_AUDIT` but becomes
actionable critical staleness eligible for the ntfy notification path.
Freshness-only timer output also carries `reboot_required` from the last saved
run, or `null` when no saved run exists, so the state summary does not hide a
host-observed reboot requirement.

## Phase contract

### `check`

`check` is read-only. It inventories owned artifacts, current versions/state,
pending reboot state, host eligibility, and last-audit freshness. It must not
wake, install, remove, reboot, or alter workload state. Because no plan exists
yet, check-phase results carry `plan_digest: null`. A pre-existing external
reboot-required signal is reported with `reboot_required: true` and a
`REBOOT_REQUIRED_EXTERNAL` finding; it does not set `REBOOT_PENDING`, which is
reserved for a successful apply whose post-apply verification is deferred.

### `plan`

`plan` is deterministic and read-only. Given the same policy revision and check
evidence, it produces the same ordered set of proposed actions and a canonical
SHA-256 `plan_digest`. The plan phase atomically transitions `plan_digest` from
`null` to that canonical digest exactly once; after that transition the digest
is immutable for the run. A plan names the exact artifact class, owner,
requested change, rollback capability, approval requirement, and verification
checks. Package plans also record the approved repository source; unknown or
unapproved source provenance must be reported as unclassified and excluded
from the plan. Every change item persisted by the controller must include its
policy owner and source so the schema enforces provenance at the trust boundary.

Plans must exclude artifacts that the policy marks `workload-managed` or
`manual/unsupported`. Generic OS/application adapters may only act on the
classes listed in `generic_mutation_classes`, and only when the artifact's
`owner` is `host-maintenance` and its `apply` value is neither
`external-authority` nor `never`. Ownership and apply authority are required
alongside class membership; an adapter must not infer ownership from class.
Artifacts with `apply: "plan-only"` may appear in a plan as report items, but
must never be mutated by the `apply` phase. NVIDIA is never in
`generic_mutation_classes`.

### `apply`

`apply` may mutate only after all eligibility and approval gates pass. The
executor takes one host-local maintenance lock before mutation and persists the
accepted `run_id`, non-null `plan_digest`, policy revision, and current phase
before the first change. It must skip every `plan-only` report item; the
presence of such an item in an approved plan does not grant mutation authority.

Host-in-use gates apply before mutation, not merely before reboot. A busy host
returns `DEFERRED_IN_USE`. A sleeping/offline host returns `DEFERRED_OFFLINE`
unless policy explicitly permits wake.

Control-channel artifacts such as Tailscale/OpenSSH are ordered late so the
host-local executor is already running before connectivity may change.

Core records apply results through the same `record` boundary as check and plan.
Keep Nexus progress and resumable results on Nexus until there is one terminal
apply result to record. Use the saved terminal result for submission retries
and Core's verify phase for later service checks.

### `verify`

`verify` proves the host and declared services recovered. Command exit code zero
is not sufficient. A failed declared check after mutation produces
`PATCHED_VERIFY_FAILED`, preserves evidence, and stops any rollout wave.

Verification is policy-declared and observation-driven. Core evaluates the
`verification` list on each host in `config/host-maintenance.json` against a
catalog of known adapters. A check that is not in that host's list never runs,
including LM Studio, ComfyUI, LAN, or WSL/Docker workload probes that exist only
as optional catalog entries. Missing or not-owned services are therefore skipped
from policy rather than hard-coded by hostname. An empty verification list, or a
declared check the host platform cannot own, is a policy error.

Platform executors supply probe evidence as JSON observations bound to `host`,
`run_id`, and `observed_at`. The controller rejects stale, future, cross-host,
or cross-run evidence and does not SSH, query Docker, or call GPU tools itself.
Until a platform adapter supplies evidence, that declared hook is skipped with a
machine-readable `platform probe unavailable` status rather than invented against
a live host. `HEALTHY` requires at least one declared check and every check
`pass`; skipped, pending, unsupported, missing, or empty evidence never counts
as recovery. A process exit code of 0 from `verify` is reserved for completed
recovery (`HEALTHY`) or a normal `REBOOT_PENDING` deferral; `FAILED` and
`PATCHED_VERIFY_FAILED` return a non-zero status. Claiming `reboot_performed`
requires `boot_id` evidence in that same bound observation, and that value must
differ from the pre-apply `boot_id` recorded on the run. A matching or missing
baseline fails closed. `reboot_performed` is re-derived from that evidence and
does not carry over from an earlier result.

If reboot is required but not eligible, persist the run as `REBOOT_PENDING` and
keep declared checks `pending`. When reboot is later approved, persist state
before restart and resume verification with the same `run_id`, incrementing
only `resume_generation`.

This path is bounded to the maintenance run. It is not a runtime monitor:
Uptime Kuma remains the owner of ordinary service availability, and this
controller does not page, poll, or duplicate that subsystem. Actionable
maintenance paging is a separate `notify` evaluator; see Notifications below.

## Run lifecycle, resume, and replay protection

Each run has a globally unique `run_id`. Before a plan exists, `(run_id,
policy_revision)` identifies the run and `plan_digest` is explicitly `null`.
When `plan` completes, it writes the canonical digest exactly once. From that
point onward, the tuple `(run_id, policy_revision, plan_digest)` identifies the
exact approved work and the digest is immutable.

Executors must persist enough host-local state to survive controller
disconnect, Tailscale/SSH interruption, and reboot:

1. accepted `run_id`, policy revision, and plan digest (`null` until planned);
2. current/last completed phase;
3. applied changes and reboot state;
4. terminal result, if one exists.

Replay rules:

- a duplicate trigger for a completed `run_id` returns the persisted result and
  performs no mutation;
- a duplicate trigger for an in-progress `run_id` reconnects to that run and
  must not start a second apply;
- a known `run_id` with a different policy revision is rejected;
- while a run's stored digest is `null`, only its `plan` phase may set the
  canonical digest; once non-null, a different plan digest is rejected;
- an unknown or expired `run_id` presented directly to `apply` is rejected;
- a resumed post-reboot run keeps the same `run_id` and increments only its
  resume generation;
- mutation should be idempotent where the platform supports it, but replay
  protection is required even when an underlying package manager is not.

One maintenance lock exists per host. Partial failure is explicit; later phases
must not erase evidence from earlier phases.

## Nexus storage watcher

`storage-dropout-watch` is the installed copy of the watcher plus its
LaunchAgent. Steward (the agent seat that runs host maintenance) owns it. Its
only adapter is
[`storage-watch-adapter.py`](../hosts/nexus/maintenance/storage-watch-adapter.py),
which applies the install steps in the
[Nexus host README](../hosts/nexus/README.md). Each run needs its own explicit
approval: the reviewed plan digest and a consumed Core authorization. The plan
installs only the last watcher commit in the checkout, which must be on
`origin/master`. All Nexus gates apply. A failed install or watcher check
restores the LaunchAgent in use before the run and the previously installed
commit, then reloads; an interrupted apply does the same. The artifact's
`verification` checks join the host list in Core's `verify` for any run that
changes it. `.pre-install` keeps the LaunchAgent from before the first
install and is never overwritten.

On macOS the `pending-reboot-conflict` gate means an update staged for restart
(`InstallAtLogout` in `/Library/Updates/index.plist`). An unreadable file defers.

## Policy and eligibility

`config/host-maintenance.json` is the source of truth for host defaults,
freshness thresholds, artifact ownership, verification declarations, and GPU
wave roles.

Conservative defaults are intentional:

- Mainframe may be woken when an approved maintenance run is otherwise eligible,
  but it may not reboot automatically.
- Colossus may not be woken solely for maintenance and may not reboot
  automatically.
- Nexus may neither be woken nor rebooted automatically; Homebrew runs in the
  configured user context and macOS OS updates remain plan-only.
- Core has no wake concept and may never reboot unattended.

An apply must also pass every declared host gate, including active interactive
or stream use, active GPU/inference work where applicable, another maintenance
run, insufficient disk, pending reboot conflicts, a maintenance-denied marker,
and workload-specific blockers.

For macOS casks, interactive use is evaluated per artifact as well as per host:
an app with a window on screen is skipped rather than quit, while an app that is
merely running without a visible window remains eligible. A skipped cask remains
outstanding work, so the run reports `UPDATE_AVAILABLE` rather than `HEALTHY`.

## Artifact ownership and rollback

Every artifact has exactly one update owner and one class:

- `os-security`
- `os-quality`
- `package-managed-app`
- `control-channel`
- `gpu-driver`
- `workload-managed`
- `manual/unsupported`

Rollback capability is always explicit as `automatic`, `operator-procedure`, or
`none`.

Generic OS/application mutation may own only policy-approved generic classes.
It must not own NVIDIA (`gpu-driver`) or anything marked `workload-managed`.
NVIDIA desired state is a separate reviewed policy item and remains ineligible
for apply until an approved version/channel is pinned.

Core's `unattended-upgrades` security ownership is represented directly in
policy so a later controller cannot silently duplicate it.

Core's container images belong to `homelab-image-update`: the weekly
`homelab-image-update.timer` (Mon 06:00) runs
[`scripts/propose-image-updates`](https://github.com/KGBos/homelab-infra/blob/master/scripts/propose-image-updates), which
proposes digest bumps as reviewable branches and never deploys. The
`homelab-git-pull.timer` starts the Git pull service. With the
[opt-in auto-deploy drop-in](../hosts/core/systemd/homelab-git-pull.auto-deploy.conf)
enabled, the service reconciles deployment-relevant changes for allowlisted
apps under the [application lifecycle policy](https://github.com/KGBos/homelab-infra/blob/master/platform/automation.md#application-lifecycle).
Apps outside the allowlist require a `deploy-ready` Deployment record and
`hl deploy <app>` on Core. The entry is
`external-authority`, so the maintenance controller neither applies it nor
duplicates it, and its rollback is `operator-procedure`: revert the digest pin
and redeploy, because nothing in the proposal path restores a previous image by
itself.

An owner in this file must name an existing unit, script, or documented
procedure. The previous `container-images` owner, `image-update-pipeline`, had
no corresponding unit, script, workflow, or documented procedure in this
repository.

## GPU rollout waves

Mainframe and Colossus share the `gpu-workers` wave. Mainframe is the preferred
initial canary by policy, not hostname logic. The second worker remains
ineligible until the configured soak period completes after successful
verification. Any canary verification failure stops the wave.

The controller records that stop as machine-readable wave state under the host
maintenance state directory and refuses new apply starts for other wave members.
`FAILED` (missing evidence) and `PATCHED_VERIFY_FAILED` both stop the wave.
The stop marker is written under a wave-wide lock before the run result; if the
marker is missing, the block is still derived from the persisted verify result.
Core issues and consumes the authorization for the recorded run. A remote
adapter takes the operator-delivered `begin-apply` record, validates it against
the reviewed plan under its host lock before mutation, and any mutating resume
uses the original consumed record. For LiteFlix DNS and Nexus, the operator
transfers Core's output unchanged over the authenticated Core-to-host path
to an execution-user-owned file with mode 0600 in a private directory. The
adapter takes the file through `apply --authorization`.

`authorize-apply` checks the wave under lock and `begin-apply` checks it again
before stamping consumption. An apply with no consumed proof is rejected with
`APPLY_NOT_AUTHORIZED`. That authorization is one-time and expires after 15 minutes.
A wave stop deletes unused peer authorizations and preserves the proof needed
to record applies that already started.
Soak timing and host-in-use eligibility remain later wave-controller work;
verification only provides the fail-closed stop signal.

## Result and evidence contract

Every phase result validates against the versioned result schema and includes at
least:

- schema version, host, `run_id`, policy revision, and `plan_digest` (`null`
  during `check`, canonical SHA-256 during `plan`/`apply`/`verify`);
- timestamps, phase, stable result state, and resume generation;
- exact changes with artifact class, before/after state, status, and rollback
  capability;
- reboot-required/performed state and optional pre-apply `boot_id`;
- findings and declared verification results.

The result format intentionally has no arbitrary environment dump, command
transcript, credential, token, or secret fields. Executors must sanitize
free-form messages before persistence or notification. Evidence must remain
useful without storing secrets.

## Notifications

Uptime Kuma remains canonical for “is the service up?” paging. Host maintenance
does not add Discord, does not attach sleeping GPU-host monitors to ntfy, and
does not rewrite `STATUS.md` after a run.

[`scripts/host-maintenance-notify`](../scripts/host-maintenance-notify) is the
only maintenance publisher onto the shared `homelab-alerts` ntfy topic. It reads
`latest/` plus failure markers, applies per-host `stale_after_hours` /
`critical_after_hours`, and maps conditions from policy:

| Condition | Default |
| --- | --- |
| `notify_on_results` (`FAILED`, `PATCHED_VERIFY_FAILED`) | page, with host, phase, `run_id`, finding codes, and any non-`pass` declared checks |
| verify-phase `FAILED` (fail-closed / hooks unavailable) | page as verify failure; not limited to `PATCHED_VERIFY_FAILED` |
| `notify_on_critical_stale` | page when freshness exceeds `critical_after_hours`, including a previously deferred host whose evidence is now too old |
| `DEFERRED_OFFLINE` / `DEFERRED_IN_USE` | quiet unless the matching `deferred_*_alert` flag is enabled |
| `quiet_results` (`HEALTHY`, `UPDATE_AVAILABLE`, `APPROVAL_REQUIRED`, `REBOOT_PENDING`, non-critical `STALE_AUDIT`) | quiet / pull-based |
| GPU-wave stop markers | ignored; wave control is not a notification input |

Notifications are concise. Full machine-readable evidence stays on Core under
`/var/lib/homelab/host-maintenance/`. The notify unit keeps
`/srv/homelab/secrets` inaccessible and bind-mounts only
`/srv/homelab/secrets/uptime-kuma/ntfy.env` read-only at
`/run/host-maintenance/ntfy.env` (policy `monitoring.ntfy_env`); a bind target
inside the hidden tree is itself hidden (#653). It must never log the topic.
curl receives the topic only through `--config -` on stdin; the alert body is
`--data-binary @file` so host-evidence newlines cannot inject curl options.
`--dry-run` prints the mapping without reading that file or calling curl. Duplicate
fingerprints are receipted so an hourly timer does not re-page the same run.

## Relationship to `host-patching.md`

[`platform/host-patching.md`](https://github.com/KGBos/homelab-infra/blob/master/platform/host-patching.md) remains the concise operator
summary for host update ownership and cadence. This file is the normative
cross-platform protocol and state contract. If the two disagree, Decision 0008
and this contract control; the summary must be updated rather than creating a
second maintenance path.
