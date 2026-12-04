# Runbooks

**A runbook is the answer to "what do I do when X breaks at 3am?"** — a scripted, step-by-step procedure that anyone on call can follow without needing to derive the fix from first principles.

Every non-trivial failure mode this platform can experience should have a runbook. If a component doesn't have a runbook, on-call engineering is being asked to do research under pressure — which is the definition of an outage getting worse.

## Structure of a good runbook

Every runbook in this directory follows the same shape:

1. **Symptom** — how does the operator notice this? (alert name, dashboard signal, user report)
2. **Impact** — who's affected, how badly, how quickly.
3. **Diagnosis** — the commands / queries that confirm the failure mode.
4. **Remediation** — the ordered steps to resolve, from safest to most invasive.
5. **Root cause investigation** — what to preserve for the postmortem (logs, traces, cluster snapshots).
6. **Prevention** — link to any ADR or code change that would prevent recurrence.

## Contents (grows per phase)

| Runbook | Introduced in | Trigger |
|---|---|---|
| [dns-delegation.md](dns-delegation.md) | Phase 1 (Task 1.8) | After every `cdk deploy DnsStack` — copy Route53 nameservers into Namecheap |
| [kind-recovery.md](kind-recovery.md) | Phase 2 (Task 2.8), extended Phase 4 | 8 failure modes for the local kind cluster: Vault sealed (with ESO backoff addendum), ArgoCD CLI JWT expired, single Application stuck, full cluster rebuild, chart-generated Secret drift after post-install rotation, CRD default-field drift, Vault storage claim stuck `Terminating` / 403 on Vault login, Vault data lost / restore from backup (Phase 9) |
| [disk-full.md](disk-full.md) | Phase 9 | Alert `NodeDiskUsageHigh` / `NodeDiskUsageCritical`, or `No space left on device`. Includes the Prometheus and Tempo log repairs that follow a full disk |
| [github-repo-restore.md](github-repo-restore.md) | Phase 9 | After restoring a deleted GitHub repository: re-enable Actions, Dependabot and secret scanning, which come back off |
| [eks-session.md](eks-session.md) | Phase 9 | One live EKS session from nothing to torn down: pre-checks at $0, deploy, bootstrap, the checks per step with what to do when one fails, the staging to production certificate switch, teardown, after-care. Run once on 2026-12-03 |

## References

- [Google SRE Book — Being On-Call](https://sre.google/sre-book/being-on-call/)
- [PagerDuty — Runbook template](https://response.pagerduty.com/before/writing_runbooks/)
