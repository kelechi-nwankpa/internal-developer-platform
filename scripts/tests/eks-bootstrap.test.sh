#!/usr/bin/env bash
# Unit tests for scripts/eks-bootstrap.sh. No AWS calls, no cluster.
# Run: make bootstrap-test   (or: bash scripts/tests/eks-bootstrap.test.sh)
#
# Part 1: the value checks. Only an exact role ARN may reach a file.
# Part 2: rendering the REAL templates in platform/eks/bootstrap.
# Part 3: the whole bootstrap against a fake `aws` and a fake `kubectl`
#         that record every call. The record must show the right order,
#         and that nothing is ever applied to the wrong cluster.

set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/eks-bootstrap.sh
source "$HERE/../eks-bootstrap.sh"

PASSED=0; FAILED=0
expect() { # expect <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then PASSED=$((PASSED + 1)); printf '  ok   %s\n' "$1"
  else FAILED=$((FAILED + 1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi
}
rc_of() { "$@" >/dev/null 2>&1; echo $?; }

ACCOUNT=111122223333
AWS_REGION=eu-west-1
CLUSTER_STACK=ClusterStack
OIDC="arn:aws:iam::$ACCOUNT:oidc-provider/oidc.eks.eu-west-1.amazonaws.com/id/0123456789ABCDEF0123456789ABCDEF"
ENDPOINT="https://0123456789ABCDEF0123456789ABCDEF.gr7.eu-west-1.eks.amazonaws.com"
role() { echo "arn:aws:iam::$ACCOUNT:role/ClusterStack-$1-AbC123xyz"; }

# outputs [key=value ...]   a describe-stacks response; overrides replace
# or (with an empty value) remove a key.
outputs() {
  local base o
  base="ClusterAdminRoleArn=$(role Admin)
LoadBalancerControllerRoleArn=$(role Lbc)
CertManagerRoleArn=$(role CertManager)
ExternalDnsRoleArn=$(role ExternalDns)
CrossplaneS3ProviderRoleArn=$(role XpS3)
CrossplaneIamProviderRoleArn=$(role XpIam)
OidcProviderArn=$OIDC"
  for o in "$@"; do
    base=$(grep -v "^${o%%=*}=" <<<"$base")
    [[ -z "${o#*=}" ]] || base="$base"$'\n'"$o"
  done
  jq -Rn '[inputs | select(length > 0) | capture("^(?<OutputKey>[^=]+)=(?<OutputValue>.*)$")] | {Stacks: [{Outputs: .}]}' <<<"$base"
}

echo "values: only an exact ARN is accepted"
expect "a role ARN" "0" "$(rc_of valid_value CertManagerRoleArn "$(role CertManager)")"
expect "the OIDC provider ARN" "0" "$(rc_of valid_value OidcProviderArn "$OIDC")"
expect "a role ARN where the OIDC provider belongs → refused" "1" "$(rc_of valid_value OidcProviderArn "$(role X)")"
expect "an OIDC provider of another region → refused" "1" \
  "$(rc_of valid_value OidcProviderArn "${OIDC/eu-west-1/us-east-1}")"
expect "a value with a newline and extra YAML → refused" "1" \
  "$(rc_of valid_value CertManagerRoleArn "$(role X)"$'\n''  evil: true')"
expect "a value with a space → refused" "1" "$(rc_of valid_value CertManagerRoleArn "$(role X) x")"
expect "a user ARN, not a role → refused" "1" "$(rc_of valid_value CertManagerRoleArn "arn:aws:iam::$ACCOUNT:user/someone")"
expect "an empty value → refused" "1" "$(rc_of valid_value CertManagerRoleArn "")"
expect "a key the script does not know → refused" "1" "$(rc_of valid_value VpcId "vpc-123")"

echo "outputs: all present, well-formed, in our account"
OUTPUTS=$(outputs)
expect "a complete set" "0" "$(rc_of check_outputs "$ACCOUNT")"
expect "logged in to another account → refused" "1" "$(rc_of check_outputs 999999999999)"
OUTPUTS=$(outputs ExternalDnsRoleArn=)
expect "one output missing → refused" "1" "$(rc_of check_outputs "$ACCOUNT")"
OUTPUTS=$(outputs "CertManagerRoleArn=arn:aws:iam::999999999999:role/other")
expect "one role in another account → refused" "1" "$(rc_of check_outputs "$ACCOUNT")"
OUTPUTS=$(outputs "CrossplaneIamProviderRoleArn=not-an-arn")
expect "one malformed value → refused" "1" "$(rc_of check_outputs "$ACCOUNT")"

echo "rendering the real templates"
OUTPUTS=$(outputs)
ALL=""
for f in "$BOOTSTRAP_DIR"/*.yaml; do
  out=$(render "$f" 2>&1); rc=$?
  expect "$(basename "$f") renders" "0" "$rc"
  expect "$(basename "$f") has no placeholder left" "0" "$(grep -cE '__[A-Z0-9_]+__' <<<"$out")"
  ALL="$ALL"$'\n'"$out"
done
expect "each provider gets its own role" \
  "$(role XpS3)|$(role XpIam)" \
  "$(grep -A8 'name: provider-aws-s3' <<<"$ALL" | grep -o 'arn:aws:iam::[^ ]*' | head -1)|$(grep -A8 'name: provider-aws-iam' <<<"$ALL" | grep -o 'arn:aws:iam::[^ ]*' | head -1)"
expect "every role output is used by exactly one ServiceAccount" "1 1 1 1 1" \
  "$(for k in Lbc CertManager ExternalDns XpS3 XpIam; do grep -c "role-arn: $(role $k)\$" <<<"$ALL"; done | tr '\n' ' ' | sed 's/ $//')"
expect "the admin role is never written into the cluster" "0" "$(grep -c "$(role Admin)" <<<"$ALL")"
expect "the EnvironmentConfig is held back until Crossplane exists" "0" \
  "$(early_templates | grep -c "$LATE_TEMPLATE")"
expect "…and is the only template held back" "$(($(find "$BOOTSTRAP_DIR" -maxdepth 1 -name '*.yaml' | wc -l) - 1))" "$(early_templates | wc -l | tr -d ' ')"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/eks-bootstrap-test.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT
printf 'kind: X\nvalue: __SOMETHING_NEW__\n' >"$TMP/unknown.yaml"
expect "a template with an unknown placeholder → refused, nothing printed" "1|" \
  "$(out=$(render "$TMP/unknown.yaml" 2>/dev/null); echo "$?|$out")"
OUTPUTS=$(outputs | jq --arg v "arn:aws:iam::$ACCOUNT:role/x"$'\n''  injected: true' '(.Stacks[0].Outputs[] | select(.OutputKey == "CertManagerRoleArn") | .OutputValue) = $v')
expect "a malformed value never reaches a rendered file" "1|" \
  "$(out=$(render "$BOOTSTRAP_DIR/cert-manager-sa.yaml" 2>/dev/null); echo "$?|$out")"

echo "the list checked in step 7 matches the templates"
OUTPUTS=$(outputs)
while IFS= read -r pair; do
  id="${pair%%=*}"
  expect "$id is created by a template, with the role from ${pair#*=}" "1" \
    "$(grep -B12 "role-arn: $(output_of "${pair#*=}")\$" <<<"$ALL" | grep -c "^  namespace: ${id%%/*}\$")"
done <<<"$SERVICE_ACCOUNTS"
expect "…and no template ServiceAccount is missing from the list" \
  "$(grep -c 'eks.amazonaws.com/role-arn' <<<"$ALL")" "$(wc -l <<<"$SERVICE_ACCOUNTS" | tr -d ' ')"

# ── Part 3: fakes ─────────────────────────────────────────────────────────
FAKE="$TMP/bin"; mkdir -p "$FAKE"
export FAKE_LOG="$TMP/calls.log" FAKE_OUTPUTS="$TMP/outputs.json" FAKE_STATE="$TMP/state"
export FAKE_ACCOUNT="$ACCOUNT" FAKE_ENDPOINT="$ENDPOINT"
outputs >"$FAKE_OUTPUTS"

cat >"$FAKE/aws" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "sts get-caller-identity"*) echo "$FAKE_ACCOUNT" ;;
  "cloudformation describe-stacks"*) [[ -z "${FAKE_NO_STACK:-}" ]] || exit 254; cat "$FAKE_OUTPUTS" ;;
  "eks describe-cluster"*) echo "$FAKE_ENDPOINT" ;;
  "eks update-kubeconfig"*) echo "aws eks update-kubeconfig" >>"$FAKE_LOG" ;;
  *) echo "fake aws: unexpected call: $*" >&2; exit 1 ;;
esac
EOF
cat >"$FAKE/kubectl" <<'EOF'
#!/usr/bin/env bash
# Every call must name the script's own kubeconfig and context.
if [[ "$1 $3" != "--kubeconfig --context" || "$4" != "idp-eks" ]]; then
  echo "kubectl WITHOUT the EKS kubeconfig: $*" >>"$FAKE_LOG"; exit 1
fi
kc="$2"; shift 4
case "$*" in
  "config view"*) echo "${FAKE_KUBECONFIG_SERVER:-$FAKE_ENDPOINT}" ;;
  "get namespace kube-system") [[ -z "${FAKE_CLUSTER_DOWN:-}" ]] ;;
  "create namespace argocd --dry-run=client -o yaml") echo "kind: Namespace" ;;
  "apply -f -")
    doc=$(cat)
    what=$(grep -E '^kind: ' <<<"$doc" | sed 's/kind: //' | tr '\n' '+' | sed 's/+$//')
    echo "kubectl apply $what" >>"$FAKE_LOG"
    # Remember ServiceAccount annotations for step 7.
    awk '/^kind: ServiceAccount/{sa=1} sa&&/^  name:/{n=$2} sa&&/^  namespace:/{ns=$2} sa&&/role-arn:/{print ns"/"n"="$2; sa=0}' \
      <<<"$doc" >>"$FAKE_STATE" ;;
  "apply --server-side --force-conflicts -k "*) echo "kubectl apply -k ${5##*/platform/}" >>"$FAKE_LOG"; [[ -z "${FAKE_ARGOCD_FAILS:-}" ]] ;;
  "-n argocd wait"*|"-n argocd rollout status"*) : ;;
  "apply -f "*) echo "kubectl apply -f ${3##*/platform/}" >>"$FAKE_LOG" ;;
  "get crd "*)
    # Crossplane "arrives" on the third look.
    n=$(grep -c '^crd-look$' "$FAKE_STATE" 2>/dev/null); echo crd-look >>"$FAKE_STATE"
    [[ -z "${FAKE_NO_CROSSPLANE:-}" && "$n" -ge 2 ]] ;;
  "wait --for=condition=Established"*) : ;;
  "-n "*" get serviceaccount "*)
    ns="$2"; name="$5"
    [[ "${FAKE_WRONG_SA:-}" == "$ns/$name" ]] && { echo "arn:aws:iam::$FAKE_ACCOUNT:role/some-other-role"; exit 0; }
    grep "^$ns/$name=" "$FAKE_STATE" | tail -1 | cut -d= -f2 ;;
  *) echo "fake kubectl: unexpected call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$FAKE/aws" "$FAKE/kubectl"

