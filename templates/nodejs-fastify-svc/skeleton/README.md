# ${{ values.name }}

${{ values.description }}

This repository was created by the platform's create form, from the [nodejs-fastify-svc](https://github.com/kelechi-nwankpa/internal-developer-platform/tree/main/templates/nodejs-fastify-svc) template. The reasons behind the template are in [ADR-0031](https://github.com/kelechi-nwankpa/internal-developer-platform/blob/main/docs/adr/0031-golden-path-template-nodejs-fastify.md).

## What you start with

| You get | Where it is |
|---|---|
| A small web service (Fastify 5, TypeScript) with tests | `src/`, `test/` |
| A container image with no shell, running as a non-root user | `Dockerfile` |
| A pipeline that tests, builds, scans and signs the image, then deploys it | `.github/workflows/ci.yml` |
| Two copies of the service, with health checks | `kubernetes/deployment.yaml` |
| An HTTPS address: `${{ values.name }}.idp.seniormankelz.dev` | `kubernetes/httproute.yaml` |
| A private storage bucket of its own | `kubernetes/objectbucket.yaml` |
| Metrics, logs and traces sent to the platform's Grafana | `kubernetes/servicemonitor.yaml`, `src/observability.ts`, `src/logger.ts` |
| A ready-made way to read secrets from Vault, switched off until you need it | `kubernetes/externalsecret.yaml` |
| An entry in the portal's catalogue | `catalog-info.yaml` |

## How it gets deployed

You do not deploy by hand. Two things happened when the form was submitted:

1. This repository was created and its pipeline started.
2. A pull request was opened in the [platform repository](https://github.com/kelechi-nwankpa/internal-developer-platform/pulls). It adds one file that tells ArgoCD about this service.

**Nothing runs until a platform engineer merges that pull request.** After the merge, ArgoCD creates the namespace `${{ values.name }}` and keeps it matching the `kubernetes/` folder of this repository.

From then on, every merge to `main` here is deployed automatically: the pipeline builds a new image and commits its tag to `kubernetes/kustomization.yaml`, and ArgoCD applies that commit.

The image tag written in `kubernetes/deployment.yaml` (`${{ values.image_tag }}`) is a starting value only. The first pipeline run on `main` replaces it with the tag of the image it built.

## Endpoints

| Path | Purpose |
|---|---|
| `GET /healthz` | Liveness check: the process is alive |
| `GET /readyz` | Readiness check: ready to receive traffic |
| `GET /metrics` | Metrics for Prometheus |
| `GET /hello` | Example: writes a small file to the bucket, reads it back, returns both |

On the laptop cluster the address does not resolve by itself, so point it at the local gateway:

```bash
curl -k --resolve ${{ values.name }}.idp.seniormankelz.dev:443:127.0.0.1 \
  https://${{ values.name }}.idp.seniormankelz.dev/hello
```

## Settings and secrets

A new service has no secrets, so nothing is read from Vault at first.

When the service needs its first secret (a database password, an API key):

1. Ask a platform engineer to store it in Vault at `secret/${{ values.owner }}/${{ values.name }}`. The command is in the header of `kubernetes/externalsecret.yaml`.
2. Add the line `- externalsecret.yaml` under `resources:` in `kubernetes/kustomization.yaml`, and merge.

Each key stored at that path then becomes an environment variable in the pod. Nothing secret belongs in this repository.

The bucket's name and credentials arrive separately, in a Secret that the platform writes (`${{ values.name }}-bucket-conn`). You do not manage those.

## Work on it locally

You need Node.js 22.

```bash
npm install
npm test
npm run dev      # restarts on every change, serves on http://localhost:3000
```

`/healthz`, `/readyz` and `/metrics` work straight away. `/hello` needs a bucket, so on your own machine it answers with an error unless you set `BUCKET_NAME`, `AWS_REGION` and credentials for a bucket you can reach.

To build the image the way the pipeline does:

```bash
npm run docker:build   # builds ${{ values.name }}:local
```

`make help` lists the same commands as make targets.

## The pipeline

`.github/workflows/ci.yml` is a short file that calls the platform's [shared pipeline](https://github.com/kelechi-nwankpa/internal-developer-platform/blob/main/.github/workflows/reusable-service-ci.yml). The design is in [ADR-0032](https://github.com/kelechi-nwankpa/internal-developer-platform/blob/main/docs/adr/0032-cicd-pipeline-reusable-workflow-oidc-cosign.md).

Do not add scanners or stages to the local file. Propose the change to the shared pipeline, so every service gets it.

| Event | What runs |
|---|---|
| Pull request to `main` | Test, build, scan. Nothing is published |
| Merge to `main` | Test, build, scan, publish the image, sign it, update the deployment |
| Tag `v*` | Same as a merge, but the deployment is not updated |

The scan stops the pipeline on any HIGH or CRITICAL finding that has a fix available. Exceptions go in `.trivyignore`, which starts empty; the rules for adding one are in that file.

Images are published to `ghcr.io/${{ values.github_org }}/${{ values.name }}`, tagged `sha-<first 7 characters of the commit>`, and `v<version>` for a tag.

**If the last job fails with a 403:** the pipeline could not commit the new image tag to this repository. In **Settings → Actions → General → Workflow permissions**, choose "Read and write permissions" and run the job again.

## Roll back

Each deployment is one commit that changes `kubernetes/kustomization.yaml`. To go back, revert that commit:

```bash
git log --oneline -- kubernetes/kustomization.yaml   # find the bad deployment
git revert <commit>
git push
```

ArgoCD applies the revert within a few minutes.

## See what it is doing

In the platform's Grafana, under Explore:

| Question | Where | Query |
|---|---|---|
| Is it being scraped? | Prometheus | `up{job="${{ values.name }}"}` |
| What did it log? | Loki | `{app="${{ values.name }}"}` |
| What happened in one request? | Tempo | search for service name `${{ values.name }}` |

Every log line carries a `trace_id`. Click it in Loki to open that request's trace in Tempo, and from a trace you can jump back to its log lines.

## Rules the platform enforces

- No `:latest` image tags. The pipeline always writes an exact tag.
- No changes with `kubectl apply`. ArgoCD reverts anything that is not in Git. (`make k8s-apply` exists for debugging only.)
- No secrets in Git. Use Vault.
