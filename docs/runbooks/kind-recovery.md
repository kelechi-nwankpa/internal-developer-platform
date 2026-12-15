# kind-recovery.md — recovering the local `kind-idp` cluster

Covers eight failure modes. The first four are ordered from least to most invasive. Read the section matching your symptom; don't do more work than you have to.

## Prerequisites

Before starting any recovery, you need:

- **Docker Desktop running** — kind runs containers inside Docker.
- **`kind`, `kubectl`, `helm`, `argocd`, `gh`** installed (`make check` verifies).
- **Password manager entries** for:
  - `IDP kind ArgoCD — dev credentials` (admin password, last changed 2026-12-15; a rebuild generates a new one that must be changed again, see the rebuild section)
  - `IDP kind Vault — dev credentials` (5 unseal keys + root token from Task 2.4.h, rotated in 2.4.m)

  If either password manager entry is missing, the "safer" recovery paths are closed and you must fall through to the full rebuild (which regenerates all credentials from scratch).

---

## Failure Mode 1: Vault sealed after pod restart or laptop reboot

**By far the most common failure mode.** Every time the Vault pod restarts — including Docker Desktop restart, laptop reboot, `kubectl delete pod`, or the pod being evicted — Vault comes back **sealed**. Deliberate per [ADR-0019](../adr/0019-vault-install-for-eso-kind-backend.md); manual unseal is the training-value trade-off.

### Symptom

Any of:

- `ExternalSecret` objects stuck at `SecretSynced: False, message: "authentication failed"`
- `ClusterSecretStore/vault-kv` status flips to `Ready: False`
- `vault operator generate-root -init` (or any other vault operation) returns `503 Vault is sealed`
- `kubectl get pods -n vault` shows `vault-0` as `0/1` (readiness probe fails on sealed Vault)

### Impact

- **ESO cannot fetch new secrets or refresh existing ones.** Workloads that already have their Secrets materialised continue working; new workloads or refresh-interval-triggered updates fail.
- **Nothing else on the cluster affected.** cert-manager, ExternalDNS, ArgoCD, individual Applications all continue as normal.

### Diagnosis

```bash
kubectl -n vault exec vault-0 -- vault status
```

Confirm: `Sealed: true, Initialized: true`. If `Initialized: false` you're in Failure Mode 4 (full rebuild) instead.

### Remediation

Straight from the password manager. Run 3 times with different unseal keys:

```bash
kubectl -n vault exec -it vault-0 -- vault operator unseal
# Paste one of the 5 unseal keys at each prompt.
# Progress shows 1/3, 2/3, 3/3 → Sealed: false
```

**Use the keys from the most recent `vault operator init`.** Every init makes a new set of five keys, and the older sets stop working. An older key is accepted at the prompt, and the failure only shows on the third one:

```text
failed to decrypt keys from storage ... cipher: message authentication failed
```

That message means "wrong set of keys", not "damaged data". To see which init the running Vault belongs to, look at the date of its seal file and use the password manager entry saved on that date:

```bash
kubectl -n vault exec vault-0 -- ls -l --full-time /vault/data/core/_seal-config
```

For the current cluster that date is **29 October 2026**. Update this line after any re-init (Failure Mode 4, Step 4).

Verify:

```bash
kubectl -n vault exec vault-0 -- vault status
# Sealed: false ← required before ESO can auth
```

**Usually no further action needed.** ESO's next reconcile (default 30s) resumes normal operation.

**BUT** — if ESO's ClusterSecretStore still shows `Ready: False` after ~2 minutes, ESO's reconciler has backed off (exponential backoff up to 5-10 min after several failures). Kick the pod to force an immediate retry:

```bash
kubectl -n external-secrets delete pod -l app.kubernetes.io/name=external-secrets
```

Within ~30s of the fresh pod starting, `ClusterSecretStore/vault-kv` flips back to `Ready: True`. The `external-secrets-stores` Application follows within another 30s.

**Discovered during Phase 4 troubleshooting after a Docker Desktop restart** — updated so future me doesn't wait for a 10-minute backoff timer at 3am when the fix is a 30-second pod kick.

### Prevention

- Long-term: swap to auto-unseal via k8s Secret (documented in [ADR-0019](../adr/0019-vault-install-for-eso-kind-backend.md) — one-line Helm values change). Deferred while manual unseal remains educational.
- Immediate: nothing. Sealed-on-restart is intentional behaviour.

---

## Failure Mode 2: ArgoCD CLI session expired (24h JWT)

### Symptom

Any `argocd` CLI command returns:

```text
level=fatal msg="rpc error: code = Unauthenticated desc = invalid session: token has invalid claims: token is expired"
```

### Impact

- `argocd app sync`, `argocd app list`, `argocd app get` all fail via the CLI.
- **Cluster is unaffected** — reconciliation continues, ArgoCD server is healthy, only your local CLI session expired.

### Diagnosis

Verify the cluster is fine via `kubectl`:

