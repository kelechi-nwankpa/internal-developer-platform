#!/usr/bin/env ruby
# eks-apps-rules.rb — rules the EKS-only ArgoCD apps must meet.
# Run by `make eks-apps-test`. No cluster, no AWS, no network.
#
# WHY: a mistake in these files shows up only in a live EKS session,
# where the clock is billing. Each rule below is a failure that would
# otherwise cost session time: a pod that stays Pending, a controller
# that exits at startup, a role nobody can assume.
#
# Ruby because macOS ships it with YAML built in, and the repo has no
# yq or PyYAML (same reason as composition-iam-rules.rb).
require 'yaml'

# The files contain non-ASCII characters; do not depend on the caller's locale.
Encoding.default_external = Encoding::UTF_8

root = ARGV[0] || '.'
bad = []
read = ->(p) { File.read(File.join(root, p)) }

# --- facts from the CDK code (the other half of each contract) ---------
cluster_ts = read.call('infra/lib/cluster-stack.ts')
role_ts = read.call('infra/lib/load-balancer-controller-role.ts')
block = cluster_ts[/export const FARGATE_NAMESPACES = \{(.*?)\} as const;/m, 1] or abort 'FARGATE_NAMESPACES not found'
fargate = block.gsub(%r{/\*\*.*?\*/}m, '').scan(/'([a-z0-9-]+)'/).flatten
cluster_name = cluster_ts[/props\.clusterName \?\? '([^']+)'/, 1] or abort 'cluster name not found'
sa_ns = role_ts[/LB_CONTROLLER_NAMESPACE = '([^']+)'/, 1] or abort 'LB_CONTROLLER_NAMESPACE not found'
sa_name = role_ts[/LB_CONTROLLER_SERVICE_ACCOUNT = '([^']+)'/, 1] or abort 'LB_CONTROLLER_SERVICE_ACCOUNT not found'

# --- the kind root app must never read the EKS folder ------------------
kind_root = YAML.safe_load(read.call('platform/argocd/root-app.yaml'))
src = kind_root.dig('spec', 'source') || {}
bad << "kind root app reads #{src['path']}, expected platform/argocd/apps" unless src['path'] == 'platform/argocd/apps'
bad << 'kind root app recurses; it would pick up EKS-only apps' if src.dig('directory', 'recurse')

# --- the EKS root app reads the EKS folder and nothing else ------------
eks_root = YAML.safe_load(read.call('platform/argocd/root-app-eks.yaml'))
esrc = eks_root.dig('spec', 'source') || {}
{
  "reads #{esrc['path'].inspect}, expected platform/argocd/apps-eks" => esrc['path'] == 'platform/argocd/apps-eks',
  'must have one source only (a second source could pull in kind apps)' => !eks_root['spec'].key?('sources'),
  'recurses; it would pick up files that are not apps' => !esrc.dig('directory', 'recurse'),
  'must read the same repository and revision as the kind root app' =>
    esrc['repoURL'] == src['repoURL'] && esrc['targetRevision'] == src['targetRevision'],
  'must be the Application argocd/root' =>
    eks_root['kind'] == 'Application' && eks_root.dig('metadata', 'name') == 'root' && eks_root.dig('metadata', 'namespace') == 'argocd',
  'must install into the argocd namespace on this cluster' =>
    eks_root.dig('spec', 'destination') == { 'server' => 'https://kubernetes.default.svc', 'namespace' => 'argocd' },
  'must keep the finalizer (deleting it must delete the children, so controllers can remove their AWS resources)' =>
    (eks_root.dig('metadata', 'finalizers') || []).include?('resources-finalizer.argocd.argoproj.io'),
  'must prune and self-heal' => eks_root.dig('spec', 'syncPolicy', 'automated') == { 'prune' => true, 'selfHeal' => true },
}.each { |msg, ok| bad << "EKS root app: #{msg}" unless ok }

# --- every EKS app -----------------------------------------------------
files = Dir[File.join(root, 'platform/argocd/apps-eks/*.yaml')].sort
abort 'no EKS apps found' if files.empty?
apps = {}
files.each do |f|
  name = File.basename(f)
  text = File.read(f)
  bad << "#{name}: contains a 12-digit number that looks like an AWS account id" if text =~ /\b\d{12}\b/
  YAML.load_stream(text) do |a|
    next unless a.is_a?(Hash) && a['kind'] == 'Application'

    apps[a.dig('metadata', 'name')] = a
    ns = a.dig('spec', 'destination', 'namespace')
    bad << "#{name}: namespace #{ns.inspect} has no Fargate profile; its pods would stay Pending" unless fargate.include?(ns)
    # An app has either one `source` or a list of `sources`.
    ([a.dig('spec', 'source')] + (a.dig('spec', 'sources') || [])).compact.each do |s|
      if s['chart']
        rev = s['targetRevision'].to_s
        bad << "#{name}: chart version #{rev.inspect} is not an exact version" unless rev =~ /\Av?\d+\.\d+\.\d+\z/
      end
      tag = s.dig('helm', 'valuesObject', 'image', 'tag')
      bad << "#{name}: image tag #{tag.inspect} has no sha256 digest" if tag && tag !~ /@sha256:[0-9a-f]{64}\z/
      bad << "#{name}: image tag is latest" if tag.to_s.start_with?('latest')
    end
  end
end

