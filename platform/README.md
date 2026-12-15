# platform/ — everything that runs inside the cluster

This folder holds the components that turn a plain Kubernetes cluster into a platform: delivery, secrets, certificates, DNS, the front door, storage, monitoring and policy.

**Nothing here is applied by hand.** ArgoCD reads this folder from Git and keeps the cluster matching it. To change the platform, change a file here and commit.

## How it is organised

There are two kinds of thing in this folder.

1. **Application files** in [`argocd/apps/`](argocd/apps/). Each one tells ArgoCD about one component: where its source is, which namespace it goes in, and which version to use. This is the list of what the platform runs.
2. **Configuration folders**, one per component, such as [`gateway/`](gateway/) or [`kyverno/`](kyverno/). They hold the YAML that an application file points at.

Most tools arrive as **two applications**:

- one installs the tool from its upstream Helm chart, for example `cert-manager`
- one applies our own settings for it from a folder here, for example `cert-manager-issuers` → [`cert-manager/`](cert-manager/)

They are separate so that a chart upgrade and a settings change are different commits, and so the tool exists before its settings are applied.

A single root application, [`argocd/root-app.yaml`](argocd/root-app.yaml), points at `argocd/apps/`. Applying that one file is the only manual step; ArgoCD installs everything else. This is the app-of-apps pattern ([ADR-0015](../docs/adr/0015-argocd-app-of-apps-pattern.md)).

## What each folder is for

| Folder | What it holds | Job on the platform |
|---|---|---|
| [`argocd/`](argocd/) | The root applications, the application files, ArgoCD's own settings | Delivery: keeps the cluster matching Git |
| [`namespaces/`](namespaces/) | Namespaces that need labels before anything is installed in them | Groundwork |
| [`vault/`](vault/) | The permission that lets Vault check a pod's identity | Secrets: where they are stored |
| [`external-secrets/`](external-secrets/) | The connection from the cluster to Vault | Secrets: copies them from Vault into the cluster |
| [`cert-manager/`](cert-manager/) | Certificate issuers for the laptop cluster | HTTPS certificates |
| [`gateway/`](gateway/) | The shared gateway, its certificate, the redirect from HTTP to HTTPS | The front door every service is reached through |
| [`crossplane/`](crossplane/) | The `ObjectBucket` definition and how a bucket is built on MinIO and on S3 | Self-service storage |
| [`minio/`](minio/) | A small local object store | Stands in for S3 on a laptop |
| [`monitoring/`](monitoring/) | Alert rules, a dashboard, the alert email settings | Metrics and alerting |
| [`observability/`](observability/) | The request for the storage credentials the log and trace tools share | Logs and traces |
| [`kyverno/`](kyverno/) | Seven cluster policies and their tests | Refuses pods that break the safety rules, and reports platform images without a valid signature |
| [`network-policies/`](network-policies/) | Which pods may talk to which | Network isolation |
| [`backstage/`](backstage/) | The portal's access to the cluster, and its requests for the secrets it needs from Vault | The developer portal |
| [`kind/`](kind/) | The local cluster's definition | Used by `make kind-up` |

The tools themselves (Prometheus, Loki, Tempo, Kyverno, Crossplane and the rest) have no folder of their own when the upstream chart needs no extra files. Their settings sit inside their application file in `argocd/apps/`.

## Laptop and AWS

The same platform runs in two places. Where a component must differ on AWS, there is a second copy with `-eks` in its name.

| For the laptop cluster (kind) | For AWS (EKS) |
|---|---|
| [`argocd/root-app.yaml`](argocd/root-app.yaml) | [`argocd/root-app-eks.yaml`](argocd/root-app-eks.yaml) |
| [`argocd/apps/`](argocd/apps/), 28 applications | [`argocd/apps-eks/`](argocd/apps-eks/), 9 applications |
| [`cert-manager/`](cert-manager/): self-signed certificates | [`cert-manager-eks/`](cert-manager-eks/): Let's Encrypt |
| [`gateway/`](gateway/) | [`gateway-eks/`](gateway-eks/): adds an AWS load balancer |
| [`crossplane/`](crossplane/): buckets on MinIO | [`crossplane-eks/`](crossplane-eks/): buckets on S3 |

The AWS side is a smaller slice on purpose. It runs delivery, certificates, DNS, the gateway, Crossplane and one service. The portal and the monitoring stack run on the laptop cluster only. The reasons are in the [Phase 9 log](../docs/phases/phase-9-eks-activation.md).

[`eks/`](eks/) holds what the AWS cluster needs before ArgoCD exists: the ArgoCD install itself, and templates for the identities that are different in every session. Those identities are filled in by `make eks-bootstrap` and never committed ([ADR-0037](../docs/adr/0037-session-identities-enter-at-bootstrap.md)).

## Common jobs

| I want to | Do this |
|---|---|
| See which version of a tool runs | Open its file in [`argocd/apps/`](argocd/apps/) and read `targetRevision` |
| Upgrade a tool | Change `targetRevision` in that file and commit |
| Change a tool's settings | Edit its application file or its folder here, and commit |
| Add a component | Add one application file to `argocd/apps/` and commit. ArgoCD picks it up |
| Remove a component | Delete its application file and commit. ArgoCD removes it from the cluster |
| Add the same component on AWS | Add a file to `argocd/apps-eks/` and run `make eks-apps-test` |

Versions are not listed in this file, because a list here would go out of date. The application files are the only place they are written.

## Checks you can run without a cluster

| Command | Checks |
|---|---|
| `make rules-test` | Every alert rule fires when it should, and only then |
| `make policy-test` | Each Kyverno policy allows and refuses the right example pods |
| `make composition-test` | A bucket request renders the expected resources and access rules |
| `make eks-apps-test` | The AWS applications agree with the AWS code in `infra/` |

## Start it locally

```bash
make kind-up                # create the local cluster
make argocd-install         # install ArgoCD
make argocd-bootstrap-root  # apply the root application; ArgoCD does the rest
```

Vault must then be unsealed and the secrets entered by hand, because they are never stored in Git. See [`docs/runbooks/kind-recovery.md`](../docs/runbooks/kind-recovery.md).

## Two things to know before you change anything

- **Do not hard-refresh every application at once.** Some charts generate passwords, and a hard refresh rewrites them so they stop matching the database.
- **Vault seals itself whenever its pod restarts.** If secrets stop arriving after a restart, unseal Vault first.

## Related folders

- [`infra/`](../infra/): the AWS network, cluster and roles this runs on.
- [`portal/`](../portal/): the Backstage app. Only its cluster access and secret requests live here.
- [`templates/`](../templates/): the starter for new services, which ArgoCD then deploys.