```bash
kubectl get applications -n argocd
```

If this succeeds, cluster is fine. Only the CLI session is stale.

### Remediation

Two options:

**Option A: re-login** (needed if you specifically want to use the argocd CLI):

```bash
# Ensure port-forward is running in another terminal:
make argocd-portforward

# Then in your main terminal:
argocd login localhost:8080 --username admin --insecure
# Paste rotated password from password manager
```

**Option B: use kubectl instead** (faster if you just need to trigger a sync):

```bash
# Force root Application refresh + sync via annotation:
kubectl -n argocd annotate application root argocd.argoproj.io/refresh=hard --overwrite
```

`kubectl` uses your kubeconfig's client cert — never expires. Whenever you're being blocked by an expired argocd JWT and just need to poke ArgoCD, this is faster than re-login.

### Prevention

- Long-term: SSO via Dex + GitHub OIDC (Phase 8) — auto-refreshes off your identity provider.
- Immediate: none. 24h JWT is standard.

---

## Failure Mode 3: Single Application stuck OutOfSync or Degraded

### Symptom

`kubectl get applications -n argocd` shows one Application with `SYNC STATUS: OutOfSync` or `HEALTH STATUS: Degraded` that doesn't self-heal.

### Impact

- Depends on the Application. Vault Degraded → ESO breaks. cert-manager Degraded → no cert issuance. Root Degraded → child Applications may become stale.
- Other Applications continue normally.

### Diagnosis

```bash
# See the diff between git and cluster state:
argocd app diff <application-name>

# See detailed status conditions:
kubectl describe application <application-name> -n argocd

# For Health: Degraded, check the underlying pods:
kubectl get pods -n <target-namespace>
kubectl describe pod -n <target-namespace> <pod-name>
```

### Remediation

Ordered from safest to most invasive:

**1. Force refresh + reconcile (most common fix):**

```bash
kubectl -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite
```

Then wait ~30s and re-check.

**2. Force sync with prune:**

```bash
argocd app sync <name> --prune --force
```

(Needs valid argocd CLI session — see Failure Mode 2 if expired.)

**3. Check for the `omitempty` drift trap.** If the diff shows a field that git has but cluster doesn't, and the field is a boolean `false`, you may be hitting the trap from [ADR-0015 postscript](../adr/0015-argocd-app-of-apps-pattern.md). Fix: remove the explicit `false` from the manifest.

**4. Nuclear option — delete the Application and let root recreate it:**

```bash
# Only for genuinely broken Applications where recreating is safer than debugging:
kubectl delete application <name> -n argocd
# Root will recreate it on next reconcile (~3 min or force with annotation above).
```

### Prevention

- Every ADR postscript documents the failure mode that motivated it. If your Application drift smells familiar, `grep` the ADRs.
- Long-term: automated alerting on Application health via [`argocd-notifications-controller`](../phases/phase-2-platform.md) — Phase 8.

---

## Failure Mode 4: Full cluster rebuild (nuclear option)

### Symptom

Any of:

- `kubectl get pods -A` fails with connection errors
- `kind get clusters` shows nothing (cluster deleted)
- Docker Desktop was reset / kind's storage got corrupted
- You want a truly fresh start (dev-loop exercise, portfolio demo)

### Impact

- **Total data loss on the cluster.** Every PVC is gone, so Vault's storage (containing the unseal state) is wiped, ArgoCD's history is gone, everything.
- No AWS impact — kind is 100% local.
- Recovery time: the ~15–20 minutes measured in Phase 2 covered 7 applications and no platform secrets. With 28 applications and six secrets to enter (Step 5), allow about an hour. The full path has not been re-timed.

### Diagnosis

```bash
kind get clusters                 # empty = cluster gone
kubectl config current-context    # points at nothing valid, or errors
```

### Remediation

Sequenced. Do them in order.

#### Step 1: Recreate the kind cluster

```bash
make kind-down                    # idempotent — no-op if cluster already gone
make kind-up                      # ~2 min
make kind-status                  # confirm node Ready
```

#### Step 2: Reinstall ArgoCD

```bash
make argocd-install               # ~3 min for chart pull + all pods Ready
make argocd-status                # confirm all argocd pods Running
```

Retrieve + rotate the ArgoCD admin password (Task 2.2.d flow):

```bash
make argocd-password              # prints bootstrap password
```

Then in another terminal:

```bash
make argocd-portforward           # blocking; leave running
```

Then back in main:

```bash
argocd login localhost:8080 --username admin --insecure
# Paste bootstrap password from make argocd-password above

argocd account update-password
# Enter bootstrap password again as current
# Enter a NEW strong password for user admin (2x)
# UPDATE your password manager entry NOW

kubectl -n argocd delete secret argocd-initial-admin-secret
```

#### Step 3: Bootstrap the app-of-apps

```bash
make argocd-bootstrap-root        # applies platform/argocd/root-app.yaml
```

Wait ~5–10 minutes for all child Applications to reconcile. Monitor:

