#!/usr/bin/env bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/helpers.sh
source "${TEST_DIR}/helpers.sh"

main() {
  local enable_output
  local disable_output
  local status_output
  local explicit_output
  local validate_output

  enable_output="$(bash "${REPO_ROOT}/scripts/router-delay.sh" enable --router-host 198.51.100.10 --delay-ms 150 --jitter-ms 20 --loss-pct 1 --dry-run)"
  assert_contains "${enable_output}" "netem delay 150ms 20ms loss 1%"
  # With no --interface, the router resolves its own default-route interface.
  assert_contains "${enable_output}" "ip route show default"
  assert_contains "${enable_output}" 'sudo tc qdisc replace dev "${iface}" root'

  disable_output="$(bash "${REPO_ROOT}/scripts/router-delay.sh" disable --router-host 198.51.100.10 --dry-run)"
  assert_contains "${disable_output}" 'sudo tc qdisc del dev "${iface}" root'

  status_output="$(bash "${REPO_ROOT}/scripts/router-delay.sh" status --router-host 198.51.100.10 --dry-run)"
  assert_contains "${status_output}" 'tc qdisc show dev "${iface}"'

  # An explicit --interface is baked in literally instead of resolved.
  explicit_output="$(bash "${REPO_ROOT}/scripts/router-delay.sh" status --router-host 198.51.100.10 --interface ens5 --dry-run)"
  assert_contains "${explicit_output}" "iface=ens5"
  assert_contains "${explicit_output}" 'tc qdisc show dev "${iface}"'

  validate_output="$(
    VALIDATE_ROUTER_DELAY_BASELINE_SAMPLES_MS="9,10,11,12,13" \
      VALIDATE_ROUTER_DELAY_DELAYED_SAMPLES_MS="160,165,170,175,180" \
      bash "${REPO_ROOT}/scripts/validate-router-delay.sh" validate \
        --probe-url http://example.invalid/ \
        --delay-ms 150 \
        --tolerance-ms 20
  )"
  assert_contains "${validate_output}" "baseline_median_ms=11"
  assert_contains "${validate_output}" "delayed_median_ms=170"
  assert_contains "${validate_output}" "delta_ms=159"

  pass_test "router delay commands and validation math"
}

main "$@"
