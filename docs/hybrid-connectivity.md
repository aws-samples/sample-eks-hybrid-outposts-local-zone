# Connecting the Outposts and the Local Zone through your network

This is step 5 of the [README](../README.md#5-direct-connectivity-between-the-outposts-and-the-local-zone).

The Terraform in this repository connects the two VPCs with **VPC peering**. Traffic from the Outposts leaves the
rack over the service link, crosses the Region, and reaches the Local Zone over the AWS network. 

If your site already connects the Outposts rack to an AWS Direct Connect location through your own network, you can
send mesh traffic over that network instead: through the Outposts local gateway, your on-premises routers, Direct
Connect, and a virtual private gateway on the Local Zone VPC. It lowers latency, avoids the service
link, and avoids the 1300-byte MTU of the peering path.

This path is enabled manually, on top of the Terraform deployment. Parts of it belong to other teams and accounts
(the Outposts owner, the network team, and your on-premises routers), so it can't be fully automated from this
repository.

| Path | How traffic flows | How it's set up |
|---|---|---|
| **VPC peering (default)** | Outposts → service link → Region → peering → Local Zone | Terraform (`stacks/10-network`). |
| **Local gateway + Direct Connect** | Outposts → local gateway → on-premises → Direct Connect → virtual private gateway → Local Zone | This guide, after the Terraform deployment. Peering stays in place as the fallback |

Istio doesn't care which path you use. 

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

The two static routes are for the **edge subnets only** (`/24` in the sample address plan). They are more specific than
the peering routes, so they take over traffic between the nodes and leave everything else on peering. Removing them
moves traffic back to peering immediately.

### Accounts and responsibilities

The resources often belong to three different teams and AWS accounts:

| Account | Owns | Does in this procedure |
|---|---|---|
| **Workload account** (runs this repository) | The VPCs, clusters, VGW, and route tables | Associates the Outposts VPC with the local gateway route table, creates the VGW, proposes the Direct Connect association, adds the routes |
| **Outposts owner account** | The Outposts and its local gateway | Shares the direct VPC routing local gateway route table with the workload account through AWS RAM ([shared Outposts resources](https://docs.aws.amazon.com/outposts/latest/userguide/sharing-outposts.html)) |
| **Network account** | The Direct Connect gateway, its private virtual interface, and the on-premises routers | Accepts the association proposal and owns its allowed prefix. Configures BGP on-premises |

When the Direct Connect gateway belongs to another account, the workload account **proposes** the association and the
network account **accepts** it. Neither team needs credentials in the other's account. Changes to the allowed prefix
later go through a new proposal ([cross-account association](https://docs.aws.amazon.com/directconnect/latest/UserGuide/multi-account-associate-vgw.html)).

### Prerequisites

Each prerequisite lives in one of the accounts above. Ask its owner, or check it there.

| Prerequisite | Account | How to check |
|---|---|---|
| **Local gateway route table in direct VPC routing mode,** associated with a virtual interface group that reaches your on-premises routers. CoIP mode translates the node IPs, which breaks the mesh and the security group rules | Outposts owner account owns it and shares it with the workload account through AWS RAM | [Step 1](#1-check-the-local-gateway-workload-account-read-only), from the workload account once it is shared |
| **A Direct Connect gateway with an attached private virtual interface.** Check before you associate anything; an empty Direct Connect gateway accepts associations but carries no traffic | Network account. The workload account usually has **no** Direct Connect gateway; `describe-direct-connect-gateways` there lists nothing, which is expected | [Step 2](#2-check-the-direct-connect-gateway-network-account-read-only), run by the network team. Ask them for the gateway ID and their account ID |
| **On-premises BGP** with the local gateway and with Direct Connect, and routing between the two | Network team (on-premises routers, not an AWS account) | [Step 6](#6-configure-on-premises-routing-network-team) |
| **A Local Zone that supports VGW edge association** (listed in [Local Zones considerations](https://docs.aws.amazon.com/local-zones/latest/ug/how-local-zones-work.html)) | Workload account | The Local Zones documentation |
| **No overlapping CIDRs.** Direct VPC routing does not support overlapping ranges ([local gateway route tables](https://docs.aws.amazon.com/outposts/latest/network-userguide/routing.html)). The VPC CIDRs (`cidrs` in `stacks/10-network`) must not overlap your on-premises ranges or the Outposts subnets of other VPCs on the same local gateway route table | Workload account (VPC CIDRs) and network team (on-premises ranges) | [Step 1](#1-check-the-local-gateway-workload-account-read-only) and your IP address plan |

### Variables

The commands below use these variables. Run this from the repository root, in the workload account. It reads the
VPCs, CIDRs, and edge route tables from your deployment:

```bash
export AWS_REGION=us-east-1
NET=$(terraform -chdir=stacks/10-network output -json network)
OUTPOSTS_ARN=$(jq -r .outposts.outpost_arn <<<"$NET")

OP_VPC=$(jq -r .outposts.vpc_id <<<"$NET");   OP_VPC_CIDR=$(jq -r .outposts.vpc_cidr <<<"$NET")
OP_SUBNET=$(jq -r .outposts.edge_subnet_id <<<"$NET")
OP_CIDR=$(aws ec2 describe-subnets --subnet-ids $OP_SUBNET --query 'Subnets[0].CidrBlock' --output text)
OP_RTB=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=$OP_SUBNET \
  --query 'RouteTables[0].RouteTableId' --output text)

LZ_VPC=$(jq -r .localzone.vpc_id <<<"$NET");  LZ_VPC_CIDR=$(jq -r .localzone.vpc_cidr <<<"$NET")
LZ_SUBNET=$(jq -r .localzone.edge_subnet_id <<<"$NET")
LZ_CIDR=$(aws ec2 describe-subnets --subnet-ids $LZ_SUBNET --query 'Subnets[0].CidrBlock' --output text)
LZ_RTB=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=$LZ_SUBNET \
  --query 'RouteTables[0].RouteTableId' --output text)

# From the network team
DXGW=<direct-connect-gateway-id>;  DXGW_OWNER=<network-account-id>

echo "Outposts $OP_VPC $OP_VPC_CIDR edge $OP_CIDR $OP_RTB | Local Zone $LZ_VPC $LZ_VPC_CIDR edge $LZ_CIDR $LZ_RTB"
```

**The CIDRs are yours to define.** The values used as examples in this guide (`10.3.0.0/16` and `10.3.10.0/24` for
the Outposts, `10.2.0.0/16` and `10.2.10.0/24` for the Local Zone) are the sample defaults of `cidrs` in
`stacks/10-network`. Set your own address plan there before you deploy (README step 1), agreed with your network
team so it fits your on-premises ranges. The variables above follow whatever you deployed.

### 1. Check the local gateway (workload account, read-only)

```bash
aws ec2 describe-local-gateway-route-tables --filters Name=outpost-arn,Values=$OUTPOSTS_ARN \
  --query 'LocalGatewayRouteTables[].[LocalGatewayRouteTableId,LocalGatewayId,Mode,State]' --output table
aws ec2 describe-local-gateway-route-table-virtual-interface-group-associations \
  --query 'LocalGatewayRouteTableVirtualInterfaceGroupAssociations[].[LocalGatewayRouteTableId,LocalGatewayVirtualInterfaceGroupId,State]' --output table
```

Pick the route table whose `Mode` is `direct-vpc-routing` **and** that is associated with a virtual interface group.
An Outposts can have more than one route table; only one in direct VPC routing mode with a virtual interface group
carries this traffic. If none is listed, the Outposts owner account has not shared it with you.

```bash
LGW_RTB=<local-gateway-route-table-id>;  LGW=<local-gateway-id>

# The local gateway needs a route that covers the Local Zone subnet (often a static 0.0.0.0/0 to the VIF group)
aws ec2 search-local-gateway-routes --local-gateway-route-table-id $LGW_RTB \
  --query 'Routes[].[DestinationCidrBlock,LocalGatewayVirtualInterfaceGroupId,Type,State]' --output table

# Nothing already in the table may overlap the VPC CIDRs: both commands must print nothing
for cidr in $LZ_VPC_CIDR $OP_VPC_CIDR; do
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

On the routers that peer with the local gateway and with Direct Connect (the CIDRs are the sample defaults; use
yours):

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
advertises to Direct Connect into the Local Zone edge route table. 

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

Traffic moves back to peering as soon as the routes are gone. **There is no automatic failover.** 

### Teardown

Do this **before** `make destroy`. Two removals are required for `make destroy` to succeed:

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
on-premises hops added about 1 ms. Your numbers depend on where your Outposts, your Direct Connect location, and the
Local Zone are.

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
