# 1. The big picture

**Question this answers:** what is the platform, who uses it, and what does it connect to?

This is the view from far away. The platform is one box. The inside of that box is in [2. What runs in the cluster](02-inside-the-cluster.md).

![The big picture: a developer fills in a form in the portal and pushes code to GitHub; a platform engineer commits platform changes to GitHub; the platform reads GitHub, deploys the developers' services, and uses AWS, Let's Encrypt and email; a visitor reaches a service over HTTPS.](img/01-big-picture.svg)

## How to read it

Read it left to right in four columns: the people, the place where changes are made, the platform, and the outside services it uses.

An arrow means "uses" or "acts on", and points at the thing being used.

### The people

| Who | What they do | What they never do |
|---|---|---|
| **Developer** | Fills in the form, then pushes code to their repository | Log in to the cluster or to AWS |
| **Platform engineer** | Changes the platform by committing to this repository | Change the running cluster by hand |
| **Visitor** | Uses a service at its HTTPS address | See anything else |

### The platform

Everything inside the box labelled "One Kubernetes cluster" runs in one Kubernetes cluster: on a laptop (kind) for development, or on AWS (EKS) for a short session.

### The outside systems

| System | What the platform uses it for | If it is unavailable |
|---|---|---|
| **GitHub: repositories and pipelines** | Holds all code and the wanted state; runs the pipelines; signs developers in | Nothing new can deploy. Services already running keep running |
| **GitHub: container registry** | Stores the built images | New pods cannot start if their image is not already on the node |
| **AWS** | During a session only: the cluster itself, S3 buckets, DNS records | No effect on the laptop cluster |
| **Let's Encrypt** | Issues the HTTPS certificate on AWS | The existing certificate keeps working until it expires |
| **Email** | Carries critical alerts to a person | Alerts still show in Grafana and Alertmanager, but nobody is told |

## The one thing to notice

**The people who build things only ever touch the portal or GitHub. Nobody reaches into the cluster to change what is running.**

People change Git. The platform reads Git and changes the cluster.

Look at the arrow between the platform and GitHub: it starts at the platform. The platform **pulls**: it goes to GitHub for its instructions and for images. Nothing outside is given access to the cluster to push changes in, so a break-in at the pipeline does not hand over the cluster.

## Left out on purpose

- **The parts inside the platform.** They are in diagram 2.
- **The order things happen in.** That is diagram 3.
- **The AWS network.** That is diagram 4.
- **Vault.** It stores the secrets, but it runs inside the cluster, so it is part of the platform box here.
