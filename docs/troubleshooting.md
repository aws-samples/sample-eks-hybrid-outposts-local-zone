# Troubleshooting

Set the contexts once:

```bash
export CTX_A=eks-outposts CTX_B=eks-localzone
```

## Deployment

| Symptom | Likely cause | Check or fix |
|---|---|---|
| `Instance type ... is not available on this outposts` at plan | Type not installed on the rack | `aws outposts get-outpost-instance-types --outpost-id <arn>` and set `outposts_nodes.instance_type` |
| Same error for `localzone` | Type not offered in the Local Zone | `aws ec2 describe-instance-type-offerings --location-type availability-zone --filters Name=location,Values=<lz>` |
| Local Zone subnet creation fails with `OptInRequired` | Zone group not opted in yet | Keep `manage_local_zone_opt_in = true`, or opt in from the EC2 console, then re-apply |
| Launch fails with an unsupported volume type | The Local Zone or Outposts does not offer that EBS type | Use `gp2` for `localzone_nodes.volume_type` |
| `wait-for-nodes.sh` times out | Node cannot join | EC2 console output of the instance; confirm the NAT route on the edge route table and the access entry for the node role |
| Mesh stack fails with `Every mesh network needs at least one gateway address` | Nodes not Ready, or missing the gateway label | `kubectl --context $CTX_A get nodes -L edge-mesh.io/gateway` |
| Mesh stack cannot reach the cluster (`Unauthorized` or timeout) | Your IP is not in `admin_cidrs`, or you are not the cluster creator | Add your CIDR and re-apply `20-clusters`; add an access entry for your role |
| `destroy` fails with `DependencyViolation` on `<cluster>-nodes-*` security group | An ENI still uses the group. The destroy-time cleanup already deleted unattached VPC CNI ENIs and waited 15 minutes, so what is left is attached or not owned by the VPC CNI (it is named in the `[eni-cleanup]` output) | `aws ec2 describe-network-interfaces --filters Name=group-id,Values=<sg-id>`; remove the owner, then re-run `make destroy`. Raise the wait with `ENI_CLEANUP_TIMEOUT=<seconds>` |
| `10-network` destroy fails with `DependencyViolation` on the VPC | A leftover `eks-cluster-sg-<cluster>-*` security group. EKS could not delete it because an orphaned VPC CNI ENI still used it when the cluster was deleted (the destroy-time cleanup now runs before the cluster is deleted) | `aws ec2 describe-security-groups --filters Name=vpc-id,Values=<vpc-id>`; delete the `eks-cluster-sg-*` group (and any ENI using it), then re-run `make destroy` |

## Mesh

**Gateway Pods stuck in `CreateContainerConfigError` or rejected.**

```bash
kubectl --context $CTX_A -n istio-system describe ds istio-eastwestgateway
```

If you see a sysctl error, the istiod `gateways.securityContext` override is missing. It is set in
`modules/istio-primary/main.tf`.

**Remote cluster not synced.**

```bash
istioctl --context $CTX_A remote-clusters
kubectl --context $CTX_A -n istio-system logs deploy/istiod | grep -i -E 'remote|kube.*config|cluster-lz'
```

Usually the peer's API endpoint is not reachable from this VPC. Confirm that both NAT IPs are in the peer endpoint's
public access CIDRs (`terraform -chdir=stacks/20-clusters output`).

**Requests only return the local version.**

1. Endpoints seen by the client sidecar. The remote endpoints must show the peer gateway IP on port 15443:

   ```bash
   istioctl --context $CTX_A proxy-config endpoints deploy/sleep.sample --cluster 'outbound|5000||helloworld.sample.svc.cluster.local'
   ```

2. meshNetworks as istiod sees it:

   ```bash
   kubectl --context $CTX_A -n istio-system get cm istio -o jsonpath='{.data.meshNetworks}'
   ```

3. Reachability of the peer gateway from a node in the other VPC (from an SSM session on an Outposts node):

   ```bash
   nc -vz <lz-gateway-node-ip> 15443
   ```

   A timeout here is a routing or security group problem: check the peering routes on the **edge** route tables, and
   the node security group rule for TCP 15443 from the peer CIDR.

4. Gateway logs in the destination cluster:

   ```bash
   kubectl --context $CTX_B -n istio-system logs ds/istio-eastwestgateway --tail=50
   ```

**A gateway node was replaced and cross-cluster calls stopped.** The meshNetworks entry still points at the old IP.
Re-run `make apply STACK=30-mesh`.

**Plaintext client is not refused in `make e2e`.** Check for a `PeerAuthentication` that overrides the mesh-wide
STRICT policy:

```bash
kubectl --context $CTX_A get peerauthentication -A
```

## Inspecting a live request

