#!/usr/bin/env bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/helpers.sh
source "${TEST_DIR}/helpers.sh"

main() {
  local patterns
  local pattern
  local leak_output
  local key_begin
  local key_private

  key_begin="BE""GIN"
  key_private="PRIV""ATE"

  patterns=(
    "Sp""lunk"
    "Thousand""Eyes"
    "streaming-service-""app"
    "ap""pd"
    "T""ME"
    "44[.]""208"
    "/""Users/"
    "gh""o_"
    "AK""IA"
    "${key_begin} .*${key_private}"
  )

  for pattern in "${patterns[@]}"; do
    if leak_output="$(rg -n "${pattern}" "${REPO_ROOT}" 2>/dev/null)"; then
      printf '%s\n' "${leak_output}" >&2
      fail_test "leak pattern matched"
    fi
  done

  pass_test "unsafe strings are absent"
}

main "$@"
