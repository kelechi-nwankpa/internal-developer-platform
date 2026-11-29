import { CfnOutput, Fn, Stack, StackProps } from 'aws-cdk-lib';
import { CfnDelegationSet } from 'aws-cdk-lib/aws-route53';
import { Construct } from 'constructs';

/**
 * A reserved set of four Route53 nameserver names (ADR-0039).
 *
 * WHY this exists: every new hosted zone normally gets four nameservers
 * picked at random. Our zone is deleted after each session, so each
 * session would get four new names, and the owner would have to paste
 * them into Namecheap and wait for them to spread while the cluster
 * bills. A "reusable delegation set" reserves four names; a zone created
 * on it always gets those four. Namecheap is then set once.
 *
 * WHY its own stack: it must survive the teardown that deletes the zone.
 * So this stack is NOT in the Makefile's WORKLOAD_STACKS and NOT in the
 * teardown timer's groups, and the audit keeps it (approved by the owner
 * on 2026-11-29). It holds no records and no zone.
 *
 * Termination protection is on: deleting this stack by accident would
 * give up the four names, and Namecheap would then point at nameservers
 * we no longer hold.
 *
 * SAFETY RULE (see the ADR): the four names go into Namecheap only
 * AFTER a zone has been created on them, and are not removed between
 * sessions.
 */
export class DnsDelegationStack extends Stack {
  /** Passed to DnsStack, which creates the zone on these nameservers. */
  public readonly delegationSetId: string;

  constructor(scope: Construct, id: string, props: StackProps) {
    super(scope, id, { terminationProtection: true, ...props });

    // No L2 construct exists for this resource, and it takes no
    // properties: Route53 picks the four names.
    const set = new CfnDelegationSet(this, 'DelegationSet');
    this.delegationSetId = set.attrId;

    new CfnOutput(this, 'DelegationSetId', {
      value: set.attrId,
      description: 'Id of the reusable delegation set the project zone is created on',
    });

    new CfnOutput(this, 'NameServers', {
      value: Fn.join(',', set.attrNameServers),
      description:
        'The four fixed nameservers. Set once at Namecheap as NS records for the `idp` label, ' +
        'only after the zone exists. See docs/runbooks/dns-delegation.md.',
    });
  }
}
