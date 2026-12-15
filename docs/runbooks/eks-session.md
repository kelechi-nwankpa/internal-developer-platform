# Runbook — one live EKS session, from nothing to torn down

The whole Phase 9 session on one page: bring the platform slice up on
EKS, prove the AWS-specific parts, tear it down, and prove nothing is
left. Planned length: **3 hours**. Planned cost: **about $2.30**
including VAT ([COST.md](../COST.md)).

**Status: run once, on 2026-12-03.** Every step passed on the first
try in 1 hour 38 minutes; the result is in the
[Phase 9 log](../phases/phase-9-eks-activation.md). Times below are
from that run. The "if / then" rows are still mostly predictions:
only the boundary row in step 9 has happened (and its cause is fixed since).

## The rules of the session

1. **The clock starts at `make aws-up`.** About $0.47 an hour from
    then on. Note the time.
2. **The teardown timer fires 4 hours after the first stack was
    created**, with a warning email about 30 minutes before. It is the
    safety net, not the plan. The plan is `make aws-down` before the
    3-hour mark.
3. **Stuck for 20 minutes on one step: stop and tear down.** A second
    session after a fix at $0 is cheaper than debugging while it bills.
    The budget has room for one retry.
4. **No fixes by hand on the cluster.** A fix is a commit, or a note
    for after the session. The one planned commit is step 6.
5. **Never remove the NS records at Namecheap, and never delete
    `DnsDelegationStack`** ([dns-delegation.md](dns-delegation.md)).

## Step 0 — before spending anything (about 15 minutes, $0)

All of these must pass. Any failure: fix it first, at $0.

```bash
# Git: ArgoCD installs what is on GitHub, not what is on this laptop.
git status --short            # expect: nothing
git fetch && git status -sb   # expect: not ahead, not behind

# The offline tests.
make eks-apps-test bootstrap-test down-test audit-test timer-test
(cd infra && npx jest)        # about 2 minutes

# The certificate must start on Let's Encrypt staging.
grep 'name: letsencrypt' platform/gateway-eks/certificate.yaml   # expect: letsencrypt-staging

# The delegation: Namecheap must still point at the four fixed nameservers.
# There is no zone yet, so those nameservers refuse the question and the
# answer is an error. That error is the pass.
dig NS idp.seniormankelz.dev | grep 'status:'   # expect: SERVFAIL

# AWS: logged in, and nothing left from before.
aws sts get-caller-identity --query Arn --output text
make aws-audit                # expect: "Clean: nothing billing, nothing left over."
```

`NXDOMAIN` instead of `SERVFAIL` means the NS records are gone at
Namecheap: stop and follow [dns-delegation.md](dns-delegation.md)
after step 1 has created the zone. (Checked 2026-12-02: `SERVFAIL`,
and a public resolver named the four fixed nameservers as the ones
that refused.)

Also:

- The teardown timer's email subscription is confirmed (checked
  2026-12-02), and that mailbox is open on your phone.
- Docker Desktop is running. kind is not needed and is not touched:
  the bootstrap uses its own kubeconfig file.
- You have three hours without interruption.

## Step 1 — deploy the AWS side (about 30 minutes)

```bash
date -u                       # write it down: the clock starts now
make aws-up
```

- It first runs the preflight (one Cost Explorer request, $0.01),
  which refuses to deploy if the Kubernetes version has left standard
  support or the spend would pass the cap.
- CDK asks for approval when a stack adds IAM permissions. Read what
  it shows, then answer `y`.
- The cluster takes about 12 minutes, the three Fargate profiles a few
  minutes each. CDK prints little while it waits; that is not a hang.

Check:

```bash
make aws-status               # every stack CREATE_COMPLETE or UPDATE_COMPLETE
dig NS idp.seniormankelz.dev +short   # now expect: four awsdns names
```

The zone exists now, so the same question that failed in step 0 gets
an answer. A resolver may repeat the old error for a few minutes; try
`dig @8.8.8.8` as well before worrying.

