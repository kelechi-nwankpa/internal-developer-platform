# 0041 — Crossplane on AWS is limited by a name prefix and a permissions boundary

- **Status:** Accepted (Composition side built; the provider roles follow in gap 6b)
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
- **The boundary is created by CDK** (gap 6b), with the providers'
  roles. It allows object and list actions on `idp-` buckets only.
- **One IAM role per provider** (gap 6b): the S3 provider gets S3
  rights only, the IAM provider gets IAM rights only. `iam:CreateRole`
  is allowed only with the boundary condition.

`make composition-test` now also fails when a bucket, policy or role
name lacks the prefix, or when a role has no boundary or another one.

## Consequences

- **Positive:** A taken-over provider cannot create an administrator
  and cannot touch another project's roles, policies or buckets.
- **Negative:** Bucket names changed. Nothing exists in AWS yet, so
  nothing has to be moved. kind (MinIO) is not affected.
- **Negative:** AWS refuses to delete a policy that is in use as a
  boundary. Roles made by Crossplane must be deleted before the stack
  that holds the boundary. `make aws-down` already sweeps `idp-` roles
  before the stacks; the teardown timer does not sweep. **Open for
  gap 6b:** make sure a leftover role cannot block the timer from
  deleting the cluster.
- **Not proven until the session:** that AWS accepts the role with the
  boundary, and that the providers' own policies are sufficient.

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
