# 3. One service, form to live

**Question this answers:** what happens, in order, when a developer clicks "Create"?

Diagrams [1](01-big-picture.md) and [2](02-inside-the-cluster.md) show the parts. This one shows them working, one step after another, for a single new service.

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant BS as Backstage
    participant GH as GitHub
    actor Rev as Reviewer
    participant CI as Pipeline
    participant Argo as ArgoCD
    participant K8s as Cluster

    Note over Dev,GH: Part 1 · Ask (about 15 seconds)
    Dev->>BS: Fill in the form (5 fields)
    BS->>GH: Create the service's repository
    BS->>GH: Open a pull request on the platform repository
    BS->>BS: Add the service to the catalogue
    BS-->>Dev: Links to the repository and the pull request

    Note over GH,CI: Part 2 · Build (about 3 minutes)
    GH->>CI: First push starts the pipeline
    CI->>CI: Test, build, scan
    CI->>GH: Push the image to the registry and sign it
    CI->>GH: Commit the new image tag to the service's repository

    Note over GH,Argo: Part 3 · Approve
    Rev->>GH: Review and merge the pull request
    Argo->>GH: Read Git, find the new application

    Note over Argo,K8s: Part 4 · Run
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
| **1. Ask** | The developer fills in the form. Backstage creates the repository and asks the platform to run the service | Developer, Backstage | About 15 seconds |
| **2. Build** | The pipeline tests the code, builds the image, scans it, signs it, and records the version in Git | Pipeline | About 3 minutes |
| **3. Approve** | A person reads the pull request and merges it | Reviewer | As long as a review takes |
| **4. Run** | ArgoCD deploys the service. The cluster checks it, gives it a bucket and connects its address | ArgoCD, the cluster | A few minutes |

The 15-second and 3-minute figures were measured in Phases 5 and 7.

## The one thing to notice

**Only two steps need a person: filling in the form (step 1) and merging the pull request (step 10).** Everything else is done by the platform.

Step 10 is deliberate. The platform could deploy without it, but then anyone who can open the form could put a service into the cluster. The merge is the approval, and it leaves a record in Git of who approved what and when.

## What the picture simplifies

- **Parts 2 and 3 overlap.** The pipeline starts as soon as the repository exists. It does not wait for the review.
- **Steps 7 and 8 cover several actions**: test the code, build the image for two processor types, scan it for known vulnerabilities, then push and sign it.
- **"Cluster" is several parts.** Kyverno, Crossplane, the gateway, cert-manager and external-dns each do their own step. Diagram 2 shows them separately.
- **The pod waits for its bucket.** The service does not start until Crossplane has written the bucket's credentials, so step 14 can hold the service back for a few minutes.

## After the first time

A new version of an existing service is shorter. There is no form and no platform pull request:

1. The developer pushes code.
2. The pipeline runs part 2 and commits the new image tag.
3. ArgoCD sees the new tag in Git and rolls out the new version.

That takes about 3 minutes, with nobody from the platform team involved.

## Left out on purpose

- **What happens when a step fails.** See the [runbooks](../runbooks/).
- **The AWS network the traffic crosses.** That is [4. The AWS layout](04-aws-layout.md).
