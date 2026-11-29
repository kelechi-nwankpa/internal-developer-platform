import * as fs from 'fs';
import * as path from 'path';
import * as cdk from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { DnsDelegationStack } from '../lib/dns-delegation-stack';
import { DnsStack } from '../lib/dns-stack';

/**
 * Tests for the reserved nameserver set (ADR-0039).
 *
 * The set is only useful if it outlives the zone. So besides the
 * template, these tests pin the two lists that decide what a teardown
 * deletes: neither may ever name this stack.
 */

const env = { account: '123456789012', region: 'eu-west-1' };

function synth() {
  const app = new cdk.App();
  const delegation = new DnsDelegationStack(app, 'DnsDelegationStack', { env });
  const dns = new DnsStack(app, 'TestDnsStack', {
    env,
    zoneName: 'idp.example.com',
    delegationSetId: delegation.delegationSetId,
  });
  return { delegation, dns, dTemplate: Template.fromStack(delegation), zTemplate: Template.fromStack(dns) };
}

describe('DnsDelegationStack', () => {
  const t = synth();

  test('holds one delegation set and nothing else (no zone, no records)', () => {
    expect(Object.values(t.dTemplate.toJSON().Resources).map((r) => (r as { Type: string }).Type)).toEqual([
      'AWS::Route53::DelegationSet',
    ]);
  });

  test('cannot be deleted by accident', () => {
    expect(t.delegation.terminationProtection).toBe(true);
  });

  test('prints the four nameservers and the set id', () => {
    t.dTemplate.hasOutput('NameServers', {});
    t.dTemplate.hasOutput('DelegationSetId', {});
  });

  test('the zone is created on the delegation set', () => {
    const zones = Object.values(t.zTemplate.findResources('AWS::Route53::HostedZone'));
    expect(zones).toHaveLength(1);
    expect(JSON.stringify(zones[0].Properties.DelegationSetId)).toContain('DnsDelegationStack');
  });

  test('without a delegation set the zone is a plain zone', () => {
    const app = new cdk.App();
    const plain = Template.fromStack(new DnsStack(app, 'Plain', { env, zoneName: 'idp.example.com' }));
    const [zone] = Object.values(plain.findResources('AWS::Route53::HostedZone'));
    expect(zone.Properties.DelegationSetId).toBeUndefined();
  });
});

describe('what a teardown deletes', () => {
  const repo = path.join(__dirname, '..', '..');
  const read = (rel: string) => fs.readFileSync(path.join(repo, rel), 'utf8');

  test('the Makefile teardown list does not name the delegation stack, and does name the zone', () => {
    const line = read('Makefile').split('\n').find((l) => l.startsWith('WORKLOAD_STACKS')) ?? '';
    const stacks = line.split(':=')[1].trim().split(/\s+/);
    expect(stacks).toContain('DnsStack');
    expect(stacks).not.toContain('DnsDelegationStack');
  });

  test('the teardown timer groups do not name the delegation stack, and do name the zone', () => {
    const src = read('infra/bin/idp.ts');
    const groups = /teardownStackGroups:\s*\[([\s\S]*?)\n {2}\],/.exec(src)?.[1] ?? '';
    const stacks = groups.match(/'[A-Za-z]+'/g)?.map((s) => s.replace(/'/g, '')) ?? [];
    expect(stacks).toContain('DnsStack');
    expect(stacks).not.toContain('DnsDelegationStack');
  });

  test('the audit keeps the delegation stack by its exact name', () => {
    const keep = /^KEEP_BUILTIN='(.*)'$/m.exec(read('scripts/aws-audit.sh'))?.[1] ?? '';
    const re = new RegExp(keep);
    expect(re.test('DnsDelegationStack')).toBe(true);
    expect(re.test('DnsStack')).toBe(false);
    expect(re.test('DnsDelegationStackCopy')).toBe(false);
  });
});