```bash
kubectl --context $CTX_A -n sample logs deploy/sleep -c istio-proxy --tail=10                 # client
kubectl --context $CTX_B -n istio-system logs ds/istio-eastwestgateway --tail=10              # gateway
kubectl --context $CTX_B -n sample logs deploy/helloworld-v2 -c istio-proxy --tail=10         # server
```

## Tracing the request path hop by hop

`make trace` (after `make e2e-keep`) shows each hop of a cross-cluster call in both directions. It runs
`validation/traceroute.sh`. Use `DIRECTION=outposts-to-lz` or `DIRECTION=lz-to-outposts` to trace one side only,
`TRACE_ARGS=--keep` to leave the tracing Pods running, and `TRACE_ARGS=--no-aws` to skip the AWS API calls.

```bash
make trace 2>&1 | tee trace-$(date +%Y%m%d-%H%M).txt
```

For each direction it prints four sections:

| Section | What it shows | Expected (Outposts → Local Zone) |
|---|---|---|
| 1. Mesh hops | Client Pod and node, VPC CNI SNAT, the client sidecar's endpoints (istioctl), meshNetworks, peer gateway nodes, east-west gateway Pods, destination Pods | Local endpoints are Pod IPs in `10.3.x.x`. Remote endpoints are `<lz-gateway-node-ip>:15443`, not Pod IPs |
| 2. Network hops | ICMP traceroute, TCP SYN traceroute to 15443, `mtr` report, path MTU, and a TCP connect, all from a Pod on the client's node | The gateway node IP is reached in one or a few hops, and the RTT shows the service link latency |
| 3. AWS path | Subnet, Outpost or zone, route table, the route used for the peer IP, peering state, and a Flow Logs Insights query for the flow, for both the source node and the return route | `10.2.0.0/16 -> pcx-…` on the Outposts edge route table and `10.3.0.0/16 -> pcx-…` on the Local Zone one, with the peering `active` |
| 4. Live request | One request that reached the remote version, matched by User-Agent in the client sidecar, east-west gateway, and server sidecar access logs | Client upstream `<lz-gateway-node-ip>:15443`, gateway connection counters for the SNI cluster `outbound_.5000_._.helloworld.sample.svc.cluster.local` (the gateway logs passthrough connections only when they close, and the client keeps its connection open), server sidecar `inbound` line from the gateway Pod IP |

The full path of an Outposts → Local Zone call, with the section that verifies each hop:

```text
client app ─HTTP─▶ client sidecar (mTLS, picks network-lz endpoint)                    [1, 4]
  ─▶ Outposts node eth0, SNAT to node IP by the VPC CNI                                [1]
  ─▶ Outposts edge route table: 10.2.0.0/16 → pcx                                      [3]
  ─▶ Outposts service link → Direct Connect → AWS backbone → Local Zone (not visible)  [2: RTT only]
  ─▶ Local Zone gateway node :15443 (SG allows TCP 15443 + ICMP from 10.3.0.0/16)      [2]
  ─▶ hostPort DNAT → east-west gateway Pod, SNI passthrough                            [1, 4]
  ─▶ destination sidecar ends mTLS ─HTTP─▶ helloworld-v2                               [1, 4]
```

Local Zone → Outposts is the same path in reverse, with the Local Zone edge route table sending `10.3.0.0/16` to the
peering connection.

How to read the traceroute:

- **Few hops is normal.** VPC routing, VPC peering, the Outposts service link, and the AWS backbone don't show up as
  TTL hops, so the gateway node usually appears as hop 1 or 2. The evidence that traffic crossed the service link is
  the latency (compare the RTT to a node in the same VPC) together with the route table and Flow Logs in section 3.
- **`* * *` up to the max hop count on ICMP or TCP** means the packet didn't arrive. Check the TCP connect line, the
  peering route on the *edge* route table, and the node security group.
- **UDP traceroute (the default mode of `traceroute`) always stalls on the last hop.** The node security group only
  allows ICMP and TCP 15443 from the peer, so the script uses ICMP (`traceroute -I`) and TCP (`tcptraceroute`).
