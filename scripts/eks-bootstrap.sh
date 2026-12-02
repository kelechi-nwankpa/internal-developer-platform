#!/usr/bin/env bash
# eks-bootstrap.sh — turn an empty EKS cluster into the running platform
# slice. Run: make eks-bootstrap   (or: make eks-bootstrap-plan)
#
# WHY this exists: almost everything on the cluster comes from Git
# through ArgoCD. Three things cannot:
#   - ArgoCD itself (it cannot install itself from nothing);
#   - the ServiceAccounts that carry IAM roles. Each needs one role ARN,
#     which contains the AWS account id and a name CloudFormation makes
#     up per session, so it is not in Git (ADR-0037);
#   - the EnvironmentConfig that tells Crossplane which cluster it is on
#     (same reason, ADR-0034).
# Done by hand that is about fifteen commands while the cluster bills,
# and one pasted ARN in the wrong ServiceAccount is an "access denied"
# an hour later. This script does it the same way every time.
#
# THE ORDER (each step needs the one before it):
#   1. read the role ARNs from the ClusterStack outputs, and check them
#   2. get credentials for the cluster, and check it IS that cluster
#   3. create the ServiceAccounts   BEFORE ArgoCD, so no controller
#                                   ever starts without its role
#   4. install ArgoCD               platform/eks/argocd
#   5. apply the root app           from here on Git drives everything
#   6. create the EnvironmentConfig AFTER Crossplane is installed (its
#                                   type comes with Crossplane)
#   7. check every ServiceAccount carries the right role
#
# It can be run again at any time: every step is an "apply".
#
# SAFETY:
#   - It never uses your normal kubeconfig. It writes its own file
#     (EKS_KUBECONFIG) and passes it to every kubectl call, so it cannot
#     apply anything to kind, whatever your current context is.
#   - Before the first change it compares the API server address in that
#     file with the one AWS reports for the cluster. No match, no change.
#   - Values read from AWS are checked against the exact shape of a role
#     ARN before they go into a file, and must all be in the account you
#     are logged in to.
#   - A template with a placeholder left over is never applied.
#   - Account ids are masked in everything it prints.
# `--plan` reads from AWS, prints what it would do and changes nothing.
#
# This is the documented-runbook exception to "no kubectl apply on a
# real cluster" (CLAUDE.md §9, ADR-0037).
#
# Configuration (from the Makefile):
#   AWS_REGION  CLUSTER_NAME  CLUSTER_STACK  ARGOCD_VERSION
#
# The functions up to `main` are small and unit-tested by
# scripts/tests/eks-bootstrap.test.sh, which sources this file.

set -uo pipefail

RED=$'\033[1;31m'; GREEN=$'\033[1;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[1;34m'; RESET=$'\033[0m'

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
BOOTSTRAP_DIR="$REPO_ROOT/platform/eks/bootstrap"
ARGOCD_DIR="$REPO_ROOT/platform/eks/argocd"
ROOT_APP="$REPO_ROOT/platform/argocd/root-app-eks.yaml"
EKS_KUBECONFIG="${EKS_KUBECONFIG:-$HOME/.kube/idp-eks.config}"
EKS_CONTEXT="idp-eks"
WAIT_ROUNDS="${WAIT_ROUNDS:-40}"  # × WAIT_SECS = how long to wait for Crossplane
WAIT_SECS="${WAIT_SECS:-15}"
ARGOCD_TIMEOUT="${ARGOCD_TIMEOUT:-10m}" # Fargate: about a minute per pod

# Applied in step 6, not with the ServiceAccounts in step 3.
LATE_TEMPLATE="crossplane-environment.yaml"
ENV_CRD="environmentconfigs.apiextensions.crossplane.io"

# placeholder in a template = ClusterStack output that fills it
PLACEHOLDERS='__LB_CONTROLLER_ROLE_ARN__=LoadBalancerControllerRoleArn
__CERT_MANAGER_ROLE_ARN__=CertManagerRoleArn
__EXTERNAL_DNS_ROLE_ARN__=ExternalDnsRoleArn
__CROSSPLANE_S3_PROVIDER_ROLE_ARN__=CrossplaneS3ProviderRoleArn
__CROSSPLANE_IAM_PROVIDER_ROLE_ARN__=CrossplaneIamProviderRoleArn
__OIDC_PROVIDER_ARN__=OidcProviderArn'

