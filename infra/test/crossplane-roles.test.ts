import * as fs from 'fs';
import * as path from 'path';
import * as cdk from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as kms from 'aws-cdk-lib/aws-kms';
import * as route53 from 'aws-cdk-lib/aws-route53';
import { ClusterStack } from '../lib/cluster-stack';
import {
  CROSSPLANE_IAM_SERVICE_ACCOUNT,
  CROSSPLANE_NAMESPACE,
  CROSSPLANE_S3_SERVICE_ACCOUNT,
} from '../lib/crossplane-roles';
import { IamStack } from '../lib/iam-stack';
import { WORKLOAD_BOUNDARY_NAME, WORKLOAD_NAME_PREFIX } from '../lib/workload-boundary';

/**
 * Tests for Crossplane's IAM on AWS (ADR-0041): the boundary (IamStack)
 * and the two provider roles (ClusterStack).
 *
 * These roles can create IAM roles, which is the most dangerous thing
 * in the platform. The tests pin both policies in full, and the three
 * things that keep "create a role" from meaning "create an
 * administrator": the name prefix, the boundary condition, and the
 * boundary's own name being out of the providers' reach. They also pin
 * WHERE the boundary lives: a boundary in ClusterStack cannot be deleted
 * while Crossplane-made roles exist, and failed the first teardown
 * (2026-12-03).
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

function synth() {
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
    hostedZone: new route53.PublicHostedZone(scaffold, 'HarnessZone', { zoneName: ZONE }),
    zoneName: ZONE,
  });
  // Both stacks before the first Template.fromStack: that call
  // synthesizes the app, and nothing may be added afterwards.
  const iamStack = new IamStack(app, 'TestIamStack', {
    env: { account: ACCOUNT, region: REGION },
    githubOrg: 'example',
    githubRepo: 'example',
  });
  const template = Template.fromStack(stack);
  const iamTemplate = Template.fromStack(iamStack);

  const roleFor = (serviceAccount: string) => {
    const roles = template.findResources('AWS::IAM::Role', {
      Properties: { Description: cdk.assertions.Match.stringLikeRegexp(`^crossplane ${serviceAccount}:`) },
    });
    const [roleId] = Object.keys(roles);
    const policies = Object.values(template.findResources('AWS::IAM::Policy')).filter((p) =>
      JSON.stringify(p.Properties.Roles).includes(roleId));
    return {
      roleCount: Object.keys(roles).length,
      role: roles[roleId],
      policyCount: policies.length,
      statements: flat(policies[0].Properties.PolicyDocument.Statement) as Statement[],
    };
  };
  const boundaries = iamTemplate.findResources('AWS::IAM::ManagedPolicy', {
    Properties: { ManagedPolicyName: WORKLOAD_BOUNDARY_NAME },
  });
  const [boundaryId] = Object.keys(boundaries);

  return {
    template,
    s3: roleFor(CROSSPLANE_S3_SERVICE_ACCOUNT),
    iam: roleFor(CROSSPLANE_IAM_SERVICE_ACCOUNT),
    boundaryCount: Object.keys(boundaries).length,
    managedPoliciesInClusterStack: Object.keys(template.findResources('AWS::IAM::ManagedPolicy')).length,
    boundary: boundaries[boundaryId],
    boundaryStatements: flat(boundaries[boundaryId].Properties.PolicyDocument.Statement) as Statement[],
  };
}

const BUCKETS = 'arn:<partition>:s3:::idp-*';
const OBJECTS = 'arn:<partition>:s3:::idp-*/*';
const ROLES = `arn:<partition>:iam::${ACCOUNT}:role/idp-*`;
const POLICIES = `arn:<partition>:iam::${ACCOUNT}:policy/idp-*`;
const actionsOf = (statements: Statement[]) => statements.flatMap((s) => [s.Action].flat());