```bash
watch kubectl get applications -n argocd
```

ArgoCD creates **28 applications** from `platform/argocd/apps/`. They do not all become healthy at this step, and that is expected:

| Group | Applications | State after this step |
|---|---|---|
| Need nothing from Vault | `root`, `namespaces`, `cert-manager`, `cert-manager-issuers`, `external-secrets`, `external-dns`, `metrics-server`, `kyverno`, `kyverno-policies`, `envoy-gateway`, `gateway`, `crossplane`, `network-policies`, `argocd-config` | Synced and Healthy within about 10 minutes |
| Vault itself | `vault`, `vault-config` | Synced, but pod `vault-0` shows `0/1` because Vault is **sealed**. Fixed in Step 4 |
| Wait for a secret from Vault | `external-secrets-stores`, `minio-config`, `observability-config`, `loki`, `tempo`, `alloy`, `otel-collector`, `crossplane-providers`, `kube-prometheus-stack`, `monitoring-servicemonitors`, `backstage-rbac`, `backstage`, `platform-hello` | Progressing or Degraded until Steps 4 and 5 are done |

The third group is listed from the manifests: each of those applications holds an `ExternalSecret`, or depends on MinIO, which does. The grouping has not been confirmed by a timed rebuild.

#### Step 4: Re-initialise and re-configure Vault (~10 min)