# namespace/ServiceAccount = ClusterStack output its role-arn must equal
# (step 7). `make eks-apps-test` checks this list against the templates.
SERVICE_ACCOUNTS='kube-system/aws-load-balancer-controller=LoadBalancerControllerRoleArn
cert-manager/cert-manager=CertManagerRoleArn
external-dns/external-dns=ExternalDnsRoleArn
crossplane-system/provider-aws-s3=CrossplaneS3ProviderRoleArn
crossplane-system/provider-aws-iam=CrossplaneIamProviderRoleArn'

say() { printf '%s==> %s%s\n' "$BLUE" "$1" "$RESET"; }
fail() { printf '%s%s%s\n' "$RED" "$1" "$RESET" >&2; return 1; }
# Hides AWS account ids (12 digits) in anything printed.
mask() { sed -E 's/[0-9]{12}/<account>/g'; }

# ── Pure helpers (unit-tested) ───────────────────────────────────────────

# output_of <key>   reads one value from $OUTPUTS (describe-stacks JSON)
output_of() {
  jq -r --arg k "$1" '.Stacks[0].Outputs[]? | select(.OutputKey == $k) | .OutputValue' <<<"$OUTPUTS"
}

# valid_value <key> <value>   the exact shape expected, nothing else.
# A value that is not exactly an ARN never reaches a file or a command.
valid_value() {
  local key="$1" value="$2" role='^arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_-]{1,64}$'
  local oidc="^arn:aws:iam::[0-9]{12}:oidc-provider/oidc\\.eks\\.${AWS_REGION}\\.amazonaws\\.com/id/[A-Za-z0-9]{16,64}\$"
  case "$key" in
    OidcProviderArn) [[ "$value" =~ $oidc ]] ;;
    *RoleArn) [[ "$value" =~ $role ]] ;;
    *) return 1 ;;
  esac
}

# Every key the script uses: the placeholders' plus the admin role.
needed_keys() {
  { cut -d= -f2 <<<"$PLACEHOLDERS"; echo ClusterAdminRoleArn; } | sort -u
}

# check_outputs <account id>   all present, well-formed, in our account.
check_outputs() {
  local account="$1" key value rc=0
  for key in $(needed_keys); do
    value=$(output_of "$key")
    if [[ -z "$value" ]]; then
      fail "stack output $key is missing (is $CLUSTER_STACK deployed from the current code?)" || rc=1
    elif ! valid_value "$key" "$value"; then
      fail "stack output $key does not look like the ARN it should be; refusing to use it" || rc=1
    elif [[ "$value" != arn:aws:iam::"$account":* ]]; then
      fail "stack output $key is in another AWS account than the one you are logged in to" || rc=1
    fi
  done
  return $rc
}

# render <template file>   prints the file with every placeholder
# filled. Fails, printing nothing, if any placeholder is left over.
render() {
  local text pair ph value
  text=$(cat "$1") || return 1
  while IFS= read -r pair; do
    ph="${pair%%=*}"
    [[ "$text" == *"$ph"* ]] || continue
    value=$(output_of "${pair#*=}")
    valid_value "${pair#*=}" "$value" || { fail "no usable value for $ph in $(basename "$1")"; return 1; }
    text="${text//$ph/$value}"
  done <<<"$PLACEHOLDERS"
  if grep -qE '__[A-Z0-9_]+__' <<<"$text"; then
    fail "$(basename "$1") still has a placeholder nothing fills: $(grep -oE '__[A-Z0-9_]+__' <<<"$text" | sort -u | tr '\n' ' ')"
    return 1
  fi
  printf '%s\n' "$text"
}

