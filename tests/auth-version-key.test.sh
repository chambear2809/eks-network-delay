#!/usr/bin/env bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/helpers.sh
source "${TEST_DIR}/helpers.sh"
# shellcheck source=scripts/common.sh
source "${REPO_ROOT}/scripts/common.sh"

test_duo_sso_retry() {
  local tmp
  local stub_dir

  tmp="$(make_temp_dir)"
  stub_dir="${tmp}/bin"
  mkdir -p "${stub_dir}"

  # shellcheck disable=SC2016 # Stub body must expand variables when the stub runs.
  make_stub "${stub_dir}" aws '#!/usr/bin/env bash
set -euo pipefail
count_file="${STUB_DIR}/sts-count"
if [[ "$*" == *"sts get-caller-identity"* ]]; then
  count="$(cat "${count_file}" 2>/dev/null || printf "0")"
  count=$((count + 1))
  printf "%s" "${count}" > "${count_file}"
  if [[ "${count}" -eq 1 ]]; then
    exit 255
  fi
  printf "{\"Account\":\"123456789012\"}\n"
  exit 0
fi
exit 2
'
  # shellcheck disable=SC2016 # Stub body must expand variables when the stub runs.
  make_stub "${stub_dir}" duo-sso '#!/usr/bin/env bash
set -euo pipefail
printf "called\n" > "${STUB_DIR}/duo-called"
'

  STUB_DIR="${stub_dir}" PATH="${stub_dir}:${PATH}" AWS_REGION="us-east-1" ensure_aws_auth
  [[ -f "${stub_dir}/duo-called" ]] || fail_test "duo-sso was not called"
  assert_file_contains "${stub_dir}/sts-count" "2"
}

test_version_validation() {
  local tmp
  local stub_dir
  local error_file

  tmp="$(make_temp_dir)"
  stub_dir="${tmp}/bin"
  error_file="${tmp}/error"
  mkdir -p "${stub_dir}"

  # shellcheck disable=SC2016 # Stub body has no test-time expansion.
  make_stub "${stub_dir}" aws '#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *"eks describe-cluster-versions"* ]]; then
  if [[ "$*" == *"1.35"* ]]; then
    printf "1.35\n"
  else
    printf "None\n"
  fi
  exit 0
fi
exit 2
'

  PATH="${stub_dir}:${PATH}" AWS_REGION="us-east-1" validate_eks_version "1.35"
  if (PATH="${stub_dir}:${PATH}" AWS_REGION="us-east-1" validate_eks_version "9.99") 2>"${error_file}"; then
    fail_test "unsupported version unexpectedly passed"
  fi
  assert_file_contains "${error_file}" "not available"
}

test_key_generation_and_import() {
  local tmp
  local stub_dir
  local state_dir

  tmp="$(make_temp_dir)"
  stub_dir="${tmp}/bin"
  state_dir="${tmp}/state"
  mkdir -p "${stub_dir}" "${state_dir}"

  # shellcheck disable=SC2016 # Stub body must expand variables when the stub runs.
  make_stub "${stub_dir}" ssh-keygen '#!/usr/bin/env bash
set -euo pipefail
if [[ "$*" == *" -y "* ]]; then
  printf "ssh-rsa generated-public\n"
  exit 0
fi
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -f)
      out="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
printf "private\n" > "${out}"
printf "ssh-rsa generated-public\n" > "${out}.pub"
'
  # shellcheck disable=SC2016 # Stub body must expand variables when the stub runs.
  make_stub "${stub_dir}" aws '#!/usr/bin/env bash
set -euo pipefail
printf "%s\n" "$*" >> "${STUB_DIR}/aws.log"
if [[ "$*" == *"ec2 describe-key-pairs"* ]]; then
  exit 255
fi
if [[ "$*" == *"ec2 import-key-pair"* ]]; then
  exit 0
fi
exit 0
'

  PATH="${stub_dir}:${PATH}" \
    STUB_DIR="${stub_dir}" \
    STATE_DIR="${state_dir}" \
    STATE_FILE="${state_dir}/test.env" \
    CLUSTER_NAME="test-cluster" \
    AWS_REGION="us-east-1" \
    EC2_KEY_NAME="" \
    SSH_PRIVATE_KEY_FILE="" \
    ensure_ec2_key_pair

  [[ -f "${state_dir}/test-cluster-router.pem" ]] || fail_test "private key was not generated"
  assert_file_contains "${stub_dir}/aws.log" "ec2 import-key-pair"
  assert_file_contains "${state_dir}/test.env" "EC2_KEY_NAME=test-cluster-router"
}

test_source_dest_checks() {
  local tmp
  local stub_dir

  tmp="$(make_temp_dir)"
  stub_dir="${tmp}/bin"
  mkdir -p "${stub_dir}"

  # shellcheck disable=SC2016 # Stub body must expand variables when the stub runs.
  make_stub "${stub_dir}" aws '#!/usr/bin/env bash
set -euo pipefail
printf "%s\n" "$*" >> "${STUB_DIR}/aws.log"
'

  PATH="${stub_dir}:${PATH}" STUB_DIR="${stub_dir}" AWS_REGION="us-east-1" \
    disable_router_source_dest_checks "i-123" "eni-a" "eni-b"

  assert_file_contains "${stub_dir}/aws.log" "ec2 modify-instance-attribute --region us-east-1 --instance-id i-123 --no-source-dest-check"
  assert_file_contains "${stub_dir}/aws.log" "ec2 modify-network-interface-attribute --region us-east-1 --network-interface-id eni-a --no-source-dest-check"
  assert_file_contains "${stub_dir}/aws.log" "ec2 modify-network-interface-attribute --region us-east-1 --network-interface-id eni-b --no-source-dest-check"
}

main() {
  test_duo_sso_retry
  test_version_validation
  test_key_generation_and_import
  test_source_dest_checks
  pass_test "auth, version, key, and router source/dest behavior"
}

main "$@"
