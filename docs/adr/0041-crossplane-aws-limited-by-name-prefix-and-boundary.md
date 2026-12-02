# 0041 — Crossplane on AWS is limited by a name prefix and a permissions boundary

- **Status:** Accepted
- **Date:** 2026-11-29
- **Deciders:** project owner
- **Consulted:** —
- **Informed:** future contributors

## Context and problem statement

On EKS a service asks for a bucket, and Crossplane creates it in AWS
together with an IAM policy and an IAM role for the service
([ADR-0034](0034-bucket-access-on-aws-via-irsa.md)). For that the
Crossplane providers need AWS permissions of their own, including
`iam:CreateRole`.

Whoever can create roles and policies can create an administrator. And
this AWS account is shared with other projects. So the question is: how
do we let Crossplane create roles without letting it, or anyone who
takes it over, become an administrator of the account?

ADR-0034 planned a name prefix (`role/idp-*`, `policy/idp-*`) and said
a permissions boundary must be added "before any shared account". The
account is shared, so that time is now.

## Decision drivers

- A taken-over provider must not be able to reach other projects.
- It must not be able to give any role more than bucket access.
- Still self-service: one bucket request creates everything.
- Checkable offline, before the billed session.

## Options considered

### Option A — Broad rights (`s3:*`, `iam:*`)

- Pros: Always works.
- Cons: The provider is an administrator of a shared account.

### Option B — Name prefix only

The providers may touch only `role/idp-*`, `policy/idp-*`.

- Pros: Other projects' roles and policies are out of reach.
- Cons: Not enough by itself. The provider can create a policy named
  `idp-anything` that allows everything, create a role `idp-anything`,
  and attach one to the other. The prefix limits the names, not the
  power.

### Option C — Name prefix and a permissions boundary (chosen)

A permissions boundary is a policy attached to a role as a ceiling: the
role can never do more than the boundary allows, whatever is attached
to it. The providers may create a role only if it carries our boundary.

- Pros: Closes the hole in option B. The worst a taken-over provider
  can create is a role that reads and writes `idp-` buckets.
- Cons: One more thing that must match exactly between the Composition
  and the IAM policy. A mismatch is "access denied" in a billed session.

### Option D — Limit by tags instead of names

- Pros: No naming rule.
- Cons: Tag conditions work differently for IAM and for S3, and for S3
  buckets they need an extra setting per bucket. More to get wrong than
  a prefix, for the same result.

### Option E — Create the roles in CDK, let Crossplane make only buckets

- Pros: Crossplane needs no IAM rights at all.
- Cons: Every new service then needs a CDK change and a deploy. That is
  the two-day onboarding the platform exists to remove.

## Decision

**Option C.**

- **Names.** Everything the S3 Composition creates in AWS starts with
  `idp-`: the bucket, the policy and the role. Buckets had no prefix
  before; they now do, so the providers' S3 rights can be limited to
  `arn:aws:s3:::idp-*` as well. Bucket and IAM names are now the same
  string, at most 63 characters.
- **Boundary.** Every role carries
  `permissionsBoundary: arn:aws:iam::<account>:policy/workload-boundary-idp`.
  The account id is taken from the OIDC provider ARN the Composition
  already reads, so no new input is needed.
- **The boundary's name does not start with `idp-`.** The providers may
  change `policy/idp-*`. If the boundary had that prefix, a taken-over
  provider could rewrite its own ceiling. The teardown sweep also
  deletes `idp-` policies, and must not delete this one.
- **The boundary is created by CDK**, with the providers' roles
  ([`infra/lib/crossplane-roles.ts`](../../infra/lib/crossplane-roles.ts)).
  It allows object and list actions on `idp-` buckets only.
- **One IAM role per provider**: the S3 provider gets S3 rights only,
  the IAM provider gets IAM rights only.

`make composition-test` now also fails when a bucket, policy or role
name lacks the prefix, or when a role has no boundary or another one.

### The S3 provider's role

Resource for both statements: `arn:aws:s3:::idp-*`.

| Statement | What it allows |
|---|---|
| `ReadBucketSettings` | Reading a bucket's settings (16 read actions) |
| `ManageBuckets` | Create, delete, tag; set public access block, versioning, encryption |

- It has no object actions. It manages buckets, not their contents.
  `DeleteBucket` works only on an empty bucket.
- Not granted: bucket policies and ACLs.
- **Why 16 reads:** on every reconcile the provider reads all of a
  bucket's settings, also the ones we never set (website, CORS,
  logging and so on). One denied read fails the whole bucket.