**If you have a backup** made with `make vault-backup`, restore it with [Failure Mode 8](#failure-mode-8-vaults-data-is-gone-node-deleted-docker-disk-reset-volume-wiped) instead of this step. The secrets come back with the data, so you also skip Step 5. You need the unseal keys that were valid when the backup was taken. That section says what has and has not been tested.

**Without a backup, all Vault state is gone.** Init, unseal, and reconfigure from scratch. **This will generate new unseal keys and a new root token — you MUST update the password manager entry.**

```bash
# 4a. Init — SAVE THE 5 UNSEAL KEYS AND ROOT TOKEN to your password manager IMMEDIATELY.
# Replace the old entry contents (the old keys don't work on this new cluster).
kubectl -n vault exec -it vault-0 -- vault operator init
```

```bash
# 4b. Unseal (3 times, one key each):
kubectl -n vault exec -it vault-0 -- vault operator unseal
kubectl -n vault exec -it vault-0 -- vault operator unseal
kubectl -n vault exec -it vault-0 -- vault operator unseal

# Verify:
kubectl -n vault exec vault-0 -- vault status
# Should show: Sealed: false, Initialized: true
```

```bash
# 4c. Enter the vault pod shell for the config commands:
kubectl -n vault exec -it vault-0 -- sh
```

Inside the pod:

```sh
# Login as root:
vault login
# Paste new root token from step 4a

# Enable Kubernetes auth method:
vault auth enable kubernetes

# Configure it. Do NOT pass a token file as token_reviewer_jwt: that stores a
# copy of this pod's token, which stops working the moment the pod is
# replaced (every login then fails with 403 — see Failure Mode 7). Left
# empty, Vault uses its own current token and re-reads it automatically.
vault write auth/kubernetes/config \
  kubernetes_host="https://kubernetes.default.svc:443" \
  kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt \
  token_reviewer_jwt="" \
  disable_local_ca_jwt=false

# Enable KV v2 engine at path `secret/`:
vault secrets enable -path=secret -version=2 kv

# Write the eso-reader policy:
cat > /tmp/eso-reader.hcl <<EOF
path "secret/data/*" {
  capabilities = ["read"]
}
EOF
vault policy write eso-reader /tmp/eso-reader.hcl
rm /tmp/eso-reader.hcl

# Create the k8s auth role binding external-secrets SA to eso-reader:
vault write auth/kubernetes/role/eso-reader \
  bound_service_account_names=external-secrets \
  bound_service_account_namespaces=external-secrets \
  policies=eso-reader \
  ttl=1h

# (Optional) Seed a test secret for end-to-end verification:
vault kv put secret/test-secret \
  username=demo-user \
  password=hello-from-vault-2026

# Exit the pod shell:
exit
```

**Note:** the `vault-tokenreview-binding` ClusterRoleBinding is now committed in git (`platform/vault/clusterrolebinding-tokenreview.yaml`) and will be recreated automatically by the `vault-config` ArgoCD Application. No manual `kubectl create clusterrolebinding` needed after Task 2.4.j.

#### Step 5: Enter the platform's secrets

A new Vault is empty. Six paths must be filled before the applications in the third group of Step 3 can start. **Values are never written in this repository**; they come from your password manager or are chosen fresh.

| Vault path (under `secret/`) | Keys | Used by | Where the value comes from |
|---|---|---|---|
| `minio/root` | `rootUser`, `rootPassword` | MinIO, the log and trace stores, Crossplane's MinIO provider | Choose new ones. MinIO starts empty on a rebuilt cluster |
| `backstage/postgres` | `user-password`, `admin-password` | The portal's database | Choose new ones. The database is created fresh with them |
| `backstage/github-app` | `appId`, `clientId`, `installationId`, `privateKey` | The portal's "create a service" form | The GitHub App's settings page and its private key file |
| `backstage/github-oauth` | `clientId`, `clientSecret` | Sign-in to the portal | The GitHub OAuth app; steps in the header of `platform/backstage/rbac/externalsecret-github-oauth.yaml` |
| `backstage/argocd` | `token` (read-only account `backstage`; never the admin login) | The portal's ArgoCD view | Steps in the header of `platform/backstage/rbac/externalsecret-argocd.yaml` |
| `monitoring/alertmanager-smtp` | `username`, `password`, `to` | Alert emails | The sending mailbox, its app password, and the address that receives alerts |

A service made from the template also reads `secret/<owner>/<service-name>`. `platform-hello` does not use one.

Enter each path from inside the Vault pod, so the values stay out of your Mac's shell history:

```bash
kubectl -n vault exec -it vault-0 -- sh
```

Inside the pod:

```sh
vault login
# Paste the root token from Step 4a

# One command per path. Replace each <...> with the real value.
vault kv put -mount=secret minio/root rootUser=<user> rootPassword=<password>

# A key whose value is a file (the GitHub App private key) is read with @:
#   privateKey=@/tmp/app-key.pem
# Copy the file in first with `kubectl cp`, and delete it from the pod afterwards.

exit
```

The mount is `secret`. A command that names another mount is refused with a 403.

External Secrets retries on its own, but slowly after many failures. To pick the new values up at once:

```bash
kubectl -n external-secrets rollout restart deployment external-secrets
kubectl get externalsecret -A        # every row should reach SecretSynced
```

When the platform's secrets are in, take a backup so the next rebuild can skip this step:

```bash
make vault-backup
```

#### Step 6: Verify end-to-end (optional but recommended)

```bash
# ClusterSecretStore should now report Ready: True after Vault is unsealed:
kubectl get clustersecretstore vault-kv
# NAME       AGE   STATUS   CAPABILITIES   READY
# vault-kv   ...   Valid    ReadWrite      True

# Optional: apply the test ExternalSecret from Task 2.4.l to prove the full chain:
kubectl apply -f - <<'EOF'
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: test-from-vault
  namespace: default
spec:
  refreshInterval: 30s
  secretStoreRef:
    name: vault-kv
    kind: ClusterSecretStore
  target:
    name: test-from-vault
    creationPolicy: Owner
  data:
    - secretKey: username
      remoteRef:
        key: test-secret
        property: username
    - secretKey: password
      remoteRef:
        key: test-secret
        property: password
EOF

# Wait ~2s for ESO reconcile, then verify:
sleep 3
kubectl get externalsecret test-from-vault -n default
kubectl get secret test-from-vault -n default -o jsonpath='{.data.password}' | base64 -d
# Expected: hello-from-vault-2026

# Cleanup:
kubectl delete externalsecret test-from-vault -n default
kubectl delete secret test-from-vault -n default
```

Last, confirm the whole platform:

```bash
kubectl get applications -n argocd   # all 28 Synced and Healthy
```

**Cluster is fully recovered.**

### Prevention

- The runbook itself is the prevention — every step is documented so future-you can execute mechanically at 3am.
- Long-term Phase 8+: script the Vault re-configuration commands as a `make vault-configure` target so step 4c becomes one command.
- Long-term Phase 8+: auto-unseal via k8s Secret ([ADR-0019](../adr/0019-vault-install-for-eso-kind-backend.md)) removes step 4b from every recovery.

---

## Failure Mode 5: Chart-generated Secret drift after post-install rotation

Any operator where a Helm chart auto-generates a credential Secret on first install (Grafana admin, some Alertmanager receivers, some database operators) can hit this pattern. Grafana is the canonical example.

### Symptom

- ArgoCD Application shows `Synced/Healthy` momentarily, then flips to `OutOfSync/Healthy` on next reconcile
- `argocd app diff <name>` shows drift on 2 resources:
  - The chart-generated `Secret` — a specific field (e.g., `data.admin-password`)
  - A `Deployment` (or StatefulSet) with a `checksum/secret` annotation that follows the Secret
- Even after force-syncing, the drift reappears within one reconcile cycle
- The Application stays `Healthy` throughout (the operator works fine)

### Impact

- **Application-level.** Cosmetic drift indicator, but the underlying workload works.
- **No user-facing impact** if you're using the rotated credential (which lives in the operator's own DB / config), not the Secret.
- **BUT:** if `syncPolicy.automated.selfHeal: true`, ArgoCD will reset the Secret every reconcile — cycling with the chart's re-generation. Grafana's login DB won't be affected (it authenticates against DB, not Secret), but you'll see a lot of noise.

### Diagnosis