| If | Then |
|---|---|
| The preflight refuses | Read why. Do not work around it. |
| A stack fails to create | `make aws-down`, then read the CloudFormation events. Do not retry while it bills. |
| `DnsStack` fails with "conflicting delegation" | A zone with our name is on the fixed nameservers already. `make aws-audit` shows it. |

## Step 2 — bootstrap the cluster (about 4 minutes)

```bash
make eks-bootstrap-plan       # reads AWS, changes nothing; read it
make eks-bootstrap            # answer y
```

It ends with **"Bootstrap complete and verified."** Then, in this
terminal:

```bash
export KUBECONFIG=~/.kube/idp-eks.config
kubectl config current-context    # expect: idp-eks
```

This applies to this terminal window only, and it stays until you undo
it (Step 10). The laptop cluster is not reachable from this window in
the meantime.

| If | Then |
|---|---|
| "the cluster does not answer" | The cluster may need a minute more. Run it again; it is safe to repeat. |
| "ArgoCD did not become ready" | `kubectl -n argocd get pods`. `Pending` for more than 3 minutes means Fargate cannot place the pod: `kubectl -n argocd describe pod <name>`. |
| "Crossplane was not installed in time" | Go to step 3, find what the `crossplane` app is waiting for, then run `make eks-bootstrap` again. |
| "BOOTSTRAP NOT VERIFIED" | A ServiceAccount lost its role. Run it again. Twice the same: stop and tear down. |

## Step 3 — watch the slice come up (about 10 minutes)

```bash
kubectl -n argocd get applications
kubectl get pods -A | grep -v Running
```

Expect ten applications (`root` and nine children), all reaching
`Synced` and `Healthy`. They install without order and retry, so
`OutOfSync`, `Progressing` and `Degraded` are normal for the first
ten minutes.

| If | Then |
|---|---|
| A pod is `Pending` for more than 3 minutes | Its namespace has no Fargate profile, or the pod asks for more than Fargate offers. `kubectl describe pod` says which. |
| A pod restarts with `OOMKilled` | Its memory request is too small for Fargate. Note which pod; this is a fix for after the session. |
| An app has stopped retrying | `kubectl -n argocd patch application <name> --type merge -p '{"operation":{"sync":{}}}'` starts one sync. Never refresh all apps at once. |
| `platform-hello` pods show `CreateContainerConfigError` | Normal until step 7's bucket is ready: the pod waits for its Secret. |
| `platform-hello` is `OutOfSync` / `Missing` with "could not find platform.idp.io/ObjectBucket" | Normal for about 5 minutes: it retries until Crossplane's providers are installed. |

## Step 4 — the load balancer

```bash
kubectl -n gateway get gateway edge
kubectl -n gateway get service
```

Expect the Gateway `Programmed=True` and a Service of type
`LoadBalancer` whose external address ends in
`.elb.eu-west-1.amazonaws.com`. The load balancer needs 2 to 3
minutes to become active after it appears.

| If | Then |
|---|---|
| No external address after 5 minutes | `kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=50`. `AccessDenied` names the missing permission ([ADR-0036](../adr/0036-trimmed-iam-policy-for-load-balancer-controller.md)). Write it down. |
| The controller has no credentials | `kubectl -n kube-system get sa aws-load-balancer-controller -o yaml` must show the role annotation. Run `make eks-bootstrap` again. |

**Write down the load balancer's name and tags** (EC2 console, Load
Balancers). The teardown sweep expects the names the controller
documents; this is the first time we see the real ones.

## Step 5 — the DNS name and the staging certificate

```bash
kubectl -n external-dns logs deploy/external-dns --tail=30
dig +short platform-hello.idp.seniormankelz.dev
kubectl -n gateway get certificate edge-wildcard
```

Expect external-dns to log that it created records, `dig` to return
addresses, and the certificate `READY=True` within about 5 minutes of
cert-manager starting.