### The IAM provider's role

| Statement | Actions | Resource | Extra limit |
|---|---|---|---|
| `ReadWorkloadRoles` | get and list | `role/idp-*` | — |
| `CreateRolesOnlyWithBoundary` | `CreateRole` | `role/idp-*` | the new role must carry the boundary |
| `ChangeOnlyRolesWithBoundary` | `UpdateAssumeRolePolicy`, `UpdateRoleDescription`, `DeleteRole` | `role/idp-*` | the role must carry the boundary |
| `AttachOnlyWorkloadPolicies` | `AttachRolePolicy`, `DetachRolePolicy` | `role/idp-*` | the role must carry the boundary; the policy must be `policy/idp-*` |
| `TagWorkloadRoles` | `TagRole`, `UntagRole` | `role/idp-*` | — (AWS has no boundary condition for tagging) |
| `ManageWorkloadPolicies` | read, create, version, delete, tag | `policy/idp-*` | — |

- **Not granted at all:** setting or removing a boundary on an existing
  role, inline policies, `PassRole`, anything about users or keys.
- **Why "must carry the boundary" on changes too:** `IamStack` has a
  role named `idp-github-deploy`. It matches `role/idp-*` and has no
  boundary. Without this condition the provider could rewrite who may
  assume it. With it, the provider can only tag that role.

The action lists were read from the providers' source code
(provider-upjet-aws v2.6.0, which builds in Terraform AWS provider
6.34.0), and each action's resource and condition keys from the AWS
service authorization reference.

Trust is IRSA, one ServiceAccount per role:
`crossplane-system:provider-aws-s3` and
`crossplane-system:provider-aws-iam`. Crossplane normally adds a random
suffix to these names; the install (gap 6c) fixes them.

### cdk-nag

Five `AwsSolutions-IAM5` findings, all of them the `idp-*` name
patterns above: two on the boundary (`s3:::idp-*`, `s3:::idp-*/*`), one
on the S3 role (`s3:::idp-*`), two on the IAM role (`role/idp-*`,
`policy/idp-*`). Each gets its own exception on that one resource,
limited with `appliesTo` to that exact string
([ADR-0013](0013-cdk-nag-suppression-policy.md)). Approved by the owner
on 2026-12-02.

Proven by breaking it: `role/*`, `s3:::*` and the action `s3:*` each
fail `cdk synth`.

## Consequences

- **Positive:** A taken-over provider cannot create an administrator
  and cannot touch another project's roles, policies or buckets.
- **Negative:** Bucket names changed. Nothing exists in AWS yet, so
  nothing has to be moved. kind (MinIO) is not affected.
- **Negative:** A taken-over IAM provider can still create an `idp-`
  role that someone outside may assume. Such a role is under the
  boundary: it reaches objects in `idp-` buckets, nothing more.
- **Negative:** AWS refuses to delete a policy that is in use as a
  boundary. `make aws-down` deletes `idp-` roles before the stacks, so
  the normal teardown is not affected. The teardown timer does not
  sweep. If it fires while a Crossplane-made role exists, deleting the
  boundary fails and `ClusterStack` ends as "delete failed". Nothing
  else in the stack depends on the boundary, so CloudFormation still
  deletes the cluster and everything billed; what stays is free (the
  boundary, the leftover role and policy) plus the bucket, and
  `make aws-audit` reports them. This is how CloudFormation documents
  deletion; it is not tested here.
- **Not proven until the session:** that AWS accepts the role with the
  boundary, that the boundary conditions behave as documented, and that
  the two policies are sufficient. Not checkable offline: how S3
  answers the newer tagging calls. Both the new and the old tagging
  actions are granted to cover that.

## When to revisit

- **A service needs more than a bucket** (a queue, a table). Widen the
  boundary on purpose, one service type at a time.
- **The account stops being shared.** The boundary still costs nothing;
  keep it.

## Related decisions

- [ADR-0034](0034-bucket-access-on-aws-via-irsa.md) — what the Composition creates, and the earlier prefix-only plan.
- [ADR-0027](0027-first-xrd-objectbucket.md) — the bucket request.
- [ADR-0037](0037-session-identities-enter-at-bootstrap.md) — how role ARNs reach the cluster.

## References

- [Permissions boundaries for IAM entities](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html)
- [Bucket naming rules](https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucketnamingrules.html)
