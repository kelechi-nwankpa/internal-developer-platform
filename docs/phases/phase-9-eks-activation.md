# Phase 9 — EKS activation + cost, DR, ops

**Status:** ✅ Complete, 2026-12-04. Wave 1 ($0 work on kind) and Wave 2
(one live EKS session, 2026-12-03, torn down the same night) are done.
One item is open: the session's real cost, read from Cost Explorer
after 2026-12-07 (see `docs/COST.md`).

## Business problem

The platform has only ever run on a laptop. Three things stand between it
and a credible "runs in the cloud" claim:

1. **Cost is not under control.** Phase 1 cost $27.17 against a $5–15 projection, and nothing stopped it.
2. **There is no front door.** Every service is reached with `kubectl port-forward`. A developer cannot open a URL.
3. **Operations are untested.** Alerts reach nobody, there are no recovery runbooks, and no restore has ever been rehearsed.

## Target users

- **Service developers:** want a working HTTPS URL for a new service with
  no certificate, DNS or load-balancer work.
- **The platform owner:** wants to run an EKS session knowing the bill in
  advance, and to be told when something breaks.

## Business value

- A new service is reachable over HTTPS as part of the golden path.
- An AWS session cannot start if it would breach the cap or land on a
  surcharged Kubernetes version.
- Failures become signals to a person instead of surprises found later.

## Architecture

```text
Mac ──80/443──▶ kind node ──hostPort──▶ Envoy proxy (ns gateway)
                                            │  TLS: *.idp.seniormankelz.dev
                                            ▼
                              HTTPRoute (team namespace) ──▶ Service ──▶ Pod
```

On EKS only the first hop changes: an NLB replaces the kind host ports.

## Components

| Component | Where | Role |
|---|---|---|
| Envoy Gateway 1.9.4 | `platform/argocd/apps/envoy-gateway.yaml` | Gateway API controller + CRDs |
| Shared edge | `platform/gateway/` | Namespace, GatewayClass, proxy settings, Gateway, wildcard certificate, HTTP redirect |
| Preflight guard | `scripts/aws-preflight.sh`, `make aws-up` | Refuses costly deploys |
| Cost record | `docs/COST.md` | Actual spend and session estimate |

## Data flow (a request)

1. The client resolves `<svc>.idp.seniormankelz.dev` (on kind: `--resolve …:443:127.0.0.1`).
2. Envoy terminates TLS with the platform wildcard certificate.
3. Envoy matches the hostname to the team's `HTTPRoute` and forwards to the Service over plain HTTP inside the cluster.
4. A plain-HTTP request never reaches a service: it gets a 301 to HTTPS.

## Security

- **Deny-by-default attachment.** Only namespaces labelled
  `edge.idp.seniormankelz.dev/allow-routes: "true"` may attach routes, and
  only to the HTTPS listener. The label is set in the platform repo.
- **One wildcard key**, kept in the `gateway` namespace, rotated at every
  renewal, 90-day lifetime.
- **One Pod Security exception:** `gateway` enforces `privileged` on kind
  for hostPort 80/443. Audit and warn stay at `baseline`. A Kyverno
  policy (`restrict-gateway-namespace`, Enforce) narrows that back to
  baseline plus host ports 80 and 443 (section 6).

## Operations

- ArgoCD marks an app `Degraded` when the Gateway refuses its route, so
  the Phase 8 app-health alert covers the edge.
- Critical alerts are emailed (section 3). Runbooks: `docs/runbooks/`
  (disk full, repo restore, kind recovery). One real restore carried
  out (section 4).

## What shipped so far

### 1. Cost facts and guardrails ($0.01 spent on Cost Explorer)

- `docs/COST.md`: actual spend **$27.19**; the largest line was the EKS
  extended-support surcharge ($11.65). Session estimate: about $2.30 for
  3 hours, about $12 if forgotten for 24 hours (`7e7ce4b`).
- EKS pinned to Kubernetes 1.36, in standard support and matching kind
  (`955f9f2`).
- `make aws-up` runs a preflight that fails closed on: tools,
  credentials, Kubernetes support status, and spend + estimate vs cap.
  17 unit tests. It currently refuses, by design (`e51b914`).

### 2. Edge routing through the Gateway API (ADR-0033)

| Step | Commit | Result |
|---|---|---|
| Controller + CRDs | `5350892` | Envoy Gateway Synced/Healthy |
| Namespace, GatewayClass, kind proxy settings | `0d0c713` | GatewayClass `Accepted` |
| Shared Gateway, HTTP listener | `4b09631`, `9af3ebe` | `curl` to port 80 reaches Envoy |
| Wildcard certificate, HTTPS listener, redirect | `ab48631` | HTTPS served, HTTP returns 301 |
| First service attached | `7fef4f6`, platform-hello `048b74c` | `/hello` returns 200 over HTTPS |
| Template, external-dns, ADR | `0987ec7`, `9cf79f1`, `2e5deee` | New services get a route by default |

**End-to-end check:**

```bash
curl -k --resolve platform-hello.idp.seniormankelz.dev:443:127.0.0.1 \
  https://platform-hello.idp.seniormankelz.dev/hello
```

Returns 200 with the S3 write and read-back. Before the namespace label
was granted, the same route was refused (`NotAllowedByListeners`).

### 3. Alerts that reach a person

**Decisions:** email through Gmail SMTP ($0, no new account); only
`severity=critical` is emailed, warnings stay in the Alertmanager UI; the
SMTP password and the email address live in Vault, never in Git.

| Step | Commit | Result |
|---|---|---|
| Remove 9 permanent false alarms (control-plane targets kubeadm binds to 127.0.0.1) | `0d7511a` | Includes a critical `etcdInsufficientMembers` that fired while etcd was healthy |
| Alertmanager config rendered from Vault by External Secrets | `a61d4e9`, `e9570b7`, `55f8d7d`, `25e4b91` | Test alert emailed and confirmed in the inbox |
| Disk and certificate alerts, `make rules-test` | `4473358` | 5 rules |
| Postgres metrics exporter (upstream image, digest-pinned) + NetworkPolicy | `ab9c24f`, `19f2818`, `5a9c6a0` | `pg_up` and per-database connection counts |
| Backstage database alerts | `3e36118` | 2 rules |

**New alerts** (`platform/monitoring/platform-health-rules.yaml`):

| Alert | Fires when | Severity |
|---|---|---|
| `NodeDiskUsageHigh` | Disk above 80% for 15m | warning |
| `NodeDiskUsageCritical` | Disk above 90% for 5m | critical |
| `CertificateExpiringSoon` | Under 14 days left (renewal is due at 30) | critical |
| `CertificateNotReady` | Not Ready for 30m | critical |
| `CertManagerMetricsAbsent` | No certificate metrics for 30m | critical |
| `BackstageNotUsingPostgres` | Backstage and Postgres up, zero connections to any plugin database for 15m | critical |
| `BackstagePostgresDown` | `pg_up` is 0 or absent for 15m | critical |

**Tests:** 13 promtool cases, each alert in both directions. Eleven
deliberate mutations of the rules (wrong thresholds, dropped guards,
inverted conditions) were all caught. `make rules-test` fails if a test
file is not registered.

**Faults found while building it:**

| # | Fault | Fix |
|---|---|---|
| P9-6 | **Prometheus write-ahead log corrupt** since the disk-full event; 152 failed compactions, memory at 733 MB and growing. | Moved `wal` and `chunks_head` aside on the node and restarted. Lost about 80 minutes of metrics; memory fell to 181 MB. |
| P9-7 | **ExternalSecret showed as drift** because the API server adds default fields. | Wrote the defaults into Git. |
| P9-8 | **Exporter logged a permission error on every scrape** (WAL collector). The chart cannot pass `--no-collector.wal`. | One-off `GRANT pg_monitor TO backstage`, recorded in `backstage.yaml`. Not in Git: re-run if the volume is recreated. |
| P9-9 | **Postgres pod failed the platform's own Kyverno policies** (no `part-of` label, no limits). | `primary.podLabels` and `primary.resources`. |

**Known gaps:**

- Nothing watches the watcher. If Prometheus, Alertmanager or the laptop
  is down, no email is sent. An external dead-man's switch on the
  `Watchdog` alert is the fix; it suits EKS, not a laptop that sleeps.
- A restart of Postgres makes `BackstageNotUsingPostgres` go pending for a
  minute or two. The 15-minute `for` absorbs it; it never fired.
- The Docker VM is short of memory (77% used, heavy paging on `vda`). The
  warnings `NodeMemoryMajorPagesFaults` and `NodeClockNotSynchronising`
  are true and are not emailed.

### 4. Runbooks and a real restore

- New runbooks: [disk-full.md](../runbooks/disk-full.md),
  [github-repo-restore.md](../runbooks/github-repo-restore.md), and
  Failure Mode 7 in [kind-recovery.md](../runbooks/kind-recovery.md).
- The rehearsed restore turned out to be a real one:

