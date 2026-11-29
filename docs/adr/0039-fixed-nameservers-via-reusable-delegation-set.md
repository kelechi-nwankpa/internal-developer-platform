# 0039 — Fixed nameservers through a Route53 reusable delegation set

- **Status:** Accepted (recreate proven by rehearsal on 2026-11-29)
- **Date:** 2026-11-29
- **Deciders:** project owner
- **Consulted:** —
- **Informed:** future contributors

## Context and problem statement

`idp.seniormankelz.dev` is delegated from Namecheap to a Route53 zone
([ADR-0012](0012-subdomain-delegation-for-idp.md)). The zone is deleted
after every session, because nothing may stay on in AWS.

Route53 gives each new zone four nameservers picked at random. So every
session would start with: read the four new names, paste them into
Namecheap, wait 5 to 60 minutes for them to spread. The cluster bills
about $0.47 an hour during that wait, and Let's Encrypt cannot issue a
certificate until it is over.

Found on 2026-11-28: the four NS records from Phase 1 are still at
Namecheap, pointing at the nameservers of a zone deleted months ago.

## Decision drivers

- No waiting on DNS while the cluster bills.
- Nothing billed between sessions.
- Nobody else may be able to answer for our name.
- As little manual work at Namecheap as possible.

## What AWS says about leftover NS records

From "Protection from dangling delegation records in Route 53":

- **Protected:** a zone is deleted and the parent's NS records stay.
  Route53 then refuses to give those nameservers to any new zone with
  the same name. The hold lasts as long as the NS records stay.
- **Not protected:** NS records are added for nameservers that never
  had a zone for that name (also when the names come from a reusable
  delegation set with no zone on it yet).
- **Not protected:** the NS records are removed and later added again
  while no zone exists. Removing them ends the hold.

The page does **not** say whether the account that owns a reusable
delegation set can create the zone on it again while the hold is
active. This decision depends on that.

## Options considered

### Option A — Keep the zone forever

- Pros: Nameservers never change. No dangling records at all.
- Cons: $0.50 a month, for ever, and an always-on resource. Records
  written by a session would also survive it.

### Option B — New nameservers every session (today)

- Pros: Nothing to build.
- Cons: The wait described above, every session, plus four records to
  replace by hand each time.

### Option C — Reusable delegation set (chosen)

A delegation set reserves four nameserver names. A zone created on it
always gets those four. The set lives in its own stack that the
teardown never deletes; the zone is still deleted every session.

- Pros: Namecheap is set once. No wait in a session. The set holds no
  zone and no records, and Route53's price list has no charge for it.
- Cons: One stack stays in AWS between sessions. Whether the zone can
  be recreated on the set under the hold is unproven.

### Option D — Automate Namecheap through its API

- Cons: Namecheap's API needs an allow-listed IP address and an API key
  with control over the whole domain, including the mail records. More
  risk than the problem is worth. It also would not remove the wait.

## Decision

**Option C**, with option B as the fallback if the recreate is refused.

- `DnsDelegationStack` (`infra/lib/dns-delegation-stack.ts`) holds one
  `AWS::Route53::DelegationSet` and nothing else. Termination
  protection is on.
- `DnsStack` creates the zone on it (`DelegationSetId`). The L2
  `HostedZone` construct has no such property, so it is set on the
  CloudFormation resource underneath.
- The stack is **not** in `WORKLOAD_STACKS` (Makefile) and **not** in
  the teardown timer's groups. Unit tests pin both.
- The audit keeps it: `DnsDelegationStack` is in `KEEP_BUILTIN` in
  `scripts/aws-audit.sh`, matched by its exact name. **Approved by the
  owner on 2026-11-29.**

**Why its own stack and not `CostStack`:** `CostStack` already survives
teardown, but it is the budget guardrail. DNS does not belong in it, and
a change to DNS should never be a deploy of the guardrail.

### Rules for the NS records at Namecheap

1. Put the four names into Namecheap **only after** a zone exists on
    them. Before that there is no hold, and someone else could get a
    zone for our name onto one of those nameservers.
2. Once set, **leave them** between sessions. Leaving them is what
    keeps the hold. (This reverses the old runbook advice to remove them
    before destroying the zone.)
3. Replace the four old Phase 1 records in one edit: zone first, then
    swap old for new.
4. Before deleting `DnsDelegationStack` for good, remove the NS records
    at Namecheap first.

### The zone and the teardown timer

The open point from the phase log ("create the zone ahead of the
cluster so the delegation can spread") is no longer needed: with fixed
nameservers there is nothing to spread. `DnsStack` stays an ordinary
session stack.

## Consequences

- **Positive:** A session no longer starts with a DNS wait or a
  Namecheap edit.
- **Negative:** One stack is left in AWS between sessions, kept by the
  audit on purpose. It is the second exception after `CostStack`.
- **Negative:** `make aws-nuke` stops at this stack (termination
  protection). That is intended; rule 4 comes first.
- **Proven by rehearsal, 2026-11-29:** the set and the zone were
  deployed, the owner replaced the four Phase 1 NS records at Namecheap
  with the set's four, the zone was deleted (the nameservers then
  answered `REFUSED`), and the zone was created again. It came back on
  the same four nameservers and answered through a public resolver at
  once. So our account can recreate the zone on its own set while the
  NS records are in place. The zone lived 9 minutes in total (16:03 to
  16:12 UTC) and was deleted; a zone deleted within 12 hours is not
  charged. `make aws-audit` afterwards: clean, with the delegation
  stack kept.
- **Still not proven:** that nobody else can get a zone for our name
  onto one of these nameservers between sessions. We rely on AWS's
  documented hold for that and cannot test it from our own account.
- **Not confirmed:** that a delegation set is free. The pricing page
  does not list it. Check the bill after the rehearsal.

## When to revisit

- **A later recreate is refused.** Fall back to option B, delete
  `DnsDelegationStack`, take it out of the audit's keep-list, and
  record it here.
- **The delegation set shows up on a bill.** Compare with option A.
- **The platform gets a long-lived cluster.** Option A; the zone then
  simply stays.

## Related decisions

- [ADR-0012](0012-subdomain-delegation-for-idp.md) — the delegation.
- [ADR-0017](0017-cert-manager-issuer-strategy.md),
  [ADR-0038](0038-cert-manager-role-limited-to-challenge-records.md) —
  what needs the delegation to work.

## References

- [Protection from dangling delegation records in Route 53](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/protection-from-dangling-dns.html)
- [AWS::Route53::DelegationSet](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/aws-resource-route53-delegationset.html)
- [Amazon Route 53 pricing](https://aws.amazon.com/route53/pricing/)
- Runbook: [dns-delegation.md](../runbooks/dns-delegation.md)