# --- the load balancer controller --------------------------------------
if (lbc = apps['aws-load-balancer-controller'])
  v = lbc.dig('spec', 'source', 'helm', 'valuesObject') || {}
  ns = lbc.dig('spec', 'destination', 'namespace')
  gates = v.dig('controllerConfig', 'featureGates') || {}
  {
    "clusterName must be #{cluster_name} (the IAM role only trusts resources tagged with it)" => v['clusterName'] == cluster_name,
    'region must be set: Fargate has no metadata service to read it from' => v['region'].to_s =~ /\A[a-z]{2}-[a-z]+-\d\z/,
    'vpcTags or vpcId must be set: Fargate has no metadata service' => !(v['vpcTags'] || {}).empty? || !v['vpcId'].to_s.empty?,
    'vpcId must not be in Git (it changes every session); use vpcTags' => v['vpcId'].to_s.empty?,
    'serviceAccount.create must be false (the bootstrap creates it, ADR-0037)' => v.dig('serviceAccount', 'create') == false,
    "serviceAccount.name must be #{sa_name} (the IAM role trusts only that name)" => v.dig('serviceAccount', 'name') == sa_name,
    "namespace must be #{sa_ns} (the IAM role trusts only that namespace)" => ns == sa_ns,
    'defaultTargetType must be ip: Fargate has no instances' => v['defaultTargetType'] == 'ip',
    'enableCertManager must be true (else the webhook cert changes on every sync)' => v['enableCertManager'] == true,
    'enableServiceMutatorWebhook must be false' => v['enableServiceMutatorWebhook'] == false,
    'Shield/WAF must be off: the IAM role has no permissions for them' =>
      %w[enableShield enableWaf enableWafv2].all? { |k| v[k] == false },
    'Gateway API feature gates must be off: Envoy Gateway owns Gateways' =>
      %w[NLBGatewayAPI ALBGatewayAPI GatewayListenerSet].all? { |k| gates[k] == false },
    'LBCapacityReservation must be off: reserved capacity is billed' => gates['LBCapacityReservation'] == false,
    'defaultTags must include Project=idp (budgets and the teardown audit look for it)' =>
      v.dig('defaultTags', 'Project') == 'idp',
  }.each { |msg, ok| bad << "aws-load-balancer-controller: #{msg}" unless ok }
else
  bad << 'aws-load-balancer-controller: Application not found'
end

# --- the bootstrap ServiceAccount --------------------------------------
sa_text = read.call('platform/eks/bootstrap/aws-load-balancer-controller-sa.yaml')
sa = YAML.safe_load(sa_text)
arn = sa.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn')
bad << "bootstrap SA: name must be #{sa_name}" unless sa.dig('metadata', 'name') == sa_name
bad << "bootstrap SA: namespace must be #{sa_ns}" unless sa.dig('metadata', 'namespace') == sa_ns
bad << 'bootstrap SA: role-arn must be the placeholder, not a real ARN' unless arn == '__LB_CONTROLLER_ROLE_ARN__'
bad << 'bootstrap SA: contains something that looks like an AWS account id' if sa_text =~ /\b\d{12}\b/

# --- the gateway on EKS --------------------------------------------------
# Shared folder minus kind-only files, plus the EKS folder.
docs_in = lambda do |dir, skip = []|
  files_in = Dir[File.join(root, dir, '*.yaml')].sort
  files_in.reject! { |f| skip.any? { |g| File.fnmatch(g, File.basename(f)) } }
  files_in.flat_map { |f| YAML.load_stream(File.read(f)).compact }
end
if (gw = apps['gateway'])
  srcs = gw.dig('spec', 'sources') || []
  shared = srcs.find { |x| x['path'] == 'platform/gateway' }
  eks = srcs.find { |x| x['path'] == 'platform/gateway-eks' }
  bad << 'gateway: must have the two sources platform/gateway and platform/gateway-eks' unless shared && eks
  globs = shared.to_h.dig('directory', 'exclude').to_s.delete('{}').split(',')
  kind_only = Dir[File.join(root, 'platform/gateway/*-kind.yaml')].map { |f| File.basename(f) }
  (kind_only + ['namespace.yaml']).each do |f|
    bad << "gateway: kind-only file #{f} is not excluded from the EKS app" unless globs.any? { |g| File.fnmatch(g, f) }
  end

  objs = docs_in.call('platform/gateway', globs) + docs_in.call('platform/gateway-eks')
  ids = objs.map { |o| [o['kind'], o.dig('metadata', 'namespace'), o.dig('metadata', 'name')] }
  ids.group_by { |i| i }.each { |i, n| bad << "gateway: #{i.compact.join('/')} is defined #{n.size} times" if n.size > 1 }
  bad << 'gateway: a host port is requested; Fargate has no host to bind it on' if objs.to_s =~ /hostPort|hostNetwork/

  nsobj = objs.find { |o| o['kind'] == 'Namespace' }
  bad << 'gateway: no Namespace in the EKS set' unless nsobj
  level = nsobj.to_h.dig('metadata', 'labels', 'pod-security.kubernetes.io/enforce')
  bad << "gateway: namespace enforces Pod Security #{level.inspect}, expected restricted" unless level == 'restricted'

  gc = objs.find { |o| o['kind'] == 'GatewayClass' }
  ep = objs.find { |o| o['kind'] == 'EnvoyProxy' }
  if gc && ep
    ref = gc.dig('spec', 'parametersRef') || {}
    same = ref['name'] == ep.dig('metadata', 'name') && ref['namespace'] == ep.dig('metadata', 'namespace')
    bad << 'gateway: GatewayClass.parametersRef does not point at the EKS EnvoyProxy' unless same
    svc = ep.dig('spec', 'provider', 'kubernetes', 'envoyService') || {}
    ann = svc['annotations'] || {}
    {
      'Service type must be LoadBalancer' => svc['type'] == 'LoadBalancer',
      'loadBalancerClass must be service.k8s.aws/nlb (else the built-in code targets nodes; Fargate has none)' =>
        svc['loadBalancerClass'] == 'service.k8s.aws/nlb',
      'scheme must be internet-facing (the default is internal)' =>
        ann['service.beta.kubernetes.io/aws-load-balancer-scheme'] == 'internet-facing',
      'target type must be ip: Fargate has no instances' =>
        ann['service.beta.kubernetes.io/aws-load-balancer-nlb-target-type'] == 'ip',
      'must not turn on deletion protection: the teardown could not delete the load balancer and it would keep billing' =>
        ann.values.join(',') !~ /deletion_protection\.enabled\s*=\s*true/,
    }.each { |msg, ok| bad << "gateway: EnvoyProxy #{msg}" unless ok }
  else
    bad << 'gateway: GatewayClass or EnvoyProxy missing from the EKS set'
  end
  %w[Gateway Certificate HTTPRoute].each do |k|
    bad << "gateway: no #{k} in the EKS set (was a shared file excluded by mistake?)" unless objs.any? { |o| o['kind'] == k }
  end
