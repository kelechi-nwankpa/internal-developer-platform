# 2. What runs in the cluster

**Question this answers:** what are the parts inside the platform, and how are they grouped?

This opens up the single "platform" box from [1. The big picture](01-big-picture.md). It shows the laptop cluster, which runs every part.

![What runs in the cluster: a request enters through the front door, reaches a service, and the service uses storage, secrets and visibility. Delivery and guardrails act on all of them.](img/02-inside-the-cluster.svg)

## How to read it

There are seven groups. Each one is a set of parts that do one job together.

- **The centre column is the path of a request.** Follow the numbers: a visitor's request comes in through the front door (1), is routed to a service (2), and the service uses storage, secrets and visibility (3).
- **The two side columns act on everything in the centre.** Delivery installs and repairs every part from Git. Guardrails check every pod before it starts.

An arrow means "uses" or "acts on", and points at the thing being used.

| Group | Parts | Namespace | Job in one line |
|---|---|---|---|
| **Delivery** | ArgoCD | `argocd` | Reads Git and makes the cluster match it |
| **Front door** | Envoy Gateway, the shared gateway, cert-manager, external-dns | `envoy-gateway-system`, `gateway`, `cert-manager`, `external-dns` | One HTTPS entrance for every service |
| **What developers get** | Backstage portal, each service | `backstage`, one namespace per service | The portal they use and the services they own |
| **Storage** | Crossplane, MinIO | `crossplane-system`, `minio` | Turns "I want a bucket" into a real bucket |
| **Secrets** | Vault, External Secrets | `vault`, `external-secrets` | Keeps secrets out of Git and delivers them to pods |
| **Visibility** | Prometheus, Alertmanager, Grafana, Loki, Tempo, and the collectors that feed them | `monitoring`, `observability` | Shows how every service is doing, and emails critical alerts |
| **Guardrails** | Kyverno, network policies | `kyverno` | Refuses unsafe pods and limits who can talk to whom |

## Two things the picture simplifies

- **Each box is several tools.** The table above gives each one its namespace.
- **Platform parts use each other too.** The portal, MinIO, the log and trace tools and the alert email all get their secrets from the secrets group, and Prometheus watches every group. Only the service's arrows are drawn.

## The same picture on AWS

On AWS the cluster runs a smaller slice. The groups stay the same; some parts are swapped or left out.

| Group | On the laptop | On AWS |
|---|---|---|
| Delivery | ArgoCD | ArgoCD |
| Front door | Envoy Gateway, self-signed certificate | Envoy Gateway behind an AWS load balancer, Let's Encrypt certificate, DNS records in Route 53 |
| Storage | Crossplane makes buckets in MinIO | Crossplane makes S3 buckets and the IAM role to reach them |
| What developers get | Portal and services | One service (`platform-hello`) |
| Secrets | Vault and External Secrets | Not installed: services reach AWS through IAM roles, with no stored keys |
| Visibility | Full stack | Not installed |
| Guardrails | Kyverno and network policies | Not installed |

The AWS slice exists to prove the delivery path, the front door and storage on real cloud services for a short session. The reasons for leaving the rest out are in the [Phase 9 log](../phases/phase-9-eks-activation.md).

## Left out on purpose

- **The order things happen in.** That is [3. One service, form to live](03-form-to-live.md).
- **Versions.** They are written in the application files in [`platform/argocd/apps/`](../../platform/argocd/apps/).
- **Kubernetes' own parts**, such as the scheduler and DNS inside the cluster.