describe('CrossplaneRoles', () => {
  let t: ReturnType<typeof synth>;
  // The roles name the boundary by its ARN: it is in another stack.
  const HAS_BOUNDARY = {
    'iam:PermissionsBoundary': `arn:<partition>:iam::${ACCOUNT}:policy/${WORKLOAD_BOUNDARY_NAME}`,
  };
  beforeAll(() => {
    t = synth();
  });

  describe('the boundary', () => {
    test('there is exactly one, with the name the Composition uses', () => {
      expect(t.boundaryCount).toBe(1);
      expect(WORKLOAD_BOUNDARY_NAME).toBe('workload-boundary-idp');
    });

    test('it is in IamStack, not in ClusterStack', () => {
      // AWS refuses to delete a policy in use as a boundary. The roles
      // using it are removed by the teardown sweep, AFTER ClusterStack
      // is destroyed, so the boundary must not be part of ClusterStack.
      expect(t.managedPoliciesInClusterStack).toBe(0);
    });

    test('its name is outside the prefix the IAM provider may change', () => {
      expect(WORKLOAD_BOUNDARY_NAME.startsWith(WORKLOAD_NAME_PREFIX)).toBe(false);
    });

    test('it is attached to nothing', () => {
      expect(t.boundary.Properties.Roles).toBeUndefined();
      expect(t.boundary.Properties.Users).toBeUndefined();
      expect(t.boundary.Properties.Groups).toBeUndefined();
    });

    test('it allows objects in idp- buckets and nothing else', () => {
      expect(t.boundaryStatements).toEqual([
        { Sid: 'ListWorkloadBuckets', Effect: 'Allow', Action: ['s3:ListBucket', 's3:GetBucketLocation'], Resource: BUCKETS },
        {
          Sid: 'ReadWriteWorkloadObjects',
          Effect: 'Allow',
          Action: ['s3:GetObject', 's3:PutObject', 's3:DeleteObject'],
          Resource: OBJECTS,
        },
      ]);
    });

    test('it covers everything the Composition grants a service', () => {
      // The Composition's policy for a service; a role gets only what
      // BOTH its policy and the boundary allow, so anything missing
      // from the boundary would silently not work.
      const composition = fs.readFileSync(
        path.join(__dirname, '..', '..', 'platform', 'crossplane', 'composition-objectbucket-s3.yaml'),
        'utf8',
      );
      const granted = [...composition.matchAll(/"Action": \[([^\]]+)\]/g)].flatMap((m) =>
        [...m[1].matchAll(/"(s3:[A-Za-z]+)"/g)].map((a) => a[1]));
      expect(granted.length).toBeGreaterThan(0);
      expect(actionsOf(t.boundaryStatements)).toEqual(expect.arrayContaining(granted));
      expect(composition).toContain(`policy/${WORKLOAD_BOUNDARY_NAME}`);
    });
  });

  describe.each([
    ['s3', CROSSPLANE_S3_SERVICE_ACCOUNT],
    ['iam', CROSSPLANE_IAM_SERVICE_ACCOUNT],
  ] as const)('the %s provider role', (key, serviceAccount) => {
    test('is one role with one inline policy and no managed policies', () => {
      expect(t[key].roleCount).toBe(1);
      expect(t[key].policyCount).toBe(1);
      expect(t[key].role.Properties.ManagedPolicyArns).toBeUndefined();
    });

    test('has no fixed name (an idp- name would put it inside its own reach)', () => {
      expect(t[key].role.Properties.RoleName).toBeUndefined();
    });

    test('can be assumed only by its own ServiceAccount', () => {
      const trust = t[key].role.Properties.AssumeRolePolicyDocument.Statement;
      expect(trust).toHaveLength(1);
      expect(trust[0].Action).toBe('sts:AssumeRoleWithWebIdentity');
      expect(Object.keys(trust[0].Condition)).toEqual(['StringEquals']);
      const conditionsId = trust[0].Condition.StringEquals['Fn::GetAtt'][0];
      const value = flat(t.template.toJSON().Resources[conditionsId].Properties.Value) as string;
      expect(JSON.parse(value)).toEqual({
        '<oidc-issuer>:aud': 'sts.amazonaws.com',
        '<oidc-issuer>:sub': `system:serviceaccount:${CROSSPLANE_NAMESPACE}:${serviceAccount}`,
      });
    });

    test('only allows, and every resource is an idp- name pattern', () => {
      for (const s of t[key].statements) {
        expect(s.Effect).toBe('Allow');
        expect([BUCKETS, ROLES, POLICIES]).toContain(s.Resource);
      }
    });
  });

  describe('the s3 provider role', () => {
    test('the policy, in full', () => {
      expect(t.s3.statements).toEqual([
        {
          Sid: 'ReadBucketSettings',
          Effect: 'Allow',
          Action: [
            's3:ListBucket',
            's3:GetBucketPolicy',
            's3:GetBucketAcl',
            's3:GetBucketCORS',
            's3:GetBucketWebsite',
            's3:GetBucketVersioning',
            's3:GetAccelerateConfiguration',
            's3:GetBucketRequestPayment',
            's3:GetBucketLogging',
            's3:GetLifecycleConfiguration',
            's3:GetReplicationConfiguration',
            's3:GetEncryptionConfiguration',
            's3:GetBucketObjectLockConfiguration',
            's3:GetBucketPublicAccessBlock',
            's3:ListTagsForResource',
            's3:GetBucketTagging',
          ],
          Resource: BUCKETS,
        },
        {
          Sid: 'ManageBuckets',
          Effect: 'Allow',
          Action: [
            's3:CreateBucket',
            's3:DeleteBucket',
            's3:TagResource',
            's3:UntagResource',
            's3:PutBucketTagging',
            's3:PutBucketPublicAccessBlock',
            's3:PutBucketVersioning',
            's3:PutEncryptionConfiguration',
          ],
          Resource: BUCKETS,
        },
      ]);
    });

    test('cannot touch objects, bucket policies or ACLs, and has no IAM rights', () => {
      const actions = actionsOf(t.s3.statements);
      expect(actions.filter((a) => /Object(?!Lock)/.test(a))).toEqual([]);
      expect(actions).not.toContain('s3:PutBucketPolicy');
      expect(actions).not.toContain('s3:PutBucketAcl');
      expect(actions.filter((a) => !a.startsWith('s3:'))).toEqual([]);
      expect(actions.filter((a) => a.includes('*'))).toEqual([]);
    });
  });

  describe('the iam provider role', () => {
    test('the policy, in full', () => {
      expect(t.iam.statements).toEqual([
        {
          Sid: 'ReadWorkloadRoles',
          Effect: 'Allow',
          Action: [
            'iam:GetRole',
            'iam:ListRolePolicies',
            'iam:ListAttachedRolePolicies',
            'iam:ListInstanceProfilesForRole',
            'iam:ListRoleTags',
          ],
          Resource: ROLES,
        },
        {
          Sid: 'CreateRolesOnlyWithBoundary',
          Effect: 'Allow',
          Action: 'iam:CreateRole',
          Resource: ROLES,
          Condition: { StringEquals: HAS_BOUNDARY },
        },
        {
          Sid: 'ChangeOnlyRolesWithBoundary',
          Effect: 'Allow',
          Action: ['iam:UpdateAssumeRolePolicy', 'iam:UpdateRoleDescription', 'iam:DeleteRole'],
          Resource: ROLES,
          Condition: { StringEquals: HAS_BOUNDARY },
        },
        {
          Sid: 'AttachOnlyWorkloadPolicies',
          Effect: 'Allow',
          Action: ['iam:AttachRolePolicy', 'iam:DetachRolePolicy'],
          Resource: ROLES,
          Condition: { StringEquals: HAS_BOUNDARY, ArnLike: { 'iam:PolicyARN': POLICIES } },
        },
        { Sid: 'TagWorkloadRoles', Effect: 'Allow', Action: ['iam:TagRole', 'iam:UntagRole'], Resource: ROLES },
        {
          Sid: 'ManageWorkloadPolicies',
          Effect: 'Allow',
          Action: [
            'iam:GetPolicy',
            'iam:GetPolicyVersion',
            'iam:ListPolicyVersions',
            'iam:ListPolicyTags',
            'iam:CreatePolicy',
            'iam:CreatePolicyVersion',
            'iam:DeletePolicyVersion',
            'iam:DeletePolicy',
            'iam:TagPolicy',
            'iam:UntagPolicy',
          ],
          Resource: POLICIES,
        },
      ]);
    });

    test('every action that gives or changes access needs the boundary on the role', () => {
      const powerful = [
        'iam:CreateRole',
        'iam:UpdateAssumeRolePolicy',
        'iam:DeleteRole',
        'iam:AttachRolePolicy',
        'iam:DetachRolePolicy',
      ];
      for (const action of powerful) {
        const holders = t.iam.statements.filter((s) => [s.Action].flat().includes(action));
        expect(holders).toHaveLength(1);
        expect(holders[0].Condition?.StringEquals).toEqual(HAS_BOUNDARY);
      }
    });

    test('cannot set or remove a boundary, write inline policies, pass roles or touch users', () => {
      const actions = actionsOf(t.iam.statements);
      for (const forbidden of [
        'iam:PutRolePermissionsBoundary',
        'iam:DeleteRolePermissionsBoundary',
        'iam:PutRolePolicy',
        'iam:PassRole',
        'iam:CreateUser',
        'iam:CreateAccessKey',
        'iam:SetDefaultPolicyVersion',
      ]) {
        expect(actions).not.toContain(forbidden);
      }
      expect(actions.filter((a) => !a.startsWith('iam:'))).toEqual([]);
      expect(actions.filter((a) => a.includes('*'))).toEqual([]);
    });

    test('the boundary policy itself is not a policy it can change', () => {
      // policy/idp-* must not match policy/workload-boundary-idp.
      const pattern = new RegExp(`^${POLICIES.replace(/[.<>]/g, '\\$&').replace('*', '.*')}$`);
      expect(pattern.test(`arn:<partition>:iam::${ACCOUNT}:policy/idp-anything`)).toBe(true);
      expect(pattern.test(`arn:<partition>:iam::${ACCOUNT}:policy/${WORKLOAD_BOUNDARY_NAME}`)).toBe(false);
    });
  });

  test('both role ARNs are stack outputs for the bootstrap to read', () => {
    t.template.hasOutput('CrossplaneS3ProviderRoleArn', {});
    t.template.hasOutput('CrossplaneIamProviderRoleArn', {});
  });
});