- **Path MTU** is 1300 from the Outposts to the Local Zone, as documented. From the Local Zone to the Outposts,
  `tracepath` reports 9001. That value is wrong, not a larger path: see
  [Known issue: path MTU from the Local Zone to the Outposts](#known-issue-path-mtu-from-the-local-zone-to-the-outposts).
- **Flow Logs** record the flow on both ends. The source node's IP is the node IP, not the Pod IP, because of SNAT.
  Run the printed query in CloudWatch Logs Insights against each VPC's flow log group. Entries take a few minutes to
  appear.

The tracing Pod (`nettrace` namespace, `nicolaka/netshoot`, overridable with `TRACE_IMAGE`) is outside the mesh,
uses the Pod network with only `NET_RAW` added, and is deleted when the script exits. The nodes pull its image
through the NAT gateway.

## Known issue: path MTU from the Local Zone to the Outposts

**Status:** observed in the lab, not fixed in this repository. Applies to the VPC peering path only; on the
[local gateway and Direct Connect path](hybrid-connectivity.md) the lab measured 1500 bytes in both directions with
working Path MTU Discovery.

The path between the two VPCs carries packets of at most 1300 bytes. In the Local Zone to Outposts direction, larger
packets are dropped and the sender never gets an ICMP "fragmentation needed" (type 3, code 4) message, so Path MTU
Discovery can't adjust the packet size. The node and Pod interfaces use the EC2 default MTU of 9001, so TCP starts
with large segments in that direction.

### What AWS documents

| Path | MTU | Source |
|---|---|---|
| Instance on Outposts → instance in the Region | 1300 bytes ("due to packet overheads") | [AWS Outposts: Connectivity through service link](https://docs.aws.amazon.com/outposts/latest/network-userguide/service-links.html) |
| Customer network under the service link | must carry 1500 bytes | same page |
| Instance in the Region → instance in a Local Zone | 1300 bytes | [AWS Prescriptive Guidance: Networking at the edge](https://docs.aws.amazon.com/prescriptive-guidance/latest/hybrid-cloud-best-practices/networking.html) |
| Path MTU Discovery | needs ICMP type 3, code 4 to reach the sender | [Amazon VPC: Path MTU Discovery](https://docs.aws.amazon.com/vpc/latest/userguide/path_mtu_discovery.html) |

Both MTU figures are stated for one direction only. Neither page says whether the Local Zone to Outposts direction
returns ICMP "fragmentation needed". The behavior in that direction comes from the tests below.

### What was observed

| Test | Outposts → Local Zone | Local Zone → Outposts |
|---|---|---|
| `tracepath` | pmtu 1300 | pmtu 9001 (no ICMP came back, so tracepath kept its starting value) |
| `ping -M do -s 1272` (1300-byte packet) | replies | replies, about 77 ms |
| `ping -M do -s 1400` (1428-byte packet) | `Frag needed ... mtu = 1300` | 100% loss and no ICMP error |
| `tcpdump` on the Outposts node during the 1400-byte ping | — | the 1280-byte requests arrive, the 1408-byte ones never do |
| VPC Flow Logs on the Local Zone VPC | — | the pings are logged as accepted ICMP, with no rejected ICMP towards the node. The security group isn't dropping the ICMP error; it never reaches the node. |

### Impact

- `make e2e` and `make trace` pass, because requests from the Local Zone are small and the large mTLS handshake
  messages (certificate chains) travel Outposts → Local Zone, where Path MTU Discovery works.
- Requests from the Local Zone to the Outposts that put more than about 1300 bytes on the wire in one packet
  (larger request bodies, uploads, streaming RPCs) can stall after the TCP connection is established. In Envoy this
  shows as upstream timeouts or resets (`503` with `UF` or `URX`), which looks like a mesh or certificate problem.
- Keep the `icmp_from_peers` security group rule. The Outposts → Local Zone direction depends on it.

### Reproduce

```bash
# Large packet, Local Zone -> Outposts: expect 100% loss and no "Frag needed"
kubectl --context eks-localzone run mtu-test --rm -it --restart=Never \
  --image=docker.io/nicolaka/netshoot:v0.13 \
  --overrides='{"spec":{"nodeName":"<lz-gateway-node>"}}' \
  -- sh -c 'ping -c 2 -M do -s 1272 <outposts-gateway-ip>; ping -c 3 -M do -s 1400 <outposts-gateway-ip>'

# In another terminal, to see which packets arrive on the Outposts node
kubectl --context eks-outposts debug node/<outposts-gateway-node> -it --profile=netadmin \
  --image=docker.io/nicolaka/netshoot:v0.13 -- tcpdump -ni any -c 30 icmp
```

Delete the `node-debugger-*` Pod afterwards.

### Possible mitigations (not applied)

- A 1300-byte MTU on each node's route to the peer VPC CIDR (`ip route replace <peer-cidr> via <subnet-router> dev
  <primary-interface> mtu 1300`). Pod traffic to the peer is SNATed through the node, so this also covers Pods, and
  traffic inside each VPC keeps 9001. On AL2023, check that the route survives systemd-networkd reconfiguring the
  interface.
- TCP MSS clamping to 1260 on the nodes for the peer CIDR (`iptables -t mangle ... -j TCPMSS --set-mss 1260` on
  `FORWARD` and `OUTPUT`). TCP only.
- `net.ipv4.tcp_mtu_probing=1` recovers without ICMP, but only after a stall, and it's set per network namespace,
  so a node setting doesn't apply to Pods.
- `AWS_VPC_ENI_MTU=1300` on the VPC CNI lowers the MTU for all traffic, including traffic that stays inside the VPC.
