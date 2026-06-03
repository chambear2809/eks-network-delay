#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

VPC_CIDR="${VPC_CIDR:-10.96.0.0/16}"
PUBLIC_SUBNET_CIDRS="${PUBLIC_SUBNET_CIDRS:-10.96.0.0/24,10.96.1.0/24}"
PRIVATE_SUBNET_CIDRS="${PRIVATE_SUBNET_CIDRS:-10.96.10.0/24,10.96.11.0/24}"
NODE_INSTANCE_TYPE="${NODE_INSTANCE_TYPE:-t3.medium}"
NODE_DESIRED_CAPACITY="${NODE_DESIRED_CAPACITY:-2}"
NODE_MIN_SIZE="${NODE_MIN_SIZE:-2}"
NODE_MAX_SIZE="${NODE_MAX_SIZE:-3}"
ROUTER_INSTANCE_TYPE="${ROUTER_INSTANCE_TYPE:-t3.micro}"
ROUTER_SSH_CIDR="${ROUTER_SSH_CIDR:-}"
ROUTER_HTTP_CIDRS="${ROUTER_HTTP_CIDRS:-0.0.0.0/0}"
KUBECONFIG_FILE="${KUBECONFIG_FILE:-${STATE_DIR}/${CLUSTER_NAME}.kubeconfig}"
SKIP_VERSION_VALIDATION="${SKIP_VERSION_VALIDATION:-false}"

usage() {
  cat <<'EOF'
Usage: deploy-eks-network-delay.sh [options]

Create the EKS network-delay lab infrastructure.

Options:
  --cluster-name <name>          Default: eks-network-delay
  --region <region>             Default: us-east-1
  --kubernetes-version <ver>     Default: 1.35
  --vpc-cidr <cidr>              Default: 10.96.0.0/16
  --public-subnet-cidrs <csv>    Default: 10.96.0.0/24,10.96.1.0/24
  --private-subnet-cidrs <csv>   Default: 10.96.10.0/24,10.96.11.0/24
  --router-ssh-cidr <cidr>       Default: current public IP/32 when discoverable
  --dry-run                     Print high-level plan and exit before AWS changes
  --skip-version-validation      Skip EKS version lookup
  --help

Environment overrides:
  CLUSTER_NAME AWS_REGION KUBERNETES_VERSION EC2_KEY_NAME SSH_PRIVATE_KEY_FILE
  AWS_LOAD_BALANCER_CONTROLLER_CHART_VERSION
  AWS_LOAD_BALANCER_CONTROLLER_POLICY_VERSION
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
      --kubernetes-version)
        KUBERNETES_VERSION="${2:?missing value for --kubernetes-version}"
        shift 2
        ;;
      --vpc-cidr)
        VPC_CIDR="${2:?missing value for --vpc-cidr}"
        shift 2
        ;;
      --public-subnet-cidrs)
        PUBLIC_SUBNET_CIDRS="${2:?missing value for --public-subnet-cidrs}"
        shift 2
        ;;
      --private-subnet-cidrs)
        PRIVATE_SUBNET_CIDRS="${2:?missing value for --private-subnet-cidrs}"
        shift 2
        ;;
      --router-ssh-cidr)
        ROUTER_SSH_CIDR="${2:?missing value for --router-ssh-cidr}"
        shift 2
        ;;
      --dry-run)
        DRY_RUN=true
        shift
        ;;
      --skip-version-validation)
        SKIP_VERSION_VALIDATION=true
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

  STATE_DIR="${STATE_DIR:-${REPO_ROOT}/.generated/aws}"
  STATE_FILE="${STATE_FILE:-${STATE_DIR}/${CLUSTER_NAME}.env}"
  KUBECONFIG_FILE="${KUBECONFIG_FILE:-${STATE_DIR}/${CLUSTER_NAME}.kubeconfig}"
}