else
  bad << 'gateway: Application not found'
end

# --- cert-manager on EKS -------------------------------------------------
cm_ts = read.call('infra/lib/cert-manager-role.ts')
cm_ns = cm_ts[/CERT_MANAGER_NAMESPACE = '([^']+)'/, 1] or abort 'CERT_MANAGER_NAMESPACE not found'
cm_sa = cm_ts[/CERT_MANAGER_SERVICE_ACCOUNT = '([^']+)'/, 1] or abort 'CERT_MANAGER_SERVICE_ACCOUNT not found'
zone = read.call('infra/bin/idp.ts')[/const zoneName = '([^']+)'/, 1] or abort 'zoneName not found in infra/bin/idp.ts'
digest = /\Asha256:[0-9a-f]{64}\z/
acme_label = cm_ts[/ACME_CHALLENGE_LABEL = '([^']+)'/, 1] or abort 'ACME_CHALLENGE_LABEL not found'

if (cm = apps['cert-manager'])
  v = cm.dig('spec', 'source', 'helm', 'valuesObject') || {}
  {
    'serviceAccount.create must be false (the bootstrap creates it, ADR-0037)' => v.dig('serviceAccount', 'create') == false,
    "serviceAccount.name must be #{cm_sa} (the IAM role trusts only that name)" => v.dig('serviceAccount', 'name') == cm_sa,
    "namespace must be #{cm_ns} (the IAM role trusts only that namespace)" => cm.dig('spec', 'destination', 'namespace') == cm_ns,
    'webhook.securePort must not be 10250: on Fargate the kubelet owns that port on the pod address' =>
      v.dig('webhook', 'securePort').is_a?(Integer) && v.dig('webhook', 'securePort') != 10_250,
    'prometheus must be off: the EKS slice has no ServiceMonitor type' => v.dig('prometheus', 'enabled') == false,
    'controller, webhook and cainjector images must each have a sha256 digest' =>
      [v.dig('image', 'digest'), v.dig('webhook', 'image', 'digest'), v.dig('cainjector', 'image', 'digest')].all? { |d| d.to_s =~ digest },
    'startupapicheck must be off, or its image needs a digest too' =>
      v.dig('startupapicheck', 'enabled') == false || v.dig('startupapicheck', 'image', 'digest').to_s =~ digest,
  }.each { |msg, ok| bad << "cert-manager: #{msg}" unless ok }
else
  bad << 'cert-manager: Application not found'
end

cm_boot_text = read.call('platform/eks/bootstrap/cert-manager-sa.yaml')
cm_boot = YAML.load_stream(cm_boot_text).compact
cm_boot_sa = cm_boot.find { |o| o['kind'] == 'ServiceAccount' } || {}
bad << "cert-manager bootstrap: no Namespace #{cm_ns} (the ServiceAccount needs it before ArgoCD runs)" unless
  cm_boot.any? { |o| o['kind'] == 'Namespace' && o.dig('metadata', 'name') == cm_ns }
bad << "cert-manager bootstrap: ServiceAccount must be #{cm_ns}/#{cm_sa}" unless
  cm_boot_sa.dig('metadata', 'name') == cm_sa && cm_boot_sa.dig('metadata', 'namespace') == cm_ns
bad << 'cert-manager bootstrap: role-arn must be the placeholder, not a real ARN' unless
  cm_boot_sa.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn') == '__CERT_MANAGER_ROLE_ARN__'
bad << 'cert-manager bootstrap: contains something that looks like an AWS account id' if cm_boot_text =~ /\b\d{12}\b/

