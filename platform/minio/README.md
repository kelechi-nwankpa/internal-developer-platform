# platform/minio/

S3-compatible object storage for Phase 3 Wave 2's Loki (chunks) and Tempo (blocks), plus any future Wave-2 Backstage/TechDocs artifact storage. Kind-local; **EKS uses AWS S3** provisioned via our Phase 4 ObjectBucket XRD (per ADR-0029).

## What's in here

Since 8W4.1 (2026-11-20) this directory is the **whole** MinIO install,
synced by the `minio-config` Application. The upstream `minio/minio`
chart was removed: MinIO stopped publishing community images (quay.io
returns 401, Docker Hub repo gone) and the chart hardcodes a
`/bin/sh -ce docker-entrypoint.sh` command that shell-less images can't
run.

| Path | Purpose |
|---|---|
| [`externalsecret.yaml`](externalsecret.yaml) | Pulls MinIO root credentials from Vault (`minio/root`) into the `minio-root-credentials` Secret. |
| [`pvc.yaml`](pvc.yaml) | 10Gi RWO data volume. |
| [`deployment.yaml`](deployment.yaml) | MinIO server, `cgr.dev/chainguard/minio` pinned by digest, nonroot 65532, read-only root filesystem. |
| [`service.yaml`](service.yaml) | `minio:9000` (S3) + `9001` (console). The name/port is a contract with Loki, Tempo and Crossplane. |
| [`bucket-job.yaml`](bucket-job.yaml) | PostSync hook creating `loki-chunks` + `tempo-blocks` with `mc mb --ignore-existing` (idempotent). |

**Upgrading MinIO:** Chainguard's free tier only publishes `latest`, so
resolve the new index digest with
`docker buildx imagetools inspect cgr.dev/chainguard/minio:latest` and
replace it in `deployment.yaml` (same for `minio-client` in
`bucket-job.yaml`).

## What's NOT in here

- **The Vault secret itself.** An out-of-band manual seed (see below);
  it must exist before the ExternalSecret can sync, or MinIO can't start.

## First-install order (one-time)

Vault must have the root credential BEFORE ArgoCD syncs this, or the ExternalSecret has nothing to pull and the MinIO pod can't start.

**Step 1 (manual, one-time) — put the root credential in Vault:**

Run this inside the Vault pod, so the password stays out of your Mac's shell history. The mount is `secret`; a command that names another mount is refused with a 403.

```bash
kubectl -n vault exec -it vault-0 -- sh
```

Inside the pod:

```sh
vault login                      # paste the root token
vault kv put -mount=secret minio/root rootUser=<user> rootPassword=<password>
exit
```

Choose a long random password and keep it in your password manager. Losing it means writing a new one to Vault and restarting MinIO. The bucket contents stay in the volume.

The same step, with the platform's other secrets, is Step 5 of the full rebuild in [`docs/runbooks/kind-recovery.md`](../../docs/runbooks/kind-recovery.md).

**Step 2 (GitOps) — sync ArgoCD:**

After seeding, `root` app-of-apps picks up `minio-config` on its next reconcile.

## Credential rotation

To rotate the MinIO root password:

1. Generate a new password
2. Inside the Vault pod: `vault kv patch -mount=secret minio/root rootPassword=<new>` (`patch` keeps `rootUser` as it is)
3. ESO detects the change on its next refresh (~1h; kick with `kubectl -n external-secrets rollout restart deployment/external-secrets` to force immediately)
4. MinIO pod picks up the new Secret on its next restart — trigger with `kubectl -n minio rollout restart deployment/minio`
5. Existing MinIO service accounts (used by Loki/Tempo — Phase 8 hardening) continue to work; only the root user credential changes

## On EKS

MinIO is not installed on EKS. In the Phase 9 session the EKS slice ran no log or trace stores, so nothing there needed it, and a service's bucket came from S3 through the `ObjectBucket` request.

Running Loki and Tempo on EKS is not built. Per [ADR-0029](../../docs/adr/0029-object-storage-strategy.md) it would need:

1. `ObjectBucket` requests for `loki-chunks` and `tempo-blocks`
2. Loki and Tempo pointed at S3 in `eu-west-1`
3. Access through an IAM role for each, with no stored key

## See also

- [ADR-0029](../../docs/adr/0029-object-storage-strategy.md) — object storage strategy (this ADR)
- [ADR-0018](../../docs/adr/0018-external-secrets-install-via-helm.md) — ESO install pattern
- [ADR-0020](../../docs/adr/0020-eso-backend-strategy.md) — Vault-vs-Secrets-Manager kind/EKS split (same shape)
- [ADR-0027](../../docs/adr/0027-first-xrd-objectbucket.md) — ObjectBucket XRD (the Phase 9 replacement path)