discover_admin_cidr() {
  local ip

  if [[ -n "${ROUTER_SSH_CIDR}" ]]; then
    return 0
  fi

  ip="$(curl -fsS https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "${ip}" =~ ^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$ ]]; then
    ROUTER_SSH_CIDR="${ip}/32"
  else
    ROUTER_SSH_CIDR="0.0.0.0/0"
    warn "Could not discover public IP; router SSH will be open to ${ROUTER_SSH_CIDR}. Override ROUTER_SSH_CIDR to narrow it."
  fi
}

first_two_azs() {
  aws ec2 describe-availability-zones \
    --region "${AWS_REGION}" \
    --filters Name=state,Values=available \
    --query 'AvailabilityZones[0:2].ZoneName' \
    --output text
}

tag_spec() {
  local resource_type="$1"
  local name="$2"
  printf 'ResourceType=%s,Tags=[{Key=Name,Value=%s},{Key=eks-network-delay/cluster,Value=%s}]' \
    "${resource_type}" "${name}" "${CLUSTER_NAME}"
}

create_vpc_resources() {
  local azs
  local public_cidrs
  local private_cidrs
  local public_route_table_id
  local private_route_table_id
  local association_id
  local subnet_id
  local index

  state_load
  if [[ -n "${VPC_ID:-}" ]]; then
    log "Reusing VPC ${VPC_ID} from state."
    return 0
  fi

  IFS=$'\t ' read -r -a azs <<< "$(first_two_azs)"
  [[ "${#azs[@]}" -ge 2 ]] || fail "Need at least two available AZs in ${AWS_REGION}."
  state_set AZ_1 "${azs[0]}"
  state_set AZ_2 "${azs[1]}"

  IFS=',' read -r -a public_cidrs <<< "${PUBLIC_SUBNET_CIDRS}"
  IFS=',' read -r -a private_cidrs <<< "${PRIVATE_SUBNET_CIDRS}"
  [[ "${#public_cidrs[@]}" -ge 2 && "${#private_cidrs[@]}" -ge 2 ]] \
    || fail "Provide at least two public and two private subnet CIDRs."

  log "Creating VPC ${VPC_CIDR}"
  VPC_ID="$(aws ec2 create-vpc \
    --region "${AWS_REGION}" \
    --cidr-block "${VPC_CIDR}" \
    --tag-specifications "$(tag_spec vpc "${CLUSTER_NAME}-vpc")" \
    --query 'Vpc.VpcId' \
    --output text)"
  state_set VPC_ID "${VPC_ID}"

  run_cmd aws ec2 modify-vpc-attribute --region "${AWS_REGION}" --vpc-id "${VPC_ID}" --enable-dns-support '{"Value":true}'
  run_cmd aws ec2 modify-vpc-attribute --region "${AWS_REGION}" --vpc-id "${VPC_ID}" --enable-dns-hostnames '{"Value":true}'

  IGW_ID="$(aws ec2 create-internet-gateway \
    --region "${AWS_REGION}" \
    --tag-specifications "$(tag_spec internet-gateway "${CLUSTER_NAME}-igw")" \
    --query 'InternetGateway.InternetGatewayId' \
    --output text)"
  state_set IGW_ID "${IGW_ID}"
  run_cmd aws ec2 attach-internet-gateway --region "${AWS_REGION}" --vpc-id "${VPC_ID}" --internet-gateway-id "${IGW_ID}"

  public_route_table_id="$(aws ec2 create-route-table \
    --region "${AWS_REGION}" \
    --vpc-id "${VPC_ID}" \
    --tag-specifications "$(tag_spec route-table "${CLUSTER_NAME}-public")" \
    --query 'RouteTable.RouteTableId' \
    --output text)"
  state_set PUBLIC_ROUTE_TABLE_ID "${public_route_table_id}"
  run_cmd aws ec2 create-route --region "${AWS_REGION}" --route-table-id "${public_route_table_id}" --destination-cidr-block 0.0.0.0/0 --gateway-id "${IGW_ID}" >/dev/null

  private_route_table_id="$(aws ec2 create-route-table \
    --region "${AWS_REGION}" \
    --vpc-id "${VPC_ID}" \
    --tag-specifications "$(tag_spec route-table "${CLUSTER_NAME}-private")" \
    --query 'RouteTable.RouteTableId' \
    --output text)"
  state_set PRIVATE_ROUTE_TABLE_ID "${private_route_table_id}"

  for index in 0 1; do
    subnet_id="$(aws ec2 create-subnet \
      --region "${AWS_REGION}" \
      --vpc-id "${VPC_ID}" \
      --cidr-block "${public_cidrs[${index}]}" \
      --availability-zone "${azs[${index}]}" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${CLUSTER_NAME}-public-${index}},{Key=eks-network-delay/cluster,Value=${CLUSTER_NAME}},{Key=kubernetes.io/role/elb,Value=1},{Key=kubernetes.io/cluster/${CLUSTER_NAME},Value=shared}]" \
      --query 'Subnet.SubnetId' \
      --output text)"
    state_set "PUBLIC_SUBNET_$((index + 1))_ID" "${subnet_id}"
    run_cmd aws ec2 modify-subnet-attribute --region "${AWS_REGION}" --subnet-id "${subnet_id}" --map-public-ip-on-launch
    association_id="$(aws ec2 associate-route-table \
      --region "${AWS_REGION}" \
      --subnet-id "${subnet_id}" \
      --route-table-id "${public_route_table_id}" \
      --query 'AssociationId' \
      --output text)"
    state_set "PUBLIC_SUBNET_$((index + 1))_ROUTE_TABLE_ASSOCIATION_ID" "${association_id}"

    subnet_id="$(aws ec2 create-subnet \
      --region "${AWS_REGION}" \
      --vpc-id "${VPC_ID}" \
      --cidr-block "${private_cidrs[${index}]}" \
      --availability-zone "${azs[${index}]}" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${CLUSTER_NAME}-private-${index}},{Key=eks-network-delay/cluster,Value=${CLUSTER_NAME}},{Key=kubernetes.io/role/internal-elb,Value=1},{Key=kubernetes.io/cluster/${CLUSTER_NAME},Value=shared}]" \
      --query 'Subnet.SubnetId' \
      --output text)"
    state_set "PRIVATE_SUBNET_$((index + 1))_ID" "${subnet_id}"
    association_id="$(aws ec2 associate-route-table \
      --region "${AWS_REGION}" \
      --subnet-id "${subnet_id}" \
      --route-table-id "${private_route_table_id}" \
      --query 'AssociationId' \
      --output text)"
    state_set "PRIVATE_SUBNET_$((index + 1))_ROUTE_TABLE_ASSOCIATION_ID" "${association_id}"
  done
}