bootstrap() { # [VAR=value ...] -- [args]   prints "<exit code>|<last line>"
  local out rc envs=()
  while [[ "${1:-}" != "--" ]]; do envs+=("$1"); shift; done; shift
  : >"$FAKE_LOG"; : >"$FAKE_STATE"
  out=$(env "${envs[@]}" PATH="$FAKE:$PATH" AWS_REGION=eu-west-1 CLUSTER_NAME=idp CLUSTER_STACK=ClusterStack \
    ARGOCD_VERSION="$ARGOCD_VERSION" EKS_KUBECONFIG="$TMP/kubeconfig" WAIT_SECS=0 \
    bash "$HERE/../eks-bootstrap.sh" "$@" 2>&1); rc=$?
  printf '%s\n' "$out" >"$TMP/last-output.txt"
  printf '%s|%s' "$rc" "$(tail -1 <<<"$out" | sed $'s/\033\\[[0-9;]*m//g')"
}
# The ArgoCD version the folder installs (the Makefile passes the same).
ARGOCD_VERSION=$(grep -oE 'argo-cd/v[0-9.]+/manifests' "$ARGOCD_DIR/kustomization.yaml" | cut -d/ -f2)

echo "whole bootstrap (fake aws + fake kubectl)"
result=$(bootstrap X=0 -- --yes)
expect "normal run → verified, exit 0" "0|  kubectl get pods -A | grep -v Running   # a Pending pod means a namespace without a Fargate profile" "$result"
expect "order: credentials, ServiceAccounts, ArgoCD, root app, then the EnvironmentConfig" \
  "aws eks update-kubeconfig