| # | Fault | Fix |
|---|---|---|
| P9-10 | **Vault's storage claim had been `Terminating` since 2026-10-29.** A `delete pvc` during the Phase 5 Vault reset raced with ArgoCD self-heal and landed on the recreated claim. Only the running pod kept it; deleting the pod would have wiped every secret. Nothing reported it. | Volume set to `Retain`; procedure rehearsed on a throwaway StatefulSet; then Vault stopped, old claim released, the same data directory re-attached through a static volume, Vault unsealed. 76 files, checksum identical before and after. No data copied. |
| P9-11 | **Vault refused every login after its pod was replaced** (403). The original setup stored a copy of the pod's own token as `token_reviewer_jwt`; the token died with the pod. | Config rewritten without it; Vault now uses its current token. Setup command in the runbook corrected. |

**What the rehearsal caught and missed.** It proved the data survives the
pending deletion and that pre-creating the claim avoids a start-up race.
It did not cover Vault's login config, so P9-11 only appeared during the
real run. Workloads were unaffected: their Kubernetes Secrets stayed in
place throughout.

**Still weak:** Vault's data is one copy on one disk. Two encrypted
copies sit in the node under `/var/local-path-provisioner/_backups/`;
neither survives losing the node. The static volume is cluster state, not
in Git, like every dynamically provisioned volume.

### 5. Backstage's Postgres passwords now come from Vault

Closes the follow-up left by P9-5. The stopgap (ArgoCD told to ignore the
chart-generated Secret) is gone.

- Vault `secret/backstage/postgres` is the source of truth. An
  ExternalSecret copies it into `backstage-postgresql-auth`; the chart is
  pointed at it with `postgresql.auth.existingSecret` and generates
  nothing. The old Secret was pruned.
- Done in two commits so each step could be checked alone: first the
  ExternalSecret (nothing reads it, nothing can break), then the switch,
  only after both values matched the live Secret by hash.
- Verified after: Backstage, Postgres and the exporter all read the new
  Secret; both database logins work; 15 plugin databases in use; catalog
  intact; `pg_up` 1; 29 of 29 Applications Synced/Healthy.

| # | Fault | Fix |
|---|---|---|
| P9-12 | **Backstage does not recover if it starts while Postgres is restarting.** The switch rolled both at once. The new Backstage pod hit "database system is shutting down", failed plugin start-up and stayed at readiness 503 for good. No outage: the old pod kept serving because the new one never became ready. | Deleted the stuck pod; its replacement started clean. Then fixed (`c8a50bc`): the chart's start-up probe checked `/liveness`, which answers 200 before any plugin has reached the database. It now checks `/readiness`, so the kubelet restarts a container whose start-up never finished (budget 120s). Proved by restarting Postgres and Backstage together: the new pod stuck, was restarted once at ~125s and was ready at 138s; the old pod served throughout. |

**What I got wrong.** I pushed the ExternalSecret before the values were
in Vault, on an ambiguous "go on". It failed with "Secret does not
exist" and was reverted (`5488e5e`) before anything consumed it.

**Rotation is two steps, in order:** change the password in Postgres,
then write the same value to Vault and restart Backstage. Postgres never
re-reads the Secret.

### 6. The `gateway` namespace exception, narrowed

Pod Security has no per-field exemption, so allowing two host ports meant
setting the namespace to `privileged`, which checks nothing. A Kyverno
policy, `restrict-gateway-namespace` (Enforce), gives the rest back:

- **Rule 1:** every `baseline` check, with the Host Ports control switched
  off.
- **Rule 2:** a hostPort must be 80 or 443 (containers, init containers,
  ephemeral containers).

Verified three ways: offline against 8 example pods (`make policy-test`);
offline against the live proxy pod and Deployment (both pass); and by
server dry-run against the cluster, where the five forbidden pods were
each denied by this policy and the real proxy was still admitted.

| # | Fault | Fix |
|---|---|---|
| P9-13 | **`kyverno test` reported "10 tests passed" for a broken policy.** A copy edited to allow port 8080, and one pointed at the wrong namespace, both passed. The CLI prints "Want fail, got pass" and still counts the row as passed; a rule that matched nothing is "Excluded" and also passes. Same on CLI v1.14.4 to v1.16.1. Found only because I broke the policy on purpose to check the tests. | `scripts/policy-test.sh` runs `kyverno apply` and compares its report line for line with an expected table. All four deliberate breakages now fail it. |

**Lesson.** A test that has never been seen to fail proves nothing. Break
the thing under test before trusting a green result.

### 7. Two owner decisions, carried out

- **No wildcard DNS record** (`eac2ff7`). The hostname-less redirect route
  made external-dns want `*.idp.seniormankelz.dev`. The route is now
  marked as not managed by external-dns. Checked: external-dns went from
  two wanted records to one (`platform-hello`), and the 301 redirect
  still works. Deny by default: only names with a real service resolve.
- **Vault backup off the node** (`make vault-backup`). Vault's data was
  one copy inside the kind node. The script copies it to
  `~/idp-backups/vault` while Vault runs, and proves consistency by
  fingerprinting the folder before and after the copy. It refuses to
  write inside a Git repository. Restore steps: Failure Mode 8 in
  [kind-recovery.md](../runbooks/kind-recovery.md).
- **Restore check:** a throwaway Vault started on the backup and
  reported initialised, sealed, 5 shares, threshold 3. On 2026-11-26
  the owner unsealed that copy with their own keys, logged in, and read
  `secret/backstage/postgres` (key names only). The backup is proven
  restorable for the current keys and image.

### 8. S3 bucket access on AWS through IRSA (offline, $0)

The S3 Composition already existed but only created the bucket: no IAM,
no connection details, never rendered once. A service on EKS would have
had a bucket it could not reach. It now also creates an IAM policy (that
bucket only), an IAM role (assumable by one ServiceAccount through the
cluster's OIDC provider) and the attachment, and publishes
`BUCKET_NAME`, `AWS_REGION` and `AWS_ROLE_ARN`. Decision and rejected
options: [ADR-0034](../adr/0034-bucket-access-on-aws-via-irsa.md).

Also fixed on the way: bucket and IAM names are capped to fit AWS limits;
a missing UID is refused where a random name used to be invented; every
AWS resource is tagged `Project=idp`; the kind default is unchanged.

Tested with `make composition-test` (8 cases): exact output, the
provider's real schemas, and IAM rules (one named bucket, one
ServiceAccount, `StringEquals` only). Ten deliberate breakages, all
caught.

| # | Fault | Fix |
|---|---|---|
| P9-14 | **`crossplane render` uses a floating `stable` engine image, which resolved to a release candidate (v2.5.0-rc.1).** The same test could give different results next month. | The script pins the engine to v2.4.1. |
| P9-15 | **The first version of the test missed a loosened Secret condition.** The Secret and `status.roleArn` each had their own copy of the condition, and `render` shows only the status. | Both now use one shared condition. |

Not proven yet, by design: that AWS accepts these resources (needs the
EKS session), and the Secret's key names (render does not print
connection details; the v1.20 CLI that might was not installed).
**The service side.** The template and platform-hello now mount a
ServiceAccount token for `sts.amazonaws.com` and set
`AWS_WEB_IDENTITY_TOKEN_FILE`. Checked two ways:

- With the real AWS SDK, offline: key + token file resolves to the key
  (kind is unchanged); role + token file with no key goes to STS.
- On kind, in the running pod: the token's audience is
  `sts.amazonaws.com` and its subject is
  `system:serviceaccount:platform-hello:platform-hello`, exactly the
  value the role's trust policy pins. `/hello` through the edge: 200.

Left for the EKS session: create the `idp-cluster` EnvironmentConfig,
give the Crossplane provider IAM rights limited to `role/idp-*` and
`policy/idp-*`, switch the XRD's default Composition to S3.

### 9. Post-teardown audit (`make aws-audit`)

"cdk destroy finished" is not proof that billing stopped: CloudFormation
only knows what it created. The audit lists resources directly. Anything
that bills is a failure (exit 1); free leftovers are warnings; a check
that cannot run is a failure; missing budget alarms are a failure.
Read-only, $0. Unit-tested without AWS (`make audit-test`, 29 cases, ten
deliberate breakages all caught).

First real run, 2026-11-21: nothing billing, budget alarms armed, and
one leftover from Phase 1.

| # | Fault | Fix |
|---|---|---|
| P9-16 | **Phase 1's teardown left the log group `/aws/eks/idp/cluster`** (134 MB, no expiry, about $0.004/month). CloudFormation did not create it (EKS did), so `cdk destroy` never removed it. | Found by the audit. Deleting it is the owner's call; the teardown order (next) removes it in future. |
| P9-17 | **The first audit reported seven S3 buckets from other projects.** The account is shared, and S3 cannot be listed by tag. | Each bucket's `Project` tag is read; only `Project=idp` buckets count. |

### 10. Teardown in an order that works (`make aws-down`)

The old `aws-down` ran `cdk destroy` and printed "complete". That
removes only what CloudFormation created. A session also leaves a load
balancer, buckets, IAM roles and DNS records made by the cluster's
controllers; they keep billing, and a VPC or hosted zone that still
contains them cannot be deleted.

Order: (1) destroy ClusterStack, so no controller can recreate anything;
(2) sweep the leftovers straight from AWS, repeating until none remain;
(3) destroy the other stacks, with one sweep-and-retry if that fails;
(4) run the audit, which decides the exit code.

