# 0040 — external-dns's IAM role may write hostname records only

- **Status:** Accepted
- **Date:** 2026-11-29
- **Deciders:** project owner
- **Consulted:** —
- **Informed:** future contributors

## Context and problem statement

On kind, external-dns runs with an in-memory provider and writes nothing
real ([ADR-0021](0021-external-dns-install-and-provider-strategy.md)).
On EKS it writes `<service>.idp.seniormankelz.dev` into our Route53
zone, pointing at the load balancer. For that it needs an IAM role.

Pointing hostnames somewhere is this tool's whole job, so its role
cannot be as narrow as cert-manager's
([ADR-0038](0038-cert-manager-role-limited-to-challenge-records.md)).
The question is how much more than its job it can do.

## Decision drivers

- The role must not reach other projects' zones in this shared account.
- It must not be able to change the zone's own NS or SOA records.
- It must not be able to get a certificate. That is cert-manager's
  role, and the two must not overlap.
- No per-session value in Git ([ADR-0037](0037-session-identities-enter-at-bootstrap.md)).

## Options considered

### Option A — external-dns's documented policy

`ChangeResourceRecordSets`, `ListResourceRecordSets` and
`ListTagsForResources` on `hostedzone/*`; `ListHostedZones` on `*`.

- Pros: Copy and paste. Known to work.
- Cons: Any record, any type, in every zone of the account.

### Option B — The documented policy, limited to our zone

- Pros: Other projects are safe.
- Cons: Inside our zone the role can change anything: the NS records,
  mail records, and the `_acme-challenge` TXT record. With that last
  one a stolen token gets a real wildcard certificate.

### Option C — Our zone, three record types, never a challenge name (chosen)

The same Route53 condition keys as ADR-0038, plus an explicit Deny.

- Pros: The role can move hostnames in our zone and nothing else.
- Cons: Three conditions to get right. A mistake shows as "access
  denied" in a billed session.

### Option D — One shared role for cert-manager and external-dns

- Pros: One role fewer.
- Cons: One stolen token could then both move a hostname and get a
  certificate for it. That is a complete takeover. Rejected.

## Decision

**Option C.** The role is `ExternalDnsRole` in
[`infra/lib/external-dns-role.ts`](../../infra/lib/external-dns-role.ts).

| Statement | Effect | Action | Resource | Extra limit |
|---|---|---|---|---|
| `ListZones` | Allow | `ListHostedZones` | `*` | read-only |
| `ReadProjectZone` | Allow | `ListResourceRecordSets`, `ListTagsForResources` | our zone's ARN | — |
| `WriteHostnameRecords` | Allow | `ChangeResourceRecordSets` | our zone's ARN | types A, AAAA, TXT; names `*.<zone>` |
| `NeverCertificateChallenges` | Deny | `ChangeResourceRecordSets` | our zone's ARN | any name `_acme-challenge.<zone>` or `_acme-challenge.*.<zone>` |

- **Why A, AAAA and TXT:** on Route53 a load balancer is reached with
  an "alias" record of type A (and AAAA; external-dns writes both by
  default). TXT is external-dns's own note of which records it made, so
  it never changes a record it does not own.
- **Why not CNAME:** an alias does the same job and nothing we publish
  needs a CNAME. If a later source does, add the type here and say why.
- **Why names `*.<zone>` only:** the zone's NS and SOA records sit on
  the zone's own name, which this pattern does not match.
- **Why the Deny:** `*.<zone>` also matches `_acme-challenge.<zone>`,
  and TXT is allowed. Without the Deny this role could write the
  challenge record. A Deny always wins over an Allow. The denied names
  are built from the same constant as cert-manager's allowed names, and
  a unit test checks the two lists are equal.
- **Why `ForAllValues` on the Allow and `ForAnyValue` on the Deny:** one
  request can change several records. It is allowed only if all of
  them match, and refused if even one is a challenge name.
- **Why `ListHostedZones` on `*`:** external-dns lists the account's
  zones and keeps the ones matching its domain filter. AWS accepts no
  resource for this call. It returns zone names and ids, also other
  projects'. Same price as in ADR-0038.

Which resources and condition keys each action accepts was read from
the AWS service authorization reference, and the actions from
external-dns's AWS tutorial for v0.21.0, not from memory.

Trust is IRSA for exactly
`system:serviceaccount:external-dns:external-dns`.

The role lives in `ClusterStack` beside cert-manager's. No stack order
or teardown change: `ClusterStack` already depends on `DnsStack`.

### cdk-nag

One `AwsSolutions-IAM5` finding, `Resource::*` on `ListZones`. It gets
one exception on this role, limited with `appliesTo` to that exact
string ([ADR-0013](0013-cdk-nag-suppression-policy.md)). Approved by the
owner on 2026-11-29.

Proven by breaking it: `hostedzone/*` on this role fails `cdk synth`.

## Consequences

- **Positive:** A stolen external-dns token cannot touch another
  project's zone, cannot redelegate our zone, and cannot get a
  certificate.
- **Negative:** It can still point any hostname in our zone at another
  address. That is the job and cannot be narrowed in IAM. Without a
  matching certificate, browsers would show a warning.
- **Negative:** The app's settings (gap 5b) must stay inside the role:
  a TXT prefix that is not `_acme-challenge`, and no record types
  beyond the three.
- **Not proven until the session:** that Route53 evaluates the
  conditions this way for external-dns's real requests (alias A and
  AAAA plus TXT in one batch), and that no further permission is
  needed.

## When to revisit

- **The conditions block a real request.** Fall back to option B plus
  the Deny for the session, and record why here.
- **A source needs CNAME records.** Add the type.
- **A second zone is added.** One role per zone, or a list of ARNs.

## Related decisions

- [ADR-0021](0021-external-dns-install-and-provider-strategy.md) — external-dns on kind.
- [ADR-0038](0038-cert-manager-role-limited-to-challenge-records.md) — the other DNS role.
- [ADR-0036](0036-trimmed-iam-policy-for-load-balancer-controller.md) — the first IRSA role.
- [ADR-0037](0037-session-identities-enter-at-bootstrap.md) — how the role ARN reaches the cluster.

## References

- [external-dns — AWS tutorial](https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/aws/)
- [Route53 — fine-grained permissions for record sets](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/specifying-rrset-conditions.html)
- [Actions, resources and condition keys for Route53](https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonroute53.html)