kubectl apply ServiceAccount
kubectl apply Namespace+ServiceAccount
kubectl apply Namespace+ServiceAccount+ServiceAccount
kubectl apply Namespace+ServiceAccount
kubectl apply Namespace
kubectl apply -k eks/argocd
kubectl apply -f argocd/root-app-eks.yaml
kubectl apply EnvironmentConfig" "$(cat "$FAKE_LOG")"
expect "no kubectl call without the script's own kubeconfig" "0" "$(grep -c 'WITHOUT' "$FAKE_LOG")"

result=$(bootstrap FAKE_KUBECONFIG_SERVER=https://127.0.0.1:6443 -- --yes)
expect "kubeconfig points at another cluster (kind) → stops" \
  "1|the kubeconfig does not point at cluster idp; nothing was changed" "$result"
expect "…and nothing was applied" "0" "$(grep -c 'kubectl apply' "$FAKE_LOG")"

result=$(bootstrap FAKE_ENDPOINT=https://evil.example.com -- --yes)
expect "AWS reports an address that is not EKS → stops, nothing applied" \
  "1|0" "${result%%|*}|$(grep -c 'kubectl apply' "$FAKE_LOG")"

result=$(bootstrap FAKE_CLUSTER_DOWN=1 -- --yes)
expect "cluster does not answer → stops, nothing applied" "1|0" "${result%%|*}|$(grep -c 'kubectl apply' "$FAKE_LOG")"

result=$(bootstrap FAKE_NO_STACK=1 -- --yes)
expect "no ClusterStack → stops before touching anything" "1|" "${result%%|*}|$(cat "$FAKE_LOG")"

outputs CertManagerRoleArn= >"$FAKE_OUTPUTS"
result=$(bootstrap X=0 -- --yes)
expect "an output missing → stops before touching anything" "1|" "${result%%|*}|$(cat "$FAKE_LOG")"
outputs >"$FAKE_OUTPUTS"

result=$(bootstrap FAKE_ACCOUNT=999999999999 -- --yes)
expect "logged in to another account → stops before touching anything" "1|" "${result%%|*}|$(cat "$FAKE_LOG")"

result=$(bootstrap FAKE_ARGOCD_FAILS=1 -- --yes)
expect "ArgoCD install fails → the root app is never applied" "1|0" "${result%%|*}|$(grep -c 'root-app' "$FAKE_LOG")"

result=$(bootstrap FAKE_NO_CROSSPLANE=1 WAIT_ROUNDS=3 -- --yes)
expect "Crossplane never arrives → fails, EnvironmentConfig not applied" "1|0" \
  "${result%%|*}|$(grep -c 'EnvironmentConfig' "$FAKE_LOG")"

result=$(bootstrap FAKE_WRONG_SA=external-dns/external-dns -- --yes)
expect "a ServiceAccount carries another role → NOT verified, exit 1" \
  "1|BOOTSTRAP NOT VERIFIED. A controller without its role fails later with 'access denied'." "$result"

echo "plan mode changes nothing"
result=$(bootstrap X=0 -- --plan)
expect "exit 0, no kubectl call, no kubeconfig written" "0||no" \
  "${result%%|*}|$(cat "$FAKE_LOG")|$([[ -e "$TMP/kubeconfig" ]] && echo yes || echo no)"
expect "the plan never prints the account id" "0" "$(grep -c "$ACCOUNT" "$TMP/last-output.txt")"
result=$(bootstrap X=0 -- --yes)
expect "a real run never prints the account id either" "0" "$(grep -c "$ACCOUNT" "$TMP/last-output.txt")"

echo
if [[ $FAILED -eq 0 ]]; then echo "bootstrap-test: OK ($PASSED checks)"; else echo "bootstrap-test: $FAILED FAILED, $PASSED passed"; exit 1; fi