# The templates applied in step 3, in a fixed order.
early_templates() {
  local f
  for f in "$BOOTSTRAP_DIR"/*.yaml; do
    [[ "$(basename "$f")" == "$LATE_TEMPLATE" ]] || echo "$f"
  done
}

# ── Talking to the cluster ───────────────────────────────────────────────

# EVERY kubectl call goes through here: own kubeconfig, own context.
kube() { kubectl --kubeconfig "$EKS_KUBECONFIG" --context "$EKS_CONTEXT" "$@"; }

# The kubeconfig must point at the API server AWS reports for our
# cluster, and that must be an EKS address in our region.
check_cluster() {
  local want have
  want=$(aws eks describe-cluster --region "$AWS_REGION" --name "$CLUSTER_NAME" \
    --query cluster.endpoint --output text) || { fail "cannot read cluster $CLUSTER_NAME from AWS"; return 1; }
  have=$(kube config view --minify -o 'jsonpath={.clusters[0].cluster.server}') || { fail "cannot read $EKS_KUBECONFIG"; return 1; }
  [[ "$want" =~ ^https://[A-Za-z0-9]+\.[a-z0-9]+\.${AWS_REGION}\.eks\.amazonaws\.com$ ]] ||
    { fail "AWS reports an API server address that is not an EKS address in $AWS_REGION"; return 1; }
  [[ -n "$have" && "$have" == "$want" ]] ||
    { fail "the kubeconfig does not point at cluster $CLUSTER_NAME; nothing was changed"; return 1; }
  kube get namespace kube-system >/dev/null 2>&1 ||
    { fail "the cluster does not answer (still starting, or no access through the admin role)"; return 1; }
}

apply_template() { # <template file>
  local doc
  doc=$(render "$1") || return 1
  kube apply -f - <<<"$doc" | mask
  return "${PIPESTATUS[0]}"
}

install_argocd() {
  kube create namespace argocd --dry-run=client -o yaml | kube apply -f - || return 1
  # Server-side: one of ArgoCD's types is too large for a client-side
  # apply (ADR-0014).
  kube apply --server-side --force-conflicts -k "$ARGOCD_DIR" >/dev/null || return 1
  kube -n argocd wait --for=condition=Available deployment --all --timeout="$ARGOCD_TIMEOUT" >/dev/null || return 1
  kube -n argocd rollout status statefulset/argocd-application-controller --timeout="$ARGOCD_TIMEOUT" >/dev/null
}

# Crossplane is installed by ArgoCD some minutes after the root app.
wait_for_crossplane() {
  local round
  for round in $(seq 1 "$WAIT_ROUNDS"); do
    if kube get crd "$ENV_CRD" >/dev/null 2>&1 &&
      kube wait --for=condition=Established "crd/$ENV_CRD" --timeout=60s >/dev/null 2>&1; then
      return 0
    fi
    printf '  waiting for Crossplane (%s/%s)\n' "$round" "$WAIT_ROUNDS"
    sleep "$WAIT_SECS"
  done
  return 1
}

# Step 7: what is ON the cluster, not what we think we applied.
verify_service_accounts() {
  local pair id want have rc=0
  while IFS= read -r pair; do
    id="${pair%%=*}"
    want=$(output_of "${pair#*=}")
    have=$(kube -n "${id%%/*}" get serviceaccount "${id#*/}" \
      -o 'jsonpath={.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null)
    if [[ -n "$want" && "$have" == "$want" ]]; then
      printf '  ok   %s\n' "$id"
    else
      printf '%s  FAIL %s does not carry its role%s\n' "$RED" "$id" "$RESET"; rc=1
    fi
  done <<<"$SERVICE_ACCOUNTS"
  return $rc
}