```bash
# Which specific resources are OutOfSync?
kubectl -n argocd get application <name> -o json | jq -r '.status.resources[] | select(.status != "Synced") | "\(.kind)/\(.name): \(.status)"'

# What annotations does the Deployment have?
kubectl -n <namespace> get deploy <name> -o jsonpath='{.spec.template.metadata.annotations}' | jq .
```

If you see a chart-generated Secret + a `checksum/*` annotation on the Deployment, this is the pattern.

### Root cause

Helm charts often use `randAlphaNum` or `lookup` functions to generate credentials on first render. When you rotate the credential post-install (via `grafana cli admin reset-admin-password` or equivalent) and delete the field from the Secret for hygiene, the chart's next render sees the field as empty and re-generates a fresh random value. Every render = different value. ArgoCD sees the difference and flags it. If it applies, chart generates again on next render, infinitely.

Grafana specifically: the Deployment has `checksum/secret` annotation set to a hash of the Secret's contents (Helm's way of forcing pod restart when Secret changes). Delete/re-add the admin-password → checksum changes → Deployment shows drift too.

### Remediation

Add `spec.ignoreDifferences` to the ArgoCD Application manifest, targeting the specific fields:

```yaml
spec:
  ignoreDifferences:
    - group: ""
      kind: Secret
      name: <chart-secret-name>
      namespace: <namespace>
      jsonPointers:
        - /data/<field-name>
    - group: apps
      kind: Deployment
      name: <chart-deployment-name>
      namespace: <namespace>
      jsonPointers:
        - /spec/template/metadata/annotations/checksum~1secret
```

Commit + push. **Trigger a ROOT refresh, not the child** — the ignoreDifferences lives in the child Application's spec, which is set by root reconciling the git file. Refreshing the child alone won't pick up the new ignoreDifferences.

```bash
kubectl -n argocd annotate application root argocd.argoproj.io/refresh=hard --overwrite
# wait 30s for root to reconcile
kubectl -n argocd annotate application <child> argocd.argoproj.io/refresh=hard --overwrite
# child now uses the new ignoreDifferences → drift skipped → Synced
```

### Prevention

- **Long-term** (Phase 4+): reference an `ExternalSecret`-managed Secret instead of chart-generated. Chart values usually have an `existingSecret` field for this. ESO reads from Vault (or AWS Secrets Manager on EKS) and materialises the Secret; chart uses that instead of generating its own. Zero drift because the Secret's contents are controlled by the ExternalSecret spec, not the chart's random generator.
- **Short-term**: the `ignoreDifferences` remediation above. Live with the noise until the ESO integration is in place.

### Real occurrence

Hit during Phase 4 troubleshooting on `kube-prometheus-stack` (Grafana admin-password). See commit `df76bfb` for the exact `ignoreDifferences` block applied to `platform/argocd/apps/kube-prometheus-stack.yaml`.

---

## Failure Mode 6: CRD-injected default fields cause chronic OutOfSync

Any CRD with default values declared in its OpenAPI schema (`x-kubernetes-defaults` or the older schema `default:` field) will auto-populate those fields on apply. If your git YAML doesn't declare them, ArgoCD's diff engine sees them as drift on every reconcile — even though the runtime state is correct and the resource is functioning.

### Symptom

- ArgoCD Application stays `OutOfSync/Healthy` indefinitely — the resources work fine but the sync-status won't clear
- `argocd app diff <name>` shows fields present in cluster but absent in git — always the same set of fields
- Refreshing the child Application doesn't help; refreshing root doesn't help; force-syncing doesn't help
- All the drifted fields are ones you never wrote — they were injected by the CRD

### Impact

- **Cosmetic** — the workload runs correctly. Health status stays `Healthy`.
- **Compounding noise** — every dashboard, every summary, every "how are things?" glance shows this Application as OutOfSync. Real drift signals get lost in the noise.
- **selfHeal interaction** — if `syncPolicy.automated.selfHeal: true`, ArgoCD keeps trying to "correct" fields the CRD keeps re-injecting. Loop is bounded (idempotent) but wastes reconcile cycles.

### Diagnosis

```bash
# Get the FULL live spec (not just what ArgoCD's summary diff shows)
kubectl -n <namespace> get <kind> <name> -o yaml | sed -n '/^spec:/,/^status:/p'

# Compare to what's in git
cat platform/<component>/*.yaml

# The extra fields in live vs git are CRD-injected defaults
```

**Note:** ArgoCD's `app diff` shows a summary that omits fields identical between live and target. When live has fields absent from target, they show as "extra." Reading them and comparing to your git YAML confirms the pattern.

### Root cause

Kubernetes CRD schemas can declare default values for fields (introduced in K8s 1.17 via structural schemas). When you apply a CR that omits a defaulted field, the API server injects the default on write. From your side of the API, it looks like the CR *contains* those fields even though your original YAML didn't.

ArgoCD's diff computation reads:

1. **Target state** — what your git YAML says (fields you declared)
2. **Live state** — what's in the cluster (your fields + CRD-injected defaults)

