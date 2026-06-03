#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

ACTION="${1:-}"
[[ $# -gt 0 ]] && shift || true

BACKEND_PROTOCOL="${BACKEND_PROTOCOL:-http}"
BACKEND_HOST="${BACKEND_HOST:-}"
BACKEND_PORT="${BACKEND_PORT:-80}"
PUBLIC_PORT="${PUBLIC_PORT:-80}"
ROUTER_HOST="${ROUTER_HOST:-}"
ROUTER_SSH_USER="${ROUTER_SSH_USER:-ec2-user}"
SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-5s}"
CLIENT_TIMEOUT="${CLIENT_TIMEOUT:-60s}"
SERVER_TIMEOUT="${SERVER_TIMEOUT:-60s}"

usage() {
  cat <<'EOF'
Usage: backend-wire.sh <render|apply> [options]

Render or apply router HAProxy backend wiring.

Options:
  --protocol <http|https|rtsp|tcp>
  --backend-host <host>
  --backend-port <port>
  --public-port <port>
  --router-host <host>
  --ssh-key <path>
  --ssh-user <user>
  --help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --protocol)
        BACKEND_PROTOCOL="${2:?missing value for --protocol}"
        shift 2
        ;;
      --backend-host)
        BACKEND_HOST="${2:?missing value for --backend-host}"
        shift 2
        ;;
      --backend-port)
        BACKEND_PORT="${2:?missing value for --backend-port}"
        shift 2
        ;;
      --public-port)
        PUBLIC_PORT="${2:?missing value for --public-port}"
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

validate_port() {
  local name="$1"
  local value="$2"

  [[ "${value}" =~ ^[0-9]+$ && "${value}" -ge 1 && "${value}" -le 65535 ]] \
    || fail "${name} must be a TCP port, got: ${value}"
}

haproxy_mode_for_protocol() {
  case "$1" in
    http)
      printf 'http\n'
      ;;
    https|rtsp|tcp)
      printf 'tcp\n'
      ;;
    *)
      fail "Unsupported protocol: $1"
      ;;
  esac
}

render_haproxy_config() {
  local protocol="$1"
  local backend_host="$2"
  local backend_port="$3"
  local public_port="$4"
  local mode

  mode="$(haproxy_mode_for_protocol "${protocol}")"

  cat <<EOF
global
  log stdout format raw local0
  maxconn 4096

defaults
  log global
  mode ${mode}
  option dontlognull
  timeout connect ${CONNECT_TIMEOUT}
  timeout client ${CLIENT_TIMEOUT}
  timeout server ${SERVER_TIMEOUT}

frontend public_${protocol}_${public_port}
  bind *:${public_port}
  mode ${mode}
  default_backend backend_${protocol}_${backend_port}

backend backend_${protocol}_${backend_port}
  mode ${mode}
  server target ${backend_host}:${backend_port} check
EOF
}

apply_haproxy_config() {
  local temp_file
  local ssh_target
  local ssh_opts=(-o StrictHostKeyChecking=accept-new)

  [[ -n "${ROUTER_HOST}" ]] || fail "Missing router host. Pass --router-host or deploy the lab first."
  ssh_target="${ROUTER_SSH_USER}@${ROUTER_HOST}"
  if [[ -n "${SSH_PRIVATE_KEY_FILE}" ]]; then
    ssh_opts+=(-i "${SSH_PRIVATE_KEY_FILE}")
  fi

  temp_file="$(mktemp)"
  render_haproxy_config "${BACKEND_PROTOCOL}" "${BACKEND_HOST}" "${BACKEND_PORT}" "${PUBLIC_PORT}" > "${temp_file}"
  scp "${ssh_opts[@]}" "${temp_file}" "${ssh_target}:/tmp/eks-network-delay-haproxy.cfg"
  ssh "${ssh_opts[@]}" "${ssh_target}" \
    'sudo install -m 0644 /tmp/eks-network-delay-haproxy.cfg /etc/haproxy/haproxy.cfg && sudo systemctl restart haproxy'
  rm -f "${temp_file}"
}

main() {
  load_env_file "${ENV_FILE:-${REPO_ROOT}/.env}"
  state_load
  ROUTER_HOST="${ROUTER_HOST:-${ROUTER_PUBLIC_IP:-}}"
  ROUTER_SSH_USER="${ROUTER_SSH_USER:-${ROUTER_SSH_USER:-ec2-user}}"
  SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-${SSH_PRIVATE_KEY_FILE:-}}"

  [[ -n "${ACTION}" ]] || fail "Missing action. Use render or apply."
  parse_args "$@"

  [[ -n "${BACKEND_HOST}" ]] || fail "Missing backend host."
  validate_port backend-port "${BACKEND_PORT}"
  validate_port public-port "${PUBLIC_PORT}"

  case "${ACTION}" in
    render)
      render_haproxy_config "${BACKEND_PROTOCOL}" "${BACKEND_HOST}" "${BACKEND_PORT}" "${PUBLIC_PORT}"
      ;;
    apply)
      apply_haproxy_config
      ;;
    *)
      fail "Unknown action: ${ACTION}"
      ;;
  esac
}

if [[ "${EKS_NETWORK_DELAY_LIBRARY_ONLY:-false}" != "true" ]]; then
  main "$@"
fi