if (iss_app = apps['cert-manager-issuers'])
  path = iss_app.dig('spec', 'source', 'path')
  bad << "cert-manager-issuers: reads #{path.inspect}, expected platform/cert-manager-eks" unless path == 'platform/cert-manager-eks'
  issuers = docs_in.call('platform/cert-manager-eks').select { |o| o['kind'] == 'ClusterIssuer' }
  want = {
    'letsencrypt-staging' => 'https://acme-staging-v02.api.letsencrypt.org/directory',
    'letsencrypt-prod' => 'https://acme-v02.api.letsencrypt.org/directory',
  }
  want.each do |name, server|
    i = issuers.find { |o| o.dig('metadata', 'name') == name }
    unless i
      bad << "issuers: #{name} is missing"
      next
    end
    acme = i.dig('spec', 'acme') || {}
    solvers = acme['solvers'] || []
    r53 = solvers.map { |x| x.dig('dns01', 'route53') }.compact
    {
      "server must be #{server}" => acme['server'] == server,
      'must not contain an email address (keep personal data out of Git)' => !acme.key?('email') && i.to_s !~ /@[a-z0-9-]+\.[a-z]/i,
      'must have exactly one solver, DNS-01 through Route53 (a wildcard cannot use HTTP-01)' => solvers.size == 1 && r53.size == 1,
      'must not name a hosted zone id or a role (both change per session, ADR-0037)' =>
        r53.none? { |x| x.key?('hostedZoneID') || x.key?('role') },
      'must not contain access keys: credentials come from the ServiceAccount (IRSA)' =>
        r53.none? { |x| x.keys.any? { |k| k =~ /accessKey|secretAccessKey/i } },
      "solver must be limited to the zone #{zone} (the only zone the IAM role can write to)" =>
        solvers.all? { |x| x.dig('selector', 'dnsZones') == [zone] },
      'account key Secret must be named after the issuer (staging and prod must not share an account key)' =>
        acme.dig('privateKeySecretRef', 'name') == "#{name}-account-key",
    }.each { |msg, ok| bad << "issuers: #{name} #{msg}" unless ok }
  end
  extra = issuers.map { |o| o.dig('metadata', 'name') } - want.keys
  bad << "issuers: unexpected ClusterIssuer(s) #{extra.join(', ')}" unless extra.empty?
else
  bad << 'cert-manager-issuers: Application not found'
end

# --- the edge certificate on EKS -----------------------------------------
# Same Certificate as on kind except who signs it, and every name on it
# must be one cert-manager's IAM role can prove (ADR-0038).
le_issuers = %w[letsencrypt-staging letsencrypt-prod]
kind_certs = docs_in.call('platform/gateway').select { |o| o['kind'] == 'Certificate' }
eks_certs = docs_in.call('platform/gateway-eks').select { |o| o['kind'] == 'Certificate' }
if kind_certs.size == 1 && eks_certs.size == 1
  kind_cert = kind_certs.first
  eks_cert = eks_certs.first
  ref = eks_cert.dig('spec', 'issuerRef') || {}
  bad << "certificate: EKS issuer is #{ref['name'].inspect}, expected one of #{le_issuers.join(', ')}" unless
    ref['kind'] == 'ClusterIssuer' && le_issuers.include?(ref['name'])
  without_issuer_name = lambda do |c|
    c = Marshal.load(Marshal.dump(c))
    (c['spec'] ||= {})['issuerRef'] = (c['spec']['issuerRef'] || {}).reject { |k, _| k == 'name' }
    c
  end
  bad << 'certificate: the kind and EKS copies differ in more than the issuer name' unless
    without_issuer_name.call(kind_cert) == without_issuer_name.call(eks_cert)
  role_patterns = ["#{acme_label}.#{zone}", "#{acme_label}.*.#{zone}"]
  names = eks_cert.dig('spec', 'dnsNames') || []
  bad << 'certificate: no dnsNames' if names.empty?
  names.each do |n|
    challenge = "#{acme_label}.#{n.sub(/\A\*\./, '')}"
    bad << "certificate: #{n} needs the record #{challenge}, which cert-manager's IAM role may not write" unless
      role_patterns.any? { |p| File.fnmatch(p, challenge) }
  end
else
  bad << "certificate: expected one Certificate in platform/gateway and one in platform/gateway-eks (found #{kind_certs.size} and #{eks_certs.size})"
end

# --- external-dns on EKS -------------------------------------------------
# Its settings must stay inside what its IAM role allows (ADR-0040);
# anything outside is an "access denied" in a billed session.
ed_ts = read.call('infra/lib/external-dns-role.ts')
ed_ns = ed_ts[/EXTERNAL_DNS_NAMESPACE = '([^']+)'/, 1] or abort 'EXTERNAL_DNS_NAMESPACE not found'
ed_sa = ed_ts[/EXTERNAL_DNS_SERVICE_ACCOUNT = '([^']+)'/, 1] or abort 'EXTERNAL_DNS_SERVICE_ACCOUNT not found'
ed_types = (ed_ts[/EXTERNAL_DNS_RECORD_TYPES = \[([^\]]+)\]/, 1] or abort 'EXTERNAL_DNS_RECORD_TYPES not found').scan(/'([A-Z]+)'/).flatten
kind_ed = YAML.safe_load(read.call('platform/argocd/apps/external-dns.yaml'))
kind_owner = kind_ed.dig('spec', 'source', 'helm', 'valuesObject', 'txtOwnerId')