Two decisions worth remembering:

- **No kubectl in teardown.** "Delete the claims and let Crossplane
  clean up" is the textbook order, but if kubectl pointed at kind it
  would wipe the local platform, and it cannot work on a broken cluster,
  which is when teardown is hardest.
- **The account is shared, so every delete must prove ownership.**
  Network resources must be in a VPC tagged `Project=idp`; DNS records in
  the project zone; buckets, roles and policies tagged `Project=idp`,
  re-checked just before the delete; log groups under the cluster's
  prefix. `make aws-down-plan` shows the list and changes nothing.

Tested with `make down-test` (28 cases): the planners against mixed
"ours and another project's" data, refusals, and the whole teardown
against a fake AWS that records every changing call; the record must
match exactly, in order. Sixteen deliberate breakages, all caught.
`make aws-down-plan` on the real account lists one item: the Phase 1
log group (P9-16).

Not proven: a teardown of a real session. In particular the names and
tags of what the load-balancer controller creates on EKS are assumed
from documentation, so the first real teardown must be watched, and the
audit is the backstop.

### 11. Teardown timer (deployed 2026-11-21)

The one guard that needs nobody at the keyboard. A rule runs a small
Lambda every 15 minutes. With no workload stacks it does nothing. Once
the oldest stack is 4 hours old it asks CloudFormation to delete the
stacks, group by group, and keeps asking until they are gone. It emails
about 30 minutes before, when it acts, once a day if stuck, and when
everything is gone.

Design choices:

- **No arming step.** The clock is the stack's own creation time, so a
  hand-run `cdk deploy` is covered. A step that can be skipped is the
  failure this exists to remove.
- **`make aws-extend HOURS=n`** writes a later deadline, capped at 12
  hours after creation so a typo cannot switch the timer off. There is
  no off switch.
- **Narrow rights.** It may describe and delete six named stacks, use
  one parameter, publish to its own topic and write its own logs. It
  holds no direct right to delete a cluster or a VPC.
- **Lives in CostStack**, which is never torn down and whose absence
  already fails the audit.
- **Rejected:** running the full `make aws-down` in CodeBuild at the
  deadline. Complete, but a standing role with broad delete rights that
  runs whatever is on the main branch of a public repository.

Known limit, with its price: it does not remove what the cluster's
controllers created. Deleting the stacks stops the cluster, Fargate and
NAT (about 90% of the hourly cost); a load balancer can leave the VPC
stack in DELETE_FAILED at about $0.04/h ($0.90/day) until `make aws-down`
is run. The email says so.

Tested: `make timer-test` (29 cases: the decision rules, then whole
sessions ticked every 15 minutes against fake AWS; eleven deliberate
breakages all caught) and 12 CDK tests on the permissions.

| # | Fault | Fix |
|---|---|---|
| P9-18 | **First version: one stuck stack held back all the others.** A DNS stack that could not be deleted would have kept the VPC stack, and so the NAT gateway, alive. Found in review before any test existed. | A group with only stuck stacks left no longer blocks the next group; stuck stacks are retried every run. |

**Switched on in code (owner approved 2026-11-21).** The right "delete
stack X" must end in a wildcard, because a stack's unique id changes on
every deploy, and cdk-nag requires a written exception per wildcard.
Six exceptions were added, one per stack name, each matching only that
stack's ARN. Checked that they are narrow: `stack/*`, another stack's
name, `stack/ClusterStack*` and `parameter/*` all still fail the linter.
`infra/bin/idp.ts` now passes the stack groups; `cdk synth --all` is
clean; 73 CDK tests pass.

**Deployed 2026-11-21 (owner approved), $0.** CostStack went to
`UPDATE_COMPLETE` with nine new resources. Checked afterwards: the four
budget alarms are unchanged; the function is `Active` on `python3.15`;
the rule is `rate(15 minutes)`, enabled; one real invocation returned
`idle`, which also shows the "stack does not exist" and "parameter not
found" answers from real AWS are read correctly.

| # | Fault | Fix |
|---|---|---|
| P9-19 | **The deploy preview showed the four budget alarms "may be replaced".** The newer aws-cdk-lib can tag a Budget, so the app-level `Project`/`ManagedBy` tags would have been added to them. A change meant to add a timer would have touched the guardrail itself. Found only because the change was previewed before deploying. | Budgets are excluded from tagging (`a7ad7e5`); the update became nine additions and no changes. The audit now also accepts a rolled-back update as "armed". |

**Email confirmed 2026-11-26.** The first confirmation email was never
clicked, and AWS drops an unconfirmed subscription after about two
days, so by then the topic had no subscriber at all. It was re-created
with `aws sns subscribe` (so this one sits outside CloudFormation) and
the owner confirmed it; AWS reports one confirmed subscription. Lesson:
confirm in the same sitting as the deploy, and check the topic's
confirmed count, not the stack status. CloudFormation still said
`UPDATE_COMPLETE` while the timer had nobody to email.

Not proven until a real session: that CloudFormation accepts a delete
from this role without `iam:PassRole`.

### 12. Leftover removed; AWS is clean

The Phase 1 log group (P9-16) was deleted with the owner's approval.
`make aws-audit`: "Clean: nothing billing, nothing left over", budget
alarms armed. `make aws-down-plan`: nothing.

### 13. A brand-new service from the template (offline)

Rendered the template for a pretend service `demo-orders` and checked,
without creating anything:

- every manifest passes the cluster's admission checks (server dry-run,
  Kyverno included), and so does the generated ArgoCD Application;
