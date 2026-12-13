# Core Tailscale Service inventory

`services.tsv` is the intended set of named Tailscale Services (`svc:<name>`)
Core may advertise, one row per name with its backend target.
[`ansible/tailscale.yml`](../../../ansible/README.md#core-tailscale-services)
applies it.

Definition, endpoint configuration, host registration/approval, and
end-to-end reachability are separate states — follow the Tailscale Services
order in AGENTS.md before changing any row. `tailscale serve get-config --all` on
Core is live truth; this file is intent only.

Funnel is a separate exposure control from named Services. Removing Funnel
capability from shared `tag:app` is planned, not applied, in
[FUNNEL-CAPABILITY-REMOVAL.md](./FUNNEL-CAPABILITY-REMOVAL.md). That document
does not authorize a live tailnet policy change.

Least-privilege Tailscale ACL policy for named Services is proposed, not
applied, in [LEAST-PRIVILEGE-ACLS.md](./LEAST-PRIVILEGE-ACLS.md) (Issue #108).
Applying tailnet ACL changes requires explicit sign-off from the operator.