if (ed = apps['external-dns'])
  v = ed.dig('spec', 'source', 'helm', 'valuesObject') || {}
  args = v['extraArgs'].is_a?(Array) ? v['extraArgs'] : []
  env = (v['env'] || []).to_h { |e| [e['name'], e['value']] }
  # TXT is written by the registry itself and is never a "managed" type.
  managed = v['managedRecordTypes'] || []
  {
    'provider.name must be aws (inmemory would publish nothing)' => v.dig('provider', 'name') == 'aws',
    'serviceAccount.create must be false (the bootstrap creates it, ADR-0037)' => v.dig('serviceAccount', 'create') == false,
    "serviceAccount.name must be #{ed_sa} (the IAM role trusts only that name)" => v.dig('serviceAccount', 'name') == ed_sa,
    "namespace must be #{ed_ns} (the IAM role trusts only that namespace)" => ed.dig('spec', 'destination', 'namespace') == ed_ns,
    "domainFilters must be exactly #{zone} (the only zone the IAM role can write to)" => v['domainFilters'] == [zone],
    '--aws-zone-type=public must be set (the account is shared; never pick a private zone)' => args.include?('--aws-zone-type=public'),
    'a region must be set in env: Fargate has no metadata service to read it from' =>
      [env['AWS_DEFAULT_REGION'], env['AWS_REGION']].compact.any? { |r| r =~ /\A[a-z]{2}-[a-z]+-\d\z/ },
    'registry must be txt (else it cannot tell its own records from others)' => v['registry'] == 'txt',
    'txtOwnerId must be set and differ from the kind instance' => !v['txtOwnerId'].to_s.empty? && v['txtOwnerId'] != kind_owner,
    "txtPrefix/txtSuffix must not contain #{acme_label} (the IAM role denies those names)" =>
      [v['txtPrefix'], v['txtSuffix']].none? { |x| x.to_s.include?(acme_label) },
    "managedRecordTypes must stay within #{(ed_types - ['TXT']).join(', ')} (the IAM role allows no other type)" =>
      (managed - (ed_types - ['TXT'])).empty? && args.none? { |a| a.start_with?('--managed-record-types') },
    'the image tag must be set, with a sha256 digest' => v.dig('image', 'tag').to_s =~ /@sha256:[0-9a-f]{64}\z/,
    'serviceMonitor must be off: the EKS slice has no ServiceMonitor type' => v.dig('serviceMonitor', 'enabled') == false,
    'must not contain access keys: credentials come from the ServiceAccount (IRSA)' => v.to_s !~ /ACCESS_KEY|secretKey|accessKey/i,
  }.each { |msg, ok| bad << "external-dns: #{msg}" unless ok }
else
  bad << 'external-dns: Application not found'
end

ed_boot_text = read.call('platform/eks/bootstrap/external-dns-sa.yaml')
ed_boot = YAML.load_stream(ed_boot_text).compact
ed_boot_sa = ed_boot.find { |o| o['kind'] == 'ServiceAccount' } || {}
bad << "external-dns bootstrap: no Namespace #{ed_ns} (the ServiceAccount needs it before ArgoCD runs)" unless
  ed_boot.any? { |o| o['kind'] == 'Namespace' && o.dig('metadata', 'name') == ed_ns }
bad << "external-dns bootstrap: ServiceAccount must be #{ed_ns}/#{ed_sa}" unless
  ed_boot_sa.dig('metadata', 'name') == ed_sa && ed_boot_sa.dig('metadata', 'namespace') == ed_ns
bad << 'external-dns bootstrap: role-arn must be the placeholder, not a real ARN' unless
  ed_boot_sa.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn') == '__EXTERNAL_DNS_ROLE_ARN__'
bad << 'external-dns bootstrap: contains something that looks like an AWS account id' if ed_boot_text =~ /\b\d{12}\b/

