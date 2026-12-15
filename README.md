# Internal Developer Platform (IDP)

> A developer fills in one form and gets a running, monitored, HTTPS-served service with its own storage. No ticket to the platform team.

![status](https://img.shields.io/badge/status-9%20of%2010%20phases%20shipped-brightgreen)
![license](https://img.shields.io/badge/license-MIT-blue)
![kubernetes](https://img.shields.io/badge/runtime-Kubernetes%20(kind%20%2B%20EKS)-326CE5)
![aws spend](https://img.shields.io/badge/total%20AWS%20spend-%2428.02-orange)

---

## What it does

Setting up a new microservice by hand usually takes one to three days: a repository, a build pipeline, Kubernetes files, DNS, a certificate, storage, secrets and dashboards. Each setup ends up slightly different, and the platform team becomes the bottleneck.

This platform turns that into a form:

1. A developer opens the portal ([Backstage](https://backstage.io)) and fills in five fields.
2. About 20 seconds later they have a GitHub repository with a working service, tests, a Dockerfile and a pipeline, plus a pull request that asks the platform to run it.
3. A person merges the pull request. That merge is the approval to deploy.
4. The platform does the rest: builds and scans the image, deploys it, creates its storage bucket, issues its HTTPS certificate, publishes its DNS name, and starts collecting its metrics, logs and traces.

## Results

These are measured on this project, not targets.

| What | Result |
|---|---|
| Form submitted → repository and deploy request exist | 22 seconds |
| First pipeline run: tested, built, scanned, published, signed | 3 min 54 s |
| Deploy request merged → new service answering requests | 50 seconds |
| Later change merged → new version running | 4 minutes |
| Empty AWS account → service answering on a real HTTPS address | 45 minutes, first attempt |
| Cost of that 98-minute AWS session | $0.83 |
| Total AWS spend for the whole project | $28.02, against a hard cap of $40 |
| Cost to develop on a laptop | $0 |
| Decisions written down with their reasons | 42 [decision records](docs/adr/) |

The four times above were measured on 15 December 2026 by creating a real service, [`invoice-api`](https://github.com/kelechi-platform/invoice-api), through the form on the laptop cluster. That run found six faults first; they and their fixes are in the [Phase 10 log](docs/phases/phase-10-showcase.md).

The "one to three days by hand" baseline is an industry estimate, not something measured here.

---

## How it works

```mermaid
flowchart LR
    DEV([Developer]) --> BS[Backstage<br/>form]
    BS --> GH[GitHub<br/>new repo + pull request]
    GH --> CI[Pipeline<br/>test, build, scan, sign]
    CI --> GIT[(Git<br/>the wanted state)]
    GIT --> ARGO[ArgoCD<br/>reads Git, applies it]
    ARGO --> K8S[Kubernetes<br/>kind or EKS]
    K8S --> OUT[Running service<br/>bucket, HTTPS, DNS, dashboards]
```

One rule holds the design together: **nothing is changed by hand. A change is a commit.**

Git holds what is wanted. [ArgoCD](https://argo-cd.readthedocs.io/) keeps comparing the cluster with Git and fixes any difference, so a manual edit to a running service is put back within minutes. Every other component works the same way for its own area:

| Component | You ask for | It keeps true |
|---|---|---|
| ArgoCD | Files in Git | The cluster matches those files |
| [Crossplane](https://www.crossplane.io/) | "A bucket for this service" | The bucket and its access exist |
| cert-manager | "HTTPS for this address" | A valid certificate, renewed in time |
| external-dns | A route with a hostname | The DNS record |
| External Secrets | "The password at this Vault path" | A Kubernetes Secret with that value |
| Kyverno | Safety rules | Pods that break them are refused |

The same manifests run in two places:

- **On a laptop** in a [kind](https://kind.sigs.k8s.io/) cluster: the full platform, 28 applications, at no cost. Buckets are made in MinIO.
- **On AWS** in EKS on Fargate: a smaller slice of 10 applications for short sessions. Buckets are real S3 buckets, and services reach them through IAM roles, with no stored keys.

A developer's request for a bucket is identical in both.

---

## What is built

| Area | What exists | Tools |
|---|---|---|
| Portal | Service catalogue and a "create a service" form | Backstage, GitHub OAuth, GitHub App |
| Template | One starter: a Node.js service with tests, health checks, tracing and a bucket | Backstage Scaffolder, Fastify |
| Pipeline | One shared workflow every service calls: test, build for two processor types, scan, sign, record the new version in Git | GitHub Actions, Trivy, cosign |
| Delivery | Everything in the cluster comes from Git | ArgoCD (app-of-apps) |
| Self-service storage | A bucket per service, on a laptop or on AWS, from one request | Crossplane, MinIO, S3 |
| Front door | One shared gateway, HTTPS for every service | Gateway API, Envoy Gateway, cert-manager, external-dns |
| Secrets | Kept in Vault, copied into the cluster on demand, never in Git | Vault, External Secrets Operator |
| Visibility | Metrics, logs and traces, linked together; critical alerts emailed | Prometheus, Grafana, Loki, Tempo, OpenTelemetry |
| Guardrails | Seven cluster policies, including a check of each platform image's signature; network rules; no `:latest` images | Kyverno, NetworkPolicy |
| AWS base | Network, cluster, registry, DNS, keys and roles, as tested code | AWS CDK (TypeScript), cdk-nag |
| Cost control | Budget alarms, a pre-deploy check that refuses to exceed the cap, an automatic teardown timer, a post-teardown audit | AWS Budgets, Lambda |
| Operations | Five [runbooks](docs/runbooks/), including a rehearsed secrets restore | |

## What went wrong, and what changed

The first AWS phase cost **$27.17 against a $5 to $15 projection**. The cluster ran on a Kubernetes version in extended support, which adds $0.50 an hour, and nobody read the final bill.

That mistake shaped the rest of the project:

- All development moved to a local cluster.
- `make aws-up` now refuses to deploy if the Kubernetes version is out of standard support or the session would not fit under the cap.
- A timer inside AWS deletes the session's resources after 4 hours, whether or not anyone remembers.
- `make aws-down` tears down in order and then audits the account for anything still billing.

The next AWS session cost $0.83. The full account is in [docs/COST.md](docs/COST.md).

## Known limits

- **Image signatures are checked, but an unsigned image is reported, not refused.** The check needs the internet when a pod starts, and a laptop cluster loses its connection after sleep, so the rule runs in report-only mode and raises an alert. Refusing is the right setting on AWS and is not switched on ([ADR-0042](docs/adr/0042-check-image-signatures-at-admission-with-kyverno.md)).
- **New service repositories have no branch protection.** The pipeline deploys by committing the new image tag to `main`, which a protected branch rejects. A team would keep protection and let only the pipeline bypass it; that is not built.
- **A new service's image must be made public by hand.** GitHub makes it private by default in an organisation and offers no command to change it. Until someone presses that button, the cluster cannot download the image.
- **One template and one resource type.** Node.js services and buckets only; no database yet.
- **The AWS slice is partial.** It runs the delivery path, the gateway and one service. The portal and the monitoring stack run on the laptop cluster only.
- **AWS is session-only.** Nothing runs there between sessions, by design.

---

## Run it yourself

You need Docker Desktop, `kind`, `kubectl` and Node.js 22. No AWS account is needed.

Give Docker Desktop **at least 12 GB of memory** (Settings → Resources); 16 GB is safer. The full platform uses about 8.5 GB of a 12 GB machine straight after a start. With 12 GB it ran for about three weeks before memory ran out and the node had to be restarted, so 12 GB works but has little room to spare.

```bash
make bootstrap              # install the commit checks, verify tool versions
make kind-up                # create the local cluster
make argocd-install         # install ArgoCD
make argocd-bootstrap-root  # hand the rest of the platform to ArgoCD
```

ArgoCD then installs everything else from this repository. Two steps stay manual on purpose, because they involve secrets that are never stored in Git: unsealing Vault and entering the secret values. Both are in the rebuild section of [docs/runbooks/kind-recovery.md](docs/runbooks/kind-recovery.md).

Run `make help` for every command. A session on AWS is described step by step in [docs/runbooks/eks-session.md](docs/runbooks/eks-session.md).

## Repository layout

```text
infra/       AWS base as CDK code: network, cluster, registry, DNS, keys, roles
platform/    Everything that runs inside the cluster, as ArgoCD applications
portal/      The Backstage app
templates/   The starter template for new services
catalog/     Catalogue entries for the platform itself
scripts/     Deploy, teardown and audit scripts, with their tests
docs/        Decisions, runbooks, phase logs, cost
```

## Documentation

| If you want to know | Read |
|---|---|
| Why a tool or design was chosen | [docs/adr/](docs/adr/) |
| How each part was built, and what broke on the way | [docs/phases/](docs/phases/) |
| What to do when something fails | [docs/runbooks/](docs/runbooks/) |
| What it cost | [docs/COST.md](docs/COST.md) |
| Proof of the AWS session | [docs/phases/phase-9-evidence/](docs/phases/phase-9-evidence/) |

## Roadmap

| Phase | Ships | Status |
|---|---|---|
| 0 | Repository, decision records, guardrails | Shipped |
| 1 | AWS base in CDK | Shipped |
| 2 | ArgoCD, certificates, secrets, DNS | Shipped |
| 3 | Metrics, logs and traces | Shipped |
| 4 | Crossplane and the first self-service resource | Shipped |
| 5 | Backstage portal and the create form | Shipped |
| 6 | Starter template and the first real service | Shipped |
| 7 | Shared build pipeline | Shipped |
| 8 | Security hardening | Shipped |
| 9 | Live run on EKS, cost controls, recovery | Shipped |
| 10 | Polish for showcase | In progress |

## License

[MIT](LICENSE)
