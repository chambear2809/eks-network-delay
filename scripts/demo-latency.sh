#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

MODE="${DEMO_MODE:-prompt}"
BACKEND_PROTOCOL="${BACKEND_PROTOCOL:-http}"
BACKEND_HOST="${BACKEND_HOST:-}"
BACKEND_PORT="${BACKEND_PORT:-80}"
PUBLIC_PORT="${DEMO_PUBLIC_PORT:-80}"
DELAY_MS="${DEMO_DELAY_MS:-150}"
JITTER_MS="${DEMO_JITTER_MS:-20}"
LOSS_PCT="${DEMO_LOSS_PCT:-0}"
SAMPLE_NAMESPACE="${SAMPLE_NAMESPACE:-eks-network-delay-sample}"
SAMPLE_SERVICE="${SAMPLE_SERVICE:-sample-http}"
ROUTER_HOST="${ROUTER_HOST:-}"
ROUTER_SSH_USER="${ROUTER_SSH_USER:-ec2-user}"
SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-}"
KUBECONFIG_FILE="${KUBECONFIG_FILE:-}"

usage() {
  cat <<'EOF'
Usage: demo-latency.sh [options]

Options:
  --mode <prompt|sample|existing|both>
  --backend-host <host>
  --backend-port <port>
  --protocol <http|https|rtsp|tcp>
  --public-port <port>
  --delay-ms <ms>
  --jitter-ms <ms>
  --loss-pct <percent>
  --router-host <host>
  --ssh-key <path>
  --ssh-user <user>
  --kubeconfig <path>
  --help
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode)
        MODE="${2:?missing value for --mode}"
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
      --protocol)
        BACKEND_PROTOCOL="${2:?missing value for --protocol}"
        shift 2
        ;;
      --public-port)
        PUBLIC_PORT="${2:?missing value for --public-port}"
        shift 2
        ;;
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
      --kubeconfig)
        KUBECONFIG_FILE="${2:?missing value for --kubeconfig}"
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

prompt_mode() {
  local answer

  printf 'Demo mode [sample/existing/both] (sample): '
  read -r answer
  answer="${answer:-sample}"
  MODE="${answer}"

  if [[ "${MODE}" == "existing" || "${MODE}" == "both" ]]; then
    printf 'Existing backend host: '
    read -r BACKEND_HOST
    printf 'Existing backend port (80): '
    read -r answer
    BACKEND_PORT="${answer:-80}"
    printf 'Backend protocol [http/https/rtsp/tcp] (http): '
    read -r answer
    BACKEND_PROTOCOL="${answer:-http}"
  fi

  printf 'Router public port (%s): ' "${PUBLIC_PORT}"
  read -r answer
  PUBLIC_PORT="${answer:-${PUBLIC_PORT}}"
  printf 'Delay ms (%s): ' "${DELAY_MS}"
  read -r answer
  DELAY_MS="${answer:-${DELAY_MS}}"
}

kubectl_cmd() {
  if [[ -n "${KUBECONFIG_FILE}" ]]; then
    kubectl --kubeconfig "${KUBECONFIG_FILE}" "$@"
  else
    kubectl "$@"
  fi
}

wait_for_sample_backend() {
  local host=""
  local attempt

  for ((attempt = 1; attempt <= 60; attempt += 1)); do
    host="$(kubectl_cmd -n "${SAMPLE_NAMESPACE}" get service "${SAMPLE_SERVICE}" \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    if [[ -n "${host}" ]]; then
      printf '%s\n' "${host}"
      return 0
    fi
    sleep 10
  done

  fail "Timed out waiting for internal sample load balancer hostname."
}

router_args() {
  [[ -n "${ROUTER_HOST}" ]] && printf ' --router-host %q' "${ROUTER_HOST}"
  [[ -n "${SSH_PRIVATE_KEY_FILE}" ]] && printf ' --ssh-key %q' "${SSH_PRIVATE_KEY_FILE}"
  [[ -n "${ROUTER_SSH_USER}" ]] && printf ' --ssh-user %q' "${ROUTER_SSH_USER}"
}

wire_backend() {
  local protocol="$1"
  local host="$2"
  local port="$3"
  local public_port="$4"
  local args=(apply --protocol "${protocol}" --backend-host "${host}" --backend-port "${port}" --public-port "${public_port}")

  [[ -n "${ROUTER_HOST}" ]] && args+=(--router-host "${ROUTER_HOST}")
  [[ -n "${SSH_PRIVATE_KEY_FILE}" ]] && args+=(--ssh-key "${SSH_PRIVATE_KEY_FILE}")
  [[ -n "${ROUTER_SSH_USER}" ]] && args+=(--ssh-user "${ROUTER_SSH_USER}")

  bash "${SCRIPT_DIR}/backend-wire.sh" "${args[@]}"
}