- the generated service installs, builds and passes its 7 tests;
- the pieces line up: pod ServiceAccount = claim name = `demo-orders`
  (what the IAM role's trust policy will pin), the token is mounted for
  `sts.amazonaws.com` at the path `AWS_WEB_IDENTITY_TOKEN_FILE` names,
  the Deployment loads the Secret the claim writes, and the route
  attaches to `gateway/edge`.

Not covered: the Backstage "Create" click itself, the new GitHub
repository and its first CI run. That creates a real public repository,
so it is the owner's call.

## Incident 2026-11-21 — node restart exposed four latent faults

The Mac's Docker VM disk filled up; recovering it restarted the kind node.
Four older faults then surfaced.

| # | Fault | Since | Fix |
|---|---|---|---|
| P9-1 | **Docker VM disk full.** kind has no kubelet image garbage collection; cached images filled 32 GB. ArgoCD failed with "No space left on device". | Gradual | Pruned unused images in the node (`crictl rmi --prune`). No alert reached anyone. |
| P9-2 | **Vault sealed after restart**, so every ExternalSecret went stale. | By design (Phase 2) | Owner unsealed; ClusterSecretStore re-validated. Needs a runbook. |
| P9-3 | **Postgres had no NetworkPolicy ingress allow** under deny-default. Wave 2's check only covered a connection that was already open. | Phase 8 Wave 2 | `allow-ingress-postgresql` (`0780dcf`), verified with a new connection. |
| P9-4 | **Backstage ran on in-memory SQLite, not Postgres.** The chart set `POSTGRES_*` env vars but app-config had no `backend.database`, so Backstage fell back silently. Scaffolder history and sessions were lost on every restart while readiness stayed 200. | Phase 5 | `backend.database` with `client: pg` (`bb8ed9d`). Verified: 15 plugin databases, 29 entities, data survives a restart. |
| P9-5 | **ArgoCD rewrote the Postgres password Secret.** The bitnami chart generates a random password on each fresh render; hard-refreshing every Application forced fresh renders. | Caused during this incident | `ignoreDifferences` on the Secret + `RespectIgnoreDifferences` (`0780dcf`); owner re-aligned the database passwords to the Secret. |

### What I got wrong (kept honest)

- **Wrong diagnosis.** I reported "Backstage cannot log in to its
  database, so the catalog won't load". I inferred it from the mismatched
  Secret and never checked Backstage's own connections. Backstage was not
  using Postgres at all (P9-4). The catalog was loading the whole time.
- **I caused P9-5** by hard-refreshing all Applications at once.
- **Three broken command blocks** handed to the owner for the password
  fix: zsh does not word-split `$P`; the pod has `PGDATA`, not
  `POSTGRESQL_DATA_DIR`; `psql -c` does not substitute `:'var'`. Each
  failure left the database unchanged, but each cost a round trip.
- **ADR-0033 claimed kind needed recreating** for port mappings. It
  already mapped 80/443. Corrected in the ADR.

### Lessons

- "Synced/Healthy" and a 200 readiness probe say the process is up, not
  that it is using the right dependencies. Check the dependency itself.
- Test a NetworkPolicy with a **new** connection, from the real client.
- Never hard-refresh every ArgoCD Application; charts with random values
  re-roll them.
- Before diagnosing "X cannot reach Y", confirm X is trying to.

## Wave 1 close-out — everything that costs $0

**Status:** Wave 1 complete, 2026-11-21. Phase 9 stays open: the live
EKS session (Wave 2) waits for the owner to raise the budget cap.

### Summary

Phase 9 set out to run the platform on EKS. Planning found that Phase 1
had cost $27.17 of a $30 cap, so the phase was split: do everything that
costs nothing first, on kind and offline, and spend money only on a
session that is short, guarded and already rehearsed. Wave 1 delivered
the edge (Gateway API), alerts that reach a person, runbooks with a real
restore behind them, the EKS version of bucket access (IRSA), and four
layers of cost control: a preflight that refuses to deploy, a teardown
that works in order, an audit that checks AWS directly, and a timer that
needs nobody.

### What I got wrong along the way (kept honest)

- Diagnosed "Backstage is locked out of its database" when Backstage had
  never used that database (P9-4).
- Pushed a change on an ambiguous "go on" before the owner's step was
  done; reverted it.
- Three of my own first versions were wrong and were caught by breaking
  them on purpose or by review: the Kyverno test tool (P9-13), the
  Composition test (P9-15), the timer's ordering (P9-18).
- Told the owner the timer would run the full teardown from CodeBuild,
  then recommended the smaller design once the permissions it needed
  were clear.

### Business value delivered (Wave 1)

- A forgotten session now costs about $3 (4 hours), not $12 to $27.
- "Is anything still billing?" has a one-command, read-only answer.
- A service's bucket on AWS needs no stored key, and its permissions are
  tested before any money is spent.
- Services are reachable by HTTPS hostname through one shared edge.
- A critical alert reaches an inbox; recovery steps were exercised on a
  real failure, not written from imagination.

### Key concepts

Gateway API (GatewayClass, Gateway, HTTPRoute) · Pod Security levels and
why `privileged` checks nothing · startup vs liveness vs readiness
probes · IRSA: OIDC trust, `sub` and `aud` conditions, the SDK
credential chain · Crossplane function pipelines, required resources,
fail-closed Compositions · golden-file tests plus independent invariants
· mutation-testing a test harness · plan/execute separation for
destructive scripts · ownership proofs on a shared account · dead-man's
switch vs arm/disarm · scoped linter exceptions.

### Tech touched

Envoy Gateway, cert-manager, external-dns, Kyverno, Alertmanager,
Prometheus (promtool), Vault + External Secrets, Crossplane
(function-go-templating, provider-aws-s3/iam), AWS IAM/STS, AWS CDK
(Lambda, EventBridge, SNS, SSM), CloudFormation, bash + jq, Python.

### Interview talking points

- "My first cloud phase cost twice its estimate. I found out four months
  late, from Cost Explorer. So I built the controls in the order the
  failure happened: refuse to deploy an expensive version, tear down in
  an order that works, audit AWS directly, and a timer for when I'm not
  there."
- "`cdk destroy` succeeding is not evidence. CloudFormation only knows
  what it created; the cluster's controllers create load balancers,
  buckets and DNS records behind its back. My audit lists resources, it
  doesn't ask CloudFormation's opinion. Its first run found a log group
  Phase 1 had left behind."
- "The teardown uses no kubectl. The textbook order is 'delete the
  claims, let the controllers clean up', but that fails exactly when the
  cluster is broken, and pointed at the wrong context it deletes the
  wrong cluster's data."
- "I break my tests on purpose. `kyverno test` reported 10 passes for a
  policy I had deliberately broken. Three of my own harnesses had the
  same kind of hole. A test you have never seen fail is a guess."
- "For the timer I chose the design with fewer rights over the one that
  cleans up more: delete six named stacks, versus a standing role with
  broad delete rights on a shared account. The cost of that choice is
  known: about $0.04 an hour for a leftover load balancer."

### Recruiter Q&A

- **Why not just leave EKS running for the demo?** The control plane
  alone is $72 a month. The platform is cluster-agnostic; kind is the
  daily driver and EKS is a rehearsed, timed session.
- **How do you know the AWS parts work if you haven't run them?** I
  don't, fully, and the log says which parts: the IRSA role is rendered
  and schema-checked but AWS has not accepted it; the teardown and timer
  ran only against fakes. Each has a named first-run check.
- **What would you do differently?** Record actual spend the week after
  every session. Every later control exists because that one habit was
  missing.

### Loose ends

- ~~Confirm the teardown timer's email subscription.~~ Done 2026-11-26;
  see section 11.
- ~~Unseal a restored Vault backup once and read a secret from it.~~
  Done 2026-11-26 by the owner; see Failure Mode 8 in the runbook.
- A real Backstage "Create" of a new service since the Gateway and IRSA
  changes (the offline render passes; see section 13).

### Suggested commit

`docs(phase-9): close out Wave 1 ($0 work)`

### Diagram updates needed

- Edge: Gateway (shared, namespace `gateway`) → HTTPRoute per service;
  remove any remaining Ingress.
- ObjectBucket flow, two variants: MinIO user + key (kind) and S3 +
  IAM role via OIDC (EKS), meeting at the same Secret name.
- New "cost controls" diagram: preflight → session → timer / aws-down →
  audit, with what each one stops.

### LinkedIn post idea

"My side project's cloud bill was 2x the estimate and I found out four
months later. I didn't add a budget alert; I already had four, and they
all fired after the money was gone. What I added instead: a deploy that
refuses, a teardown that proves itself, and a timer that doesn't need
me. Total cost of building all of it: one cent."

### YouTube video idea

"cdk destroy said 'complete'. It wasn't." A walk through why
CloudFormation cannot see what Kubernetes controllers create, a
read-only audit that can, and the ordered teardown tested against a fake
AWS that records every delete, including the tests failing when the
safety checks are removed.

## Wave 2 — the live EKS session

**Status 2026-11-26:** cap raised to $40; timer email confirmed; Vault
restore test passed. The session itself is NOT ready to start.

### What I got wrong

Wave 1's close-out said everything that costs $0 was done. It was not.
Wave 1 built the safety side (preflight, teardown, audit, timer) and
proved IRSA offline. It did not change the AWS code, which still
described the Phase 1 cluster: no internet egress, two Fargate
profiles, nothing to install a platform with. That work is also $0 and
comes first.

### Preparation ($0, nothing deployed), one task per gap

| # | Gap | Today | Needed | State |
|---|---|---|---|---|
| 1 | Network | No NAT, 9 Interface endpoints | One NAT Gateway, endpoints removed | **Done** (ADR-0035) |
| 2 | Fargate profiles | `kube-system`, `default` | The eight namespaces of the slice, in three profiles | **Done** (ADR-0010 postscript) |
| 3 | Load balancer | Host ports on kind | AWS Load Balancer Controller + IAM role | **Built, not yet run** (3a role, 3b install, 3c Gateway, 3d teardown test; ADR-0036/0037, ADR-0033 update) |
| 4 | Certificates | Self-signed | Let's Encrypt, DNS-01 through Route53 | **In progress** (4a role, 4b install and issuers, 4c certificate built; 4d fixed nameservers built and rehearsed on AWS 2026-11-29; ADR-0038, ADR-0039, ADR-0017 update). Issuance itself waits for the session |
| 5 | DNS | In-memory provider | Route53 provider + IAM role | **Built** (5a role, ADR-0040; 5b app and bootstrap ServiceAccount). The first real record waits for the session |
| 6 | Crossplane | MinIO only | provider-aws, IAM limited to `idp-*` | **Built** (6a Composition: `idp-` names and a permissions boundary; 6b the providers' roles and the boundary; 6c install on EKS; ADR-0041). The first real bucket waits for the session |
| 7 | Install path | One root app (kind) | A smaller root app for EKS | **Built** (7a Envoy Gateway, 7b the demo service, 7c the root app, 7d the bootstrap script: `make eks-bootstrap`). First real run waits for the session |

Then: a session runbook with every command, its expected output and the
abort point for each step.

#### Gap 1 — network (done 2026-11-26)

`VpcStack` now has one NAT Gateway shared by three private subnets, the
two free Gateway endpoints, and no Interface endpoints.
[ADR-0035](../adr/0035-nat-gateway-for-eks-sessions.md) supersedes
ADR-0007. About $0.24/h cheaper than Phase 1's network.

- Given up: "a compromised pod cannot reach the internet". Accepted for
  a three-hour session with no data; the ADR says when it would not be.
- Tests: 13 for the VPC, including that no private subnet routes
  straight to the internet gateway and nothing gets a public address.
  Six deliberate breakages (three NATs, no NAT, private subnets made
  public, public addresses on, an Interface endpoint back, the S3
  endpoint dropped) each fail at least one test. 77 CDK tests pass;
  `cdk synth --all` is clean under cdk-nag.
- Not proven until the session: that the cluster deploys through the
  NAT (Phase 1 failed here once for lack of an endpoint), and the NAT's
  price on our own bill.

#### Gap 2 — Fargate profiles (done 2026-11-26)

A Fargate-only cluster has no nodes. A pod runs only if a profile names
its namespace; otherwise it stays `Pending` with "no nodes available to
schedule pods". So this list decides what the EKS slice is:

| Profile | Namespaces |
|---|---|
| KubeSystem | `kube-system` (CoreDNS, load balancer controller) |
| Platform | `argocd`, `cert-manager`, `crossplane-system`, `envoy-gateway-system`, `external-dns` |
| Workloads | `gateway`, `platform-hello` |

- Explicit list, no wildcard: deny-by-default. The price is that a new
  service needs a line and a redeploy (ADR-0010 postscript says when a
  wildcard is the better answer).
- Three profiles, not eight: EKS creates them one at a time while the
  control plane bills.
- `default` is closed. Backstage, Vault and monitoring stay on kind.
- Tests: 9 for the profiles. Five deliberate breakages (a wildcard,
  `default` opened, a namespace in two profiles, a service forgotten,
  an extra namespace) each fail. 85 CDK tests pass; synth is clean.
- Not proven until the session: how long three profiles take to create,
  and that every pod of the slice fits a Fargate size.
- How a forgotten namespace would show up: the ArgoCD app stays
  `Progressing`, pods `Pending`. The EKS slice has no Prometheus, so
  nothing alerts; the session runbook must check for Pending pods
  after each install step.

#### Gap 3 — load balancer (built, not yet run)

On kind the proxy borrows ports 80 and 443 on the laptop. Fargate has
no machine to borrow from, so an NLB sends traffic straight to the
Envoy pod's IP. The AWS Load Balancer Controller (pinned to v3.6.3)
creates that NLB. Four tasks: 3a role, 3b install, 3c Gateway on EKS,
3d teardown test.

**3a — IAM role (built 2026-11-26).**
[ADR-0036](../adr/0036-trimmed-iam-policy-for-load-balancer-controller.md).

- Not the published policy: that one allows writes on every resource
  in the account, and the account is shared. Ours is NLB-only (54
  actions, upstream has 80) and every write is limited to the project
  VPC or to resources tagged `elbv2.k8s.aws/cluster = idp`.
- Only `system:serviceaccount:kube-system:aws-load-balancer-controller`
  can use it (IRSA). CDK does not create the ServiceAccount; ArgoCD
  will (3b).
- Facts were checked, not remembered: resources and condition keys
  from the AWS service authorization reference; the controller's
  tagging from its source at v3.6.3.
- Tests: 16. They pin the full policy and compare it with a copy of
  the published one (IAM accepts a misspelt action silently). Seven
  deliberate breakages (ServiceAccount check removed, VPC limit
  removed, `*` resource, a WAF action added, a misspelt action, a
  fixed `idp-` name, security groups in any VPC) each fail. 101 CDK
  tests pass.
- Found and fixed: `ClusterStack` had a stack-wide cdk-nag IAM5
  exception from Phase 1 that hid every wildcard in the stack,
  including the five in this role. Owner approved (2026-11-26) five
  exact exceptions for the role, and narrowing the old one to CDK's
  own patterns. A careless wildcard now fails `cdk synth` (tried two).
- Known gap: the role can tag another project's NLB listener in this
  region as ours (AWS documents no "only while creating" condition
  for listeners). Narrower than upstream; see the ADR.
- Not proven until the session: that the trimmed list is enough. A
  missing action shows as `AccessDenied` in the controller's log.

**3b — install (built 2026-11-26).**
[`platform/argocd/apps-eks/aws-load-balancer-controller.yaml`](../../platform/argocd/apps-eks/aws-load-balancer-controller.yaml),
chart and image pinned to 3.6.3 (image by digest).

- New folder `apps-eks/`: the kind root app reads `apps/` only, so
  this controller is never synced on kind. Gap 7 adds the EKS root app.
- Fargate has no node metadata, so the region is set and the VPC is
  found by its `Project=idp` tag. No VPC id in Git. The controller
  refuses to start if no VPC, or more than one, carries the tag.
- The ServiceAccount is not in the chart. Its role ARN holds the
  account id and a generated name, so the bootstrap applies
  `platform/eks/bootstrap/aws-load-balancer-controller-sa.yaml` with
  the ARN from the stack output
  ([ADR-0037](../adr/0037-session-identities-enter-at-bootstrap.md)).
- One pod, not two. Webhook certificate from cert-manager (the
  chart's own changes on every render, so ArgoCD would rewrite it on
  every sync). WAF, Shield, its Gateway API support and reserved
  capacity are off: the role has no permissions for them.
- The "make me the default for every LoadBalancer Service" webhook is
  off. The Envoy Service will ask for this controller by name (3c).
- Checked by rendering the pinned chart with these values: one
  Deployment with one replica, the pinned digest, no ServiceAccount,
  no Secret, no IngressClass.
- Tests: `make eks-apps-test` compares the app and the template with
  the CDK code (namespace has a Fargate profile; ServiceAccount name
  and namespace equal the role's trust policy; cluster name equal).
  Thirteen deliberate breakages each fail.
- Not proven until the session: that the pod starts on Fargate, finds
  the VPC, and assumes the role.

**3c — Gateway on EKS (built 2026-11-26).**
[ADR-0033 update](../adr/0033-edge-routing-via-gateway-api.md).

- Two files differ from kind, in `platform/gateway-eks/`: the proxy's
  Service becomes a `LoadBalancer` that asks for the controller by
  class (internet-facing NLB, pod IPs as targets, no host ports), and
  the namespace enforces Pod Security `restricted`.
- Everything else is the same files. The EKS `gateway` app
  (`platform/argocd/apps-eks/gateway.yaml`) takes `platform/gateway`
  minus the kind-only files, plus `platform/gateway-eks`.
- TLS still ends at Envoy; the NLB forwards TCP.
- The controller now tags what it creates with `Project=idp`, so the
  budget alarms and the teardown audit can see the load balancer.
- Checked: the EKS proxy settings pass a server-side dry run against
  the Envoy Gateway 1.9.4 schema on kind (nothing changed there). The
  proxy running on kind meets every `restricted` rule but host ports.
- Tests: `make eks-apps-test` now covers the gateway; eleven
  deliberate breakages each fail. One new CDK test pins the
  `kubernetes.io/role/elb` tag on public subnets. The controller picks
  subnets by it, and it comes from the EKS construct, not from a line
  of ours. 102 CDK tests pass.
- Cost: about $0.03/h (NLB plus three public addresses), already in
  `docs/COST.md`.
- Not proven until the session: that the NLB is created, gets
  healthy targets, and that `curl` from the internet reaches Envoy.

**3d — teardown test (built 2026-11-26).**

The controller creates five things CloudFormation has never heard of:
one NLB, two target groups (ports 80 and 443) and two security groups
(one in front of the NLB, one shared "backend" group the pods allow
traffic from). `scripts/aws-down.sh` already swept all of these by VPC;
what was missing was proof against the controller's real shapes.

- `make down-test` now holds exactly those five in its fake account,
  with the names and tags from the controller's source (v3.6.3), next
  to another project's look-alikes carrying the same tags in a
  different VPC.
- The fake refuses to delete a security group while the NLB's network
  interface exists, as AWS does. So the test proves the sweep needs a
  second round and takes it.
- A security group that never frees ends in "TEARDOWN NOT VERIFIED",
  exit 1.
- WHY find by VPC and not by the controller's tag: the tag is a string
  anyone can set; the VPC is ours alone. A look-alike with our tags in
  another VPC is left alone.
- `make eks-apps-test` now rejects NLB deletion protection, which would
  make the NLB survive the sweep and keep billing.
- Seven deliberate breakages of the sweep each fail the test.
- Known limit: two security groups that reference each other would
  never delete; the sweep does not remove rules. The controller does
  not create that shape (its rule sits on the cluster's own group,
  which goes with the cluster), and the audit would report it.
- Not proven until the session: how long AWS really takes to free the
  NLB's interfaces (the sweep allows 4 rounds, 45 s apart, and a second
  sweep if the VPC destroy fails).

#### Gap 4 — certificates (in progress)

On EKS the wildcard certificate comes from Let's Encrypt through a
DNS-01 challenge: cert-manager writes one TXT record into the Route53
zone. Decided 2026-11-27: Let's Encrypt staging first, then production;
fixed nameservers for the zone (a Route53 reusable delegation set, free)
so Namecheap is set once. Four tasks: 4a role, 4b install and issuers,
4c certificate on EKS, 4d fixed nameservers.

**4a — IAM role for cert-manager (built 2026-11-27).**

- `infra/lib/cert-manager-role.ts`, used by `ClusterStack`; the ARN is
  the stack output `CertManagerRoleArn`
  ([ADR-0038](../adr/0038-cert-manager-role-limited-to-challenge-records.md)).
- The one write, `ChangeResourceRecordSets`, is limited to our zone, to
  TXT records, and to names starting with `_acme-challenge.`. WHY: a
  role that can write any record can redirect any hostname.
- cert-manager finds the zone by name, so no zone id goes into Git.
- `ClusterStack` now depends on `DnsStack`. The teardown timer deletes
  `DnsStack` in its second group. `CostStack` holds that list and must
  be redeployed once before the session.
- 11 unit tests pin the whole policy.
- Two cdk-nag exceptions on this role, both read-only, each matching
  one exact string. Approved by the owner on 2026-11-27.
- Not proven until the session: that Route53 accepts cert-manager's
  real requests under the two conditions.

**4b — cert-manager and the issuers on EKS (built 2026-11-27).**

- `platform/argocd/apps-eks/cert-manager.yaml`: same chart and version
  as kind (v1.21.0), images pinned by digest. Four differences, each
  with its reason in the file: the chart does not create the
  controller's ServiceAccount; the webhook listens on 10260 (on Fargate
  the kubelet owns 10250 on the pod's address); no Prometheus scraping;
  no startup check Job.
- `platform/cert-manager-eks/clusterissuers.yaml`: `letsencrypt-staging`
  and `letsencrypt-prod`, DNS-01 through Route53, limited to our zone.
  No email, no zone id, no role, no keys.
- `platform/eks/bootstrap/cert-manager-sa.yaml`: Namespace and
  ServiceAccount template with the placeholder
  `__CERT_MANAGER_ROLE_ARN__` (ADR-0037).
- `make eks-apps-test` covers all of it; 18 deliberate breakages each
  fail. The chart was rendered with these values: three Deployments,
  the controller runs as `cert-manager`, no ServiceAccount is created
  for it. The issuers pass a server-side dry run against cert-manager
  v1.21 on kind.
- Not proven until the session: that the webhook answers on Fargate,
  that the controller gets the role's credentials, and that Let's
  Encrypt can see the challenge record (needs the delegation, 4d).

**4c — the certificate on EKS (built 2026-11-28).**

- The Certificate is the same on kind and EKS except who signs it.
  `platform/gateway/certificate.yaml` became `certificate-kind.yaml`
  (the EKS app skips `*-kind.yaml`), and
  `platform/gateway-eks/certificate.yaml` is the EKS copy. Same object
  name, so kind sees no change.
- The EKS copy names `letsencrypt-staging`. In the session, once the
  staging certificate is Ready, one commit changes that line to
  `letsencrypt-prod` (about two minutes of cluster time, about $0.02).
  After the session it goes back to staging. Rejected: starting on
  production (a wrong IAM condition could use up the 5 failed
  validations an hour), two Certificates at once (production is then
  not held back by staging), patching the live object (ArgoCD undoes
  it).
- `make eks-apps-test`: the two copies may differ in the issuer name
  only; the EKS issuer must be one of the two Let's Encrypt issuers;
  every name on the certificate must need a challenge record that
  cert-manager's IAM role may write (ADR-0038). 9 deliberate breakages
  each fail; switching to prod passes.
- Teardown: the sweep already deletes every extra record in the zone.
  `make down-test` now has a leftover `_acme-challenge` TXT record and
  checks the delete request still carries the value with its quotes.
  Breaking the quoting on purpose fails the test.
- Not proven until the session: issuance itself, and that changing the
  issuer name makes cert-manager issue again without help.

**4d — fixed nameservers (built 2026-11-29, ADR-0039).**

- Problem: each new zone gets four random nameservers, so each session
  would start with a Namecheap edit and a wait while the cluster bills.
- `infra/lib/dns-delegation-stack.ts`: a stack with one reusable
  delegation set (four reserved nameserver names) and nothing else.
  `DnsStack` creates the zone on it. The zone is still deleted every
  session; this stack is not.
- It is absent from `WORKLOAD_STACKS` and the timer's groups (unit
  tests pin both), has termination protection, and is in the audit's
  keep-list by exact name (approved by the owner 2026-11-29).
- Found on the way: the four Phase 1 NS records are still at
  Namecheap. AWS documents that Route53 holds those nameservers for
  our name while the records stay. The runbook's old advice (remove
  the records before destroying the zone) was the wrong way round and
  is rewritten: zone first, records after, and leave them.
