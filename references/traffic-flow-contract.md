# Traffic Flow Contract

This lab keeps one clear symptom path:

1. Public clients connect to the router EC2 public IP or DNS name.
2. HAProxy on the router forwards to a selected backend target.
3. Backends should normally be private: an internal Kubernetes load balancer, an internal service reachable from the VPC, or another private host.
4. Private EKS worker nodes use the router as their default egress path through the generated private route table.
5. `tc netem` delay is applied on the router interface that carries public-path responses by default.

Do not give demo clients a direct internal load balancer target when the goal is to show router-injected latency. Direct backend URLs bypass the router and will not show the same delay.

Subnet tag contract:

- Public subnets: `kubernetes.io/role/elb=1`
- Private subnets: `kubernetes.io/role/internal-elb=1`
- All cluster subnets: `kubernetes.io/cluster/<cluster-name>=shared`

Router contract:

- Source/destination checks must be disabled on the router instance.
- Source/destination checks must also be disabled on each router network interface.
- The private route table default route targets the router private network interface.
- HAProxy owns the public listener ports used by the demo.
- Delay controls use `tc qdisc replace` for enablement and `tc qdisc del` for cleanup.
