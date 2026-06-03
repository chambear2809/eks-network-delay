# EKS Network Delay

A standalone Codex skill and script set for building an AWS EKS latency lab:

- Dedicated VPC
- Public EC2 router with HAProxy and `tc netem`
- Private EKS worker nodes
- AWS Load Balancer Controller
- Optional bundled sample HTTP app behind an internal NLB
- Optional forwarding to an existing backend
- Local validation and teardown scripts

## Architecture

Public clients connect to the router EC2 instance. HAProxy forwards those requests to a private backend, usually an internal Kubernetes load balancer in the generated EKS cluster. Private worker nodes use the router for outbound access. Delay, jitter, and packet loss are injected at the router, so validation checks the same public path users exercise.

## Prerequisites

Install these CLIs locally:

- `aws`
- `eksctl`
- `kubectl`
- `helm`
- `jq`
- `curl`
- `ssh-keygen`

For environments that use SSO, make sure `duo-sso` is installed. The deploy script runs it once if the first AWS identity check fails.

## Quick Start

```bash
git clone https://github.com/chambear2809/eks-network-delay.git
cd eks-network-delay
cp example.env .env
bash scripts/check-prerequisites.sh
bash scripts/deploy-eks-network-delay.sh
```

Defaults:

- `CLUSTER_NAME=eks-network-delay`
- `AWS_REGION=us-east-1`
- `KUBERNETES_VERSION=1.35`

Override them in `.env` or the shell:

```bash
AWS_REGION=us-west-2 KUBERNETES_VERSION=1.35 bash scripts/deploy-eks-network-delay.sh
```

The deploy flow stops after infrastructure, kubeconfig, router, private nodes, and AWS Load Balancer Controller are ready.

## Demo Modes

Run the guided prompt:

```bash
bash scripts/demo-latency.sh
```

Use the bundled sample HTTP app:

```bash
bash scripts/demo-latency.sh --mode sample --public-port 80 --delay-ms 150
```

Forward to an existing backend:

```bash
bash scripts/demo-latency.sh \
  --mode existing \
  --backend-host internal-nlb.example.elb.amazonaws.com \
  --backend-port 80 \
  --public-port 80 \
  --delay-ms 150
```

Run both sample and existing backend paths sequentially:

```bash
bash scripts/demo-latency.sh \
  --mode both \
  --backend-host internal-nlb.example.elb.amazonaws.com \
  --backend-port 80 \
  --public-port 80 \
  --delay-ms 150
```

## Delay Controls

```bash
bash scripts/router-delay.sh status
bash scripts/router-delay.sh enable --delay-ms 150 --jitter-ms 20 --loss-pct 1
bash scripts/router-delay.sh disable
```

By default the scripts read router connection details from `.generated/aws/<cluster>.env`. You can also pass `--router-host`, `--ssh-key`, and `--ssh-user`.

## Validation

Validate that the router path changed by measuring baseline and delayed response times:

```bash
bash scripts/validate-router-delay.sh validate \
  --delay-ms 150 \
  --probe-url http://<router-public-ip>/
```

When router SSH details are available, validation disables delay, measures baseline, enables the requested delay, measures again, and checks the median delta.

## Cleanup

```bash
bash scripts/destroy-eks-network-delay.sh
```

Pass `--yes` for non-interactive cleanup:

```bash
bash scripts/destroy-eks-network-delay.sh --yes
```

## Generated Files

Generated files are written under `.generated/aws/`, including:

- Local EC2 key material when no key is supplied
- EKS kubeconfig
- EKS cluster config
- AWS resource state
- Temporary controller IAM policy downloads

These files are intentionally ignored by Git.

## Troubleshooting

If AWS auth fails, run:

```bash
duo-sso
aws sts get-caller-identity
```

If the sample app never receives an internal load balancer hostname, check that AWS Load Balancer Controller is running:

```bash
kubectl -n kube-system rollout status deployment/aws-load-balancer-controller
kubectl -n kube-system logs deployment/aws-load-balancer-controller
```

If private nodes cannot pull images, confirm the private route table has a default route to the router private network interface and that source/destination checks are disabled on the router instance and both router network interfaces.

If delay does not show up in validation, confirm your probe URL uses the router public host, not a direct backend hostname.