create_router_user_data() {
  local user_data_file="$1"

  mkdir -p "$(dirname "${user_data_file}")"
  cat > "${user_data_file}" <<'EOF'
#!/bin/bash
set -euxo pipefail

dnf install -y haproxy iproute-tc iptables-services

cat >/etc/sysctl.d/99-eks-network-delay-router.conf <<'SYSCTL'
net.ipv4.ip_forward = 1
SYSCTL
sysctl --system

cat >/usr/local/sbin/eks-network-delay-router-bootstrap <<'BOOTSTRAP'
#!/bin/bash
set -euo pipefail

public_if="$(ip route show default | awk '{print $5; exit}')"
private_if="$(ip -o link show | awk -F': ' '{print $2}' | grep -v -E "^(lo|${public_if})$" | head -n 1)"

if [[ -n "${public_if}" ]]; then
  iptables -t nat -C POSTROUTING -o "${public_if}" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -o "${public_if}" -j MASQUERADE
fi

if [[ -n "${private_if}" ]]; then
  ip link set "${private_if}" up || true
fi

service iptables save || true
systemctl enable --now haproxy
BOOTSTRAP
chmod +x /usr/local/sbin/eks-network-delay-router-bootstrap

cat >/etc/systemd/system/eks-network-delay-router-bootstrap.service <<'UNIT'
[Unit]
Description=Configure EKS network-delay router
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/eks-network-delay-router-bootstrap
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now eks-network-delay-router-bootstrap.service
EOF
}

