# Phase log

Each phase of this project ships a discrete slice of the platform, with a written record of what was built, what was learned, and what was deferred. These logs double as **portfolio talking points** — a phase log is what turns "I built an IDP" into "in Phase 3, I evaluated Loki against ELK for log aggregation and picked Loki because…".

## Phases

| # | Phase | Status | Log |
|---|---|---|---|
| 0 | Foundations & docs | ✅ shipped | [phase-0-foundations.md](phase-0-foundations.md) |
| 1 | AWS baseline via CDK | ✅ shipped | [phase-1-baseline.md](phase-1-baseline.md) |
| 2 | Cluster add-ons (GitOps'd) — ArgoCD + cert-manager + ESO + Vault + external-dns | ✅ shipped | [phase-2-platform.md](phase-2-platform.md) |
| 3 | Observability stack — Wave 1 (metrics) + Wave 2 (logs + traces) | ✅ shipped | [phase-3-observability.md](phase-3-observability.md) |
| 4 | Crossplane + AWS provider + first XRD (ObjectBucket) | ✅ shipped | [phase-4-crossplane.md](phase-4-crossplane.md) |
| 5 | Backstage MVP — Wave 1 (install + catalog) + Wave 2 (custom image + GitHub App auth) + Wave 3 (click-to-create end-to-end + plugin wiring) | ✅ shipped (all 3 waves) | [phase-5-backstage.md](phase-5-backstage.md) |
| 6 | Golden path template (Node.js + Fastify) — template + first real service (`platform-hello`) end-to-end | ✅ shipped | [phase-6-golden-path.md](phase-6-golden-path.md) |
| 7 | CI/CD golden pipeline — reusable workflow + OIDC + Trivy + cosign + CI-commits-manifest, first real service through it | ✅ shipped | [phase-7-cicd-golden-pipeline.md](phase-7-cicd-golden-pipeline.md) |
| 8 | Security hardening — Wave 1 (Backstage OAuth + scoped ArgoCD account) + Wave 2 (Kyverno + NetworkPolicy + PSS) + Wave 3 (supply chain: Wolfi image, CVE sweep, SHA-pinned CI, Dependabot) + Wave 4 (drift/outage cleanup, golden-path bucket credentials, app-health alerting) | ✅ shipped (all 4 waves) | [phase-8-security-hardening.md](phase-8-security-hardening.md) |
| 9 | EKS activation + cost, DR, ops — Gateway API edge routing (ADR-0033), IRSA for Crossplane/S3 (S3 Composition fulfils the connection-Secret contract), alert routing to a human, budget guardrails, DR | ✅ complete 2026-12-04 (one live EKS session on 2026-12-03, torn down and audited; real cost $0.83, see `docs/COST.md`) | [phase-9-eks-activation.md](phase-9-eks-activation.md) |
| 10 | Polish for showcase | 🔄 in progress (docs, diagrams and handbook brought up to date; first real service created through the form on 2026-12-15) | [phase-10-showcase.md](phase-10-showcase.md) |

## What each phase log contains

- **Business problem** — what problem this phase addresses.
- **Target users** — who benefits.
- **Business value** — quantified where possible.
- **What shipped** — files, components, commits.
- **Key decisions** — links to ADRs written during the phase.
- **What was learned** — the "aha" moments.
- **What was deferred** — deliberate cuts, so future-us doesn't rediscover them as gaps.
- **Interview talking points** — the 30-second pitches for this phase.
- **Recruiter Q&A** — anticipated questions and prepared answers.
- **Suggested LinkedIn / YouTube content** — content extraction opportunities.
