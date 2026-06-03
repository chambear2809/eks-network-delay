#!/usr/bin/env bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/helpers.sh
source "${TEST_DIR}/helpers.sh"

main() {
  local manifest="${REPO_ROOT}/k8s/sample-http-app.yaml"
  local content

  content="$(< "${manifest}")"
  assert_contains "${content}" "registry.k8s.io/e2e-test-images/agnhost"
  assert_contains "${content}" "netexec"
  assert_contains "${content}" "service.beta.kubernetes.io/aws-load-balancer-scheme: internal"
  assert_contains "${content}" "service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip"
  assert_contains "${content}" "type: LoadBalancer"

  pass_test "sample app uses internal NLB manifest"
}

main "$@"
