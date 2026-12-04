import { Stack } from 'aws-cdk-lib';
import { Effect, ManagedPolicy, PolicyStatement } from 'aws-cdk-lib/aws-iam';
import { NagSuppressions } from 'cdk-nag';
import { Construct } from 'constructs';

/**
 * Every bucket, policy and role the S3 Composition creates starts with
 * this (platform/crossplane/composition-objectbucket-s3.yaml). The
 * Crossplane providers can touch nothing else.
 */
export const WORKLOAD_NAME_PREFIX = 'idp-';

/**
 * The permissions boundary every Crossplane-made role must carry.
 * The name must NOT start with WORKLOAD_NAME_PREFIX: the IAM provider
 * may change `policy/idp-*`, and must not be able to change its own
 * ceiling. The Composition names the same policy.
 */
export const WORKLOAD_BOUNDARY_NAME = 'workload-boundary-idp';

/**
 * The boundary's ARN, built from its fixed name. Whoever needs the
 * boundary (the providers' roles in ClusterStack, the Composition)
 * names it this way; nobody imports it from the stack that creates it.
 */
export function workloadBoundaryArn(scope: Construct): string {
  const stack = Stack.of(scope);
  return `arn:${stack.partition}:iam::${stack.account}:policy/${WORKLOAD_BOUNDARY_NAME}`;
}

/**
 * The permissions boundary for roles Crossplane creates (ADR-0041).
 *
 * A ceiling: a role that carries it can read and write objects in
 * `idp-` buckets and nothing else, whatever is attached to it. It
 * grants nothing by itself, and it is attached to nothing here; the
 * Composition puts it on every role it creates.
 *
 * WHY it is its own construct, placed in IamStack and not next to the
 * providers' roles in ClusterStack: AWS refuses to delete a policy that
 * is in use as a boundary. The roles that use it are made by Crossplane
 * during a session and removed by the teardown sweep, which runs AFTER
 * ClusterStack is destroyed (the cluster must be gone first, or
 * Crossplane recreates them). So the boundary must be deleted after the
 * sweep, and IamStack is. In ClusterStack it made the first destroy end
 * in DELETE_FAILED (seen in the session of 2026-12-03).
 */
export class WorkloadBoundary extends Construct {
  public readonly policy: ManagedPolicy;

  constructor(scope: Construct, id: string) {
    super(scope, id);

    const stack = Stack.of(this);
    const buckets = `arn:${stack.partition}:s3:::${WORKLOAD_NAME_PREFIX}*`;
    const objects = `arn:${stack.partition}:s3:::${WORKLOAD_NAME_PREFIX}*/*`;

    this.policy = new ManagedPolicy(this, 'Policy', {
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

    // cdk-nag: the same TWO exceptions the owner approved on 2026-12-02
    // (ADR-0013 policy, ADR-0041), moved here with the policy. Each is
    // limited to one exact string, so any other wildcard is still an
    // error.
    NagSuppressions.addResourceSuppressions(this.policy, [
      {
        id: 'AwsSolutions-IAM5',
        reason:
          'The boundary is a ceiling for roles of services that do not exist yet, so bucket ' +
          'names cannot be listed. It is limited to buckets with the idp- prefix. Approved 2026-12-02.',
        appliesTo: [`Resource::arn:<AWS::Partition>:s3:::${WORKLOAD_NAME_PREFIX}*`],
      },
      {
        id: 'AwsSolutions-IAM5',
        reason: 'Objects in idp- buckets; same reason as the bucket pattern. Approved 2026-12-02.',
        appliesTo: [`Resource::arn:<AWS::Partition>:s3:::${WORKLOAD_NAME_PREFIX}*/*`],
      },
    ]);
  }
}
