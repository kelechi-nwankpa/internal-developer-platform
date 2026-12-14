# Architecture

This directory holds the durable architecture artefacts:

- **Context diagrams** — what the platform is, who uses it, what it touches.
- **Container / component diagrams** — the C4-model views of internal structure.
- **Sequence diagrams** — key flows (e.g. "developer clicks Create Service", "GitOps sync", "on-call debugs a failed pod").
- **Infra diagrams** — AWS-level topology (VPC, subnets, EKS, RDS, Route53).

## How the diagrams are made

Every diagram is **text in Git**, so a change to a picture is a reviewable diff. Two formats are used:

- **Hand-written SVG** in [`img/`](img/), for diagrams where the arrangement carries the meaning (1, 2 and 4). The layout is chosen by hand, because an automatic layout tool gave pictures with crossing lines that were hard to read.
- **Mermaid** inside the Markdown file, for step-by-step diagrams (3), where the tool's layout is already clear.

No exported PNG copies are kept: GitHub renders both formats directly, and a second copy would drift from the first.

## Contents (grows per phase)

| File | Introduced in | Purpose |
|---|---|---|
| [01-big-picture.md](01-big-picture.md) | Phase 10 | What the platform is, who uses it, and what it connects to |
| [02-inside-the-cluster.md](02-inside-the-cluster.md) | Phase 10 | The parts inside the cluster, grouped by job, on the laptop and on AWS |
| [03-form-to-live.md](03-form-to-live.md) | Phase 10 | The steps, in order, from the create form to a live service |
| [04-aws-layout.md](04-aws-layout.md) | Phase 10 | What exists in AWS during a session, and how a request gets in |

## References

- [C4 Model](https://c4model.com/)
- [Mermaid](https://mermaid.js.org/)
- [D2](https://d2lang.com/)