# --- Envoy Gateway on EKS ------------------------------------------------
# A copy of the kind app; only the image pin and the retries may differ.
if (eg = apps['envoy-gateway'])
  kind_eg = YAML.safe_load(read.call('platform/argocd/apps/envoy-gateway.yaml'))
  v = eg.dig('spec', 'source', 'helm', 'valuesObject') || {}
  kind_v = kind_eg.dig('spec', 'source', 'helm', 'valuesObject') || {}
  rev = eg.dig('spec', 'source', 'targetRevision').to_s
  strip = lambda do |a|
    a = Marshal.load(Marshal.dump(a))
    a['spec']['source']['helm']['valuesObject'].delete('global')
    a['spec']['syncPolicy'].delete('retry')
    a
  end
  {
    'differs from the kind app in more than the image pin and the retries' => strip.call(eg) == strip.call(kind_eg),
    'the kind app now sets `global` values; compare the two files by hand and update this rule' => !kind_v.key?('global'),
    'only the controller image may be set under `global`' =>
      v['global'] == { 'images' => { 'envoyGateway' => { 'image' => v.dig('global', 'images', 'envoyGateway', 'image') } } },
    "the controller image must be docker.io/envoyproxy/gateway:v#{rev} with a sha256 digest" =>
      v.dig('global', 'images', 'envoyGateway', 'image').to_s =~
        %r{\Adocker\.io/envoyproxy/gateway:v#{Regexp.escape(rev)}@sha256:[0-9a-f]{64}\z},
  }.each { |msg, ok| bad << "envoy-gateway: #{msg}" unless ok }
else
  bad << 'envoy-gateway: Application not found'
end

# --- the demo service on EKS ---------------------------------------------
# Same repository as on kind, plus patches for what the EKS slice lacks.
if (ph = apps['platform-hello'])
  kind_ph = YAML.safe_load(read.call('platform/argocd/apps/platform-hello.yaml'))
  s = ph.dig('spec', 'source') || {}
  ks = kind_ph.dig('spec', 'source') || {}
  patches = s.dig('kustomize', 'patches') || []
  patch_for = ->(kind) { patches.find { |p| p.dig('target', 'kind') == kind }.to_h['patch'].to_s }
  cluster_region = apps['aws-load-balancer-controller'].to_h.dig('spec', 'source', 'helm', 'valuesObject', 'region').to_s
  {
    'must read the same repository, branch and folder as on kind' =>
      %w[repoURL targetRevision path].all? { |k| s[k] == ks[k] },
    'the namespace label that allows routes on the shared Gateway must be the same as on kind' =>
      ph.dig('spec', 'syncPolicy', 'managedNamespaceMetadata') == kind_ph.dig('spec', 'syncPolicy', 'managedNamespaceMetadata'),
    'must delete the ServiceMonitor (the EKS slice has no such type; the sync would fail)' =>
      patch_for.call('ServiceMonitor').include?('$patch: delete'),
    "must set the bucket region to #{cluster_region} (the cluster's region; the service's own value is a kind placeholder)" =>
      !cluster_region.empty? && patch_for.call('ObjectBucket') =~ %r{path: /spec/parameters/region\s+value: #{Regexp.escape(cluster_region)}\b},
    'must switch tracing off (no collector on EKS)' =>
      patch_for.call('Deployment') =~ /name: OTEL_SDK_DISABLED\s+value: "true"/,
    'patches must not change the image, the ServiceAccount or the bucket Secret (the IAM role trusts them as the service defines them)' =>
      patches.map { |p| p['patch'].to_s }.join !~ /image:|serviceAccountName|secretRef|writeConnectionSecretToRef/,
  }.each { |msg, ok| bad << "platform-hello: #{msg}" unless ok }
else
  bad << 'platform-hello: Application not found'
end

# --- Crossplane on EKS ---------------------------------------------------
# The providers hold the right to create IAM roles (ADR-0041). Their
# ServiceAccount names must be the ones the roles trust, and nothing
# from the kind-only MinIO path may reach EKS.
xp_ts = read.call('infra/lib/crossplane-roles.ts')
xp_ns = xp_ts[/CROSSPLANE_NAMESPACE = '([^']+)'/, 1] or abort 'CROSSPLANE_NAMESPACE not found'
xp_sa = {
  'provider-aws-s3' => (xp_ts[/CROSSPLANE_S3_SERVICE_ACCOUNT = '([^']+)'/, 1] or abort 'CROSSPLANE_S3_SERVICE_ACCOUNT not found'),
  'provider-aws-iam' => (xp_ts[/CROSSPLANE_IAM_SERVICE_ACCOUNT = '([^']+)'/, 1] or abort 'CROSSPLANE_IAM_SERVICE_ACCOUNT not found'),
}
xp_placeholder = {
  'provider-aws-s3' => '__CROSSPLANE_S3_PROVIDER_ROLE_ARN__',
  'provider-aws-iam' => '__CROSSPLANE_IAM_PROVIDER_ROLE_ARN__',
}
pkgs = ->(objs) { objs.select { |o| o['kind'] == 'Provider' }.to_h { |o| [o.dig('metadata', 'name'), o.dig('spec', 'package')] } }

if (xp = apps['crossplane'])
  v = xp.dig('spec', 'source', 'helm', 'valuesObject') || {}
  kind_xp = YAML.safe_load(read.call('platform/argocd/apps/crossplane.yaml'))
  mem = v.dig('resourcesCrossplane', 'requests', 'memory').to_s
  {
    "namespace must be #{xp_ns} (the IAM roles trust only that namespace)" => xp.dig('spec', 'destination', 'namespace') == xp_ns,
    'chart version must be the same as on kind' =>
      xp.dig('spec', 'source', 'targetRevision') == kind_xp.dig('spec', 'source', 'targetRevision'),
    'the image tag must be set, with a sha256 digest, for the chart version' =>
      v.dig('image', 'tag').to_s =~ /\Av#{Regexp.escape(xp.dig('spec', 'source', 'targetRevision').to_s)}@sha256:[0-9a-f]{64}\z/,
    'memory request must be at least 768Mi: with less, Fargate gives a 0.5 GB pod and Crossplane uses about 400 MB idle' =>
      mem =~ /\A(\d+)Mi\z/ && Regexp.last_match(1).to_i >= 768,
  }.each { |msg, ok| bad << "crossplane: #{msg}" unless ok }
else
  bad << 'crossplane: Application not found'
end

if (xpp = apps['crossplane-providers'])
  srcs = xpp.dig('spec', 'sources') || []
  shared = srcs.find { |x| x['path'] == 'platform/crossplane' }
  eks = srcs.find { |x| x['path'] == 'platform/crossplane-eks' }
  bad << 'crossplane-providers: must have the two sources platform/crossplane and platform/crossplane-eks' unless shared && eks
  bad << "crossplane-providers: namespace must be #{xp_ns}" unless xpp.dig('spec', 'destination', 'namespace') == xp_ns
  globs = shared.to_h.dig('directory', 'exclude').to_s.delete('{}').split(',')
  bad << 'crossplane-providers: the shared source recurses; it would pick up the test cases' if shared.to_h.dig('directory', 'recurse')

  kind_objs = docs_in.call('platform/crossplane')
  objs = docs_in.call('platform/crossplane', globs) + docs_in.call('platform/crossplane-eks')
  ids = objs.map { |o| [o['kind'], o.dig('metadata', 'namespace'), o.dig('metadata', 'name')] }
  ids.group_by { |i| i }.each { |i, n| bad << "crossplane-providers: #{i.compact.join('/')} is defined #{n.size} times" if n.size > 1 }
  objs.each do |o|
    # The XRD's field descriptions mention MinIO; it is compared with
    # the kind copy below instead.
    next if o['kind'] == 'CompositeResourceDefinition'
    next unless o.to_s =~ /minio/i

    bad << "crossplane-providers: #{o['kind']}/#{o.dig('metadata', 'name')} mentions MinIO; a kind-only file is not excluded"
  end
  bad << 'crossplane-providers: an ExternalSecret is in the EKS set; the EKS slice has no External Secrets' if
    objs.any? { |o| o['kind'] == 'ExternalSecret' }

  # Providers: exactly the three AWS ones, at kind's versions.
  want_pkgs = pkgs.call(kind_objs).select { |n, _| n.include?('aws') }
  got_pkgs = pkgs.call(objs)
  bad << "crossplane-providers: providers are #{got_pkgs.keys.sort.join(', ')}, expected #{want_pkgs.keys.sort.join(', ')}" unless
    got_pkgs.keys.sort == want_pkgs.keys.sort
  want_pkgs.each do |n, pkg|
    bad << "crossplane-providers: #{n} is #{got_pkgs[n].inspect}, kind runs #{pkg} (the Composition is tested against that version)" unless
      got_pkgs[n].nil? || got_pkgs[n] == pkg
  end
  got_pkgs.each_value { |pkg| bad << "crossplane-providers: package #{pkg} has no exact version" unless pkg.to_s =~ /:v\d+\.\d+\.\d+\z/ }

  # Runtime configs: fixed ServiceAccount names, enough memory.
  drcs = objs.select { |o| o['kind'] == 'DeploymentRuntimeConfig' }.to_h { |o| [o.dig('metadata', 'name'), o] }
  objs.select { |o| o['kind'] == 'Provider' }.each do |p|
    n = p.dig('metadata', 'name')
    drc = drcs[p.dig('spec', 'runtimeConfigRef', 'name')]
    unless drc
      bad << "crossplane-providers: #{n} has no runtime config in the EKS set"
      next
    end
    sa = drc.dig('spec', 'serviceAccountTemplate', 'metadata') || {}
    pod = drc.dig('spec', 'deploymentTemplate', 'spec', 'template', 'spec') || {}
    main = (pod['containers'] || []).find { |c| c['name'] == 'package-runtime' } || {}
    mem = main.dig('resources', 'requests', 'memory').to_s
    bad << "crossplane-providers: #{n} memory request must be at least 768Mi (Fargate gives 0.5 GB without one)" unless
      mem =~ /\A(\d+)Mi\z/ && Regexp.last_match(1).to_i >= 768
    bad << "crossplane-providers: #{n} runtime config must not carry a role ARN (it changes per session, ADR-0037)" if
      drc.to_s =~ /role-arn|arn:aws/
    if xp_sa.key?(n)
      bad << "crossplane-providers: #{n} ServiceAccount must be named #{xp_sa[n]} (the IAM role trusts only that name)" unless
        sa['name'] == xp_sa[n] && pod['serviceAccountName'].nil?
    else
      # The family provider never calls AWS; it must not share a role.
      bad << "crossplane-providers: #{n} must not use a ServiceAccount that has an IAM role" if
        xp_sa.value?(sa['name']) || xp_sa.value?(pod['serviceAccountName'])
    end
  end
  bad << 'crossplane-providers: two providers share one ServiceAccount name' unless
    drcs.values.map { |d| d.dig('spec', 'serviceAccountTemplate', 'metadata', 'name') }.compact.then { |a| a == a.uniq }

  # Credentials: the pod's own role, no stored key.
  pcs = objs.select { |o| o['kind'] == 'ProviderConfig' }
  pc = pcs.find { |o| o['apiVersion'].to_s.start_with?('aws.upbound.io/') && o.dig('metadata', 'name') == 'default' }
  bad << 'crossplane-providers: expected exactly one ProviderConfig, aws.upbound.io `default`' unless pcs.size == 1 && pc
  bad << 'crossplane-providers: ProviderConfig must be exactly `credentials.source: IRSA` (no Secret, no key, no role ARN)' unless
    pc.to_h['spec'] == { 'credentials' => { 'source' => 'IRSA' } }

  # The bucket API: same as kind except the default Composition.
  comps = objs.select { |o| o['kind'] == 'Composition' }.map { |o| o.dig('metadata', 'name') }
  kind_xrd = kind_objs.find { |o| o['kind'] == 'CompositeResourceDefinition' }
  eks_xrds = objs.select { |o| o['kind'] == 'CompositeResourceDefinition' }
  if kind_xrd && eks_xrds.size == 1
    eks_xrd = eks_xrds.first
    default = eks_xrd.dig('spec', 'defaultCompositionRef', 'name')
    without_default = lambda do |x|
      x = Marshal.load(Marshal.dump(x))
      x['spec'].delete('defaultCompositionRef')
      x
    end
    bad << 'crossplane-providers: the kind and EKS copies of the XRD differ in more than the default Composition' unless
      without_default.call(kind_xrd) == without_default.call(eks_xrd)
    bad << "crossplane-providers: the XRD defaults to #{default.inspect}, which is not in the EKS set (#{comps.join(', ')})" unless
      comps.include?(default)
  else
    bad << "crossplane-providers: expected one XRD on kind and one in the EKS set (found #{eks_xrds.size})"
  end
  bad << "crossplane-providers: expected exactly one Composition in the EKS set, found #{comps.size}" unless comps.size == 1
  bad << 'crossplane-providers: no Function in the EKS set (was functions.yaml excluded by mistake?)' unless
    objs.count { |o| o['kind'] == 'Function' } >= 2
  eks_text = Dir[File.join(root, 'platform/crossplane-eks/*.yaml')].map { |f| File.read(f) }.join
  bad << 'crossplane-providers: platform/crossplane-eks contains something that looks like an AWS account id' if eks_text =~ /\b\d{12}\b/
else
  bad << 'crossplane-providers: Application not found'
end

xp_boot_text = read.call('platform/eks/bootstrap/crossplane-provider-sas.yaml')
xp_boot = YAML.load_stream(xp_boot_text).compact
bad << "crossplane bootstrap: no Namespace #{xp_ns}" unless
  xp_boot.any? { |o| o['kind'] == 'Namespace' && o.dig('metadata', 'name') == xp_ns }
xp_boot_sas = xp_boot.select { |o| o['kind'] == 'ServiceAccount' }
bad << "crossplane bootstrap: expected exactly the ServiceAccounts #{xp_sa.values.sort.join(', ')}" unless
  xp_boot_sas.map { |o| o.dig('metadata', 'name') }.sort == xp_sa.values.sort
xp_sa.each do |provider, name|
  sa = xp_boot_sas.find { |o| o.dig('metadata', 'name') == name } || {}
  bad << "crossplane bootstrap: #{name} must be in namespace #{xp_ns}" unless sa.dig('metadata', 'namespace') == xp_ns
  bad << "crossplane bootstrap: #{name} role-arn must be the placeholder #{xp_placeholder[provider]} (each provider its own role)" unless
    sa.dig('metadata', 'annotations', 'eks.amazonaws.com/role-arn') == xp_placeholder[provider]
end
bad << 'crossplane bootstrap: contains something that looks like an AWS account id' if xp_boot_text =~ /\b\d{12}\b/

env_text = read.call('platform/eks/bootstrap/crossplane-environment.yaml')
env_cfg = YAML.safe_load(env_text)
bad << 'crossplane environment: must be the EnvironmentConfig idp-cluster (the S3 Composition asks for that name)' unless
  env_cfg['kind'] == 'EnvironmentConfig' && env_cfg.dig('metadata', 'name') == 'idp-cluster'
bad << 'crossplane environment: data must be exactly oidcProviderArn with the placeholder __OIDC_PROVIDER_ARN__' unless
  env_cfg['data'] == { 'oidcProviderArn' => '__OIDC_PROVIDER_ARN__' }
bad << 'crossplane environment: contains something that looks like an AWS account id' if env_text =~ /\b\d{12}\b/

# --- ArgoCD itself on EKS --------------------------------------------------
# Applied by the bootstrap, not by ArgoCD. Same version as kind, sized
# for Fargate, image pinned.
argo_version = read.call('Makefile')[/^ARGOCD_VERSION\s*:=\s*(\S+)/, 1] or abort 'ARGOCD_VERSION not found in the Makefile'
argo_k = YAML.safe_load(read.call('platform/eks/argocd/kustomization.yaml'))
argo_img = (argo_k['images'] || []).find { |i| i['name'] == 'quay.io/argoproj/argocd' } || {}
argo_mem = lambda do |kind, name|
  p = (argo_k['patches'] || []).find { |x| x.dig('target', 'kind') == kind && x.dig('target', 'name') == name }
  YAML.safe_load(p.to_h['patch'].to_s).to_h.dig('spec', 'template', 'spec', 'containers', 0, 'resources', 'requests', 'memory').to_s
end
mi = ->(s) { s =~ /\A(\d+)(Mi|Gi)\z/ ? Regexp.last_match(1).to_i * (Regexp.last_match(2) == 'Gi' ? 1024 : 1) : 0 }
{
  "must install exactly ArgoCD #{argo_version}, the version kind runs (Makefile)" =>
    argo_k['resources'] == ["https://raw.githubusercontent.com/argoproj/argo-cd/#{argo_version}/manifests/install.yaml"],
  'must install into the argocd namespace' => argo_k['namespace'] == 'argocd',
  "the ArgoCD image must be pinned: tag #{argo_version} with a sha256 digest" =>
    argo_img['newTag'] == argo_version && argo_img['digest'].to_s =~ digest,
  'the application controller needs a memory request of at least 1Gi (it uses about 560 MB on kind; Fargate gives 0.5 GB without one)' =>
    mi.call(argo_mem.call('StatefulSet', 'argocd-application-controller')) >= 1024,
  'the repo server needs a memory request of at least 768Mi (it renders the Helm charts)' =>
    mi.call(argo_mem.call('Deployment', 'argocd-repo-server')) >= 768,
}.each { |msg, ok| bad << "ArgoCD on EKS: #{msg}" unless ok }

# --- the slice as a whole --------------------------------------------------
# Every file in the EKS folder must be exactly one Application (the root
# app applies whatever is there), each name once, each one for this
# cluster, and every Fargate namespace must be used by something.
app_names = []
files.each do |f|
  docs = YAML.load_stream(File.read(f)).compact
  bad << "#{File.basename(f)}: must contain exactly one Application and nothing else" unless
    docs.size == 1 && docs[0]['kind'] == 'Application'
  docs.each do |a|
    next unless a['kind'] == 'Application'

    app_names << a.dig('metadata', 'name')
    bad << "#{File.basename(f)}: Application must live in the argocd namespace" unless a.dig('metadata', 'namespace') == 'argocd'
    bad << "#{File.basename(f)}: must deploy to this cluster (https://kubernetes.default.svc)" unless
      a.dig('spec', 'destination', 'server') == 'https://kubernetes.default.svc'
    bad << "#{File.basename(f)}: must sync automatically with prune and self-heal (nobody clicks Sync in a billed session)" unless
      a.dig('spec', 'syncPolicy', 'automated') == { 'prune' => true, 'selfHeal' => true }
  end
end
app_names.group_by { |n| n }.each { |n, c| bad << "EKS slice: Application #{n} is defined #{c.size} times" if c.size > 1 }
bad << 'EKS slice: an app is named root; it would replace the root app' if app_names.include?('root')
used = apps.values.map { |a| a.dig('spec', 'destination', 'namespace') }.uniq + ['argocd']
(fargate - used).each do |ns|
  bad << "EKS slice: namespace #{ns} has a Fargate profile but no app uses it (a leftover, or a missing app)"
end

if bad.empty?
  puts "eks-apps-test: OK (#{files.size} app(s), #{fargate.size} Fargate namespaces)"
else
  bad.each { |b| puts "FAIL #{b}" }
  exit 1
end