enable_delay() {
  local args=(enable --delay-ms "${DELAY_MS}" --jitter-ms "${JITTER_MS}" --loss-pct "${LOSS_PCT}")

  [[ -n "${ROUTER_HOST}" ]] && args+=(--router-host "${ROUTER_HOST}")
  [[ -n "${SSH_PRIVATE_KEY_FILE}" ]] && args+=(--ssh-key "${SSH_PRIVATE_KEY_FILE}")
  [[ -n "${ROUTER_SSH_USER}" ]] && args+=(--ssh-user "${ROUTER_SSH_USER}")

  bash "${SCRIPT_DIR}/router-delay.sh" "${args[@]}"
}

validate_public_path() {
  local url="$1"
  local args=(validate --delay-ms "${DELAY_MS}" --jitter-ms "${JITTER_MS}" --loss-pct "${LOSS_PCT}" --probe-url "${url}")

  [[ -n "${ROUTER_HOST}" ]] && args+=(--router-host "${ROUTER_HOST}")
  [[ -n "${SSH_PRIVATE_KEY_FILE}" ]] && args+=(--ssh-key "${SSH_PRIVATE_KEY_FILE}")
  [[ -n "${ROUTER_SSH_USER}" ]] && args+=(--ssh-user "${ROUTER_SSH_USER}")

  bash "${SCRIPT_DIR}/validate-router-delay.sh" "${args[@]}"
}

run_sample_mode() {
  local sample_host
  local probe_url

  log "Applying sample HTTP app."
  kubectl_cmd apply -f "${REPO_ROOT}/k8s/sample-http-app.yaml"
  kubectl_cmd -n "${SAMPLE_NAMESPACE}" rollout status deployment/sample-http --timeout=5m
  sample_host="$(wait_for_sample_backend)"
  log "Sample internal backend: ${sample_host}:80"

  wire_backend http "${sample_host}" 80 "${PUBLIC_PORT}"
  enable_delay
  probe_url="http://${ROUTER_HOST:-${ROUTER_PUBLIC_IP:-}}:${PUBLIC_PORT}/"
  validate_public_path "${probe_url}"
}

run_existing_mode() {
  local probe_scheme="http"
  local probe_url

  [[ -n "${BACKEND_HOST}" ]] || fail "--backend-host is required for existing mode."

  if [[ "${BACKEND_PROTOCOL}" == "https" ]]; then
    probe_scheme="https"
  fi

  wire_backend "${BACKEND_PROTOCOL}" "${BACKEND_HOST}" "${BACKEND_PORT}" "${PUBLIC_PORT}"
  enable_delay
  probe_url="${probe_scheme}://${ROUTER_HOST:-${ROUTER_PUBLIC_IP:-}}:${PUBLIC_PORT}/"
  validate_public_path "${probe_url}"
}

main() {
  load_env_file "${ENV_FILE:-${REPO_ROOT}/.env}"
  parse_args "$@"
  state_load
  ROUTER_HOST="${ROUTER_HOST:-${ROUTER_PUBLIC_IP:-}}"
  ROUTER_SSH_USER="${ROUTER_SSH_USER:-ec2-user}"
  SSH_PRIVATE_KEY_FILE="${SSH_PRIVATE_KEY_FILE:-${SSH_PRIVATE_KEY_FILE:-}}"
  KUBECONFIG_FILE="${KUBECONFIG_FILE:-${KUBECONFIG_FILE:-}}"

  if [[ "${MODE}" == "prompt" ]]; then
    prompt_mode
  fi

  [[ -n "${ROUTER_HOST}" ]] || fail "Missing router host. Deploy the lab first or pass --router-host."

  case "${MODE}" in
    sample)
      run_sample_mode
      ;;
    existing)
      run_existing_mode
      ;;
    both)
      run_sample_mode
      log "Sample run complete. Rewiring the same public port to existing backend for comparison."
      run_existing_mode
      ;;
    *)
      fail "Unknown mode: ${MODE}"
      ;;
  esac
}

if [[ "${EKS_NETWORK_DELAY_LIBRARY_ONLY:-false}" != "true" ]]; then
  main "$@"
fi