| If | Then |
|---|---|
| external-dns logs `AccessDenied` on `ChangeResourceRecordSets` | The IAM conditions refuse its request. Note the exact record names and types in the message. Fallback in [ADR-0040](../adr/0040-external-dns-role-limited-to-hostname-records.md); it needs an infra change, so decide: fix and redeploy `ClusterStack` (about 5 minutes), or stop. |
| The certificate stays `False` | `kubectl get challenges -A` and `kubectl describe challenge -A`. `AccessDenied`: same as above, with [ADR-0038](../adr/0038-cert-manager-role-limited-to-challenge-records.md). "Waiting for DNS-01 propagation" for more than 5 minutes: `dig TXT _acme-challenge.idp.seniormankelz.dev +short`. |
| Every Certificate is rejected with a TLS error | cert-manager's webhook is not reachable on its Fargate port. `kubectl -n cert-manager get pods`. |

Staging certificates are not trusted by browsers. That is expected:

```bash
curl -sk https://platform-hello.idp.seniormankelz.dev/healthz   # -k only for staging
```

## Step 6 — switch to a real certificate (one commit, about 2 minutes)

Only when step 5's certificate is `READY=True`. This is the one
planned commit of the session.

```bash
sed -i '' 's/name: letsencrypt-staging/name: letsencrypt-prod/' platform/gateway-eks/certificate.yaml
make eks-apps-test
git add platform/gateway-eks/certificate.yaml
git commit -m "chore(platform): issue the EKS edge certificate from Let's Encrypt production"
git push
kubectl -n gateway get certificate edge-wildcard -w    # READY goes False, then True
```

ArgoCD picks the commit up within 3 minutes. Then, without `-k`:

```bash
curl -s https://platform-hello.idp.seniormankelz.dev/healthz
```

| If | Then |
|---|---|
| The certificate does not issue again after 5 minutes | `kubectl -n gateway get certificaterequest`. If none is new, cert-manager did not react to the issuer change: note it. Do not delete the Secret by hand more than once; production allows 5 failures an hour. |
| `curl` still reports an untrusted certificate | Envoy may still serve the old one for a minute. Try again before doing anything. |

## Step 7 — the bucket, with no stored key

```bash
kubectl -n platform-hello get objectbucket
kubectl -n crossplane-system get providers
kubectl -n platform-hello get pods
```

Expect the bucket request `SYNCED=True` and `READY=True` within about
3 minutes, and then two running pods.

The proof that there is no key (this prints key names only, no
values):

```bash
kubectl -n platform-hello get secret platform-hello-bucket-conn -o json | jq '.data | keys'
# expect exactly: AWS_REGION, AWS_ROLE_ARN, BUCKET_NAME

curl -s https://platform-hello.idp.seniormankelz.dev/hello
```

`/hello` reads and writes the bucket. A normal answer means a pod
used a role it got from its own ServiceAccount token.

| If | Then |
|---|---|
| The bucket request stays `READY=False` | `kubectl get managed` shows which part is not ready; `kubectl describe` on it shows the AWS error. `AccessDenied` names the action missing from [ADR-0041](../adr/0041-crossplane-aws-limited-by-name-prefix-and-boundary.md)'s policies. |
| A provider is not `HEALTHY` | `kubectl -n crossplane-system get pods`; look for `Pending` or `OOMKilled`. |
| The Composition reports "EnvironmentConfig idp-cluster not found" | `make eks-bootstrap` again (its step 6). |
| `/hello` returns an access error | `kubectl -n platform-hello logs deploy/platform-hello --tail=30`. Check the role's trust names `system:serviceaccount:platform-hello:platform-hello`. |

## Step 8 — collect the evidence (10 minutes)

For the phase log and the portfolio. Take these before tearing down;
they cannot be taken afterwards.

