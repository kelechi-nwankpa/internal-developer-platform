import { CfnJson, Stack } from 'aws-cdk-lib';
import { ICluster } from 'aws-cdk-lib/aws-eks';
import { Effect, FederatedPrincipal, ManagedPolicy, PolicyStatement, Role } from 'aws-cdk-lib/aws-iam';
import { NagSuppressions } from 'cdk-nag';
import { Construct } from 'constructs';

/**
 * Where the Crossplane AWS providers run. Each provider pod gets its own
 * ServiceAccount with a FIXED name (by default Crossplane adds a random
 * suffix, which a trust policy cannot name). The install (platform/)
 * must use exactly these names.
 */
export const CROSSPLANE_NAMESPACE = 'crossplane-system';
export const CROSSPLANE_S3_SERVICE_ACCOUNT = 'provider-aws-s3';
export const CROSSPLANE_IAM_SERVICE_ACCOUNT = 'provider-aws-iam';

/**
 * Every bucket, policy and role the S3 Composition creates starts with
 * this (platform/crossplane/composition-objectbucket-s3.yaml). The
 * providers can touch nothing else.
 */
export const WORKLOAD_NAME_PREFIX = 'idp-';

/**
 * The permissions boundary every Crossplane-made role must carry.
 * The name must NOT start with WORKLOAD_NAME_PREFIX: the IAM provider
 * may change `policy/idp-*`, and must not be able to change its own
 * ceiling. The Composition names the same policy.
 */
export const WORKLOAD_BOUNDARY_NAME = 'workload-boundary-idp';

export interface CrossplaneRolesProps {
  /** The cluster whose OIDC provider signs the ServiceAccounts' tokens. */
  readonly cluster: ICluster;
}

/**
 * IAM for Crossplane on AWS (ADR-0041): a boundary and two roles.
 *
 * A service asks for a bucket; Crossplane creates the bucket, an IAM
 * policy and an IAM role for the service (ADR-0034). So Crossplane must
 * be able to create roles, and whoever can create roles can normally
 * create an administrator. Three limits prevent that:
 *
 *  1. Names. Both providers may touch only things named `idp-…`.
 *  2. The boundary. A role may be created only if it carries the
 *     boundary below, and may be changed or deleted only while it does.
 *     The boundary is a ceiling: such a role can read and write objects
 *     in `idp-` buckets and nothing else, whatever is attached to it.
 *  3. Two roles, not one. The S3 provider has no IAM rights and the IAM
 *     provider has no S3 rights.
 *
 * Neither provider can read or write the OBJECTS in a bucket. They
 * manage buckets, not their contents.
 *
 * The action lists were read from the providers' source (Terraform AWS
 * provider 6.34.0, as built into provider-upjet-aws v2.6.0), not
 * guessed: a read the provider makes on every reconcile fails the whole
 * resource if it is denied.
 */
export class CrossplaneRoles extends Construct {
  public readonly boundary: ManagedPolicy;
  public readonly s3Role: Role;
  public readonly iamRole: Role;

