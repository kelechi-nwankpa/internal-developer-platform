# templates/ — the starter for new services

This folder holds the Backstage [Software Templates](https://backstage.io/docs/features/software-templates/): the recipes behind the portal's "Create" form. A developer fills in the form and the template turns the answers into a working service.

## What is here

One template, [`nodejs-fastify-svc/`](nodejs-fastify-svc/): a Node.js service built on Fastify, with its own storage bucket.

```text
nodejs-fastify-svc/
├── template.yaml          The form (5 fields) and the 5 steps Backstage runs
├── skeleton/              Every file of the new service's repository
│   ├── src/               The service: /hello, /healthz, /readyz, /metrics
│   ├── test/              Its tests
│   ├── Dockerfile
│   ├── .github/workflows/ A short pipeline file that calls the shared pipeline
│   ├── kubernetes/        What ArgoCD deploys (listed below)
│   └── catalog-info.yaml  The service's catalogue entry
├── platform-skeleton/     One file added to THIS repository by pull request:
│                          the ArgoCD Application for the new service
└── bin/render.sh          Retired. Prints an error and exits; kept for history
```

## What a new service starts with

| It gets | From which file |
|---|---|
| Health checks at `/healthz` and `/readyz` | `skeleton/src/routes/health.ts` |
| Metrics at `/metrics`, collected by Prometheus | `skeleton/kubernetes/servicemonitor.yaml` |
| Structured logs and request traces | `skeleton/src/logger.ts`, `skeleton/src/observability.ts` |
| A build pipeline: test, build, scan, sign, record the version | `skeleton/.github/workflows/ci.yml`, which calls [`reusable-service-ci.yml`](../.github/workflows/reusable-service-ci.yml) |
| An HTTPS address through the shared gateway | `skeleton/kubernetes/httproute.yaml` |
| A private bucket and its credentials | `skeleton/kubernetes/objectbucket.yaml` |
| A way to read secrets from Vault, switched off until needed | `skeleton/kubernetes/externalsecret.yaml` |
| A catalogue entry in the portal | `skeleton/catalog-info.yaml` |

**One manual step:** GitHub makes a new image private by default in an organisation, and the cluster downloads images without a login. After the first pipeline run, switch the image to public on its package settings page (the organisation must allow public images under Settings → Packages). The service's Vault settings are switched off until the service has a secret; turning them on is described in the generated README.

## What the form does

`template.yaml` runs five steps:

1. Render `skeleton/` with the form's answers
2. Render `platform-skeleton/`
3. Create the service's repository on GitHub and push the rendered files
4. Open a pull request on this repository that adds the service's ArgoCD Application
5. Register the service in the catalogue

A person merges the pull request in step 4. That merge is the approval to deploy.

## Why a change here is a big change

Every service made from the template inherits what the template contains. A mistake in `skeleton/` is copied into every service created after it. Review a pull request against this folder as a change to all future services.

Services already created do not update themselves when the template changes. The shared pipeline is different: every service calls it by reference, so a change to `reusable-service-ci.yml` reaches all of them at once.

## Not built

- Templates for other languages (Python and Go were planned)
- A frontend template
- A dashboard and alerts created per service
- A way to move existing services to a newer version of the template

## Related

- [`portal/`](../portal/): Backstage, which runs these templates
- [`platform/`](../platform/): what the new service is deployed onto
- [ADR-0031](../docs/adr/0031-golden-path-template-nodejs-fastify.md): why Node.js and Fastify, and why one repository per service
- [`docs/architecture/03-form-to-live.md`](../docs/architecture/03-form-to-live.md): the steps from the form to a live service, as a diagram
