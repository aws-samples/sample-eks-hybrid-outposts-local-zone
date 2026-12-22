# Multi-cluster Amazon EKS service mesh across AWS Outposts and AWS Local Zones

Customers run workloads at the edge to serve end users with low latency, process data close to its source, modernize
and migrate on-premises applications, and meet data residency requirements. A common pattern combines AWS Outposts
and AWS Local Zones: systems of record and latency-sensitive integrations stay on Outposts in the customer data
center, and a nearby Local Zone adds burst capacity, user-facing tiers, or a second edge location for resilience.

This sample joins an Amazon EKS cluster in each location into one Istio service mesh. Services in either location
call each other by their normal Kubernetes name, with mutual TLS and locality-aware load balancing, and each location
keeps working if the other fails.

It also shows how to connect the two locations **directly**, through the Outposts local gateway, your on-premises
network, and AWS Direct Connect, instead of through the parent Region. The direct path is a tested, step-by-step procedure that you enable afterwards
([step 5](#5-direct-connectivity-between-the-outposts-and-the-local-zone)), because parts of it may belong to other
teams and AWS accounts.

> **Note:** This sample is provided for demonstration and educational purposes only and is not intended for production
> use without additional security review, testing, and hardening. See [docs/security.md](docs/security.md) for the
> changes recommended before any production deployment.

![Architecture](docs/images/architecture.png)

## What gets deployed

| Stack | Creates |
|---|---|
| `stacks/10-network` | Two VPCs (`10.3.0.0/16` for Outposts, `10.2.0.0/16` for the Local Zone), each with two regional subnets, one edge subnet, a NAT gateway, and KMS-encrypted VPC Flow Logs. VPC peering with routes in every route table. Local Zone opt-in. |
| `stacks/20-clusters` | EKS clusters `eks-outposts` and `eks-localzone`. Control planes in the Region, self-managed nodes on the edge subnets. Secrets encrypted with KMS, all control plane logs on, IMDSv2 required, EKS access entries. |
| `stacks/30-mesh` | Istio in both clusters: shared root CA, per-cluster intermediates, istiod, a hostPort east-west gateway, meshNetworks built from the gateway node IPs, remote secrets in both directions, and mesh-wide STRICT mTLS. |
| Direct connectivity (manual, [docs/hybrid-connectivity.md](docs/hybrid-connectivity.md)) | Outposts VPC associated with the local gateway route table, a virtual private gateway on the Local Zone VPC associated with your Direct Connect gateway, and one static route per edge subnet. VPC peering stays as the fallback. |

Each stack has its own state. A stack's output is handed to the next one as an `*.auto.tfvars.json` file, so you can
use any backend.

## Prerequisites

- An AWS Outposts rack associated with the parent Region.
- A Local Zone in the same parent Region (this repo uses `us-east-1-mia-2a`, Miami).
- An instance type for each side that is **installed on your Outposts rack** and **offered in your Local Zone**
  (`make discover` lists both; you set them in [step 2](#2-clusters-stacks20-clusters)).
- AWS credentials allowed to create VPC, EC2, EKS, IAM, KMS, and CloudWatch Logs resources.
- Tools: Terraform 1.10 or later (tested with 1.17.1), AWS CLI v2, kubectl, Helm 3.8 or later, jq, and curl.
  istioctl is optional (troubleshooting only).

Check them with:

```bash
export AWS_REGION=us-east-1
make preflight
```

## Quick start

```bash
# 1. Discover your Outposts and Local Zone, and write starter tfvars files
export AWS_REGION=us-east-1 LOCAL_ZONE=us-east-1-mia-2a
make discover

# 2. Add the instance types to stacks/20-clusters/terraform.tfvars (see step 2 below), then deploy all three stacks
make deploy                 # asks before each apply; AUTO_APPROVE=1 make deploy to skip

# 3. Prove cross-cluster traffic, mTLS, and discovery
make e2e

# 4. Remove everything
make destroy
```

The whole deployment takes about 35–45 minutes, mostly EKS control plane creation.

## Step by step

### 1. Network (`stacks/10-network`)

```bash
export AWS_REGION=us-east-1 LOCAL_ZONE=us-east-1-mia-2a
make discover
make apply STACK=10-network
```

Use `make discover` rather than copying the example file. The example's `outpost_arn` is a placeholder, so an
unedited copy fails at plan. `make discover` finds your Outpost and Local Zone, lists the instance types available on
each side (you need them in step 2), and writes `stacks/10-network/terraform.tfvars` and
`stacks/20-clusters/terraform.tfvars`. It never overwrites an existing `terraform.tfvars`; delete one you copied
earlier before you run it.

The stack reads the Outposts Availability Zone and the Local Zone's parent AZ, and anchors each VPC's regional
subnets on them. Regional subnets carry both ELB discovery tags. The edge subnets carry none, because Network Load
Balancers are not supported on Outposts subnets.

`make apply` writes `stacks/20-clusters/network.auto.tfvars.json` when it finishes.

**Parameters.** Edit `stacks/10-network/terraform.tfvars` before you apply. All variables, with descriptions and
defaults, are in [stacks/10-network/variables.tf](stacks/10-network/variables.tf).

| Variable | Default | Change it to |
|---|---|---|
| `region`, `outpost_arn`, `local_zone_name` | written by `make discover` | Point at a different Outpost or Local Zone |
| `cidrs` | `10.3.0.0/16` (Outposts) and `10.2.0.0/16` (Local Zone), each with two regional `/24`s and one edge `/24` | Fit your address plan. The VPCs must not overlap each other, your on-premises ranges, or other VPCs on the Outposts local gateway |
| `name_prefix` | `edge-mesh` | Rename the VPCs and related resources |
| `enable_flow_logs` | `true` | Turn VPC Flow Logs off |
| `kms_admin_principal_arns` | the role running Terraform | Name the KMS key admins |
| `tags` | `{}` | Add your own tags to every resource |

For example, to use your own address plan:

```hcl
cidrs = {
  outposts  = { vpc = "10.30.0.0/16", regional = ["10.30.1.0/24", "10.30.2.0/24"], edge = "10.30.10.0/24" }
  localzone = { vpc = "10.20.0.0/16", regional = ["10.20.1.0/24", "10.20.2.0/24"], edge = "10.20.10.0/24" }
}
```

### 2. Clusters (`stacks/20-clusters`)

`make discover` already wrote `stacks/20-clusters/terraform.tfvars` with your egress IP in `admin_cidrs`. Add the
instance types for both sides, picked from the lists `make discover` printed, then apply:

```hcl
# stacks/20-clusters/terraform.tfvars
admin_cidrs     = ["198.51.100.7/32"]               # written by make discover
outposts_nodes  = { instance_type = "m5.xlarge" }   # installed on your Outposts rack
localzone_nodes = { instance_type = "m6i.xlarge" }  # offered in your Local Zone
```

```bash
make apply STACK=20-clusters
```

Don't apply the example file as is either: its `admin_cidrs` is a documentation address, so you would be locked out
of both API servers, and its instance types may not exist on your rack or in your Local Zone.

This creates both clusters, adds the `eks-outposts` and `eks-localzone` contexts to your kubeconfig, and waits until a
gateway node is Ready in each cluster. Plan fails early if your instance type is not installed on the Outposts or not
offered in the Local Zone.

Each public EKS endpoint admits your `admin_cidrs` plus both NAT gateway IPs. The NAT IPs are needed because the
peer cluster's istiod reaches this API through its own NAT gateway. For a lab where your IP changes often, you can set
`allow_public_api_from_anywhere = true` to open the endpoints to any IP (IAM authentication still applies). Do not do
this in production; see [EKS API endpoint access](docs/security.md#eks-api-endpoint-access).

**Parameters.** Edit `stacks/20-clusters/terraform.tfvars`. All variables are in
[stacks/20-clusters/variables.tf](stacks/20-clusters/variables.tf); the example file shows the common ones.

| Variable | Default | Change it to |
|---|---|---|
| `admin_cidrs` | written by `make discover` | Add CI runner or office CIDRs (public, `/16` or narrower) |
| `outposts_nodes`, `localzone_nodes` | `m7i.xlarge` / `m6i.xlarge`, 1 node (max 2), 100 GiB `gp3` | Set `instance_type`, `min_size`, `max_size`, `desired_size`, `volume_type`, `volume_size_gib`, `ami_architecture` per side |
| `kubernetes_version` | `1.37` | Another EKS version supported by Istio 1.30 |
| `name_prefix` | `eks` | Rename the clusters |
| `allow_public_api_from_anywhere` | `false` | `true` in a lab whose IP changes often |
| `cluster_admin_principal_arns`, `bootstrap_cluster_creator_admin_permissions` | the cluster creator is admin | Name the admins. Decide before the first apply; changing it later replaces both clusters |
| `reader_token_alarm` | alarm on, no actions | Add an SNS topic in `alarm_actions` |
| `kms_admin_principal_arns`, `tags` | as in step 1 | As in step 1 |

### 3. Mesh (`stacks/30-mesh`)

```bash
cp stacks/30-mesh/terraform.tfvars.example stacks/30-mesh/terraform.tfvars
make apply STACK=30-mesh
```

Terraform reads the InternalIP of every node labelled `edge-mesh.io/gateway=true` in each cluster and writes them
into `meshNetworks` in both istiods. The east-west gateway runs as a DaemonSet on those nodes and publishes TCP 15443 on
each node IP with a hostPort.

**Parameters.** The example file works as is, and every variable has a default, so the copy is optional. To change
a value, edit `stacks/30-mesh/terraform.tfvars`; all variables are in
[stacks/30-mesh/variables.tf](stacks/30-mesh/variables.tf).

| Variable | Default | Change it to |
|---|---|---|
| `istio_version` | `1.30.8` | Another release; check the [Istio support matrix](https://istio.io/latest/docs/releases/supported-releases/) against `kubernetes_version` first |
| `mesh_id` | `edge-mesh` | Your mesh name |
| `create_cacerts` | `true` (lab CA generated by Terraform) | `false` when `cacerts` comes from cert-manager and AWS Private CA |
| `enforce_strict_mtls` | `true` | `false` to allow plaintext clients during a migration |
| `remote_secret_token_rotation_days` | `30` | Rotate the reader tokens more or less often |
| `gateway_node_selector` | `edge-mesh.io/gateway=true` | Run the gateway on a different set of nodes |
| `gateway_addresses` | `{}` (peers dial the gateway node IPs) | The address of an existing edge load balancer per side (see [Design decisions](#design-decisions)) |

### 4. Validate

```bash
make e2e
```

The test checks that istiod and the gateway are healthy, that each cluster holds a remote secret for the other, and
that a plaintext client is refused. It then deploys `helloworld` v1 on the Outposts and v2 in the Local Zone, and
calls the service 20 times from each side. A healthy mesh prints something like:

```text
    eks-outposts: v1=11 v2=9 errors=0 avg=0.041s
    eks-localzone: v1=8 v2=12 errors=0 avg=0.037s
```

Use `make e2e-keep` to leave the sample workloads running so you can explore them. With them running, `make trace`
shows every hop of a request from the Outposts to the Local Zone and back, at the mesh, network, and AWS route
level. See [Tracing the request path](docs/troubleshooting.md#tracing-the-request-path-hop-by-hop).

### 5. Direct connectivity between the Outposts and the Local Zone

By default, mesh traffic between the locations leaves the rack over the service link and crosses the parent Region
through VPC peering. If your Outposts rack already reaches an AWS Direct Connect location through your own network,
you can send it directly instead:

![Request path over the local gateway and Direct Connect](docs/images/traffic-path-dx.png)

| | VPC peering (steps 1–4) | Local gateway + Direct Connect (this step) |
|---|---|---|
| Path | Outposts → service link → Region → peering → Local Zone | Outposts → local gateway → your routers → Direct Connect → virtual private gateway → Local Zone |
| Lab round trip | about 80 ms | about 52 ms |
| Path MTU | 1300 bytes ([known issue](docs/troubleshooting.md#known-issue-path-mtu-from-the-local-zone-to-the-outposts)) | 1500 bytes, both directions |
| Set up by | Terraform | You, the Outpost owner, and your network team |

You need a local gateway route table in **direct VPC routing** mode (shared by the Outposts owner account), a Direct
Connect gateway with a private virtual interface to your routers (usually in your network account, not the workload
account), and a Local Zone that supports virtual private gateway (VGW) edge association. The work, in order
([full procedure](docs/hybrid-connectivity.md#enable-the-local-gateway-and-direct-connect-path)):

1. Check the local gateway route table and the Direct Connect gateway (read-only).
2. Associate the Outposts VPC with the local gateway route table.
3. Create a virtual private gateway on the Local Zone VPC and propose the association with the Direct Connect
   gateway. The allowed prefix is the Local Zone **VPC CIDR**, not the subnet.
4. The Direct Connect gateway owner accepts the proposal.
5. Your network team routes the two VPC CIDRs between the local gateway and Direct Connect.
6. Test with one Pod per side, then add one static route per edge subnet: Outposts edge → local gateway, Local Zone
   edge → virtual private gateway.
7. Validate with `make trace` and `make e2e`.

Nothing in the mesh changes. Deleting the two routes falls back to peering. Terraform does not manage these
resources, so remove them before `make destroy` ([teardown](docs/hybrid-connectivity.md#teardown)).

**Parameters.** This step has no tfvars. The guide reads the VPC IDs, CIDRs, and edge route tables from the
`10-network` output, so it follows whatever `cidrs` you set in step 1. You choose the VGW's Amazon-side ASN
(`--amazon-side-asn`, default in the guide `64512`); it must not clash with your on-premises ASNs.

### Explore the sample workloads

After `make e2e-keep`, both clusters have a `sample` namespace with `helloworld` (v1 on the Outposts, v2 in the
Local Zone) and a `sleep` client. The Outposts cluster also has `sample-nomesh`, a `sleep` client without a sidecar.

Call the service from each side. Both versions answer, so traffic crosses the east-west gateways. Each line shows
the request time measured by curl inside the client Pod (`kubectl exec` overhead is not included), so cross-network
calls stand out from local ones:

```bash
for ctx in eks-outposts eks-localzone; do
  echo "== from $ctx"
  for i in $(seq 1 10); do
    kubectl --context "$ctx" -n sample exec deploy/sleep -c sleep -- \
      curl -sS -w '%{time_total}\n' helloworld.sample:5000/hello \
      | awk 'NR == 1 { body = $0; next } { printf "%s  %.0f ms\n", body, $1 * 1000 }'
  done
done
```

```text
== from eks-outposts
Hello version: v1, instance: helloworld-v1-6d4f9c7b8-2xk9p  4 ms
Hello version: v2, instance: helloworld-v2-7f8b6d5c4-q8m2z  38 ms
```

Take v1 away and watch the Outposts client fail over to the Local Zone (every reply becomes v2), then bring it back:

```bash
kubectl --context eks-outposts -n sample scale deploy/helloworld-v1 --replicas=0
kubectl --context eks-outposts -n sample exec deploy/sleep -c sleep -- curl -sS helloworld.sample:5000/hello
kubectl --context eks-outposts -n sample scale deploy/helloworld-v1 --replicas=1
```

Confirm STRICT mTLS: a client without a sidecar is refused (expect a connection reset or `curl: (56)` error):

```bash
kubectl --context eks-outposts -n sample-nomesh exec deploy/sleep -- curl -sS --max-time 5 helloworld.sample:5000/hello
```

See the endpoints the Outposts proxy uses. With `istioctl` installed, the remote v2 Pods show up behind the Local
Zone gateway node IP on port 15443:

```bash
istioctl --context eks-outposts proxy-config endpoints deploy/sleep.sample \
  --cluster "outbound|5000||helloworld.sample.svc.cluster.local"
```

When you're done, delete the sample namespaces on both clusters:

```bash
kubectl --context eks-outposts delete namespace sample sample-nomesh --ignore-not-found
kubectl --context eks-localzone delete namespace sample --ignore-not-found
```

## Repository layout

```text
modules/
  edge-vpc/            VPC with regional subnets and one Outposts or Local Zone subnet
  vpc-peering/         Peering connection and routes in every route table
  eks-edge-cluster/    EKS cluster and self-managed nodes on the edge subnet
  mesh-ca/             Shared root CA and per-cluster intermediates (lab use)
  istio-primary/       Istio base, istiod, and the bundled hostPort gateway chart
  istio-remote-secret/ Remote secret for cross-cluster endpoint discovery
stacks/                10-network, 20-clusters, 30-mesh (apply in order)
scripts/               preflight, discover, deploy, destroy, and helpers
validation/            End-to-end tests and sample manifests
tests/chart/           Helm chart tests for the gateway
docs/                  Architecture, direct connectivity, security, troubleshooting, diagrams
```

## Quality checks

Everything here runs offline, without AWS credentials:

| Command | What it checks |
|---|---|
| `make fmt-check` | Terraform formatting |
| `make validate` | `terraform validate` for every module and stack |
| `make lint` | TFLint with the AWS ruleset |
| `make test-unit` | 53 `terraform test` cases with mocked providers (networking rules, hardening, mesh wiring, input validation) |
| `make test-chart` | 18 assertions on the rendered gateway chart (hostPort 15443, no host networking, no sysctls, ClusterIP only, AUTO_PASSTHROUGH, STRICT mTLS) |
| `make shellcheck` | All shell scripts |
| `make security` | Checkov, Trivy, and a secret scan |
| `make ci` | All of the above |

`pre-commit install` runs the same checks on every commit. GitHub Actions run them on every pull request
(`.github/workflows/ci.yml`, `.github/workflows/security.yml`) and upload scanner results to code scanning.

## Design decisions

- **hostPort east-west gateway, no load balancer.** Istio's standard multi-network install puts the east-west
  gateway behind a `LoadBalancer` Service, which on AWS is an NLB. NLBs are not supported on Outposts subnets, and
  load balancer availability in Local Zones varies. Instead, the gateway publishes port 15443 on each gateway node
  with a hostPort (forwarded by the VPC CNI portmap plugin), and peers dial those node IPs directly.

  Trade-offs:

  | | hostPort on the node IPs (default) | Edge load balancer in front of the gateways |
  |---|---|---|
  | Extra components | None | A load balancer you run and scale |
  | Address the peers dial | Every gateway node IP, listed in meshNetworks | One stable address |
  | Gateway node replaced | Its IP changes; cross-cluster calls to it fail until you re-run `make apply STACK=30-mesh` (or automate it, see [security.md](docs/security.md#production-hardening), item 2) | No change for the peers |
  | Gateway node fails | Peers keep sending part of their traffic to its IP until meshNetworks is updated | The load balancer's health checks take it out |
  | Peer access to the nodes | Each gateway node accepts TCP 15443 from the peer VPC | Only the load balancer reaches the nodes; allow its address on TCP 15443 in the node security group |

  If you already run a load balancer at the edge, such as HAProxy or an F5 appliance on your Outposts site network,
  you can use it instead of the node IPs. Configure it for TCP passthrough on 15443 to the gateway nodes (no TLS
  termination: the gateway routes on SNI and the mTLS session must stay end to end), and set its address in
  `gateway_addresses` in `stacks/30-mesh/terraform.tfvars`. The DaemonSet stays as its backend.
- **No host networking.** Istio's sidecar injector skips every `hostNetwork` Pod, so a host-network gateway would
  never get its proxy and would stay on the placeholder `auto` image. A hostPort keeps the node-IP model while the
  proxy is still injected and follows istiod upgrades.
- **DaemonSet, not Deployment.** Two Pods cannot claim the same hostPort on one node. A DaemonSet keeps one
  gateway per gateway node, and the node set is what meshNetworks advertises.
- **No sysctls on the gateway.** Istio's gateway injection template adds `net.ipv4.ip_unprivileged_port_start` so a
  gateway can bind ports below 1024. This gateway only binds 15021 and 15443, so the istiod values replace it with a
  plain non-root security context.
- **meshNetworks through Helm values.** Setting `global.meshNetworks` on the istiod chart replaces patching the
  `istio` ConfigMap and restarting istiod.

See [docs/architecture.md](docs/architecture.md) for the request path and the reasoning behind the network layout.

## Security

Defaults: KMS encryption for EKS secrets, control plane logs, and flow logs. IMDSv2 required with a hop limit of 1.
No public IPs on any subnet. Default security groups emptied. Public EKS endpoints restricted to listed CIDRs. Mesh-wide
STRICT mTLS. Accepted scanner findings are documented with reasons.

The `30-mesh` state contains the mesh CA private keys and a service account token for each cluster, so store state in
an encrypted, access-controlled backend ([examples/backend-s3.tf.example](examples/backend-s3.tf.example)).
[docs/security.md](docs/security.md) has the details and the changes to make before production.

## Cost

You pay for two EKS control planes, two NAT gateways (hourly and per GB), the Local Zone instances and volumes,
three KMS keys, and CloudWatch Logs ingestion and storage. Outposts capacity is already paid for under your Outposts
subscription. Run `make destroy` when you are done.

## Versions

| Component | Pinned version |
|---|---|
| Terraform | 1.17.1 (`.terraform-version`), 1.10 minimum |
| AWS provider | ~> 6.69 |
| Kubernetes / Helm / TLS providers | ~> 3.4 / ~> 3.3 / ~> 4.4 |
| Amazon EKS | 1.37 (`kubernetes_version`) |
| Istio | 1.30.8 (`istio_version`) |

## Cleaning up

If you enabled the local gateway and Direct Connect path, remove the VGW and the local gateway route table
association first ([teardown](docs/hybrid-connectivity.md#teardown)). Terraform does not manage them, and they
block deleting the VPCs.

```bash
make destroy
```

This removes the validation namespace, then destroys `30-mesh`, `20-clusters`, and `10-network` in that order. 

## Troubleshooting

See [docs/troubleshooting.md](docs/troubleshooting.md).

## Security issues

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.