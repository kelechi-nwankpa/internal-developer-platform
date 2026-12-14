# 4. The AWS layout

**Question this answers:** what exists in AWS during a session, and how does a visitor's request get in?

Diagrams [1](01-big-picture.md) to [3](03-form-to-live.md) are the same on a laptop and on AWS. This one is AWS only.

![The AWS layout: a visitor looks up a service's name in Route 53, connects to the load balancer in the public subnets, which forwards to the gateway pod in the private subnets, which passes the request to the service. The service uses an S3 bucket. Pods reach the internet only through the NAT gateway.](img/04-aws-layout.svg)

## How to read it

Follow the numbers. They are one visitor's request.

| Step | What happens |
|---|---|
| **1** | The visitor's browser asks Route 53 for the address behind the service's name |
| **2** | The browser connects to the load balancer over HTTPS |
| **3** | The load balancer forwards the connection to the gateway pod. It does not open the HTTPS itself |
| **4** | The gateway ends the HTTPS, reads which service is wanted, and passes the request on |
| **5** | The service reads and writes its files in its own S3 bucket |

The **dashed line** is the way out. Pods fetch code, images and certificates from the internet through the NAT gateway. Nothing on the internet can start a connection back along it.

## The network in plain words

| Part | What it is | Why it is there |
|---|---|---|
| **The network (VPC)** | A private network inside AWS, spread over three zones (separate data centres) | Keeps the cluster apart from everything else in the account |
| **Public subnets** | The part of the network the internet can reach | Holds only two things: the load balancer and the NAT gateway |
| **Private subnets** | The part with no route in from the internet | Every pod runs here |
| **Load balancer** | The single entrance for visitors | One public address in front of every service |
| **NAT gateway** | The single exit for pods | Lets pods fetch from the internet without being reachable from it |
| **Fargate** | AWS runs each pod on its own small machine | No servers to patch or pay for when nothing runs ([ADR-0010](../adr/0010-fargate-only-eks-cluster.md)) |

## The AWS services in plain words

| Service | Used for | Who uses it |
|---|---|---|
| **Route 53** | The DNS zone for the platform's domain | external-dns writes each service's name; cert-manager proves ownership of the domain to Let's Encrypt |
| **EKS control plane** | The part of Kubernetes that decides what runs where | Run by AWS; the pods report to it |
| **KMS keys** | Encryption keys that we control | Encrypt the cluster's secrets, its logs and the image registry |
| **S3** | File storage | Crossplane creates one bucket per service |
| **IAM roles** | Permissions | Each job gets its own role with only what it needs |

## The one thing to notice

**There is one way in and one way out, and both sit in the public subnets. Every pod is in the private subnets.**

A pod never has a public address. A visitor can reach the load balancer and nothing else.

The same idea applies to permissions. No pod holds an AWS key. Each one proves who it is to AWS and is handed a short-lived permission for its own role: the service's role can reach its own bucket and no other ([ADR-0034](../adr/0034-bucket-access-on-aws-via-irsa.md)).

## What stays and what goes

| Stays between sessions | Created per session, then deleted |
|---|---|
| Budget alarms | The network, the NAT gateway |
| The automatic teardown timer | The cluster and its pods |
| The fixed nameservers | The load balancer, the DNS zone, the buckets, the roles, the keys |

Nothing that bills by the hour is left running. A session's resources are deleted by `make aws-down`, and by the timer after 4 hours if nobody runs it. The steps are in the [EKS session runbook](../runbooks/eks-session.md).

## What the picture simplifies

- **Three zones are drawn as one.** Each subnet band is really three subnets, one per zone. There is one NAT gateway for all three, to save cost ([ADR-0035](../adr/0035-nat-gateway-for-eks-sessions.md)).
- **Only one path to an AWS service is drawn.** The platform parts also call Route 53, S3 and IAM, and every pod talks to the control plane.
- **The image registry in AWS is left out.** The demo service's image comes from GitHub's registry.