print_plan() {
  local f pair
  echo "  cluster:      $CLUSTER_NAME in $AWS_REGION (stack $CLUSTER_STACK)"
  echo "  kubeconfig:   $EKS_KUBECONFIG (context $EKS_CONTEXT; your normal kubeconfig is not touched)"
  echo "  values read from the stack:"
  while IFS= read -r pair; do
    printf '    %-38s <- %-30s %s\n' "${pair%%=*}" "${pair#*=}" "$(output_of "${pair#*=}" | mask)"
  done <<<"$PLACEHOLDERS"
  echo "  step 3, ServiceAccounts:"
  for f in $(early_templates); do echo "    $(basename "$f")"; done
  echo "  step 4, ArgoCD $ARGOCD_VERSION:  platform/eks/argocd"
  echo "  step 5, root app:        platform/argocd/root-app-eks.yaml"
  echo "  step 6, after Crossplane: $LATE_TEMPLATE"
}

main() {
  local mode="run" t account f
  case "${1:-}" in
    --plan) mode="plan" ;;
    --yes) mode="yes" ;;
    "") ;;
    *) echo "usage: eks-bootstrap.sh [--plan|--yes]" >&2; exit 2 ;;
  esac
  : "${AWS_REGION:?set AWS_REGION}" "${CLUSTER_NAME:?set CLUSTER_NAME}" "${CLUSTER_STACK:?set CLUSTER_STACK}"
  : "${ARGOCD_VERSION:?set ARGOCD_VERSION}"
  for t in aws jq kubectl; do
    command -v "$t" >/dev/null 2>&1 || { echo "required tool not found: $t" >&2; exit 1; }
  done
  [[ -f "$ROOT_APP" && -d "$BOOTSTRAP_DIR" && -f "$ARGOCD_DIR/kustomization.yaml" ]] ||
    { echo "platform files not found under $REPO_ROOT" >&2; exit 1; }
  # The folder installs one ArgoCD version; the Makefile names one.
  grep -q "/argo-cd/$ARGOCD_VERSION/manifests/install.yaml" "$ARGOCD_DIR/kustomization.yaml" ||
    { echo "platform/eks/argocd does not install ArgoCD $ARGOCD_VERSION" >&2; exit 1; }

  say "1/7 read the role ARNs from $CLUSTER_STACK"
  account=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) ||
    { fail "AWS credentials not working; nothing was done"; exit 1; }
  OUTPUTS=$(aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$CLUSTER_STACK" --output json 2>/dev/null) ||
    { fail "stack $CLUSTER_STACK not found in $AWS_REGION; deploy it first (make aws-up)"; exit 1; }
  check_outputs "$account" || { fail "nothing was changed"; exit 1; }
  # Render everything now: a template problem must stop us before the
  # first change, not half way through.
  for f in "$BOOTSTRAP_DIR"/*.yaml; do
    render "$f" >/dev/null || { fail "nothing was changed"; exit 1; }
  done

  if [[ "$mode" == "plan" ]]; then
    say "what the bootstrap would do (nothing is changed)"
    print_plan
    exit 0
  fi
  if [[ "$mode" != "yes" ]]; then
    print_plan
    printf '%sThis installs ArgoCD and the platform slice on the EKS cluster %s. Continue? [y/N] %s' "$YELLOW" "$CLUSTER_NAME" "$RESET"
    read -r t; [[ "$t" == "y" ]] || { echo "Aborted. Nothing was changed."; exit 1; }
  fi

  say "2/7 get credentials for the cluster and check it is the right one"
  aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER_NAME" \
    --role-arn "$(output_of ClusterAdminRoleArn)" --kubeconfig "$EKS_KUBECONFIG" --alias "$EKS_CONTEXT" >/dev/null ||
    { fail "could not write $EKS_KUBECONFIG"; exit 1; }
  check_cluster || exit 1

  say "3/7 create the ServiceAccounts that carry IAM roles"
  for f in $(early_templates); do
    apply_template "$f" || { fail "could not apply $(basename "$f"); stopping before ArgoCD is installed"; exit 1; }
  done

  say "4/7 install ArgoCD $ARGOCD_VERSION (several minutes on Fargate)"
  install_argocd || { fail "ArgoCD did not become ready. Look at: kubectl --kubeconfig $EKS_KUBECONFIG -n argocd get pods"; exit 1; }

  say "5/7 apply the root app"
  kube apply -f "$ROOT_APP" || { fail "could not apply the root app"; exit 1; }

  say "6/7 wait for Crossplane, then tell it which cluster this is"
  wait_for_crossplane || { fail "Crossplane was not installed in time. Check the apps, then run this script again; it is safe to repeat."; exit 1; }
  apply_template "$BOOTSTRAP_DIR/$LATE_TEMPLATE" || { fail "could not apply $LATE_TEMPLATE"; exit 1; }

  say "7/7 check every ServiceAccount carries its role"
  verify_service_accounts || { fail "BOOTSTRAP NOT VERIFIED. A controller without its role fails later with 'access denied'."; exit 1; }

  printf '%sBootstrap complete and verified.%s\n' "$GREEN" "$RESET"
  printf 'Next:\n'
  printf '  export KUBECONFIG=%s\n' "$EKS_KUBECONFIG"
  printf '  kubectl -n argocd get applications      # all should reach Synced / Healthy\n'
  printf '  kubectl get pods -A | grep -v Running   # a Pending pod means a namespace without a Fargate profile\n'
}

# Run only when executed, not when sourced by the tests.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