Diff = "live has X, target doesn't" → OutOfSync.

Common offenders:

- **ExternalSecret** (external-secrets.io/v1) — injects `conversionStrategy: Default`, `decodingStrategy: None`, `metadataPolicy: None`, `deletionPolicy: Retain`
- **many Crossplane XRs/Compositions** — inject `writeConnectionSecretToRef.namespace` defaults
- **Istio VirtualService** — injects `spec.hosts` from other computed fields
- **cert-manager Certificate** — injects `spec.usages` defaults if omitted
- Effectively anything with a mature CRD.

### Remediation

**Option A (recommended) — declare the defaults explicitly in git:**

```yaml
# Before (drift)
spec:
  data:
    - secretKey: rootUser
      remoteRef:
        key: minio/root
        property: rootUser

# After (no drift)
spec:
  data:
    - secretKey: rootUser
      remoteRef:
        key: minio/root
        property: rootUser
        conversionStrategy: Default   # CRD default
        decodingStrategy: None        # CRD default
        metadataPolicy: None          # CRD default
  target:
    name: minio-root-credentials
    creationPolicy: Owner
    deletionPolicy: Retain            # CRD default
```

**Preserves "git is truth"** — your YAML matches what's in-cluster.

**Option B — use `spec.ignoreDifferences` on the Application:**

```yaml
spec:
  ignoreDifferences:
    - group: external-secrets.io
      kind: ExternalSecret
      jsonPointers:
        - /spec/data/0/remoteRef/conversionStrategy
        - /spec/data/0/remoteRef/decodingStrategy
        # ... one per field × per array element
```

Faster to write but scales badly — you need one jsonPointer per field per array element. And you lose the intent-clarity that Option A provides.

### Prevention

- **When authoring a new CR** for a CRD you haven't used before: apply once, read the live YAML back, and add any CRD-injected defaults to your git YAML preemptively. Saves a reconcile-and-diagnose cycle.
- **When bumping a CRD version**: new fields with defaults may be added. Re-diff after the CRD version bump.
- **Use `kubectl apply --dry-run=server -o yaml`** to see what the server would materialise, including defaults, before committing. (Not always faithful but usually close.)

### Real occurrence

Hit during **Phase 3 Wave 2 Task 3.5.2b** on the MinIO ExternalSecret. First fix (commit `3c7056b`) caught `conversionStrategy` + `decodingStrategy`; second fix (commit `afd4d09`) caught the remaining `metadataPolicy` + `deletionPolicy`. Lesson: check the full live spec in one pass rather than iterating on ArgoCD's summary diff.

---

## Reference: Expected reconcile times per Application

For monitoring `watch kubectl get applications -n argocd` during a full rebuild (Failure Mode 4):

| Application | Time to Synced/Healthy | Notes |
|---|---|---|
| `root` | Immediate | Empty diff on first reconcile |
| `cert-manager` | ~2 min | Chart pull dominates; 3 pods to schedule |
| `cert-manager-issuers` | ~30s after cert-manager Healthy | Waits for CRDs from cert-manager |
| `external-secrets` | ~2 min | 3 pods (operator + webhook + cert-controller) |
| `external-secrets-stores` | ~30s after ESO Healthy | `ClusterSecretStore` reports `Invalid` until Vault unsealed |
| `vault` | ~2 min | Comes up `0/1` **because sealed** — expected |
| `vault-config` | ~30s | Just a ClusterRoleBinding — trivial |
| `external-dns` | ~1 min | Single pod, straightforward |

**Total: ~5–10 min after `make argocd-bootstrap-root`** for all 7 Applications to reach Synced/Healthy (with Vault caveat about sealed).

Then Vault init + unseal + reconfigure adds another ~10 min (step 4 of Failure Mode 4).

---

## Reference: Command cheat sheet

```bash
# Cluster state
kubectl get pods -A                                     # everything running
kubectl get applications -n argocd                      # ArgoCD app status
make kind-status                                        # kind + node + system pods
make argocd-status                                      # ArgoCD pods + CRDs + secrets

# Force reconcile (works even with expired argocd CLI)
kubectl -n argocd annotate application <name> argocd.argoproj.io/refresh=hard --overwrite

# Vault
kubectl -n vault exec vault-0 -- vault status           # sealed / initialized state
kubectl -n vault exec -it vault-0 -- vault operator unseal   # unseal (3x)
kubectl -n vault exec -it vault-0 -- sh                 # get shell for admin commands

# ArgoCD
make argocd-password                                    # bootstrap password (post-install only)
make argocd-portforward                                 # UI on https://localhost:8080
argocd login localhost:8080 --username admin --insecure # CLI session
argocd account update-password                          # rotate password

# Full nuke and rebuild
make kind-down && make kind-up && make argocd-install && make argocd-bootstrap-root
# Then step 4 of Failure Mode 4 for Vault
```

---

## Related decisions