  constructor(scope: Construct, id: string, props: CrossplaneRolesProps) {
    super(scope, id);

    const stack = Stack.of(this);
    const buckets = `arn:${stack.partition}:s3:::${WORKLOAD_NAME_PREFIX}*`;
    const objects = `arn:${stack.partition}:s3:::${WORKLOAD_NAME_PREFIX}*/*`;
    const roles = `arn:${stack.partition}:iam::${stack.account}:role/${WORKLOAD_NAME_PREFIX}*`;
    const policies = `arn:${stack.partition}:iam::${stack.account}:policy/${WORKLOAD_NAME_PREFIX}*`;

    // -----------------------------------------------------------------
    // The boundary. Attached to nothing here; the Composition puts it on
    // every role it creates. It grants nothing by itself: a role gets
    // only what BOTH its own policy and this ceiling allow.
    // -----------------------------------------------------------------
    this.boundary = new ManagedPolicy(this, 'Boundary', {
      managedPolicyName: WORKLOAD_BOUNDARY_NAME,
      description: 'Ceiling for roles Crossplane creates: objects in idp- buckets only (ADR-0041)',
      statements: [
        new PolicyStatement({
          sid: 'ListWorkloadBuckets',
          effect: Effect.ALLOW,
          actions: ['s3:ListBucket', 's3:GetBucketLocation'],
          resources: [buckets],
        }),
        new PolicyStatement({
          sid: 'ReadWriteWorkloadObjects',
          effect: Effect.ALLOW,
          actions: ['s3:GetObject', 's3:PutObject', 's3:DeleteObject'],
          resources: [objects],
        }),
      ],
    });
    const hasBoundary = { 'iam:PermissionsBoundary': this.boundary.managedPolicyArn };

    this.s3Role = this.providerRole('S3', props.cluster, CROSSPLANE_S3_SERVICE_ACCOUNT, 'buckets');
    this.iamRole = this.providerRole('Iam', props.cluster, CROSSPLANE_IAM_SERVICE_ACCOUNT, 'roles and policies');

    // -----------------------------------------------------------------
    // S3 provider
    // -----------------------------------------------------------------

    // On every reconcile the provider reads all of a bucket's settings,
    // also the ones we never set (website, CORS, logging …). One denied
    // read fails the whole bucket. ListBucket here is the "does the
    // bucket exist" check; it does not list objects for anyone, because
    // nothing below grants s3:GetObject.
    this.s3Role.addToPolicy(
      new PolicyStatement({
        sid: 'ReadBucketSettings',
        effect: Effect.ALLOW,
        actions: [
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
        resources: [buckets],
      }),
    );

    // Create, tag, harden, delete. DeleteBucket works only on an empty
    // bucket, and the provider cannot empty one. Tags: the provider
    // uses the newer TagResource calls and falls back to
    // PutBucketTagging, so both are here.
    this.s3Role.addToPolicy(
      new PolicyStatement({
        sid: 'ManageBuckets',
        effect: Effect.ALLOW,
        actions: [
          's3:CreateBucket',
          's3:DeleteBucket',
          's3:TagResource',
          's3:UntagResource',
          's3:PutBucketTagging',
          's3:PutBucketPublicAccessBlock',
          's3:PutBucketVersioning',
          's3:PutEncryptionConfiguration',
        ],
        resources: [buckets],
      }),
    );

    // -----------------------------------------------------------------
    // IAM provider
    // -----------------------------------------------------------------

    // Reads. The provider reads a role before creating it, so these
    // must be allowed on names that do not exist yet.
    this.iamRole.addToPolicy(
      new PolicyStatement({
        sid: 'ReadWorkloadRoles',
        effect: Effect.ALLOW,
        actions: [
          'iam:GetRole',
          'iam:ListRolePolicies',
          'iam:ListAttachedRolePolicies',
          'iam:ListInstanceProfilesForRole',
          'iam:ListRoleTags',
        ],
        resources: [roles],
      }),
    );

    // THE statement that matters: a role can be created only with the
    // boundary on it. Without the condition this role could create an
    // administrator named `idp-anything`.
    this.iamRole.addToPolicy(
      new PolicyStatement({
        sid: 'CreateRolesOnlyWithBoundary',
        effect: Effect.ALLOW,
        actions: ['iam:CreateRole'],
        resources: [roles],
        conditions: { StringEquals: hasBoundary },
      }),
    );

    // Changing or deleting a role is allowed only while the role
    // carries the boundary. That keeps this role away from roles that
    // merely share the prefix, such as `idp-github-deploy` (IamStack),
    // which has no boundary. Not granted at all: setting or removing a
    // boundary on an existing role.
    this.iamRole.addToPolicy(
      new PolicyStatement({
        sid: 'ChangeOnlyRolesWithBoundary',
        effect: Effect.ALLOW,
        actions: ['iam:UpdateAssumeRolePolicy', 'iam:UpdateRoleDescription', 'iam:DeleteRole'],
        resources: [roles],
        conditions: { StringEquals: hasBoundary },
      }),
    );

    // Attaching: only an `idp-` policy, only to a role with the boundary.
    this.iamRole.addToPolicy(
      new PolicyStatement({
        sid: 'AttachOnlyWorkloadPolicies',
        effect: Effect.ALLOW,
        actions: ['iam:AttachRolePolicy', 'iam:DetachRolePolicy'],
        resources: [roles],
        conditions: {
          StringEquals: hasBoundary,
          ArnLike: { 'iam:PolicyARN': policies },
        },
      }),
    );

    // AWS has no boundary condition for tagging. Tags give no access.
    this.iamRole.addToPolicy(
      new PolicyStatement({
        sid: 'TagWorkloadRoles',
        effect: Effect.ALLOW,
        actions: ['iam:TagRole', 'iam:UntagRole'],
        resources: [roles],
      }),
    );

    // Policies named `idp-…`. The provider can write anything into one,
    // but can attach it only to a role under the boundary, so the
    // content can never take effect beyond the ceiling.
    this.iamRole.addToPolicy(
      new PolicyStatement({
        sid: 'ManageWorkloadPolicies',
        effect: Effect.ALLOW,
        actions: [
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
        resources: [policies],
      }),
    );

    // -----------------------------------------------------------------
    // cdk-nag: FIVE approved exceptions (ADR-0013 policy, ADR-0041),
    // approved by the owner on 2026-12-02. Each sits on one resource
    // and `appliesTo` limits it to one exact string, so any other
    // wildcard here (`role/*`, `s3:::*`, an action wildcard) is still
    // an error. The names cannot be exact: they are made per service,
    // when a service asks for a bucket. The `idp-` prefix is the limit.
    // -----------------------------------------------------------------
    const nagBuckets = `Resource::arn:<AWS::Partition>:s3:::${WORKLOAD_NAME_PREFIX}*`;
    const nagObjects = `Resource::arn:<AWS::Partition>:s3:::${WORKLOAD_NAME_PREFIX}*/*`;
    const nagRoles = `Resource::arn:<AWS::Partition>:iam::${stack.account}:role/${WORKLOAD_NAME_PREFIX}*`;
    const nagPolicies = `Resource::arn:<AWS::Partition>:iam::${stack.account}:policy/${WORKLOAD_NAME_PREFIX}*`;

    NagSuppressions.addResourceSuppressions(this.boundary, [
      {
        id: 'AwsSolutions-IAM5',
        reason:
          'The boundary is a ceiling for roles of services that do not exist yet, so bucket ' +
          'names cannot be listed. It is limited to buckets with the idp- prefix. Approved 2026-12-02.',
        appliesTo: [nagBuckets],
      },
      {
        id: 'AwsSolutions-IAM5',
        reason: 'Objects in idp- buckets; same reason as the bucket pattern. Approved 2026-12-02.',
        appliesTo: [nagObjects],
      },
    ]);
    NagSuppressions.addResourceSuppressions(
      this.s3Role,
      [
        {
          id: 'AwsSolutions-IAM5',
          reason:
            'Crossplane creates one bucket per service request; the names are not known in ' +
            'advance. Limited to buckets with the idp- prefix, and no object actions. Approved 2026-12-02.',
          appliesTo: [nagBuckets],
        },
      ],
      true,
    );
    NagSuppressions.addResourceSuppressions(
      this.iamRole,
      [
        {
          id: 'AwsSolutions-IAM5',
          reason:
            'Crossplane creates one role per service request. Limited to the idp- prefix, and ' +
            'create/change/delete/attach additionally require the permissions boundary. Approved 2026-12-02.',
          appliesTo: [nagRoles],
        },
        {
          id: 'AwsSolutions-IAM5',
          reason:
            'Crossplane creates one policy per service request. Limited to the idp- prefix; such ' +
            'a policy can only be attached to a role under the boundary. Approved 2026-12-02.',
          appliesTo: [nagPolicies],
        },
      ],
      true,
    );
  }

  /** A role one provider's ServiceAccount, and nothing else, can assume. */
  private providerRole(id: string, cluster: ICluster, serviceAccount: string, what: string): Role {
    const provider = cluster.openIdConnectProvider;
    const issuer = provider.openIdConnectProviderIssuer;

    // The issuer URL is part of the condition keys and only known at
    // deploy time; CfnJson builds the object then.
    const trustConditions = new CfnJson(this, `${id}TrustConditions`, {
      value: {
        [`${issuer}:aud`]: 'sts.amazonaws.com',
        [`${issuer}:sub`]: `system:serviceaccount:${CROSSPLANE_NAMESPACE}:${serviceAccount}`,
      },
    });

    // No roleName: CloudFormation picks one. A fixed `idp-` name would
    // put this role inside its own reach.
    return new Role(this, `${id}Role`, {
      description: `crossplane ${serviceAccount}: ${what} named ${WORKLOAD_NAME_PREFIX}* (ADR-0041)`,
      assumedBy: new FederatedPrincipal(
        provider.openIdConnectProviderArn,
        { StringEquals: trustConditions },
        'sts:AssumeRoleWithWebIdentity',
      ),
    });
  }
}
