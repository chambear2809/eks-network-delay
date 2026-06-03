#!/usr/bin/env bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/helpers.sh
source "${TEST_DIR}/helpers.sh"
# shellcheck source=scripts/common.sh
source "${REPO_ROOT}/scripts/common.sh"

main() {
  local tmp
  local stub_dir
  local dry_log

  tmp="$(make_temp_dir)"
  stub_dir="${tmp}/bin"
  dry_log="${tmp}/dry-run.log"
  mkdir -p "${stub_dir}"

  # shellcheck disable=SC2016 # Stub body must expand variables when the stub runs.
  make_stub "${stub_dir}" aws '#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *"sts get-caller-identity"* ]]; then
  printf "123456789012\n"
  exit 0
fi
if [[ "$*" == *"iam get-policy"* ]]; then
  exit 255
fi
exit 0
'

  PATH="${stub_dir}:${PATH}" \
    STATE_DIR="${tmp}/state" \
    STATE_FILE="${tmp}/state/test.env" \
    DRY_RUN=true \
    DRY_RUN_LOG="${dry_log}" \
    AWS_REGION="us-east-1" \
    CLUSTER_NAME="test-cluster" \
    install_aws_load_balancer_controller "test-cluster" "us-east-1" "vpc-123"

  assert_file_contains "${dry_log}" "helm repo add eks https://aws.github.io/eks-charts"
  assert_file_contains "${dry_log}" "eksctl create iamserviceaccount"
  assert_file_contains "${dry_log}" "--attach-policy-arn arn:aws:iam::123456789012:policy/test-cluster-AWSLoadBalancerControllerIAMPolicy"
  assert_file_contains "${dry_log}" "--role-name test-cluster-aws-load-balancer-controller"
  assert_file_contains "${dry_log}" "helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller"
  assert_file_contains "${dry_log}" "--version 3.4.0"
  assert_file_contains "${dry_log}" "--set serviceAccount.create=false"
  assert_file_contains "${dry_log}" "--set serviceAccount.name=aws-load-balancer-controller"

  pass_test "load balancer controller Helm and IRSA args"
}

main "$@"