- [ADR-0015](../adr/0015-argocd-app-of-apps-pattern.md) — app-of-apps pattern (the recursion this runbook restores) + omitempty drift postscript
- [ADR-0017](../adr/0017-cert-manager-issuer-strategy.md) — ClusterIssuer strategy
- [ADR-0019](../adr/0019-vault-install-for-eso-kind-backend.md) — Vault standalone + manual unseal (the reason step 4b exists)
- [ADR-0020](../adr/0020-eso-backend-strategy.md) — ESO backend strategy
- [ADR-0021](../adr/0021-external-dns-install-and-provider-strategy.md) — ExternalDNS inmemory provider
- [ADR-0022](../adr/0022-aws-load-balancer-controller-defer-to-eks.md) — AWS LBC deferred (why there's no 8th Application to wait for on kind)

---

## Failure Mode 7: Vault's storage claim stuck `Terminating`, or logins fail with 403 after the Vault pod is replaced

Carried out for real on 2026-11-21 (Phase 9 log, P9-10 and P9-11), after a
rehearsal on a throwaway StatefulSet.

### Symptom

Either or both:

- `kubectl -n vault get pvc` shows `data-vault-0` as `Terminating` while
  Vault runs normally. ArgoCD shows Vault as Synced/Healthy; nothing
  alerts.
- After the `vault-0` pod has been deleted and recreated, the
  ClusterSecretStore reports `InvalidProviderConfig` and the External
  Secrets log shows `403 permission denied` on `auth/kubernetes/login`,
  even though Vault is unsealed.

### Impact

- **Terminating claim:** the secret store is one pod deletion away from
  being wiped. The claim is only kept by the running pod. With the
  default reclaim policy `Delete`, deleting the pod deletes every secret.
- **403 on login:** no ExternalSecret can refresh. Existing Kubernetes
  Secrets keep their values, so workloads keep running until a secret
  needs to change.

### Diagnosis

```bash
kubectl -n vault get pvc data-vault-0 -o jsonpath='{.metadata.deletionTimestamp}{"\n"}'
kubectl get pv "$(kubectl -n vault get pvc data-vault-0 -o jsonpath='{.spec.volumeName}')" \
  -o jsonpath='reclaim={.spec.persistentVolumeReclaimPolicy} deleting={.metadata.deletionTimestamp}{"\n"}'
kubectl get clustersecretstore vault-kv -o jsonpath='{.status.conditions[0].reason}{"\n"}'
```

A non-empty `deletionTimestamp` confirms the first problem.

### Root cause

- **Terminating claim:** a `kubectl delete pvc` raced with ArgoCD
  self-heal during the Phase 5 Vault reset. The StatefulSet had already
  recreated the pod and claim; the delete landed on the new claim and has
  been pending since.
- **403:** `auth/kubernetes/config` was written with
  `token_reviewer_jwt=@<pod token file>`. That token is bound to the pod
  it was read from and dies with it.

### Remediation

A pending deletion cannot be cancelled. The repair lets the old claim go
and re-attaches the same data directory through a new, static volume. No
data is copied. You need the three unseal keys and the root token.

**1. Protect the data first (safe at any time).**

```bash
PV=$(kubectl -n vault get pvc data-vault-0 -o jsonpath='{.spec.volumeName}')
P=$(kubectl get pv "$PV" -o jsonpath='{.spec.hostPath.path}')
kubectl patch pv "$PV" --type merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Retain"}}'
```

**2. Pause auto-sync on the root app AND the Vault app.** Pausing only
the Vault app does not hold: the root app restores it.

```bash
kubectl -n argocd patch application root  --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl -n argocd patch application vault --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
```

**3. Stop Vault and take a consistent copy.** A copy taken while Vault
runs can catch a file mid-write.

```bash
kubectl -n vault scale sts vault --replicas=0
kubectl -n vault wait pod/vault-0 --for=delete --timeout=180s
docker exec idp-control-plane sh -c "mkdir -p /var/local-path-provisioner/_backups && cp -a $P /var/local-path-provisioner/_backups/vault-data-$(date +%F)-stopped"
```

**4. Wait for the old claim and volume to disappear, and confirm the
data is still there.**

```bash
kubectl -n vault get pvc data-vault-0; kubectl get pv "$PV"     # both: NotFound
docker exec idp-control-plane sh -c "find $P -type f | wc -l"   # same count as before
```

**5. Create a static volume on the same directory, and the claim bound
to it, before starting Vault.**

```bash
cat <<MANIFEST | kubectl apply -f -
apiVersion: v1
kind: PersistentVolume
metadata:
  name: vault-data-restored
spec:
  capacity: {storage: 1Gi}
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: standard
  claimRef: {namespace: vault, name: data-vault-0}
  hostPath: {path: $P, type: Directory}
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - {key: kubernetes.io/hostname, operator: In, values: [idp-control-plane]}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data-vault-0, namespace: vault}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: standard
  volumeName: vault-data-restored
  resources: {requests: {storage: 1Gi}}
MANIFEST
kubectl -n vault get pvc data-vault-0     # Bound to vault-data-restored
```

**6. Start Vault and unseal** (Failure Mode 1). `vault status` must say
`Initialized true` before you unseal: that proves it found its data.

```bash
kubectl -n vault scale sts vault --replicas=1
```

**7. Fix the login config.** This is also the whole fix when the only
symptom is the 403.

```bash
read -s "VT?Vault root token: "; echo
kubectl -n vault exec -i vault-0 -- env VAULT_TOKEN="$VT" \
  vault write auth/kubernetes/config \
    kubernetes_host="https://kubernetes.default.svc:443" \
    kubernetes_ca_cert=@/var/run/secrets/kubernetes.io/serviceaccount/ca.crt \
    token_reviewer_jwt="" disable_local_ca_jwt=false
unset VT
```

**8. Re-validate, then resume auto-sync.**

```bash
kubectl annotate clustersecretstore vault-kv idp/revalidate="$(date +%s)" --overwrite
kubectl get externalsecret -A        # all SecretSynced
kubectl -n argocd patch application root --type merge \
  -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
```

Restoring the root app restores the Vault app's policy from Git.

### Prevention

- Never run `kubectl delete pvc` while auto-sync is on for the owning
  application: pause the root app and the application first.
- The static volume `vault-data-restored` uses `Retain`, so a future
  accidental delete of the claim no longer deletes the data.
- The setup command in Failure Mode 4 no longer stores a pod-bound token.
- Vault's data is still a single copy on one disk. The real fix is a
  backup kept off the node, or (on EKS) a managed secret store.

---

## Failure Mode 8: Vault's data is gone (node deleted, Docker disk reset, volume wiped)

### Symptom

After a rebuild, `vault status` says `Initialized false`, or the Vault
data folder on the node is empty. Every ExternalSecret fails.

### Impact

No secret can be read or refreshed. On a rebuilt cluster nothing that
needs a secret starts.

### Before it happens: take backups

```bash
make vault-backup
```

Saves `~/idp-backups/vault/vault-data-<time>.tar.gz` (override with
`VAULT_BACKUP_DIR`). Vault keeps running; the script proves the copy is
consistent by fingerprinting the folder before and after. Take one after
every change to a secret. The file is encrypted by Vault and useless
without the unseal keys: keep the keys somewhere else.

### Remediation: restore the latest backup

You need the three unseal keys that were valid when the backup was taken.

**1. Pause auto-sync on the root app AND the Vault app** (Failure Mode 7,
step 2), then stop Vault.

```bash
kubectl -n vault scale sts vault --replicas=0
kubectl -n vault wait pod/vault-0 --for=delete --timeout=180s
```

**2. Put the backup in place of the data folder.** The old folder is
moved aside, not deleted.

```bash
B=$(ls -t ~/idp-backups/vault/vault-data-*.tar.gz | head -1); echo "$B"
P=$(kubectl get pv "$(kubectl -n vault get pvc data-vault-0 -o jsonpath='{.spec.volumeName}')" \
  -o jsonpath='{.spec.hostPath.path}')
docker exec idp-control-plane sh -c "mv '$P' '$P.before-restore-$(date +%s)' && mkdir -p '$P'"
docker exec -i idp-control-plane tar -C "$P" -xzf - < "$B"
docker exec idp-control-plane sh -c "find '$P' -type f | wc -l"   # matches files= in fingerprints.txt
```

On a brand-new cluster there is no claim yet: let the Vault app create
it first, then run this step.

**3. Start Vault and unseal** (Failure Mode 1). `vault status` must say
`Initialized true` before you unseal.

```bash
kubectl -n vault scale sts vault --replicas=1
```

**4. Re-validate and resume auto-sync** (Failure Mode 7, step 8).

### What has and has not been tested

- Tested 2026-11-21: a throwaway Vault (same image, on the Mac, no
  network) started on an extracted backup and reported `Initialized true`,
  `Sealed true`, 5 shares, threshold 3.
- Tested 2026-11-26, by the owner with their own keys: the same
  throwaway Vault, on the backup `vault-data-2026-11-21T220352Z.tar.gz`,
  unsealed with three of the five keys, accepted the root token, and
  returned `secret/backstage/postgres` with both expected key names.
  Only key names were printed. The backup, the unseal keys and the root
  token therefore belong together and a secret decrypts.
- NOT tested: the full path of this runbook on the cluster (stopping
  the real Vault and re-attaching restored data to it). The pieces were
  each exercised: the re-attach in Failure Mode 7, the unseal here.
- Repeat the unseal test after re-keying Vault or changing its version:
  a backup is only proven for the keys and image it was tested with.

### Prevention

- Anything changed in Vault after the latest backup is lost on restore.
  Re-enter it from its source.
- The backup is one copy on one laptop. For a real platform use a
  managed secret store (AWS Secrets Manager on EKS) or Vault's own
  replicated storage with snapshots.
