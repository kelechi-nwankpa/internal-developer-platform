import * as cdk from 'aws-cdk-lib';
import { Aspects } from 'aws-cdk-lib';
import { AwsSolutionsChecks } from 'cdk-nag';
import { ClusterStack } from '../lib/cluster-stack';
import { CostStack } from '../lib/cost-stack';
import { DnsDelegationStack } from '../lib/dns-delegation-stack';
import { DnsStack } from '../lib/dns-stack';
import { IamStack } from '../lib/iam-stack';
import { KmsStack } from '../lib/kms-stack';
import { RegistryStack } from '../lib/registry-stack';
import { VpcStack } from '../lib/vpc-stack';

const app = new cdk.App();

// Deploy target is derived from ambient AWS credentials at the moment the
// CDK CLI runs. Hardcoding `account` here would decouple "where I'm
// authenticated" from "where CDK deploys" — a real security foot-gun.
// See ADR-0002 discussion in Task 1.1 and Phase 1 opening.
const env: cdk.Environment = {
  account: process.env.CDK_DEFAULT_ACCOUNT,
  region: process.env.CDK_DEFAULT_REGION ?? 'eu-west-1',
};

// Tag every resource so Cost Explorer, AWS Budgets, and IAM condition
// keys can gate on `Project=idp`. Required for the CostStack budgets
// to filter this project's spend.
//
// Budgets are left untagged, as they have been since Phase 1. Newer CDK
// versions can tag a Budget, and CloudFormation reports that adding the
// tags "may replace" it. The budget alarms are the guardrail; a deploy
// that adds something else must never risk replacing them. A budget
// costs nothing, so there is no spend to trace with a tag anyway.
const tagOptions = { excludeResourceTypes: ['AWS::Budgets::Budget'] };
cdk.Tags.of(app).add('Project', 'idp', tagOptions);
cdk.Tags.of(app).add('ManagedBy', 'cdk', tagOptions);

// cdk-nag AwsSolutions ruleset applied to every stack in this app.
// Findings surface at `cdk synth` and block deploy. Any suppression
// must be justified in an ADR (see docs/adr/).
Aspects.of(app).add(new AwsSolutionsChecks({ verbose: true }));

// Cost guardrails FIRST — before any workload stack. If this stack fails
// to deploy or fails cdk-nag, no other stack should ship.
new CostStack(app, 'CostStack', {
  env,
  notificationEmail: 'nwankpakelechisamuel@gmail.com',
  projectTag: 'idp',
  // The session's stacks, deleted by the teardown timer if a session is
  // left running. Must match WORKLOAD_STACKS in the Makefile. Second
  // group: stacks the first group depends on (the cluster lives in the
  // VPC, uses the KMS keys and names the DNS zone in cert-manager's
  // role), so they go once the first group is gone.
  teardownStackGroups: [
    ['ClusterStack', 'RegistryStack', 'IamStack'],
    ['VpcStack', 'KmsStack', 'DnsStack'],
  ],
});

// Network foundation — VPC with one NAT Gateway and the two free
// Gateway endpoints; no Interface endpoints (ADR-0035).
const vpcStack = new VpcStack(app, 'VpcStack', {
  env,
});

// Customer-managed KMS keys, one per data domain (ADR-0008).
const kmsStack = new KmsStack(app, 'KmsStack', {
  env,
});

// IAM baseline — GitHub OIDC provider + deploy role (ADR-0009), and the
// permissions boundary for roles Crossplane creates (ADR-0041).
const iamStack = new IamStack(app, 'IamStack', {
  env,
  githubOrg: 'kelechi-nwankpa',
  githubRepo: 'internal-developer-platform',
});

// Public Route53 zone for the platform subdomain (ADR-0012). Namecheap
// NS delegation happens post-deploy — see docs/runbooks/dns-delegation.md.
// Defined before the cluster: cert-manager's role in ClusterStack names
// this zone (ADR-0038).
//
// The zone is created on a reserved set of four nameservers that
// survives teardown, so Namecheap is set once (ADR-0039). That stack is
// deliberately absent from teardownStackGroups above and from
// WORKLOAD_STACKS in the Makefile.
const dnsDelegationStack = new DnsDelegationStack(app, 'DnsDelegationStack', {
  env,
});

const zoneName = 'idp.seniormankelz.dev';
const dnsStack = new DnsStack(app, 'DnsStack', {
  env,
  zoneName,
  delegationSetId: dnsDelegationStack.delegationSetId,
});

// EKS control plane — Fargate-only (ADR-0010). Consumes the VPC, the
// EKS secrets key and the DNS zone via cross-stack references.
const clusterStack = new ClusterStack(app, 'ClusterStack', {
  env,
  vpc: vpcStack.vpc,
  eksSecretsKey: kmsStack.eksSecretsKey,
  hostedZone: dnsStack.hostedZone,
  zoneName,
});
// Crossplane's roles name the boundary in IamStack by its ARN, which
// CDK cannot see. Said here so IamStack is deployed first and destroyed
// last. An ordering for CDK only: no CloudFormation export, so the
// teardown timer may still ask for both stacks at once.
clusterStack.addStackDependency(iamStack, 'the workload permissions boundary');

// Container image registries — 2 seed repos with immutable tags (ADR-0011).
new RegistryStack(app, 'RegistryStack', {
  env,
  ecrKey: kmsStack.ecrKey,
});

app.synth();
