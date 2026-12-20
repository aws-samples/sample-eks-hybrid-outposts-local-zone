# Connecting the Outposts and the Local Zone through your network

This is step 5 of the [README](../README.md#5-direct-connectivity-between-the-outposts-and-the-local-zone).

The Terraform in this repository connects the two VPCs with **VPC peering**. Traffic from the Outposts leaves the
rack over the service link, crosses the Region, and reaches the Local Zone over the AWS network. That works on any
Outpost and any Local Zone, and it needs nothing outside AWS.

If your site already connects the Outposts rack to an AWS Direct Connect location through your own network, you can
send mesh traffic over that network instead: through the Outposts local gateway, your on-premises routers, Direct
Connect, and a virtual private gateway on the Local Zone VPC. In the lab this lowered latency, avoided the service
link, and avoided the 1300-byte MTU of the peering path.

This path is enabled manually, on top of the Terraform deployment. Parts of it belong to other teams and accounts
(the Outpost owner, the network team, and your on-premises routers), so it can't be fully automated from this
repository. Read [Terraform and drift](#terraform-and-drift) before you start.

| Path | How traffic flows | How it's set up |
|---|---|---|
| **VPC peering (default)** | Outposts → service link → Region → peering → Local Zone | Terraform (`stacks/10-network`). Path MTU is 1300 bytes ([known issue](troubleshooting.md#known-issue-path-mtu-from-the-local-zone-to-the-outposts)) |
| **Local gateway + Direct Connect** | Outposts → local gateway → on-premises → Direct Connect → virtual private gateway → Local Zone | This guide, after the Terraform deployment. Peering stays in place as the fallback |

Istio doesn't care which path you use. The east-west gateways listen on the node IPs, and both paths keep those IPs,
so `meshNetworks`, the remote secrets, and the security groups stay as they are.

## Enable the local gateway and Direct Connect path

### Target design

![Request path over the local gateway and Direct Connect](images/traffic-path-dx.png)

| Component | Setting |
|---|---|
| Local gateway route table | **Direct VPC routing** mode, associated with the Outposts VPC |
| Outposts edge route table | Static route: Local Zone edge subnet → local gateway |
| Virtual private gateway (VGW) | Attached to the Local Zone VPC, associated with a Direct Connect gateway that has a private virtual interface |
| Allowed prefix on the association | The **Local Zone VPC CIDR** (or wider) |
| Local Zone edge route table | Static route: Outposts edge subnet → VGW. **No route propagation** |
| VPC peering `/16` routes | Unchanged. They carry all other traffic between the VPCs, and they are the fallback |

The two static routes are for the **edge subnets only** (`/24` in the default layout). They are more specific than
the peering routes, so they take over traffic between the nodes and leave everything else on peering. Removing them
moves traffic back to peering immediately.

### Accounts and responsibilities

The resources often belong to three different teams and AWS accounts:

| Account | Owns | Does in this procedure |
|---|---|---|
| **Workload account** (runs this repository) | The VPCs, clusters, VGW, and route tables | Associates the Outposts VPC with the local gateway route table, creates the VGW, proposes the Direct Connect association, adds the routes |
| **Outpost owner account** | The Outpost and its local gateway | Shares the direct VPC routing local gateway route table with the workload account through AWS RAM ([shared Outposts resources](https://docs.aws.amazon.com/outposts/latest/userguide/sharing-outposts.html)) |
| **Network account** | The Direct Connect gateway, its private virtual interface, and the on-premises routers | Accepts the association proposal and owns its allowed prefix. Configures BGP on-premises |

When the Direct Connect gateway belongs to another account, the workload account **proposes** the association and the
network account **accepts** it. Neither team needs credentials in the other's account. Changes to the allowed prefix
later go through a new proposal ([cross-account association](https://docs.aws.amazon.com/directconnect/latest/UserGuide/multi-account-associate-vgw.html)).

### Prerequisites

- **Local gateway route table in direct VPC routing mode,** associated with a virtual interface group that reaches
  your on-premises routers. CoIP mode translates the node IPs, which breaks the mesh and the security group rules.
- **A Direct Connect gateway with an attached private virtual interface.** Check before you associate anything;
  an empty Direct Connect gateway accepts associations but carries no traffic.
- **On-premises BGP** with the local gateway and with Direct Connect, and routing between the two.
- **A Local Zone that supports VGW edge association** (listed in
  [Local Zones considerations](https://docs.aws.amazon.com/local-zones/latest/ug/how-local-zones-work.html)).
- **No overlapping CIDRs.** Direct VPC routing does not support overlapping ranges
  ([local gateway route tables](https://docs.aws.amazon.com/outposts/latest/network-userguide/routing.html)). The
  VPC CIDRs (`cidrs` in `stacks/10-network`) must not overlap your on-premises ranges or the Outposts subnets of
  other VPCs on the same local gateway route table.

### Variables

The commands below use these variables. Values in angle brackets are yours.

```bash
export AWS_REGION=us-east-1
OUTPOST_ARN=<outpost-arn>
OP_VPC=<outposts-vpc-id>;   OP_RTB=<outposts-edge-route-table-id>;   OP_CIDR=10.3.10.0/24   # Outposts edge subnet
LZ_VPC=<localzone-vpc-id>;  LZ_RTB=<localzone-edge-route-table-id>;  LZ_CIDR=10.2.10.0/24   # Local Zone edge subnet
LZ_VPC_CIDR=10.2.0.0/16
DXGW=<direct-connect-gateway-id>;  DXGW_OWNER=<network-account-id>
```

The VPC and edge route table IDs are in the `network` output of `stacks/10-network`
(`terraform -chdir=stacks/10-network output -json network`).

### 1. Check the local gateway (workload account, read-only)

```bash
aws ec2 describe-local-gateway-route-tables --filters Name=outpost-arn,Values=$OUTPOST_ARN \
  --query 'LocalGatewayRouteTables[].[LocalGatewayRouteTableId,LocalGatewayId,Mode,State]' --output table
aws ec2 describe-local-gateway-route-table-virtual-interface-group-associations \
  --query 'LocalGatewayRouteTableVirtualInterfaceGroupAssociations[].[LocalGatewayRouteTableId,LocalGatewayVirtualInterfaceGroupId,State]' --output table
```

Pick the route table whose `Mode` is `direct-vpc-routing` **and** that is associated with a virtual interface group.
An Outpost can have more than one route table; only one in direct VPC routing mode with a virtual interface group
carries this traffic. If none is listed, the Outpost owner account has not shared it with you.

```bash
LGW_RTB=<local-gateway-route-table-id>;  LGW=<local-gateway-id>

# The local gateway needs a route that covers the Local Zone subnet (often a static 0.0.0.0/0 to the VIF group)
aws ec2 search-local-gateway-routes --local-gateway-route-table-id $LGW_RTB \
  --query 'Routes[].[DestinationCidrBlock,LocalGatewayVirtualInterfaceGroupId,Type,State]' --output table

# Nothing already in the table may overlap the VPC CIDRs: both commands must print nothing
for cidr in 10.2.0.0/16 10.3.0.0/16; do
  aws ec2 search-local-gateway-routes --local-gateway-route-table-id $LGW_RTB \
    --filters Name=route-search.subnet-of-match,Values=$cidr --query 'Routes[].DestinationCidrBlock' --output text
done
```

### 2. Check the Direct Connect gateway (network account, read-only)

```bash
aws directconnect describe-direct-connect-gateway-attachments --direct-connect-gateway-id $DXGW \
  --query 'directConnectGatewayAttachments[].[virtualInterfaceId,attachmentType,attachmentState,virtualInterfaceOwnerAccount]' --output table
```

There must be a `PrivateVirtualInterface` that is `attached`, with BGP up. No rows means the Direct Connect gateway
is not connected to anything; stop here. A `TransitVirtualInterface` means the gateway is for transit gateways and
can't be used with a VGW.

### 3. Associate the Outposts VPC with the local gateway route table (workload account)

```bash
aws ec2 create-local-gateway-route-table-vpc-association --local-gateway-route-table-id $LGW_RTB --vpc-id $OP_VPC
aws ec2 describe-local-gateway-route-table-vpc-associations --filters Name=vpc-id,Values=$OP_VPC \
  --query 'LocalGatewayRouteTableVpcAssociations[].[LocalGatewayRouteTableVpcAssociationId,State]' --output table
```

Wait for `associated`. This moves no traffic.

### 4. Create the VGW and propose the association (workload account)

```bash
VGW=$(aws ec2 create-vpn-gateway --type ipsec.1 --amazon-side-asn 64512 \
  --tag-specifications 'ResourceType=vpn-gateway,Tags=[{Key=Name,Value=edge-mesh-localzone}]' \
  --query VpnGateway.VpnGatewayId --output text)
aws ec2 attach-vpn-gateway --vpn-gateway-id $VGW --vpc-id $LZ_VPC

aws directconnect create-direct-connect-gateway-association-proposal --direct-connect-gateway-id $DXGW \
  --direct-connect-gateway-owner-account $DXGW_OWNER --gateway-id $VGW \
  --add-allowed-prefixes-to-direct-connect-gateway cidr=$LZ_VPC_CIDR \
  --query 'directConnectGatewayAssociationProposal.proposalId' --output text
```

Pick an `--amazon-side-asn` that doesn't clash with your on-premises ASNs. Send the proposal ID to the network team.

If the Direct Connect gateway is in the workload account, associate directly instead:

```bash
aws directconnect create-direct-connect-gateway-association --direct-connect-gateway-id $DXGW \
  --gateway-id $VGW --add-allowed-prefixes-to-direct-connect-gateway cidr=$LZ_VPC_CIDR
```

**The allowed prefix must be the VPC CIDR or wider, never the subnet.** AWS advertises the whole VPC CIDR from a
VGW, and the allowed prefix only filters it. A prefix narrower than the VPC CIDR, such as the `/24` edge subnet,
means nothing is advertised to your network
([allowed prefixes interactions](https://docs.aws.amazon.com/directconnect/latest/UserGuide/allowed-to-prefixes.html)).
As a result, your on-premises network receives a route to the whole Local Zone VPC, not only the edge subnet.

### 5. Accept the proposal (network account)

```bash
aws directconnect accept-direct-connect-gateway-association-proposal --direct-connect-gateway-id <dxgw-id> \
  --proposal-id <proposal-id> --associated-gateway-owner-account <workload-account-id> \
  --override-allowed-prefixes-to-direct-connect-gateway cidr=<localzone-vpc-cidr>
```

Back in the workload account, wait until the association is `associated` (10 to 20 minutes):

```bash
aws directconnect describe-direct-connect-gateway-associations --associated-gateway-id $VGW \
  --query 'directConnectGatewayAssociations[].[directConnectGatewayId,associationState,allowedPrefixesToDirectConnectGateway[].cidr]' --output text
```

### 6. Configure on-premises routing (network team)

On the routers that peer with the local gateway and with Direct Connect:

| Check | Expected |
|---|---|
| BGP with the local gateway | Established. Receives the Outposts edge subnet (`10.3.10.0/24`) |
| BGP with Direct Connect | Established. Receives the Local Zone VPC CIDR (`10.2.0.0/16`) |
| Advertised to Direct Connect | The Outposts edge subnet, or a range that covers it |
| Route to the Local Zone subnet | Towards Direct Connect |
| Route to the Outposts subnet | Towards the local gateway peers |
| Firewalls or uRPF between the two | Allow traffic between the two edge subnets, at least ICMP and TCP 15443 |

The local gateway advertises an Outposts subnet over BGP **only once that subnet's route table has a route targeting
the local gateway** ([local gateway route tables](https://docs.aws.amazon.com/outposts/latest/network-userguide/routing.html)).
Until step 7 adds one, the network team won't see the Outposts subnet.

### 7. Test without moving the mesh (workload account)

Use test Pods and `/32` routes, so the node-to-node mesh traffic stays on peering. The first `/32` route also starts
the local gateway's BGP advertisement of the Outposts subnet.

```bash
kubectl --context eks-outposts run dxtest --image=docker.io/nicolaka/netshoot:v0.13 \
  --overrides='{"spec":{"nodeName":"<outposts-gateway-node>"}}' -- sleep 3600
kubectl --context eks-localzone run dxtest --image=docker.io/nicolaka/netshoot:v0.13 \
  --overrides='{"spec":{"nodeName":"<localzone-gateway-node>"}}' -- sleep 3600
OP_TEST=$(kubectl --context eks-outposts get pod dxtest -o jsonpath='{.status.podIP}')
LZ_TEST=$(kubectl --context eks-localzone get pod dxtest -o jsonpath='{.status.podIP}')

# Outposts -> Local Zone over the local gateway (replies return over peering)
aws ec2 create-route --route-table-id $OP_RTB --destination-cidr-block $LZ_TEST/32 --local-gateway-id $LGW
kubectl --context eks-outposts exec dxtest -- sh -c "traceroute -n -I -m 10 $LZ_TEST; ping -c 3 $LZ_TEST"

# Local Zone -> Outposts over the VGW (replies return over peering)
aws ec2 create-route --route-table-id $LZ_RTB --destination-cidr-block $OP_TEST/32 --gateway-id $VGW
kubectl --context eks-localzone exec dxtest -- sh -c "traceroute -n -I -m 10 $OP_TEST; ping -c 3 $OP_TEST"
```

Both directions should get replies, with on-premises routers visible in the traceroute. Then remove the test routes:

```bash
aws ec2 delete-route --route-table-id $OP_RTB --destination-cidr-block $LZ_TEST/32
aws ec2 delete-route --route-table-id $LZ_RTB --destination-cidr-block $OP_TEST/32
```

If a direction fails, see [Troubleshooting](#troubleshooting).

### 8. Cut over (workload account)

Add both routes together:

```bash
aws ec2 create-route --route-table-id $OP_RTB --destination-cidr-block $LZ_CIDR --local-gateway-id $LGW
aws ec2 create-route --route-table-id $LZ_RTB --destination-cidr-block $OP_CIDR --gateway-id $VGW
```

Use a static route on the Local Zone side, not VGW route propagation. Propagation copies every prefix your network
advertises to Direct Connect into the Local Zone edge route table. In the lab it added 17 on-premises prefixes,
including the Outposts subnets of unrelated VPCs. A static route keeps the table limited to what you declared.

### 9. Validate

| Check | Command | Pass |
|---|---|---|
| Path and mesh | `make trace` | Section 3: the edge subnet routes point to `lgw-…` and `vgw-…`. Section 2: on-premises hops. Section 4: the remote version from both sides |
| Mesh health | `make e2e` | All checks pass |
| MTU | `ping -M do -s 1472 <peer-node-ip>` from a Pod on each gateway node | Replies in both directions, or `Frag needed` with a size. Silent loss means a black hole |
| Bulk TCP | 5 MB over TCP 15443 between the `dxtest` Pods (`head -c 5000000 /dev/zero \| nc <peer-pod-ip> 15443` into `nc -l -p 15443 \| wc -c`) | All bytes arrive in both directions |

### Rollback and failover

```bash
aws ec2 delete-route --route-table-id $OP_RTB --destination-cidr-block $LZ_CIDR
aws ec2 delete-route --route-table-id $LZ_RTB --destination-cidr-block $OP_CIDR
```

Traffic moves back to peering as soon as the routes are gone.

**There is no automatic failover.** If Direct Connect or the on-premises routing fails, the static routes still point
to the local gateway and the VGW, and cross-cluster calls fail. Failing over to peering means deleting the two routes.
Monitor the Direct Connect virtual interface and the BGP sessions, and have the rollback ready in your runbook.

### Teardown

Do this **before** `make destroy`. Terraform does not know about the VGW or the local gateway route table
association, and both keep a VPC in use: `make destroy` destroys the mesh and the clusters, then stops on
`10-network` with `DependencyViolation: The vpc '<vpc-id>' has dependencies and cannot be deleted`. If that has
already happened, run the steps below and then `make destroy` again; it only has `10-network` left to do.

Two removals are required for `make destroy` to succeed:

| Required | Resource | Blocks |
|---|---|---|
| Yes | VGW attached to the Local Zone VPC | Deleting the Local Zone VPC |
| Yes | Local gateway route table association with the Outposts VPC | Deleting the Outposts VPC |
| Recommended | Direct Connect gateway association | Nothing in this repository, but it leaves a stale association on the network account's gateway |
| Optional | The static routes from step 8 | Nothing; Terraform deletes the route tables that hold them |

Run these in the workload account. The variables are the ones from [Variables](#variables); set `VGW` to your
gateway ID if you are in a new shell.

```bash
aws sts get-caller-identity --query Account --output text      # the workload account

# 1. Optional: move the mesh back to peering first (also the rollback).
aws ec2 delete-route --route-table-id $OP_RTB --destination-cidr-block $LZ_CIDR
aws ec2 delete-route --route-table-id $LZ_RTB --destination-cidr-block $OP_CIDR

# 2. Recommended: remove the Direct Connect gateway association. Either account can delete it.
aws directconnect describe-direct-connect-gateway-associations --virtual-gateway-id $VGW \
  --query 'directConnectGatewayAssociations[].[associationId,associationState]' --output text
aws directconnect delete-direct-connect-gateway-association --association-id <association-id>
# Repeat the describe until the association is disassociated or no longer listed.

# 3. Required: detach and delete the VGW.
aws ec2 detach-vpn-gateway --vpn-gateway-id $VGW --vpc-id $LZ_VPC
aws ec2 describe-vpn-gateways --vpn-gateway-ids $VGW \
  --query 'VpnGateways[0].VpcAttachments[0].State' --output text  # wait for: detached
aws ec2 delete-vpn-gateway --vpn-gateway-id $VGW

# 4. Required: remove the local gateway route table association from the Outposts VPC.
aws ec2 describe-local-gateway-route-table-vpc-associations --filters Name=vpc-id,Values=$OP_VPC \
  --query 'LocalGatewayRouteTableVpcAssociations[].[LocalGatewayRouteTableVpcAssociationId,State]' --output text
aws ec2 delete-local-gateway-route-table-vpc-association \
  --local-gateway-route-table-vpc-association-id <association-id>

# 5. Destroy the Terraform stacks.
make destroy
```

Then:

- Ask the network team to remove any static on-premises routes or prefix filters they added for the two VPC
  CIDRs. Routes learned over BGP disappear with the association; static configuration does not.
- Leave the Direct Connect gateway, the virtual interface, and the resource share of the local gateway route
  table alone. They belong to the network and Outposts owner accounts and other workloads may use them.
- Delete the local state files. After a destroy the `.backup` files still hold the mesh CA private keys and the
  remote-secret tokens:
  `rm -f stacks/*/terraform.tfstate stacks/*/terraform.tfstate.backup stacks/*/*.auto.tfvars.json`

**Rebuilding later.** You can create a new VGW, attach it, send the proposal, and associate the local gateway
route table yourself (steps 3 and 4). The VGW gets a new ID; use the same `--amazon-side-asn` as before so the
network side sees no change. The network account must accept the new proposal again (step 5). On-premises
routing usually needs no change if the VPC CIDRs are the same.

To keep the Direct Connect path and only stop paying for the clusters, skip this section and destroy the two
upper stacks instead: `terraform -chdir=stacks/30-mesh destroy` and then
`terraform -chdir=stacks/20-clusters destroy`. The VGW, both associations, and the routes stay valid, and
`make apply STACK=20-clusters` followed by `make apply STACK=30-mesh` brings the mesh back on the same path.

## Lab results

Measured between the two gateway nodes in the lab, before and after the cutover:

| | VPC peering | Local gateway + Direct Connect |
|---|---|---|
| Round-trip time | about 77–80 ms | about 51.6 ms |
| Visible hops in traceroute | 1 visible (the destination), 3 AWS segments hidden: the service link, the Region with VPC peering, and the AWS backbone to the Local Zone. They don't decrement TTL | 6 or 7: the local gateway, on-premises routers, the Direct Connect peering address, then the destination. The AWS side after the VGW is not visible either |
| 1500-byte packets | Outposts → Local Zone limited to 1300; Local Zone → Outposts dropped silently above 1300 | Pass in both directions |
| Path MTU discovery | Works one way only | Works both ways |
| 5 MB TCP transfer on 15443 | — | Complete in both directions |
| Mesh (`make trace` section 4) | Works | Works |

Hop count is not a measure of distance here: AWS carries traffic encapsulated, so traceroute only shows the
routed hops in your network. Use the round-trip time to compare paths.

Most of the Direct Connect latency in the lab was between the Direct Connect location and the Local Zone; the
on-premises hops added about 1 ms. Your numbers depend on where your Outpost, your Direct Connect location, and the
Local Zone are.

## Terraform and drift

None of these resources are in Terraform state, and `terraform plan` doesn't report them:

| Resource | Visible to `terraform plan`? |
|---|---|
| The two static `/24` routes | Only with `plan -refresh-only`, as a change to the edge route table's `route` attribute. A normal `plan` shows "No changes" |
| VGW, its attachment, the Direct Connect association | No |
| Local gateway route table VPC association | No |

To list routes that Terraform didn't create:

```bash
terraform -chdir=stacks/10-network show -json \
| jq -r '.. | objects | select(.type? == "aws_route") | .values | "\(.route_table_id) \(.destination_cidr_block)"' | sort > /tmp/tf-routes.txt
aws ec2 describe-route-tables --filters Name=vpc-id,Values=$OP_VPC,$LZ_VPC --output json \
| jq -r '.RouteTables[] | .RouteTableId as $r | .Routes[] | select(.GatewayId != "local")
    | "\($r) \(.DestinationCidrBlock // .DestinationPrefixListId) \(.LocalGatewayId // .GatewayId // .NatGatewayId // .VpcPeeringConnectionId // "-")"' | sort > /tmp/aws-routes.txt
awk 'NR==FNR {tf[$1" "$2]=1; next} !tf[$1" "$2]' /tmp/tf-routes.txt /tmp/aws-routes.txt
```

Resources created by this repository carry the tag `ManagedBy=terraform`; the VGW you create here does not. CloudTrail
event history (`CreateRoute`, `AttachVpnGateway`, `CreateLocalGatewayRouteTableVpcAssociation`,
`CreateDirectConnectGatewayAssociationProposal`, ...) records who changed what. Keep a record of what you created
in each account, and remove it before `make destroy` (see [Teardown](#teardown)).

## Security

- Your on-premises network receives a route to the **whole** Local Zone VPC, including the regional subnets with the
  EKS control plane network interfaces. Keep the node security groups limited to the peer VPC CIDRs (the default);
  don't add on-premises ranges unless you mean to.
- VGW route propagation would import every prefix your network advertises into the Local Zone edge route table. The
  static route in step 8 avoids that.
- VPC Flow Logs (on by default in this repository) record the traffic on both ends, so they show any on-premises
  source that reaches the nodes.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Traceroute from the Outposts stops at the first on-premises router | The on-premises router has no route to the Local Zone subnet towards Direct Connect, or a firewall drops it |
| Traceroute from the Local Zone shows no hops after the node | The VGW has no route to the Outposts subnet: the Direct Connect gateway has no virtual interface, the association is not `associated`, or on-premises doesn't advertise the Outposts subnet to Direct Connect |
| On-premises doesn't learn the Local Zone VPC | The allowed prefix is narrower than the VPC CIDR |
| On-premises doesn't learn the Outposts subnet | No route in the Outposts edge route table targets the local gateway yet, or the VPC isn't associated with the local gateway route table |
| Mesh works but source IPs on the far side are not the node IPs | The local gateway route table is in CoIP mode |

To see which routes the VGW learns over Direct Connect without changing any subnet's routing, create an empty route
table in the Local Zone VPC, enable VGW propagation on it, list its routes, then delete it:

```bash
TMP_RTB=$(aws ec2 create-route-table --vpc-id $LZ_VPC --query RouteTable.RouteTableId --output text)
aws ec2 enable-vgw-route-propagation --route-table-id $TMP_RTB --gateway-id $VGW; sleep 60
aws ec2 describe-route-tables --route-table-ids $TMP_RTB \
  --query 'RouteTables[0].Routes[?Origin==`EnableVgwRoutePropagation`].DestinationCidrBlock' --output text
aws ec2 delete-route-table --route-table-id $TMP_RTB
```
