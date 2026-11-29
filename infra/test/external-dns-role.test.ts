import * as cdk from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as kms from 'aws-cdk-lib/aws-kms';
import * as route53 from 'aws-cdk-lib/aws-route53';
import { ClusterStack } from '../lib/cluster-stack';

/**
 * Tests for external-dns's IAM role (ADR-0040).
 *
 * This role may move hostnames, which is its job. What these tests pin
 * is the fence around that: one zone, three record types, names below
 * the zone only, and never a certificate challenge name. The policy is
 * pinned in full.
 */

const ACCOUNT = '123456789012';
const REGION = 'eu-west-1';
const ZONE = 'idp.example.com';

type Statement = {
  Sid: string;
  Effect: string;
  Action: string | string[];
  Resource: unknown;
  Condition?: Record<string, Record<string, unknown>>;
};

/** Turns CloudFormation intrinsics into readable text. */
function flat(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(flat);
  if (v === null || typeof v !== 'object') return v;
  const o = v as Record<string, unknown>;
  const keys = Object.keys(o);
  if (keys.length === 1) {
    const [k] = keys;
    if (k === 'Ref') return o[k] === 'AWS::Partition' ? '<partition>' : `<ref:${String(o[k])}>`;
    if (k === 'Fn::Join') {
      const [sep, parts] = o[k] as [string, unknown[]];
      return (flat(parts) as unknown[]).join(sep);
    }
    if (k === 'Fn::ImportValue') return /HarnessZone/.test(JSON.stringify(o[k])) ? '<project-zone-id>' : '<import>';
    if (k === 'Fn::GetAtt') return `<attr:${(o[k] as string[]).join('.')}>`;
    if (k === 'Fn::Select' || k === 'Fn::Split') return '<oidc-issuer>';
  }
  return Object.fromEntries(keys.map((k) => [k, flat(o[k])]));
}

function synth(zoneName = ZONE) {
  const app = new cdk.App();
  const scaffold = new cdk.Stack(app, 'ScaffoldStack', { env: { account: ACCOUNT, region: REGION } });
  const vpc = new ec2.Vpc(scaffold, 'HarnessVpc', {
    maxAzs: 3,
    natGateways: 1,
    subnetConfiguration: [
      { name: 'pub', subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24 },
      { name: 'p', subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS, cidrMask: 20 },
    ],
  });
  const stack = new ClusterStack(app, 'TestClusterStack', {
    env: { account: ACCOUNT, region: REGION },
    vpc,
    eksSecretsKey: new kms.Key(scaffold, 'HarnessKey'),
    hostedZone: new route53.PublicHostedZone(scaffold, 'HarnessZone', { zoneName }),
    zoneName,
  });
  const template = Template.fromStack(stack);

  const roles = template.findResources('AWS::IAM::Role', {
    Properties: { Description: cdk.assertions.Match.stringLikeRegexp('^external-dns ') },
  });
  const [roleId] = Object.keys(roles);
  const policies = Object.values(template.findResources('AWS::IAM::Policy')).filter((p) =>
    JSON.stringify(p.Properties.Roles).includes(roleId));

  return {
    template,
    roleCount: Object.keys(roles).length,
    role: roles[roleId],
    policyCount: policies.length,
    statements: flat(policies[0].Properties.PolicyDocument.Statement) as Statement[],
  };
}

const ZONE_ARN = 'arn:<partition>:route53:::hostedzone/<project-zone-id>';

