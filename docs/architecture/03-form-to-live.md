# 3. One service, form to live

**Question this answers:** what happens, in order, when a developer clicks "Create"?

Diagrams [1](01-big-picture.md) and [2](02-inside-the-cluster.md) show the parts. This one shows them working, one step after another, for a single new service.

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant BS as Backstage
    participant GH as GitHub
    actor Rev as Platform engineer
    participant CI as Pipeline
    participant Argo as ArgoCD
    participant K8s as Cluster

    Note over Dev,GH: Part 1 · Ask (22 seconds)
    Dev->>BS: Fill in the form (5 fields)
    BS->>GH: Create the service's repository
    BS->>GH: Open a pull request on the platform repository
    BS->>BS: Add the service to the catalogue
    BS-->>Dev: Links to the repository and the pull request

    Note over GH,CI: Part 2 · Build (about 4 minutes)
    GH->>CI: First push starts the pipeline
    CI->>CI: Test, build, scan
    CI->>GH: Push the image to the registry and sign it
    CI->>GH: Commit the new image tag to the service's repository

    Note over GH,Argo: Part 3 · Approve
    Rev->>GH: Make the new image public (first time only)
    Rev->>GH: Review and merge the pull request
    Argo->>GH: Read Git, find the new application

    Note over Argo,K8s: Part 4 · Run (under 1 minute)
    Argo->>K8s: Apply the service's Kubernetes files
    K8s->>K8s: Kyverno checks each pod
    K8s->>K8s: Crossplane creates the bucket and its credentials
    K8s->>K8s: Gateway, certificate and DNS name connect
    K8s-->>Dev: Service answers at its HTTPS address
```

## How to read it

Time runs from top to bottom. Each column is a person or a system. An arrow means "this one asks that one to do something". A looped arrow is work a system does on its own.

The yellow bars split the story into four parts.

| Part | What happens | Who acts | How long |
|---|---|---|---|
| **1. Ask** | The developer fills in the form. Backstage creates the repository and asks the platform to run the service | Developer, Backstage | 22 seconds |
| **2. Build** | The pipeline tests the code, builds the image, scans it, signs it, and records the version in Git | Pipeline | 3 min 54 s |
| **3. Approve** | A platform engineer makes the image public, then reads the pull request and merges it | Platform engineer | As long as a review takes |
| **4. Run** | ArgoCD deploys the service. The cluster checks it, gives it a bucket and connects its address | ArgoCD, the cluster | 50 seconds from the merge to the first answered request |

These times were measured on 15 December 2026, when the service `invoice-api` was created through the form on the laptop cluster. That run also found six faults; they are listed in the [Phase 10 log](../phases/phase-10-showcase.md).

## The one thing to notice

**Three steps need a person: filling in the form (step 1), making the image public (step 10) and merging the pull request (step 11).** Everything else is done by the platform.

Step 11 is deliberate. The platform could deploy without it, but then anyone who can open the form could put a service into the cluster. The merge is the approval, and it leaves a record in Git of who approved what and when.

Step 10 is a gap, not a design choice. GitHub makes a new image private by default in an organisation, and the cluster downloads images without a login. There is no command to change it, only a button on the image's settings page.

## What the picture simplifies

- **Part 3 must wait for part 2.** The pipeline starts as soon as the repository exists, but the merge should come after it finishes. Merged earlier, ArgoCD tries to start a service whose image does not exist yet, and the pods wait until it does.
- **Steps 7 and 8 cover several actions**: test the code, build the image for two processor types, scan it for known vulnerabilities, then push and sign it.
- **"Cluster" is several parts.** Kyverno, Crossplane, the gateway, cert-manager and external-dns each do their own step. Diagram 2 shows them separately.
- **The pod waits for its bucket.** The service does not start until Crossplane has written the bucket's credentials (step 15). On the laptop cluster that took about 2 seconds; on AWS it takes longer.

## After the first time

A new version of an existing service is shorter. There is no form and no platform pull request:

1. The developer pushes code.
2. The pipeline runs part 2 and commits the new image tag.
3. ArgoCD sees the new tag in Git and rolls out the new version.

Measured on the same day: 4 minutes from merging a change to both new copies running, with nobody from the platform team involved. About 2.5 minutes is the pipeline; the rest is ArgoCD noticing the commit, which it checks for on a timer of up to 3 minutes.

## Left out on purpose

- **What happens when a step fails.** See the [runbooks](../runbooks/).
- **The AWS network the traffic crosses.** That is [4. The AWS layout](04-aws-layout.md).