create_router_security_group() {
  state_load
  if [[ -n "${ROUTER_SECURITY_GROUP_ID:-}" ]]; then
    log "Reusing router security group ${ROUTER_SECURITY_GROUP_ID}."
    return 0
  fi

  ROUTER_SECURITY_GROUP_ID="$(aws ec2 create-security-group \
    --region "${AWS_REGION}" \
    --group-name "${CLUSTER_NAME}-router" \
    --description "Router for EKS network delay lab" \
    --vpc-id "${VPC_ID}" \
    --tag-specifications "$(tag_spec security-group "${CLUSTER_NAME}-router")" \
    --query 'GroupId' \
    --output text)"
  state_set ROUTER_SECURITY_GROUP_ID "${ROUTER_SECURITY_GROUP_ID}"

  run_cmd aws ec2 authorize-security-group-ingress \
    --region "${AWS_REGION}" \
    --group-id "${ROUTER_SECURITY_GROUP_ID}" \
    --ip-permissions \
    "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=${ROUTER_SSH_CIDR},Description=admin-ssh}]" \
    "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=${ROUTER_HTTP_CIDRS},Description=http}]" \
    "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=${ROUTER_HTTP_CIDRS},Description=https}]" \
    "IpProtocol=tcp,FromPort=554,ToPort=554,IpRanges=[{CidrIp=${ROUTER_HTTP_CIDRS},Description=rtsp}]" \
    "IpProtocol=tcp,FromPort=8554,ToPort=8554,IpRanges=[{CidrIp=${ROUTER_HTTP_CIDRS},Description=rtsp-alt}]" \
    "IpProtocol=-1,IpRanges=[{CidrIp=${VPC_CIDR},Description=vpc}]"
}

