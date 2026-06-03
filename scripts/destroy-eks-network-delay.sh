#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

ASSUME_YES=false
DELETE_GENERATED_KEY="${DELETE_GENERATED_KEY:-true}"

usage() {
  cat <<'EOF'
Usage: destroy-eks-network-delay.sh [options]

Destroy resources recorded in .generated/aws/<cluster>.env.

Options:
  --cluster-name <name>    Default: eks-network-delay
  --region <region>       Default: us-east-1
  --yes                   Do not prompt
  --keep-key              Do not delete the generated EC2 key pair
  --help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cluster-name)
        CLUSTER_NAME="${2:?missing value for --cluster-name}"
        shift 2
        ;;
      --region)
        AWS_REGION="${2:?missing value for --region}"
        shift 2
        ;;
      --yes)
        ASSUME_YES=true
        shift
        ;;
      --keep-key)
        DELETE_GENERATED_KEY=false
        shift
        ;;
      --help|-h)
        usage
        exit 0
        ;;
      *)
        fail "Unknown option: $1"
        ;;
    esac
  done

  STATE_FILE="${STATE_FILE:-${STATE_DIR}/${CLUSTER_NAME}.env}"
}

confirm_destroy() {
  local answer

  if bool_is_true "${ASSUME_YES}"; then
    return 0
  fi

  printf 'Destroy EKS network-delay lab "%s" in "%s"? Type "destroy" to continue: ' "${CLUSTER_NAME}" "${AWS_REGION}"
  read -r answer
  [[ "${answer}" == "destroy" ]] || fail "Destroy cancelled."
}

delete_route_if_present() {
  [[ -n "${PRIVATE_ROUTE_TABLE_ID:-}" ]] || return 0
  run_cmd aws ec2 delete-route \
    --region "${AWS_REGION}" \
    --route-table-id "${PRIVATE_ROUTE_TABLE_ID}" \
    --destination-cidr-block 0.0.0.0/0 >/dev/null 2>&1 || true
}

delete_router() {
  if [[ -n "${ROUTER_PRIVATE_ENI_ATTACHMENT_ID:-}" ]]; then
    run_cmd aws ec2 detach-network-interface \
      --region "${AWS_REGION}" \
      --attachment-id "${ROUTER_PRIVATE_ENI_ATTACHMENT_ID}" \
      --force >/dev/null 2>&1 || true
  fi

  if [[ -n "${ROUTER_INSTANCE_ID:-}" ]]; then
    run_cmd aws ec2 terminate-instances \
      --region "${AWS_REGION}" \
      --instance-ids "${ROUTER_INSTANCE_ID}" >/dev/null 2>&1 || true
    run_cmd aws ec2 wait instance-terminated \
      --region "${AWS_REGION}" \
      --instance-ids "${ROUTER_INSTANCE_ID}" >/dev/null 2>&1 || true
  fi

  if [[ -n "${ROUTER_PRIVATE_ENI_ID:-}" ]]; then
    run_cmd aws ec2 delete-network-interface \
      --region "${AWS_REGION}" \
      --network-interface-id "${ROUTER_PRIVATE_ENI_ID}" >/dev/null 2>&1 || true
  fi
}

delete_network() {
  local association_id
  local subnet_id
  local route_table_id

  for association_id in \
    "${PUBLIC_SUBNET_1_ROUTE_TABLE_ASSOCIATION_ID:-}" \
    "${PUBLIC_SUBNET_2_ROUTE_TABLE_ASSOCIATION_ID:-}" \
    "${PRIVATE_SUBNET_1_ROUTE_TABLE_ASSOCIATION_ID:-}" \
    "${PRIVATE_SUBNET_2_ROUTE_TABLE_ASSOCIATION_ID:-}"; do
    [[ -n "${association_id}" ]] || continue
    run_cmd aws ec2 disassociate-route-table --region "${AWS_REGION}" --association-id "${association_id}" >/dev/null 2>&1 || true
  done

  for route_table_id in "${PUBLIC_ROUTE_TABLE_ID:-}" "${PRIVATE_ROUTE_TABLE_ID:-}"; do
    [[ -n "${route_table_id}" ]] || continue
    run_cmd aws ec2 delete-route-table --region "${AWS_REGION}" --route-table-id "${route_table_id}" >/dev/null 2>&1 || true
  done

  for subnet_id in "${PUBLIC_SUBNET_1_ID:-}" "${PUBLIC_SUBNET_2_ID:-}" "${PRIVATE_SUBNET_1_ID:-}" "${PRIVATE_SUBNET_2_ID:-}"; do
    [[ -n "${subnet_id}" ]] || continue
    run_cmd aws ec2 delete-subnet --region "${AWS_REGION}" --subnet-id "${subnet_id}" >/dev/null 2>&1 || true
  done

  if [[ -n "${IGW_ID:-}" && -n "${VPC_ID:-}" ]]; then
    run_cmd aws ec2 detach-internet-gateway --region "${AWS_REGION}" --internet-gateway-id "${IGW_ID}" --vpc-id "${VPC_ID}" >/dev/null 2>&1 || true
    run_cmd aws ec2 delete-internet-gateway --region "${AWS_REGION}" --internet-gateway-id "${IGW_ID}" >/dev/null 2>&1 || true
  fi

  if [[ -n "${ROUTER_SECURITY_GROUP_ID:-}" ]]; then
    run_cmd aws ec2 delete-security-group --region "${AWS_REGION}" --group-id "${ROUTER_SECURITY_GROUP_ID}" >/dev/null 2>&1 || true
  fi

  if [[ -n "${VPC_ID:-}" ]]; then
    run_cmd aws ec2 delete-vpc --region "${AWS_REGION}" --vpc-id "${VPC_ID}" >/dev/null 2>&1 || true
  fi
}

delete_key_pair() {
  if ! bool_is_true "${DELETE_GENERATED_KEY}"; then
    return 0
  fi

  [[ -n "${EC2_KEY_NAME:-}" ]] || return 0
  run_cmd aws ec2 delete-key-pair --region "${AWS_REGION}" --key-name "${EC2_KEY_NAME}" >/dev/null 2>&1 || true
}

main() {
  load_env_file "${ENV_FILE:-${REPO_ROOT}/.env}"
  parse_args "$@"
  state_load

  [[ -f "${STATE_FILE}" ]] || fail "State file not found: ${STATE_FILE}"

  require_cmd aws
  require_cmd eksctl
  ensure_aws_auth
  confirm_destroy

  if eksctl get cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    run_cmd eksctl delete cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" --wait
  fi

  delete_route_if_present
  delete_router
  delete_network
  delete_key_pair

  log "Destroy complete. Generated local files remain under ${STATE_DIR}; remove them manually when no longer needed."
}

if [[ "${EKS_NETWORK_DELAY_LIBRARY_ONLY:-false}" != "true" ]]; then
  main "$@"
fi
