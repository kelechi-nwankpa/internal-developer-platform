# 1. The big picture

**Question this answers:** what is the platform, who uses it, and what does it connect to?

This is the view from far away. The platform is one box. The inside of that box is in [2. What runs in the cluster](02-inside-the-cluster.md).

```mermaid
flowchart TB
    dev(["Developer<br/>wants a new service"])
    eng(["Platform engineer<br/>runs the platform"])

    github["GitHub<br/>repositories, pipelines, sign-in"]
    registry["GitHub Container Registry<br/>built images"]

    subgraph idp ["The platform (one Kubernetes cluster)"]
        direction LR
        portal["Backstage portal<br/>catalogue + create form"]
        core["Platform components<br/>delivery, secrets, storage,<br/>front door, monitoring, policy"]
        services["Developers' services"]
    end

    aws["AWS (sessions only)<br/>cluster, S3 buckets, DNS"]
    le["Let's Encrypt<br/>HTTPS certificates"]
    mail["Email<br/>critical alerts"]
    visitor(["Visitor<br/>uses a deployed service"])

    dev -- "fills in the form" --> portal
    dev -- "pushes code" --> github
    eng -- "commits platform changes" --> github
    portal -- "creates repository,<br/>opens pull request" --> github
    github -- "pipeline pushes<br/>signed image" --> registry
    github -. "wanted state,<br/>pulled by the platform" .-> core
    registry -. "images,<br/>pulled by the platform" .-> core
    core -- "deploys and watches" --> services
    core -- "creates buckets,<br/>writes DNS records" --> aws
    core -- "requests certificates" --> le
    core -- "sends critical alerts" --> mail
    services -- "answers over HTTPS" --> visitor
```

## How to read it

A solid arrow is an action. A dotted arrow is something the platform fetches for itself.

### The people

| Who | What they do | What they never do |
|---|---|---|
| **Developer** | Fills in the form, then pushes code to their repository | Log in to the cluster or to AWS |
| **Platform engineer** | Changes the platform by committing to this repository | Change the running cluster by hand |
| **Visitor** | Uses a service at its HTTPS address | See anything else |

### The platform

Everything inside the large box runs in one Kubernetes cluster: on a laptop (kind) for development, or on AWS (EKS) for a short session.

### The outside systems

| System | What the platform uses it for | If it is unavailable |
|---|---|---|
| **GitHub** | Holds all code and the wanted state; runs the pipelines; signs developers in | Nothing new can deploy. Services already running keep running |
| **GitHub Container Registry** | Stores the built images | New pods cannot start if their image is not already on the node |
| **AWS** | During a session only: the cluster itself, S3 buckets, DNS records | No effect on the laptop cluster |
| **Let's Encrypt** | Issues the HTTPS certificate on AWS | The existing certificate keeps working until it expires |
| **Email** | Carries critical alerts to a person | Alerts still show in Grafana and Alertmanager, but nobody is told |

## The one thing to notice

**The people who build things only ever touch the portal or GitHub. Nobody reaches into the cluster to change what is running.**

People change Git. The platform reads Git and changes the cluster.

The two dotted arrows are things the platform **pulls**: it goes to GitHub for its instructions and to the registry for images. Nothing outside is given access to the cluster to push changes in, so a break-in at the pipeline does not hand over the cluster.

## Left out on purpose

- **The parts inside the platform.** They are in diagram 2.
- **The order things happen in.** That is diagram 3.
- **The AWS network.** That is diagram 4.
- **Vault.** It stores the secrets, but it runs inside the cluster, so it is part of the platform box here.