create_router_instance() {
  local ami_id
  local user_data_file
  local attachment_id

  state_load
  if [[ -n "${ROUTER_INSTANCE_ID:-}" ]]; then
    log "Reusing router instance ${ROUTER_INSTANCE_ID}."
    return 0
  fi

  ensure_ec2_key_pair
  create_router_security_group

  ami_id="$(aws ssm get-parameter \
    --region "${AWS_REGION}" \
    --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
    --query 'Parameter.Value' \
    --output text)"
  user_data_file="${STATE_DIR}/${CLUSTER_NAME}-router-user-data.sh"
  create_router_user_data "${user_data_file}"

  ROUTER_INSTANCE_ID="$(aws ec2 run-instances \
    --region "${AWS_REGION}" \
    --image-id "${ami_id}" \
    --instance-type "${ROUTER_INSTANCE_TYPE}" \
    --key-name "${EC2_KEY_NAME}" \
    --network-interfaces "DeviceIndex=0,SubnetId=${PUBLIC_SUBNET_1_ID},Groups=${ROUTER_SECURITY_GROUP_ID},AssociatePublicIpAddress=true" \
    --user-data "file://${user_data_file}" \
    --tag-specifications "$(tag_spec instance "${CLUSTER_NAME}-router")" \
    --query 'Instances[0].InstanceId' \
    --output text)"
  state_set ROUTER_INSTANCE_ID "${ROUTER_INSTANCE_ID}"

  run_cmd aws ec2 wait instance-running --region "${AWS_REGION}" --instance-ids "${ROUTER_INSTANCE_ID}"

  ROUTER_PRIMARY_ENI_ID="$(aws ec2 describe-instances \
    --region "${AWS_REGION}" \
    --instance-ids "${ROUTER_INSTANCE_ID}" \
    --query "Reservations[0].Instances[0].NetworkInterfaces[?Attachment.DeviceIndex==\`0\`].NetworkInterfaceId | [0]" \
    --output text)"
  state_set ROUTER_PRIMARY_ENI_ID "${ROUTER_PRIMARY_ENI_ID}"

  ROUTER_PRIVATE_ENI_ID="$(aws ec2 create-network-interface \
    --region "${AWS_REGION}" \
    --subnet-id "${PRIVATE_SUBNET_1_ID}" \
    --groups "${ROUTER_SECURITY_GROUP_ID}" \
    --description "${CLUSTER_NAME} private router interface" \
    --tag-specifications "$(tag_spec network-interface "${CLUSTER_NAME}-router-private")" \
    --query 'NetworkInterface.NetworkInterfaceId' \
    --output text)"
  state_set ROUTER_PRIVATE_ENI_ID "${ROUTER_PRIVATE_ENI_ID}"

  attachment_id="$(aws ec2 attach-network-interface \
    --region "${AWS_REGION}" \
    --network-interface-id "${ROUTER_PRIVATE_ENI_ID}" \
    --instance-id "${ROUTER_INSTANCE_ID}" \
    --device-index 1 \
    --query 'AttachmentId' \
    --output text)"
  state_set ROUTER_PRIVATE_ENI_ATTACHMENT_ID "${attachment_id}"

  disable_router_source_dest_checks "${ROUTER_INSTANCE_ID}" "${ROUTER_PRIMARY_ENI_ID}" "${ROUTER_PRIVATE_ENI_ID}"

  : "${PRIVATE_ROUTE_TABLE_ID:?missing private route table id}"
  run_cmd aws ec2 create-route \
    --region "${AWS_REGION}" \
    --route-table-id "${PRIVATE_ROUTE_TABLE_ID}" \
    --destination-cidr-block 0.0.0.0/0 \
    --network-interface-id "${ROUTER_PRIVATE_ENI_ID}" >/dev/null \
    || run_cmd aws ec2 replace-route \
      --region "${AWS_REGION}" \
      --route-table-id "${PRIVATE_ROUTE_TABLE_ID}" \
      --destination-cidr-block 0.0.0.0/0 \
      --network-interface-id "${ROUTER_PRIVATE_ENI_ID}" >/dev/null

  ROUTER_PUBLIC_IP="$(aws ec2 describe-instances \
    --region "${AWS_REGION}" \
    --instance-ids "${ROUTER_INSTANCE_ID}" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' \
    --output text)"
  state_set ROUTER_PUBLIC_IP "${ROUTER_PUBLIC_IP}"
  state_set ROUTER_SSH_USER "ec2-user"
}

# Private worker nodes route 0.0.0.0/0 through the router's private ENI and
# depend on its MASQUERADE/ip_forward setup for egress. instance-running fires
# before user-data finishes, so block on the bootstrap oneshot completing
# before eksctl launches nodes that would otherwise have no internet path.
wait_for_router_ready() {
  local ssh_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes)
  local ssh_target="ec2-user@${ROUTER_PUBLIC_IP}"
  local attempt

  if bool_is_true "${DRY_RUN}"; then
    return 0
  fi

  [[ -n "${SSH_PRIVATE_KEY_FILE:-}" ]] && ssh_opts+=(-i "${SSH_PRIVATE_KEY_FILE}")

  log "Waiting for router bootstrap (ip_forward + NAT) to finish on ${ROUTER_PUBLIC_IP}"
  for ((attempt = 1; attempt <= 60; attempt += 1)); do
    if ssh "${ssh_opts[@]}" "${ssh_target}" \
      'systemctl is-active --quiet eks-network-delay-router-bootstrap.service \
        && [[ "$(cat /proc/sys/net/ipv4/ip_forward)" == "1" ]]' 2>/dev/null; then
      log "Router bootstrap complete."
      return 0
    fi
    sleep 10
  done

  fail "Timed out waiting for router bootstrap to finish on ${ROUTER_PUBLIC_IP}."
}

write_eksctl_config() {
  local config_file="$1"

  mkdir -p "$(dirname "${config_file}")"
  cat > "${config_file}" <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig

metadata:
  name: ${CLUSTER_NAME}
  region: ${AWS_REGION}
  version: "${KUBERNETES_VERSION}"

vpc:
  id: ${VPC_ID}
  clusterEndpoints:
    publicAccess: true
    privateAccess: true
  subnets:
    private:
      ${AZ_1}:
        id: ${PRIVATE_SUBNET_1_ID}
      ${AZ_2}:
        id: ${PRIVATE_SUBNET_2_ID}
    public:
      ${AZ_1}:
        id: ${PUBLIC_SUBNET_1_ID}
      ${AZ_2}:
        id: ${PUBLIC_SUBNET_2_ID}

iam:
  withOIDC: true

addons:
  - name: vpc-cni
  - name: coredns
  - name: kube-proxy

managedNodeGroups:
  - name: private-workers
    instanceType: ${NODE_INSTANCE_TYPE}
    desiredCapacity: ${NODE_DESIRED_CAPACITY}
    minSize: ${NODE_MIN_SIZE}
    maxSize: ${NODE_MAX_SIZE}
    privateNetworking: true
    subnets:
      - ${PRIVATE_SUBNET_1_ID}
      - ${PRIVATE_SUBNET_2_ID}
EOF
}

create_eks_cluster() {
  local config_file

  state_load
  config_file="${STATE_DIR}/${CLUSTER_NAME}.eksctl.yaml"
  write_eksctl_config "${config_file}"
  state_set EKSCTL_CONFIG_FILE "${config_file}"
  state_set KUBECONFIG_FILE "${KUBECONFIG_FILE}"

  if eksctl get cluster --name "${CLUSTER_NAME}" --region "${AWS_REGION}" >/dev/null 2>&1; then
    log "Reusing EKS cluster ${CLUSTER_NAME}."
  else
    run_cmd eksctl create cluster -f "${config_file}"
  fi

  run_cmd aws eks update-kubeconfig \
    --region "${AWS_REGION}" \
    --name "${CLUSTER_NAME}" \
    --kubeconfig "${KUBECONFIG_FILE}"

  run_cmd kubectl --kubeconfig "${KUBECONFIG_FILE}" wait nodes --all --for=condition=Ready --timeout=15m
}

print_dry_run_plan() {
  cat <<EOF
Plan:
  cluster: ${CLUSTER_NAME}
  region: ${AWS_REGION}
  kubernetes: ${KUBERNETES_VERSION}
  vpc cidr: ${VPC_CIDR}
  public subnets: ${PUBLIC_SUBNET_CIDRS}
  private subnets: ${PRIVATE_SUBNET_CIDRS}
  router key: ${EC2_KEY_NAME:-${CLUSTER_NAME}-router}
  kubeconfig: ${KUBECONFIG_FILE}
  controller chart: ${AWS_LOAD_BALANCER_CONTROLLER_CHART_VERSION}
  controller policy source: ${AWS_LOAD_BALANCER_CONTROLLER_POLICY_VERSION}
EOF
}

main() {
  load_env_file "${ENV_FILE:-${REPO_ROOT}/.env}"
  parse_args "$@"

  require_prerequisites
  ensure_aws_auth

  if ! bool_is_true "${SKIP_VERSION_VALIDATION}"; then
    validate_eks_version "${KUBERNETES_VERSION}"
  fi

  discover_admin_cidr
  state_note_defaults

  if bool_is_true "${DRY_RUN}"; then
    print_dry_run_plan
    exit 0
  fi

  create_vpc_resources
  state_load
  create_router_instance
  state_load
  wait_for_router_ready
  create_eks_cluster
  state_load
  install_aws_load_balancer_controller "${CLUSTER_NAME}" "${AWS_REGION}" "${VPC_ID}"

  log "Ready."
  log "Router public IP: ${ROUTER_PUBLIC_IP}"
  log "Kubeconfig: ${KUBECONFIG_FILE}"
  log "State: ${STATE_FILE}"
}

if [[ "${EKS_NETWORK_DELAY_LIBRARY_ONLY:-false}" != "true" ]]; then
  main "$@"
fi
