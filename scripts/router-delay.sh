#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

ACTION="${1:-}"
[[ $# -gt 0 ]] && shift || true

ROUTER_HOST="${ROUTER_HOST:-}"
ROUTER_SSH_USER="${ROUTER_SSH_USER:-ec2-user}"
SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-}"
ROUTER_DELAY_INTERFACE="${ROUTER_DELAY_INTERFACE:-}"
DELAY_MS="${DELAY_MS:-150}"
JITTER_MS="${JITTER_MS:-0}"
LOSS_PCT="${LOSS_PCT:-0}"

usage() {
  cat <<'EOF'
Usage: router-delay.sh <status|enable|disable> [options]

Options:
  --delay-ms <ms>
  --jitter-ms <ms>
  --loss-pct <percent>
  --interface <name>
  --router-host <host>
  --ssh-key <path>
  --ssh-user <user>
  --dry-run
  --help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --delay-ms)
        DELAY_MS="${2:?missing value for --delay-ms}"
        shift 2
        ;;
      --jitter-ms)
        JITTER_MS="${2:?missing value for --jitter-ms}"
        shift 2
        ;;
      --loss-pct)
        LOSS_PCT="${2:?missing value for --loss-pct}"
        shift 2
        ;;
      --interface)
        ROUTER_DELAY_INTERFACE="${2:?missing value for --interface}"
        shift 2
        ;;
      --router-host)
        ROUTER_HOST="${2:?missing value for --router-host}"
        shift 2
        ;;
      --ssh-key)
        SSH_PRIVATE_KEY_FILE="${2:?missing value for --ssh-key}"
        shift 2
        ;;
      --ssh-user)
        ROUTER_SSH_USER="${2:?missing value for --ssh-user}"
        shift 2
        ;;
      --dry-run)
        DRY_RUN=true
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
}

validate_number() {
  local name="$1"
  local value="$2"

  [[ "${value}" =~ ^[0-9]+([.][0-9]+)?$ ]] || fail "${name} must be numeric, got: ${value}"
}

render_shell_command() {
  local rendered=""
  local arg

  for arg in "$@"; do
    printf -v rendered '%s %q' "${rendered}" "${arg}"
  done
  printf '%s' "${rendered# }"
}

# Emit a shell assignment that resolves the target interface on the router.
# When --interface is given we bake in the literal name; otherwise the router
# resolves its own default-route interface at runtime, matching the user-data
# bootstrap. This avoids hardcoding eth0, which is wrong on Nitro/AL2023 where
# the primary ENI is typically ens5.
remote_interface_assignment() {
  if [[ -n "${ROUTER_DELAY_INTERFACE}" ]]; then
    printf 'iface=%q' "${ROUTER_DELAY_INTERFACE}"
  else
    printf "iface=\"\$(ip route show default | awk '{print \$5; exit}')\""
  fi
}

run_router_command() {
  local remote_command="$1"
  local ssh_target
  local ssh_opts=(-o StrictHostKeyChecking=accept-new)

  [[ -n "${ROUTER_HOST}" ]] || fail "Missing router host. Pass --router-host or deploy the lab first."
  ssh_target="${ROUTER_SSH_USER}@${ROUTER_HOST}"
  if [[ -n "${SSH_PRIVATE_KEY_FILE}" ]]; then
    ssh_opts+=(-i "${SSH_PRIVATE_KEY_FILE}")
  fi

  if bool_is_true "${DRY_RUN}"; then
    local rendered=""
    local arg
    for arg in ssh "${ssh_opts[@]}" "${ssh_target}"; do
      printf -v rendered '%s %q' "${rendered}" "${arg}"
    done
    rendered="${rendered# } -- ${remote_command}"
    printf '[dry-run] %s\n' "${rendered}"
    if [[ -n "${DRY_RUN_LOG}" ]]; then
      printf '%s\n' "${rendered}" >> "${DRY_RUN_LOG}"
    fi
  else
    # shellcheck disable=SC2029
    ssh "${ssh_opts[@]}" "${ssh_target}" "${remote_command}"
  fi
}

enable_delay() {
  local netem_args=(netem delay "${DELAY_MS}ms")

  validate_number delay-ms "${DELAY_MS}"
  validate_number jitter-ms "${JITTER_MS}"
  validate_number loss-pct "${LOSS_PCT}"

  if [[ "${JITTER_MS}" != "0" && "${JITTER_MS}" != "0.0" ]]; then
    netem_args+=("${JITTER_MS}ms")
  fi

  if [[ "${LOSS_PCT}" != "0" && "${LOSS_PCT}" != "0.0" ]]; then
    netem_args+=(loss "${LOSS_PCT}%")
  fi

  run_router_command "$(remote_interface_assignment); sudo tc qdisc replace dev \"\${iface}\" root $(render_shell_command "${netem_args[@]}")"
}

disable_delay() {
  run_router_command "$(remote_interface_assignment); sudo tc qdisc del dev \"\${iface}\" root 2>/dev/null || true"
}

status_delay() {
  run_router_command "$(remote_interface_assignment); tc qdisc show dev \"\${iface}\""
}

main() {
  load_env_file "${ENV_FILE:-${REPO_ROOT}/.env}"
  state_load
  ROUTER_HOST="${ROUTER_HOST:-${ROUTER_PUBLIC_IP:-}}"
  ROUTER_SSH_USER="${ROUTER_SSH_USER:-ec2-user}"

  [[ -n "${ACTION}" ]] || fail "Missing action. Use status, enable, or disable."
  parse_args "$@"

  case "${ACTION}" in
    status)
      status_delay
      ;;
    enable)
      enable_delay
      ;;
    disable)
      disable_delay
      ;;
    *)
      fail "Unknown action: ${ACTION}"
      ;;
  esac
}

if [[ "${EKS_NETWORK_DELAY_LIBRARY_ONLY:-false}" != "true" ]]; then
  main "$@"
fi
