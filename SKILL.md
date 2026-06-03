---
name: eks-network-delay
description: Deploy and operate a standalone AWS EKS network-delay lab with a public EC2 router, private EKS workers, AWS Load Balancer Controller, HAProxy backend wiring, tc netem delay controls, sample HTTP targets, validation, and cleanup.
---

# EKS Network Delay

Use this skill when the user wants an AWS EKS lab where public traffic enters through a router EC2 instance, reaches private Kubernetes backends, and can be delayed with `tc netem`.

## Workflow

1. Establish AWS access.
   - Run `aws sts get-caller-identity`.
   - If it fails, run `duo-sso`, then retry once.
   - Confirm `AWS_REGION` and `CLUSTER_NAME` before creating or changing cloud resources.

2. Deploy the infra-first lab.
   - Entry point: `scripts/deploy-eks-network-delay.sh`
   - Defaults: `CLUSTER_NAME=eks-network-delay`, `AWS_REGION=us-east-1`, `KUBERNETES_VERSION=1.35`.
   - The script validates the requested EKS Kubernetes version with `aws eks describe-cluster-versions`.
   - It creates a dedicated VPC, public router instance, private worker-node subnets, subnet tags for load balancer discovery, kubeconfig, and AWS Load Balancer Controller.
   - It stops after infrastructure, kubeconfig, router, private nodes, and the controller are ready.

3. Run a latency demo only after infra is ready.
   - Entry point: `scripts/demo-latency.sh`
   - Prompted mode lets the user choose the bundled sample HTTP app, an existing backend, or both.
   - Non-interactive mode supports `--mode`, `--backend-host`, `--backend-port`, `--public-port`, `--delay-ms`, `--jitter-ms`, and `--loss-pct`.

4. Wire backends through the router.
   - Use `scripts/backend-wire.sh apply` for live router changes.
   - Use `scripts/backend-wire.sh render` to inspect HAProxy config without touching the router.
   - Supported protocols are `http`, `https`, `rtsp`, and generic `tcp`; HTTPS and RTSP use TCP passthrough.
   - Each `apply` replaces the entire HAProxy config with one frontend/backend pair, so only one backend is live at a time; re-applying with new parameters drops the previous backend.

5. Toggle delay.
   - `scripts/router-delay.sh status`
   - `scripts/router-delay.sh enable --delay-ms 150 --jitter-ms 20 --loss-pct 1`
   - `scripts/router-delay.sh disable`
   - By default the router resolves its own default-route interface (e.g. `ens5` on Nitro/AL2023); pass `--interface <name>` only to target a different one.

6. Validate the effect.
   - Use `scripts/validate-router-delay.sh validate --delay-ms 150 --probe-url http://<router-public-ip>/`.
   - Prefer validation that can disable, measure baseline, enable, then measure delayed traffic through the router.

7. Destroy only when the user explicitly asks.
   - Entry point: `scripts/destroy-eks-network-delay.sh`
   - The script reads `.generated/aws/<cluster>.env` and tears down the generated AWS resources.

## Reference

Read `references/traffic-flow-contract.md` before changing route-table behavior, router listener behavior, subnet tagging, or validation assumptions.
