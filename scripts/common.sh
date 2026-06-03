#!/usr/bin/env bash
# shellcheck shell=bash

if [[ -n "${EKS_NETWORK_DELAY_COMMON_SOURCED:-}" ]]; then
  return 0
fi
EKS_NETWORK_DELAY_COMMON_SOURCED=1

COMMON_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${COMMON_SCRIPT_DIR}/.." && pwd)"

CLUSTER_NAME="${CLUSTER_NAME:-eks-network-delay}"
AWS_REGION="${AWS_REGION:-us-east-1}"
KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.35}"
STATE_DIR="${STATE_DIR:-${REPO_ROOT}/.generated/aws}"
STATE_FILE="${STATE_FILE:-${STATE_DIR}/${CLUSTER_NAME}.env}"
DRY_RUN="${DRY_RUN:-false}"
DRY_RUN_LOG="${DRY_RUN_LOG:-}"

AWS_LOAD_BALANCER_CONTROLLER_CHART_VERSION="${AWS_LOAD_BALANCER_CONTROLLER_CHART_VERSION:-3.4.0}"
AWS_LOAD_BALANCER_CONTROLLER_POLICY_VERSION="${AWS_LOAD_BALANCER_CONTROLLER_POLICY_VERSION:-v3.4.0}"
AWS_LOAD_BALANCER_CONTROLLER_POLICY_NAME="${AWS_LOAD_BALANCER_CONTROLLER_POLICY_NAME:-}"
AWS_LOAD_BALANCER_CONTROLLER_ROLE_NAME="${AWS_LOAD_BALANCER_CONTROLLER_ROLE_NAME:-}"

log() {
  printf '[eks-network-delay] %s\n' "$*"
}

warn() {
  printf '[eks-network-delay] WARN: %s\n' "$*" >&2
}

fail() {
  printf '[eks-network-delay] ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  local name="$1"
  command -v "${name}" >/dev/null 2>&1 || fail "Missing required command: ${name}"
}

bool_is_true() {
  [[ "$1" == "true" || "$1" == "1" || "$1" == "yes" ]]
}