describe('ExternalDnsRole', () => {
  let t: ReturnType<typeof synth>;
  beforeAll(() => {
    t = synth();
  });
  const bySid = (sid: string) => t.statements.find((s) => s.Sid === sid) as Statement;

  test('there is one role with one inline policy and no managed policies', () => {
    expect(t.roleCount).toBe(1);
    expect(t.policyCount).toBe(1);
    expect(t.role.Properties.ManagedPolicyArns).toBeUndefined();
  });

  test('the role has no fixed name (a fixed idp- name would match the teardown sweep)', () => {
    expect(t.role.Properties.RoleName).toBeUndefined();
  });

  test('only the external-dns ServiceAccount can assume it', () => {
    const trust = t.role.Properties.AssumeRolePolicyDocument.Statement;
    expect(trust).toHaveLength(1);
    expect(trust[0].Action).toBe('sts:AssumeRoleWithWebIdentity');
    expect(Object.keys(trust[0].Condition)).toEqual(['StringEquals']);
    const [jsonId] = trust[0].Condition.StringEquals['Fn::GetAtt'] as string[];
    const json = t.template.findResources('Custom::AWSCDKCfnJson');
    expect(JSON.parse(flat(json[jsonId].Properties.Value) as string)).toEqual({
      '<oidc-issuer>:aud': 'sts.amazonaws.com',
      '<oidc-issuer>:sub': 'system:serviceaccount:external-dns:external-dns',
    });
  });

  test('the policy is exactly these four statements', () => {
    expect(t.statements.map((s) => `${s.Effect} ${s.Sid}`).sort()).toEqual([
      'Allow ListZones',
      'Allow ReadProjectZone',
      'Allow WriteHostnameRecords',
      'Deny NeverCertificateChallenges',
    ]);
  });

  test('the only allowed write action is ChangeResourceRecordSets', () => {
    const allowed = t.statements
      .filter((s) => s.Effect === 'Allow')
      .flatMap((s) => ([] as string[]).concat(s.Action))
      .sort();
    expect(allowed).toEqual([
      'route53:ChangeResourceRecordSets',
      'route53:ListHostedZones',
      'route53:ListResourceRecordSets',
      'route53:ListTagsForResources',
    ]);
  });

  test('the write is limited to the project zone, three record types and names below the zone', () => {
    expect(bySid('WriteHostnameRecords')).toEqual({
      Sid: 'WriteHostnameRecords',
      Effect: 'Allow',
      Action: 'route53:ChangeResourceRecordSets',
      Resource: ZONE_ARN,
      Condition: {
        'ForAllValues:StringEquals': { 'route53:ChangeResourceRecordSetsRecordTypes': ['A', 'AAAA', 'TXT'] },
        'ForAllValues:StringLike': { 'route53:ChangeResourceRecordSetsNormalizedRecordNames': [`*.${ZONE}`] },
      },
    });
  });

  test("the zone's own name is not writable (its NS and SOA records stay out of reach)", () => {
    const names = bySid('WriteHostnameRecords').Condition!['ForAllValues:StringLike'][
      'route53:ChangeResourceRecordSetsNormalizedRecordNames'
    ] as string[];
    expect(names).toEqual([`*.${ZONE}`]);
    expect(names.every((n) => n.startsWith('*.'))).toBe(true);
  });

  test('certificate challenge names are denied, whatever else the request holds', () => {
    expect(bySid('NeverCertificateChallenges')).toEqual({
      Sid: 'NeverCertificateChallenges',
      Effect: 'Deny',
      Action: 'route53:ChangeResourceRecordSets',
      Resource: ZONE_ARN,
      Condition: {
        'ForAnyValue:StringLike': {
          'route53:ChangeResourceRecordSetsNormalizedRecordNames': [
            `_acme-challenge.${ZONE}`,
            `_acme-challenge.*.${ZONE}`,
          ],
        },
      },
    });
  });

  test("the denied names are exactly the names cert-manager's role may write", () => {
    const cm = Object.values(t.template.findResources('AWS::IAM::Policy'))
      .flatMap((p) => flat(p.Properties.PolicyDocument.Statement) as Statement[])
      .find((s) => s.Sid === 'WriteAcmeChallengeRecords') as Statement;
    const key = 'route53:ChangeResourceRecordSetsNormalizedRecordNames';
    expect(bySid('NeverCertificateChallenges').Condition!['ForAnyValue:StringLike'][key]).toEqual(
      cm.Condition!['ForAllValues:StringLike'][key],
    );
  });

  test('reading is limited to the project zone', () => {
    expect(bySid('ReadProjectZone')).toEqual({
      Sid: 'ReadProjectZone',
      Effect: 'Allow',
      Action: ['route53:ListResourceRecordSets', 'route53:ListTagsForResources'],
      Resource: ZONE_ARN,
    });
  });

  test('the one statement with a wildcard resource is read-only, one action', () => {
    expect(bySid('ListZones')).toEqual({
      Sid: 'ListZones',
      Effect: 'Allow',
      Action: 'route53:ListHostedZones',
      Resource: '*',
    });
    const wild = t.statements.filter((s) => JSON.stringify(s.Resource).includes('*'));
    expect(wild.map((s) => s.Sid)).toEqual(['ListZones']);
  });

  test('the role ARN is a stack output for the bootstrap to read', () => {
    t.template.hasOutput('ExternalDnsRoleArn', {});
  });

  test('another zone name changes every name pattern with it', () => {
    const other = synth('other.example.org');
    const text = JSON.stringify(other.statements);
    expect(text).toContain('*.other.example.org');
    expect(text).toContain('_acme-challenge.other.example.org');
    expect(text).not.toContain(ZONE);
  });
});
