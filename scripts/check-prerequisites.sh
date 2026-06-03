#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

main() {
  local optional=(duo-sso)
  local cmd

  require_prerequisites

  for cmd in "${optional[@]}"; do
    if command -v "${cmd}" >/dev/null 2>&1; then
      log "Found optional command: ${cmd}"
    else
      warn "Optional command not found: ${cmd}"
    fi
  done

  log "Prerequisites are present."
}

main "$@"
