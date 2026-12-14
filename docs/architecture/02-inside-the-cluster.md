# 2. What runs in the cluster

**Question this answers:** what are the parts inside the platform, and how are they grouped?

This opens up the single "platform" box from [1. The big picture](01-big-picture.md). It shows the laptop cluster, which runs every part.

```mermaid
flowchart TB
    git[("Git<br/>the wanted state")]
    visitor(["Visitor"])

    subgraph cluster ["One Kubernetes cluster"]
        direction TB

        subgraph delivery ["Delivery"]
            argocd["ArgoCD"]
        end

        subgraph door ["Front door"]
            gateway["Gateway<br/>(Envoy Gateway)"]
            certs["cert-manager"]
            dns["external-dns"]
        end

        subgraph work ["What developers get"]
            portal["Backstage portal"]
            service["A service<br/>(platform-hello)"]
        end

        subgraph storage ["Self-service storage"]
            crossplane["Crossplane"]
            minio["MinIO<br/>(S3 on AWS)"]
        end

        subgraph secrets ["Secrets"]
            eso["External Secrets"]
            vault["Vault"]
        end

        subgraph watch ["Visibility"]
            metrics["Prometheus<br/>Alertmanager"]
            logs["Loki + Tempo"]
            grafana["Grafana"]
        end

        subgraph guard ["Guardrails"]
            kyverno["Kyverno"]
            netpol["Network policies"]
        end
    end

    git -. "read by" .-> argocd
    argocd == "installs and repairs<br/>everything in the cluster" ==> work

    visitor -- "HTTPS" --> gateway
    gateway -- "routes to" --> service
    certs -- "certificate" --> gateway
    dns -- "DNS name" --> gateway

    service -- "asks for a bucket" --> crossplane
    crossplane -- "creates" --> minio
    service -- "reads and writes files" --> minio

    eso -- "copies secrets from" --> vault
    eso -- "hands secrets to" --> work

    service -- "metrics, logs, traces" --> watch
    metrics --> grafana
    logs --> grafana

    kyverno -- "checks every pod" --> work
```

## How to read it

Each inner box is a group of parts that do one job together. Start at the service in the middle and follow its arrows: that is everything a service needs from the platform.

| Group | Parts | Namespace | Job in one line |
|---|---|---|---|
| **Delivery** | ArgoCD | `argocd` | Reads Git and makes the cluster match it |
| **Front door** | Envoy Gateway, the shared gateway, cert-manager, external-dns | `envoy-gateway-system`, `gateway`, `cert-manager`, `external-dns` | One HTTPS entrance for every service |
| **What developers get** | Backstage portal, each service | `backstage`, one namespace per service | The portal they use and the services they own |
| **Self-service storage** | Crossplane, MinIO | `crossplane-system`, `minio` | Turns "I want a bucket" into a real bucket |
| **Secrets** | Vault, External Secrets | `vault`, `external-secrets` | Keeps secrets out of Git and delivers them to pods |
| **Visibility** | Prometheus, Alertmanager, Grafana, Loki, Tempo, and the collectors that feed them | `monitoring`, `observability` | Shows how every service is doing, and emails critical alerts |
| **Guardrails** | Kyverno, network policies | `kyverno` | Refuses unsafe pods and limits who can talk to whom |

## Three things the picture simplifies

- **ArgoCD installs everything, not only the portal and the services.** Its arrow points at one group to keep the picture readable. Every box in the cluster, including the other platform parts, comes from Git through ArgoCD.
- **Secrets go wherever they are asked for.** The arrow points at the developers' group, but the portal, MinIO, the log and trace tools and the alert email all get their secrets the same way.
- **Kyverno checks every pod in the cluster**, platform parts included.

## The same picture on AWS

On AWS the cluster runs a smaller slice. The groups stay the same; some parts are swapped or left out.

| Group | On the laptop | On AWS |
|---|---|---|
| Delivery | ArgoCD | ArgoCD |
| Front door | Envoy Gateway, self-signed certificate | Envoy Gateway behind an AWS load balancer, Let's Encrypt certificate, DNS records in Route 53 |
| Self-service storage | Crossplane makes buckets in MinIO | Crossplane makes S3 buckets and the IAM role to reach them |
| What developers get | Portal and services | One service (`platform-hello`) |
| Secrets | Vault and External Secrets | Not installed: services reach AWS through IAM roles, with no stored keys |
| Visibility | Full stack | Not installed |
| Guardrails | Kyverno and network policies | Not installed |

The AWS slice exists to prove the delivery path, the front door and storage on real cloud services for a short session. The reasons for leaving the rest out are in the [Phase 9 log](../phases/phase-9-eks-activation.md).

## Left out on purpose

- **The order things happen in.** That is [3. One service, form to live](03-form-to-live.md).
- **Versions.** They are written in the application files in [`platform/argocd/apps/`](../../platform/argocd/apps/).
- **Kubernetes' own parts**, such as the scheduler and DNS inside the cluster.