- Rehearsed on AWS 2026-11-29 (the owner said yes): set and zone
  deployed, the owner swapped the four NS records at Namecheap (live
  on Namecheap's servers within 15 seconds), zone deleted, zone
  created again: same four nameservers, answering publicly at once.
  Zone deleted after 9 minutes; audit clean. Expected cost $0; check
  the next bill for a delegation set line.

#### Gap 5 — DNS records (built)

**5a — IAM role for external-dns (built 2026-11-29, ADR-0040).**

- Problem: on EKS external-dns writes real records into Route53. Its
  documented policy allows any record in every zone of the account.
- `infra/lib/external-dns-role.ts`: our zone only; record types A,
  AAAA and TXT; names below the zone only, so the zone's NS and SOA
  records are out of reach.
- An explicit Deny on the certificate challenge names. Without it this
  role could write the `_acme-challenge` TXT record and get a
  certificate. A unit test checks the denied names equal the names
  cert-manager's role may write.
- One cdk-nag exception, `Resource::*` for read-only
  `ListHostedZones` (approved by the owner 2026-11-29). Widening the
  read statement to `hostedzone/*` on purpose fails `cdk synth`.
- Not proven until the session: that Route53 accepts external-dns's
  real requests under these conditions.

**5b — external-dns on EKS (built 2026-11-29).**

- `platform/argocd/apps-eks/external-dns.yaml`: same chart and version
  as kind, with the `aws` provider. The image is pinned by digest.
- Limits set in the app, each matching the IAM role: only our zone
  (`domainFilters`), only public zones, one source
  (`gateway-httproute`), its own owner id (`idp-eks`) so it only
  changes records it created.
- `platform/eks/bootstrap/external-dns-sa.yaml`: namespace and
  ServiceAccount with a placeholder for the role ARN (ADR-0037).
- `make eks-apps-test` now checks the app against the role: names,
  zone, record types, TXT prefix, digest, no ServiceMonitor. Eleven
  deliberate mistakes were each caught.
- The chart was rendered with these values: one Deployment, no
  ServiceAccount, the expected arguments.
- The teardown already deletes whatever records are left in the zone,
  alias records included (it sends back the record exactly as listed).
- Open for gap 7: the EKS slice has no route with a hostname yet, so
  external-dns has nothing to publish until the session's first
  service is deployed.
- Not proven until the session: credentials through the
  ServiceAccount, and the first record appearing in Route53.

#### Gap 6 — Crossplane on AWS (built)

Three tasks: 6a what the Composition creates, 6b the providers' IAM
roles and the boundary (CDK), 6c the providers' install on EKS.

**6a — names and boundary in the S3 Composition (built 2026-11-29,
ADR-0041).**

- Problem: the providers need `iam:CreateRole`. A name prefix alone
  does not stop them from creating a role that can do everything.
- Buckets are now named `idp-…` like the roles and policies, so the
  providers' S3 rights can be limited by name too.
- Every role carries a permissions boundary
  (`workload-boundary-idp`): a ceiling of bucket access, whatever
  is attached later. Its account id comes from the OIDC provider ARN
  the Composition already reads.
- `make composition-test` checks the prefix on all three names and
  the boundary on every role. Removing either on purpose fails it.
- Open for 6b: AWS will not delete a boundary policy while a role
  uses it, so a leftover role must not be able to block the timer.

**6b — the providers' IAM roles and the boundary (built 2026-12-02,
ADR-0041).**

