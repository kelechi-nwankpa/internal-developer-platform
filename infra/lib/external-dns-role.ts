import { CfnJson } from 'aws-cdk-lib';
import { ICluster } from 'aws-cdk-lib/aws-eks';
import { Effect, FederatedPrincipal, PolicyStatement, Role } from 'aws-cdk-lib/aws-iam';
import { IHostedZone } from 'aws-cdk-lib/aws-route53';
import { NagSuppressions } from 'cdk-nag';
import { Construct } from 'constructs';
import { ACME_CHALLENGE_LABEL } from './cert-manager-role';

/**
 * Where external-dns runs in the cluster. The role below can be used by
 * this one ServiceAccount and nothing else, so the Helm install
 * (platform/) must use exactly these two names.
 */
export const EXTERNAL_DNS_NAMESPACE = 'external-dns';
export const EXTERNAL_DNS_SERVICE_ACCOUNT = 'external-dns';

/**
 * The record types external-dns may write.
 *  - A and AAAA: a hostname pointing at the load balancer (Route53
 *    "alias" records; external-dns writes both by default).
 *  - TXT: external-dns's own notes on which records it created, so it
 *    never changes a record it does not own.
 * Not CNAME: on Route53 a load balancer is reached with an alias, not a
 * CNAME. Not NS, MX or anything else.
 */
export const EXTERNAL_DNS_RECORD_TYPES = ['A', 'AAAA', 'TXT'];

export interface ExternalDnsRoleProps {
  /** The cluster whose OIDC provider signs the ServiceAccount's token. */
  readonly cluster: ICluster;

  /** The project's public DNS zone. Record changes are limited to it. */
  readonly hostedZone: IHostedZone;

  /** The zone's name as plain text, without a trailing dot. */
  readonly zoneName: string;
}

/**
 * IAM role for external-dns (ADR-0040).
 *
 * external-dns gives every service its hostname: it reads the routes in
 * the cluster and writes `<service>.<zone>` into Route53, pointing at
 * the load balancer. Pointing hostnames somewhere is its whole job, so
 * unlike cert-manager's role this one CAN move a hostname. What it is
 * limited to:
 *
 *  - one zone: this project's, by its exact ARN;
 *  - names below the zone (`<anything>.<zone>`), never the zone's own
 *    name, so the zone's NS and SOA records are out of reach;
 *  - three record types (see EXTERNAL_DNS_RECORD_TYPES);
 *  - never a certificate challenge name. Those belong to cert-manager's
 *    role (ADR-0038). An explicit Deny keeps the two roles from
 *    overlapping: this one moves hostnames, that one proves ownership
 *    to Let's Encrypt, and neither can do the other's job.
 *
 * external-dns's documented policy allows every record in every zone of
 * the account; this one is narrower.
 */
export class ExternalDnsRole extends Construct {
  public readonly role: Role;

  constructor(scope: Construct, id: string, props: ExternalDnsRoleProps) {
    super(scope, id);

    const provider = props.cluster.openIdConnectProvider;
    const issuer = provider.openIdConnectProviderIssuer;

    // The issuer URL is part of the condition keys and only known at
    // deploy time; CfnJson builds the object then.
    const trustConditions = new CfnJson(this, 'TrustConditions', {
      value: {
        [`${issuer}:aud`]: 'sts.amazonaws.com',
        [`${issuer}:sub`]: `system:serviceaccount:${EXTERNAL_DNS_NAMESPACE}:${EXTERNAL_DNS_SERVICE_ACCOUNT}`,
      },
    });

    this.role = new Role(this, 'Role', {
      description: `external-dns hostname records in ${props.zoneName} (ADR-0040)`,
      assumedBy: new FederatedPrincipal(
        provider.openIdConnectProviderArn,
        { StringEquals: trustConditions },
        'sts:AssumeRoleWithWebIdentity',
      ),
    });

    const zone = props.hostedZone.hostedZoneArn;
    const challengeNames = [
      `${ACME_CHALLENGE_LABEL}.${props.zoneName}`,
      `${ACME_CHALLENGE_LABEL}.*.${props.zoneName}`,
    ];

    // external-dns lists the account's zones and keeps the ones that
    // match its domain filter. AWS accepts no resource for this call.
    // Read-only: it returns zone names and ids.
    this.role.addToPolicy(
      new PolicyStatement({
        sid: 'ListZones',
        effect: Effect.ALLOW,
        actions: ['route53:ListHostedZones'],
        resources: ['*'],
      }),
    );

    // Reading the zone: its records, and its tags (external-dns's
    // documented policy asks for both).
    this.role.addToPolicy(
      new PolicyStatement({
        sid: 'ReadProjectZone',
        effect: Effect.ALLOW,
        actions: ['route53:ListResourceRecordSets', 'route53:ListTagsForResources'],
        resources: [zone],
      }),
    );

    // The write. Route53 normalises names before comparing: lower case,
    // no trailing dot. ForAllValues: one request can change several
    // records, and every one of them must match.
    this.role.addToPolicy(
      new PolicyStatement({
        sid: 'WriteHostnameRecords',
        effect: Effect.ALLOW,
        actions: ['route53:ChangeResourceRecordSets'],
        resources: [zone],
        conditions: {
          'ForAllValues:StringEquals': {
            'route53:ChangeResourceRecordSetsRecordTypes': EXTERNAL_DNS_RECORD_TYPES,
          },
          'ForAllValues:StringLike': {
            'route53:ChangeResourceRecordSetsNormalizedRecordNames': [`*.${props.zoneName}`],
          },
        },
      }),
    );

    // `*.<zone>` above also matches `_acme-challenge.<zone>`, and TXT is
    // allowed. Without this Deny a stolen external-dns token could write
    // a challenge record and get a wildcard certificate. ForAnyValue: a
    // request is refused if even one of its records is a challenge name.
    this.role.addToPolicy(
      new PolicyStatement({
        sid: 'NeverCertificateChallenges',
        effect: Effect.DENY,
        actions: ['route53:ChangeResourceRecordSets'],
        resources: [zone],
        conditions: {
          'ForAnyValue:StringLike': {
            'route53:ChangeResourceRecordSetsNormalizedRecordNames': challengeNames,
          },
        },
      }),
    );

    // -----------------------------------------------------------------
    // cdk-nag: ONE approved exception (ADR-0013 policy, ADR-0040).
    // `appliesTo` limits it to the exact string `Resource::*` on this
    // role. Any other wildcard here, for example `hostedzone/*`, is
    // still an error.
    // -----------------------------------------------------------------
    NagSuppressions.addResourceSuppressions(
      this.role,
      [
        {
          id: 'AwsSolutions-IAM5',
          reason:
            'route53:ListHostedZones is read-only and AWS supports no resource-level ' +
            'permission for it, so "*" is the only valid form. external-dns lists the zones ' +
            'and keeps the one matching its domain filter. Approved 2026-11-29.',
          appliesTo: ['Resource::*'],
        },
      ],
      true,
    );
  }
}
