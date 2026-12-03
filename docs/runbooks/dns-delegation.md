# Runbook — Delegate the `idp` subdomain to Route53 at Namecheap

Follow this **once**. Since ADR-0039 the zone is created on four fixed nameservers (`DnsDelegationStack`), so a new zone gets the same four and Namecheap does not change again.

**Order matters:** the zone must exist before its nameservers go into Namecheap, and the records are not removed between sessions. See Prevention.

## Symptom / trigger

Any of:

- Freshly deployed `DnsStack` — need to make `idp.seniormankelz.dev` resolvable.
- `dig NS idp.seniormankelz.dev` reports `NXDOMAIN` or the apex's nameservers (means delegation didn't take yet or was undone). `SERVFAIL` with no answer is different and normal between sessions: the NS records are in place, but the zone they point at is deleted (seen 2026-12-02).
- ExternalDNS logs show `HostedZoneId not found` — usually a stale NS record from a previous zone.

## Impact

Until this runbook completes, no workload on the platform is reachable at a real hostname. `cert-manager` can't validate DNS-01 challenges. Backstage, ArgoCD's public URL, and every service Ingress are `curl`-unreachable.

## Diagnosis — what state are we in?

```bash
# What nameservers does Namecheap currently return for the subdomain?
dig NS idp.seniormankelz.dev +short

# What does Route53 say the zone's nameservers are?
aws cloudformation describe-stacks \
  --stack-name DnsStack \
  --region eu-west-1 \
  --query 'Stacks[0].Outputs[?OutputKey==`NameServers`].OutputValue' \
  --output text

# And the four fixed names? Must be the same four as the zone's.
aws cloudformation describe-stacks \
  --stack-name DnsDelegationStack \
  --region eu-west-1 \
  --query 'Stacks[0].Outputs[?OutputKey==`NameServers`].OutputValue' \
  --output text
```

If the two sets match — delegation is live. Skip to the "Verify" section below.
If they differ, proceed with remediation.

## Remediation — the actual delegation

### Step 1 — grab the four Route53 nameservers

```bash
aws cloudformation describe-stacks \
  --stack-name DnsStack \
  --region eu-west-1 \
  --query 'Stacks[0].Outputs[?OutputKey==`NameServers`].OutputValue' \
  --output text | tr ',' '\n'
```

You'll get output like:

```text
ns-123.awsdns-15.com
ns-456.awsdns-57.net
ns-789.awsdns-11.org
ns-1024.awsdns-64.co.uk
```

Copy these — you'll paste each into Namecheap in Step 3.

### Step 2 — open Namecheap Advanced DNS for the apex

1. Log into <https://ap.www.namecheap.com/> (account `kaycee90`).
2. **Domain List** → find `seniormankelz.dev` → **Manage**.
3. Top tabs → **Advanced DNS**.
4. Scroll to the **Host Records** table.

### Step 3 — add four NS records for the `idp` label

If four older NS records for `idp` are there (from an earlier zone), replace them in the same edit: remove the old four, add the new four, save once.

For each of the 4 nameservers from Step 1:

| Type | Host | Value | TTL |
|---|---|---|---|
| `NS Record` | `idp` | `ns-123.awsdns-15.com` | Automatic |
| `NS Record` | `idp` | `ns-456.awsdns-57.net` | Automatic |
| `NS Record` | `idp` | `ns-789.awsdns-11.org` | Automatic |
| `NS Record` | `idp` | `ns-1024.awsdns-64.co.uk` | Automatic |

**Do NOT** touch any existing records with Host `@` or any other host — those belong to Zoho Mail and the apex. Adding NS records at the `idp` label is a pure add; nothing else changes.

Click the **green checkmark** to save. Namecheap accepts the change immediately.

### Step 4 — wait for DNS propagation

Route53 responds instantly. Namecheap's edge and every downstream resolver in the world need to pick up the new records. Typical time: **5–60 minutes.** Worst-case: **~4 hours** (TTL at intermediate resolvers).

## Verify

```bash
# Should return the 4 AWS nameservers, not Namecheap BasicDNS
dig NS idp.seniormankelz.dev +short

# Should return NOERROR with an NS answer section
dig NS idp.seniormankelz.dev +noall +answer

# Sanity — from a public DNS resolver (Google's), same result
dig @8.8.8.8 NS idp.seniormankelz.dev +short
```

All three should return the four `ns-*.awsdns-*` records within an hour.

## Root cause preservation

If this runbook was triggered because delegation *broke*, capture in an incident log:

- Timestamps of when it worked / when it stopped.
- Diff of `dig NS` outputs before/after.
- Any Namecheap Advanced DNS changes visible in Namecheap's change history.
- Any `cdk deploy` / `cdk destroy` events on `DnsStack` around the failure window.

## Prevention

- **Add the NS records only after the zone exists** on those nameservers. Records for nameservers that never held our zone are unprotected: someone else could get a zone for our name onto one of them.
- **Leave the NS records in place between sessions.** When a zone is deleted and its NS records stay, Route53 refuses to give those nameservers to a new zone with our name. Removing the records ends that protection. (Before ADR-0039 this runbook said the opposite.)
- Between sessions the name does not resolve (`SERVFAIL`). That is expected: there is no zone.
- **Never delete `DnsDelegationStack` while the NS records are at Namecheap.** Remove the records first. The stack has termination protection for this reason.
- If a new zone ever comes back with different nameservers, the delegation set was not used. Stop and check `DnsStack` before touching Namecheap.
- Consider adding a Namecheap DNS API integration in a future stack (Phase 10 stretch) so this becomes fully automated.

## References

- [ADR-0012 — Subdomain delegation for idp.seniormankelz.dev](../adr/0012-subdomain-delegation-for-idp.md)
- [ADR-0039 — Fixed nameservers through a reusable delegation set](../adr/0039-fixed-nameservers-via-reusable-delegation-set.md)
- [AWS docs — Protection from dangling delegation records](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/protection-from-dangling-dns.html)
- [`memory/dns-setup`](../../.claude/projects/-Users-kaycee-Project-internal-developer-platform/memory/dns_setup.md) — background context.
- [AWS docs — Testing DNS with dig](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-configuring.html)