- `infra/lib/crossplane-roles.ts`: the boundary policy and one role
  per provider. The S3 provider manages `idp-` buckets and cannot
  touch objects. The IAM provider manages `idp-` roles and policies.
- The IAM provider can create a role only with the boundary on it, and
  can change, delete or attach to a role only while it carries the
  boundary. It cannot set or remove a boundary.
- Found on the way: `IamStack`'s `idp-github-deploy` role matches
  `role/idp-*` and has no boundary. The "only while it carries the
  boundary" condition keeps the provider away from it.
- The action lists were read from the providers' source, not guessed:
  the S3 provider reads 16 bucket settings on every reconcile and one
  denied read fails the bucket.
- Five cdk-nag exceptions for the `idp-*` patterns (approved by the
  owner 2026-12-02). `role/*`, `s3:::*` and `s3:*` on purpose each
  fail `cdk synth`.
- The timer question from 6a: a leftover role makes the boundary's
  deletion fail, but nothing depends on the boundary, so the cluster
  is still deleted. What stays is free and the audit reports it.
- Not proven until the session: that AWS accepts all of this.

**6c — the providers' install on EKS (built 2026-12-02).**

- Two EKS apps: `crossplane.yaml` (the core, same chart as kind) and
  `crossplane-providers.yaml`. The second reads the shared
  `platform/crossplane` folder without its kind-only files, plus
  `platform/crossplane-eks`.
- `platform/crossplane-eks`: the three AWS providers at kind's
  versions, each with a runtime config; a ProviderConfig that says
  "use the pod's own role" (IRSA); and a copy of the bucket API that
  defaults to the S3 Composition. No MinIO on EKS.
- Fixed ServiceAccount names (`provider-aws-s3`, `provider-aws-iam`),
  because an IAM role must name the ServiceAccount it trusts and
  Crossplane's default names end in a random suffix. The family
  provider gets no role: it never calls AWS.
- Memory: on kind the core and each provider use about 370 to 400 MB
  idle. Fargate's default pod is 0.5 GB, so each asks for 768Mi and
  gets a 1 GB pod. About $0.002 an hour more per pod; under $0.03 for
  four pods over three hours.