load_env_file() {
  local env_file="$1"
  local line key value

  [[ -f "${env_file}" ]] || return 0

  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line}" || "${line}" == \#* ]] && continue
    [[ "${line}" == export\ * ]] && line="${line#export }"
    [[ "${line}" == *=* ]] || continue

    key="${line%%=*}"
    value="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    [[ "${key}" == [A-Za-z_][A-Za-z0-9_]* ]] || continue
    [[ -z "${!key:-}" ]] || continue

    if [[ "${value}" == \"*\" && "${value}" == *\" ]]; then
      value="${value:1:${#value}-2}"
    elif [[ "${value}" == \'*\' && "${value}" == *\' ]]; then
      value="${value:1:${#value}-2}"
    fi

    export "${key}=${value}"
  done < "${env_file}"
}

state_load() {
  [[ -f "${STATE_FILE}" ]] || return 0
  # shellcheck source=/dev/null
  source "${STATE_FILE}"
}

state_set() {
  local key="$1"
  local value="$2"
  local tmp

  mkdir -p "$(dirname "${STATE_FILE}")"
  tmp="$(mktemp "${STATE_FILE}.XXXXXX")"

  if [[ -f "${STATE_FILE}" ]]; then
    grep -v -E "^${key}=" "${STATE_FILE}" > "${tmp}" || true
  fi

  printf '%s=%q\n' "${key}" "${value}" >> "${tmp}"
  mv "${tmp}" "${STATE_FILE}"
}

state_note_defaults() {
  mkdir -p "${STATE_DIR}"
  state_set CLUSTER_NAME "${CLUSTER_NAME}"
  state_set AWS_REGION "${AWS_REGION}"
  state_set KUBERNETES_VERSION "${KUBERNETES_VERSION}"
}

record_dry_run() {
  local rendered=""
  local arg

  for arg in "$@"; do
    printf -v rendered '%s %q' "${rendered}" "${arg}"
  done
  rendered="${rendered# }"
  printf '[dry-run] %s\n' "${rendered}"
  if [[ -n "${DRY_RUN_LOG}" ]]; then
    printf '%s\n' "${rendered}" >> "${DRY_RUN_LOG}"
  fi
}

run_cmd() {
  if bool_is_true "${DRY_RUN}"; then
    record_dry_run "$@"
    return 0
  fi

  "$@"
}

require_prerequisites() {
  local required=(
    aws
    curl
    eksctl
    helm
    jq
    kubectl
    ssh-keygen
  )
  local cmd

  for cmd in "${required[@]}"; do
    require_cmd "${cmd}"
  done
}

ensure_aws_auth() {
  require_cmd aws

  if aws sts get-caller-identity --region "${AWS_REGION}" --output json >/dev/null 2>&1; then
    return 0
  fi

  warn "AWS identity check failed; trying duo-sso once."
  require_cmd duo-sso
  duo-sso

  aws sts get-caller-identity --region "${AWS_REGION}" --output json >/dev/null 2>&1 \
    || fail "AWS authentication still failed after duo-sso."
}

validate_eks_version() {
  local version="$1"
  local found
  local query

  [[ "${version}" =~ ^[0-9]+[.][0-9]+$ ]] \
    || fail "KUBERNETES_VERSION must look like 1.35, got: ${version}"

  query="clusterVersions[?clusterVersion=='${version}' && versionStatus!='UNSUPPORTED'].clusterVersion | [0]"
  found="$(aws eks describe-cluster-versions \
    --region "${AWS_REGION}" \
    --include-all \
    --cluster-versions "${version}" \
    --query "${query}" \
    --output text 2>/dev/null || true)"

  if [[ "${found}" != "${version}" ]]; then
    fail "EKS Kubernetes version ${version} is not available in ${AWS_REGION}. Choose a supported version or override KUBERNETES_VERSION."
  fi
}

ensure_ec2_key_pair() {
  local public_key_file

  EC2_KEY_NAME="${EC2_KEY_NAME:-${CLUSTER_NAME}-router}"
  SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-${STATE_DIR}/${EC2_KEY_NAME}.pem}"
  public_key_file="${SSH_PRIVATE_KEY_FILE}.pub"

  mkdir -p "${STATE_DIR}"

  if [[ ! -f "${SSH_PRIVATE_KEY_FILE}" ]]; then
    log "Generating local router key at ${SSH_PRIVATE_KEY_FILE}"
    run_cmd ssh-keygen -t rsa -b 4096 -m PEM -f "${SSH_PRIVATE_KEY_FILE}" -N "" -C "${EC2_KEY_NAME}"
    run_cmd chmod 600 "${SSH_PRIVATE_KEY_FILE}"
  fi

  if [[ ! -f "${public_key_file}" && -f "${SSH_PRIVATE_KEY_FILE}" ]]; then
    ssh-keygen -y -f "${SSH_PRIVATE_KEY_FILE}" > "${public_key_file}"
  fi

  if aws ec2 describe-key-pairs \
    --region "${AWS_REGION}" \
    --key-names "${EC2_KEY_NAME}" >/dev/null 2>&1; then
    log "Reusing EC2 key pair ${EC2_KEY_NAME}"
  else
    [[ -f "${public_key_file}" ]] || fail "Missing public key file for import: ${public_key_file}"
    run_cmd aws ec2 import-key-pair \
      --region "${AWS_REGION}" \
      --key-name "${EC2_KEY_NAME}" \
      --public-key-material "fileb://${public_key_file}" >/dev/null
  fi

  state_set EC2_KEY_NAME "${EC2_KEY_NAME}"
  state_set SSH_PRIVATE_KEY_FILE "${SSH_PRIVATE_KEY_FILE}"
}

disable_router_source_dest_checks() {
  local instance_id="$1"
  local eni_id
  shift

  [[ -n "${instance_id}" ]] || fail "Missing router instance id."

  run_cmd aws ec2 modify-instance-attribute \
    --region "${AWS_REGION}" \
    --instance-id "${instance_id}" \
    --no-source-dest-check

  for eni_id in "$@"; do
    [[ -n "${eni_id}" ]] || continue
    run_cmd aws ec2 modify-network-interface-attribute \
      --region "${AWS_REGION}" \
      --network-interface-id "${eni_id}" \
      --no-source-dest-check
  done
}

install_aws_load_balancer_controller() {
  local cluster_name="$1"
  local region="$2"
  local vpc_id="$3"
  local account_id
  local policy_arn
  local policy_file
  local policy_name
  local role_name

  [[ -n "${cluster_name}" && -n "${region}" && -n "${vpc_id}" ]] \
    || fail "install_aws_load_balancer_controller requires cluster, region, and VPC id."

  mkdir -p "${STATE_DIR}"
  policy_file="${STATE_DIR}/aws-load-balancer-controller-iam-policy-${AWS_LOAD_BALANCER_CONTROLLER_POLICY_VERSION}.json"
  policy_name="${AWS_LOAD_BALANCER_CONTROLLER_POLICY_NAME:-${cluster_name}-AWSLoadBalancerControllerIAMPolicy}"
  role_name="${AWS_LOAD_BALANCER_CONTROLLER_ROLE_NAME:-${cluster_name}-aws-load-balancer-controller}"

  run_cmd helm repo add eks https://aws.github.io/eks-charts
  run_cmd helm repo update eks

  if [[ ! -f "${policy_file}" ]]; then
    run_cmd curl -fsSL \
      "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/${AWS_LOAD_BALANCER_CONTROLLER_POLICY_VERSION}/docs/install/iam_policy.json" \
      -o "${policy_file}"
  fi

  account_id="$(aws sts get-caller-identity --region "${region}" --query Account --output text)"
  policy_arn="arn:aws:iam::${account_id}:policy/${policy_name}"

  if aws iam get-policy --policy-arn "${policy_arn}" >/dev/null 2>&1; then
    log "Reusing IAM policy ${policy_arn}"
  else
    run_cmd aws iam create-policy \
      --policy-name "${policy_name}" \
      --policy-document "file://${policy_file}" >/dev/null
  fi

  run_cmd eksctl utils associate-iam-oidc-provider \
    --cluster "${cluster_name}" \
    --region "${region}" \
    --approve

  run_cmd eksctl create iamserviceaccount \
    --cluster "${cluster_name}" \
    --region "${region}" \
    --namespace kube-system \
    --name aws-load-balancer-controller \
    --role-name "${role_name}" \
    --attach-policy-arn "${policy_arn}" \
    --approve \
    --override-existing-serviceaccounts

  run_cmd helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
    --version "${AWS_LOAD_BALANCER_CONTROLLER_CHART_VERSION}" \
    --namespace kube-system \
    --set "clusterName=${cluster_name}" \
    --set "region=${region}" \
    --set "vpcId=${vpc_id}" \
    --set serviceAccount.create=false \
    --set serviceAccount.name=aws-load-balancer-controller

  run_cmd kubectl -n kube-system rollout status deployment/aws-load-balancer-controller --timeout=5m
}