- `kubectl -n argocd get applications` with all ten healthy.
- The browser showing `https://platform-hello.idp.seniormankelz.dev/hello`. Chrome has no padlock any more: click the icon left of the address and capture "Connection is secure" and "Certificate is valid".
- The Secret's key names from step 7.
- The IAM console: one `idp-…` role with its permissions boundary.
- `kubectl get pods -A -o wide` (every pod on its own Fargate node).
- The time from `make aws-up` to the first `/hello`.

Account ids show in the AWS console. Crop or blur them.

## Step 9 — tear down (about 32 minutes)

Start this no later than 2 hours 30 minutes after step 1.

```bash
make aws-down-plan            # what the sweep would delete; read it
make aws-down                 # answer y
```

It destroys the cluster first, sweeps what the controllers left (the
load balancer, records, the bucket, the `idp-` role and policy),
destroys the other stacks, and runs the audit. It must end with
**"Teardown complete and verified."**

| If | Then |
|---|---|
| "TEARDOWN NOT VERIFIED" | Read the audit lines above it. Run `make aws-down` again; it is safe to repeat. Do not close the laptop until it is verified. |
| A stack ends "delete failed" on the boundary policy | A Crossplane-made role still uses it. Seen on 2026-12-03 in `ClusterStack`. Since 2026-12-04 the boundary is in `IamStack`, deleted after the sweep, so this should not happen again (not yet re-tested live). If it does: do nothing. The script continues, the sweep deletes the role, and the same run ends verified. |
| The terminal shows nothing for 10 minutes during step 1/4 | Normal: the Fargate profiles go one at a time, then the cluster. `make aws-status` in a second terminal shows the progress. |
| The audit lists "free leftovers" (NAT gateway, endpoints, keys) | AWS's tag listing lags. The NAT gateway must say `deleted` in `aws ec2 describe-nat-gateways`; keys are pending deletion for 7 days. |
| You are out of time | `make aws-extend HOURS=1` moves the timer. It cannot go past 12 hours after the deploy. |

Stays in AWS on purpose: `CostStack`, `CDKToolkit`,
`DnsDelegationStack`.

## Step 10 — after the session ($0)

```bash
# Back to staging, so the next session starts safely.
sed -i '' 's/name: letsencrypt-prod/name: letsencrypt-staging/' platform/gateway-eks/certificate.yaml
make eks-apps-test
git add platform/gateway-eks/certificate.yaml
git commit -m "chore(platform): return the EKS edge certificate to Let's Encrypt staging"
git push

rm ~/.kube/idp-eks.config     # it points at a cluster that no longer exists
make aws-audit                # once more, an hour later
```

Then, **in every terminal window where you ran the `export` in Step 2**:

```bash
unset KUBECONFIG
kubectl config current-context    # expect: kind-idp
```

Deleting the file is not enough. The window still points at it, so every
`kubectl` command there fails with `context "kind-idp" does not exist`
until you unset it or close the window. This caught the owner twice
after the 2026-12-03 session.

- Write the result into the Phase 9 log: what worked first time, what
  did not, every `AccessDenied`, and the timings.
- Three days later: read the real spend from Cost Explorer into
  [COST.md](../COST.md), and check the bill for a delegation set line
  ([ADR-0039](../adr/0039-fixed-nameservers-via-reusable-delegation-set.md)).
- Correct this runbook where the session disagreed with it.

## What this session proves, and what it does not

Proves, if every step passes: the three IAM designs (cert-manager,
external-dns, Crossplane) work as written; a service gets a hostname,
a trusted certificate and a bucket without a stored key; the teardown
leaves nothing.

Does not prove: anything about load, high availability, upgrades, or
a second session behaving like the first.

## Related

- [Phase 9 log](../phases/phase-9-eks-activation.md) — how each step was prepared.
- [ADR-0037](../adr/0037-session-identities-enter-at-bootstrap.md) — why the bootstrap exists.
- [dns-delegation.md](dns-delegation.md) — the nameservers.
- [COST.md](../COST.md) — the estimate this session is measured against.