- Bootstrap templates (not synced, placeholders only):
  `crossplane-provider-sas.yaml` and `crossplane-environment.yaml`
  (the `idp-cluster` EnvironmentConfig, which closes the "create it
  during the session" item).
- `make eks-apps-test` checks all of it against the CDK code and the
  kind files. Fifteen deliberate mistakes were each caught. kind's API
  server accepts the new objects in a dry run.
- For gap 7: the bootstrap must apply the ServiceAccounts before
  ArgoCD installs the providers, and the EnvironmentConfig after
  Crossplane is installed.
- Not proven until the session: that Crossplane keeps the role ARN on
  a ServiceAccount it adopts (read in its source, not run), and a
  bucket request end to end.

#### Gap 7 — install path (built)

What is still missing before a cluster can be brought up from nothing.
Four tasks: 7a Envoy Gateway on EKS, 7b the demo service on EKS, 7c
the EKS root app, 7d the bootstrap script.

**7a — Envoy Gateway on EKS (built 2026-12-02).**

- The Gateway on EKS (gap 3c) needs its controller, and `apps-eks/`
  had none.
- `platform/argocd/apps-eks/envoy-gateway.yaml`: a copy of the kind
  app with the controller image pinned by digest and retries for
  Fargate's slow pod starts.
- `make eks-apps-test` fails if the copy differs from the kind app in
  anything else. Five deliberate mistakes were each caught. The chart
  renders with the digest on the controller and its certificate job.
- Known gap: the Envoy proxy image is pinned by version tag, not by
  digest, on both clusters.

**7b — the demo service on EKS (built 2026-12-02).**

- `platform/argocd/apps-eks/platform-hello.yaml`: the same service
  repository, branch and folder as on kind. It is the end-to-end
  proof: a DNS name, the load balancer, the certificate, and a real
  bucket with a role only this service can assume.
- Three patches in the app, none in the service repo:
  - the ServiceMonitor is removed (no Prometheus on EKS; the sync
    would fail);
  - the bucket region becomes `eu-west-1`. The service's request
    says `us-east-1`, which MinIO ignores on kind but S3 would obey;
  - tracing is switched off (no collector on EKS).
- Checked: the service's manifests rendered with the patches give five
  objects, no ServiceMonitor, the right region and the two settings.
  The tracing library in the service honours the off switch (read in
  its installed code). The image has an amd64 build, which Fargate
  needs, and kind pulls it without a pull secret, so it is public.
- `make eks-apps-test` checks the app against the kind app and the
  cluster's region. Seven deliberate mistakes were each caught.
- This gives external-dns its first hostname on EKS
  (`platform-hello.idp.seniormankelz.dev`), the open point from 5b.
- Cost: two small Fargate pods, about $0.025 an hour together.
- Not pinned by digest: the tag is written by the service's CI
  (`sha-<commit>`). Nothing on EKS verifies its signature.

**7c — the EKS root app (built 2026-12-02).**

- `platform/argocd/root-app-eks.yaml`: installs the nine apps in
  `apps-eks/` and nothing else. The kind root reads `apps/`; neither
  reads the other's folder.
- No ordering between the apps: each retries until what it needs is
  there.
- It keeps the finalizer, so deleting it deletes the children and
  lets the controllers remove their AWS resources before the cluster
  goes.
- `make eks-apps-test` now also checks the slice as a whole: every
  file in `apps-eks/` is exactly one app, each name once, each syncs
  by itself, and every Fargate namespace is used. Eight deliberate
  mistakes were each caught.
- For 7d: ArgoCD's application controller uses about 560 MB on kind
  (with 28 apps) and the stock install sets no memory request, so on
  Fargate it would get a 0.5 GB pod. The bootstrap must give it more.

**7d — the bootstrap script (built 2026-12-02).**

- Problem: three things cannot come from Git through ArgoCD: ArgoCD
  itself, the ServiceAccounts with their role ARNs, and the
  EnvironmentConfig for Crossplane (ADR-0037). By hand that is about
  fifteen commands while the cluster bills.
- `scripts/eks-bootstrap.sh` (`make eks-bootstrap`), seven steps: read
  and check the stack outputs, get cluster credentials and check it
  is the right cluster, create the ServiceAccounts, install ArgoCD,
  apply the root app, wait for Crossplane and create the
  EnvironmentConfig, then check every ServiceAccount carries its
  role. Safe to run again.
- Safety rules:
  - it writes and uses its own kubeconfig file, never the normal one,
    so it cannot apply anything to kind;
  - before the first change it compares the kubeconfig's server
    address with the one AWS reports for the cluster;
  - a value from AWS must be exactly a role ARN, in the account you
    are logged in to, before it goes into a file;
  - a template with a placeholder left over is never applied;
  - account ids are masked in everything it prints.
- `make eks-bootstrap-plan` reads AWS and prints what it would do.
- `platform/eks/argocd`: the same upstream ArgoCD as kind, with a
  memory request on the application controller (1Gi, a 2 GB pod) and
  the repo server (768Mi, a 1 GB pod), and the image pinned by
  digest. About $0.01 an hour more.
- Tests: `make bootstrap-test`, 53 checks against a fake `aws` and a
  fake `kubectl` that record every call: the order, the refusals
  (wrong cluster, cluster down, missing or malformed output, another
  account, a ServiceAccount with the wrong role), and that plan mode
  changes nothing. Six deliberate breakages of the script each fail
  it. `make eks-apps-test` checks the ArgoCD folder against the
  Makefile's version.
- Not proven until the session: every real `aws` and `kubectl` call
  in it, and how long ArgoCD and Crossplane take to start on Fargate.

### Before the session

- ~~Raise the cap.~~ Done 2026-11-26: the owner set $40 (`BUDGET_CAP_USD`
  in the Makefile, docs/COST.md and CLAUDE.md, one commit).
- Check the timer topic still has one confirmed email subscription
  (confirmed 2026-11-26).
- ~~Redeploy `CostStack` once.~~ Done 2026-12-02 (the owner said yes).
  The diff showed two changes: the timer's stack order, and the same
  six stack names reordered in its policy. Checked afterwards: the
  timer holds the new order, the email subscription is still
  confirmed, `cdk diff` is empty, `make aws-audit` is clean. $0.
- ~~Nameserver rehearsal.~~ Done 2026-11-29 (ADR-0039). Namecheap now
  holds the four fixed nameservers; do not remove them.

### The session runbook

[docs/runbooks/eks-session.md](../runbooks/eks-session.md) (written
2026-12-02, not yet run): ten steps from pre-checks at $0 to
after-care, each with what to expect and what to do when it fails.
Its rules: the clock starts at `make aws-up`; stuck for 20 minutes on
one step means tear down; no fixes by hand on the cluster; one planned
commit (staging to production certificate).

### During the session

- ~~Create the `idp-cluster` EnvironmentConfig; switch the XRD's
  default Composition to S3.~~ Prepared in gap 6c: the bootstrap
  applies the EnvironmentConfig, and EKS installs its own XRD copy.
- First-run checks: a pod reads its bucket with no stored key; the
  load-balancer controller's names and tags match what the teardown
  sweep expects; `make aws-down` ends "complete and verified".

### The session — result (2026-12-03)

Run once, from 22:32 UTC to 00:10 UTC: 1 hour 38 minutes against 3
planned. Every step of the runbook passed on the first try, and no
controller got an `AccessDenied`. Evidence is in
[phase-9-evidence/](phase-9-evidence/).

| Time (UTC) | Minute | What |
|---|---|---|
| 22:32 | 0 | `make aws-up`; preflight passed ($27.22 spent, $4 reserved) |
| 23:02 | 29 | Six stacks deployed; `dig` returns the four fixed nameservers with no change at Namecheap |
| 23:06 | 34 | `make eks-bootstrap` ends "Bootstrap complete and verified" |
| 23:16 | 44 | Eight of nine apps healthy; load balancer active; staging certificate issued |
| 23:17 | 45 | Bucket, role, policy and settings ready about 15 seconds after the request synced |
| 23:18 | 45 | First `/hello`: an object written to the bucket and read back |
| 23:20 | 48 | The one planned commit (`d56a641`): issuer to production |
| 23:25 | 52 | Production certificate served; `/hello` passes with certificate checking on |
| 23:38 | 66 | `make aws-down` started |
| 00:10 | 98 | "Teardown complete and verified" |

What it proved, on real AWS:

- **The three narrow IAM designs work as written.** cert-manager
  ([ADR-0038](../adr/0038-cert-manager-role-limited-to-challenge-records.md)),
  external-dns
  ([ADR-0040](../adr/0040-external-dns-role-limited-to-hostname-records.md))
  and Crossplane
  ([ADR-0041](../adr/0041-crossplane-aws-limited-by-name-prefix-and-boundary.md))
  each did their job with the permissions they were given.
- **No stored key.** The bucket Secret holds `AWS_REGION`,
  `AWS_ROLE_ARN` and `BUCKET_NAME` only. The role Crossplane made
  carries the boundary `workload-boundary-idp`.
- **Fixed nameservers.** A new zone came up on the same four
  nameservers ([ADR-0039](../adr/0039-fixed-nameservers-via-reusable-delegation-set.md)).
- **The bootstrap** ([ADR-0037](../adr/0037-session-identities-enter-at-bootstrap.md)):
  Crossplane kept the role on the ServiceAccounts made before it.
- **The teardown** found and removed everything the controllers made:
  the load balancer `k8s-gateway-edge-…`, two target groups, three
  security groups, four DNS records, the bucket, the role and the
  policy. Its tags were the ones the sweep was written for.

What it found (all to fix at $0):

1. **`ClusterStack` fails to delete once.** The boundary policy cannot
    be deleted while the role Crossplane made still uses it. The
    script continued, the sweep removed the role, and the same run
    ended verified, but the role should go before the boundary.
    **Fixed 2026-12-04:** the boundary moved to `IamStack`, which is
    destroyed after the sweep
    ([ADR-0041](../adr/0041-crossplane-aws-limited-by-name-prefix-and-boundary.md),
    amendment). Tested offline only.
2. **`platform-hello` waited about 5 minutes.** It retried five times
    until Crossplane's providers had installed the `ObjectBucket`
    type.
    **Decided 2026-12-04: left as it is.** The app retries by design
    (15 s, doubling, at most 3 min between tries). The longest
    avoidable wait is one 3-minute gap, about $0.01 of session time.
    Shorter gaps would use up the 15 tries sooner, and an app that
    runs out of tries needs a manual sync, which is worse. Ordering
    the apps with sync waves needs ArgoCD to judge the health of
    Applications, which is extra configuration for the same $0.01.
3. **The sweep plan lists `idp-github-deploy`**, a role that belongs
    to `IamStack`. No harm was seen; why it is listed is not yet
    checked.
    **Fixed 2026-12-04:** the sweep chose roles by the `idp-` prefix
    and the `Project=idp` tag, and that role has both. So the sweep
    deleted a role CloudFormation owns; `IamStack` was destroyed right
    after, which hid it. The sweep now also requires the permissions
    boundary, which only a Crossplane-made role carries. Tested
    offline only. CloudTrail confirms the order: the teardown's own
    credentials deleted the role at 00:04, CloudFormation reached it
    at 00:06.
4. **The audit shows seven "free leftovers" right after teardown.**
    Checked by hand: the NAT gateway was deleted, the endpoints and
    flow log were gone, the three keys were pending deletion. AWS's
    tag listing lags.
5. **Not checked:** whether the teardown timer disarmed itself after
    a manual teardown.
    **Answered 2026-12-04:** it has nothing to disarm. Its clock is
    the age of the oldest stack; with no stacks it does nothing
    (`infra/lambda/teardown-timer/index.py`, covered by its tests).

Not proven: load, high availability, upgrades, a second session, or
the timer's own teardown path. Cost: estimated under $1; the real
figure goes into [COST.md](../COST.md) from Cost Explorer after
2026-12-07, together with a look for a delegation set line.

## Wave 2 close-out — the live session

**Status:** Wave 2 complete, 2026-12-04.

### Summary

Wave 2 closed the seven gaps between the Phase 1 AWS code and a
platform that can run on EKS, all at $0, and then ran the platform
there once. The session took 1 hour 38 minutes against 3 planned.
Every runbook step passed on the first try. A service got an HTTPS
URL with a trusted certificate and an S3 bucket it reaches with no
stored key. Teardown ended verified in the same run, and the audit
afterwards found nothing billing.

### What I got wrong along the way (kept honest)

- Wave 1's close-out said all $0 work was done. Seven gaps were left.
- The runbook's first DNS check expected four nameservers between
  sessions. The real answer is `SERVFAIL`. A $0 rehearsal of step 0
  found it before the session did.
- ADR-0041 said the teardown deletes Crossplane's roles before the
  stacks. It does the opposite, and `ClusterStack` failed to delete
  once. Fixed after the session.
- The sweep's rule for "our role" also matched a role CloudFormation
  owns, and deleted it. Nothing broke, because that stack was
  destroyed two minutes later. Fixed after the session.
- One commit body names an ADR file that does not exist (`7cca278`).
  Left as it is: fixing it needs a force push to `main`.

### Business value delivered (Wave 2)

- **Proof, not a claim.** The platform has run on AWS, with dated
  evidence in [phase-9-evidence/](phase-9-evidence/).
- **A developer's view on EKS:** a request for a bucket in Git became
  a bucket, a role and a URL about 15 seconds after it synced.
- **A known price.** A full session, from nothing to torn down, in
  under two hours and an estimated under $1.
- **A session anyone can repeat:** one runbook, corrected from the
  real run, with the measured time of each step.

### Key concepts

IRSA (a pod's identity as an IAM role, no stored key) · permissions
boundary as a ceiling · IAM condition keys that limit DNS record names
and types · DNS-01 challenges · Let's Encrypt staging before
production · reusable delegation sets and lame delegation · Gateway API
on a network load balancer · Fargate profiles · identities that enter
at bootstrap, not through Git · teardown order when controllers create
what CloudFormation cannot see · cdk-nag exceptions limited to one
exact string.

### Tech touched

AWS CDK, CloudFormation, EKS on Fargate, IAM, Route 53, S3, KMS, NAT
Gateway, AWS Load Balancer Controller, Envoy Gateway, cert-manager,
Let's Encrypt, external-dns, Crossplane (Upbound AWS providers),
ArgoCD, cdk-nag, CloudTrail, Cost Explorer.

### Interview talking points

- "Crossplane has to create IAM roles, and whoever can create roles
  can normally create an administrator. I limited it three ways: a
  name prefix, a permissions boundary every new role must carry, and
  two provider roles so the one that makes buckets has no IAM rights.
  On real AWS it worked with exactly those permissions."
- "The session ran once and passed every step on the first try. That
  is not luck. Each of the seven gaps was built and tested offline,
  step 0 of the runbook was rehearsed at $0, and that rehearsal found
  a wrong check before it could cost money."
- "The teardown still surprised me twice. A policy could not be
  deleted while a role used it as a boundary, and my sweep deleted a
  role CloudFormation owned. Both were hidden by the run ending
  green. I found the second one in the plan output, and confirmed it
  in CloudTrail."
- "The fix for the sweep was to change the question. 'Does it have
  our prefix and our tag' also matched someone else's role. 'Does it
  carry the boundary only Crossplane can attach' matches nothing
  else."
- "I switched from Let's Encrypt staging to production with one
  commit during the session, and back afterwards. Staging first means
  a broken DNS setup cannot use up the production rate limit."

### Recruiter Q&A

- **Does it run in the cloud?** Yes. It ran on EKS on 2026-12-03 for
  98 minutes, and the evidence is in the repository. It does not run
  there permanently, by choice: the control plane alone is $72 a
  month.
- **What did the session not prove?** Load, high availability,
  upgrades, a second session, and the timer's own teardown. The two
  fixes made after the session are tested offline only.
- **What would you do differently?** Rehearse the teardown against a
  real leftover role before the session. The offline tests used a
  fake AWS that had no reason to refuse.

### Loose ends

- The session's real cost into [COST.md](../COST.md), after
  2026-12-07, and a look for a delegation set line on the bill.
- A second session would prove the two teardown fixes and the
  repeatability of the runbook. It needs the owner's go; about $1.
- A real Backstage "Create" of a new service since the Gateway and
  IRSA changes (carried over from Wave 1).

## Phase 9 close-out

**Status:** ✅ Phase 9 complete (Waves 1–2), 2026-12-04, with the real
cost figure still to come.

### Summary

Phase 9 took the platform from "runs on a laptop" to "has run on AWS,
at a known price, and came down clean". Wave 1 built what costs
nothing: a front door, alerts that reach a person, tested runbooks,
and four layers of cost control. Wave 2 rebuilt the AWS side for a
short session, ran it once, and fixed what the session showed.

### Business value delivered (whole phase)

- A new service gets an HTTPS URL and its own storage from one
  request in Git, on kind and on EKS, with the same manifests.
- An AWS session cannot start if it would breach the cap, and cannot
  be forgotten: a timer deletes its stacks.
- Spend is known: $27.22 before the session against a $40 cap, and a
  full session estimated under $1.
- Failures reach a person, and the recovery runbooks have a real
  restore behind them.

### Suggested commit

`docs(phases): close out Wave 2 and Phase 9`

### Diagram updates needed

- EKS runtime view: Route 53 → network load balancer → Envoy Gateway
  → service pod on Fargate; cert-manager and external-dns beside it,
  each with its own role.
- Bucket access on EKS: request → Crossplane → bucket + policy + role
  (with boundary) → Secret with three names → pod assumes the role.
- Session lifecycle: preflight → `aws-up` → bootstrap → ArgoCD apps →
  `aws-down` (cluster, sweep, the rest) → audit, with the timer
  beside it.
- Which stack owns what, including the boundary in `IamStack` and the
  delegation set that stays.

### LinkedIn post idea

"I ran my Kubernetes platform on AWS for 98 minutes and it cost less
than a coffee. The run was green from start to finish, and it still
hid two mistakes: a policy AWS refused to delete, and a cleanup script
that deleted a role it did not own. Green told me the result was
right. Only reading the logs told me how it got there."

### YouTube video idea

"Letting Kubernetes create IAM roles without creating an admin": the
permissions boundary explained on screen. Show the role Crossplane
made, the ceiling on it, what the provider's own policy refuses, and
then the teardown failure the boundary caused and the one-line reason
for the fix.

## See also

- [ADR-0033](../adr/0033-edge-routing-via-gateway-api.md) — edge routing via the Gateway API
- [COST.md](../COST.md) — spend, estimates, guardrails
- [Phase 8 log](phase-8-security-hardening.md) — the outages that led to the app-health alerts
