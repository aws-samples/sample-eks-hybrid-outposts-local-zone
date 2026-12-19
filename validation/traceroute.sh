#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Trace every hop of a cross-cluster request, Outposts -> Local Zone and
# Local Zone -> Outposts, at three layers:
#
#  1. Mesh:    client Pod, the endpoints its sidecar picked, the peer east-west
#              gateway, and the destination Pods.
#  2. Network: ICMP and TCP/15443 traceroute plus an mtr report from the client's
#              node (Pod network, same SNAT as real traffic) to the peer gateway
#              node IP.
#  3. AWS:     subnet, Outpost/zone, route table entry for the peer CIDR, VPC
#              peering state, and a Flow Logs query for the flow (read-only API
#              calls; skipped with --no-aws or when the AWS CLI has no credentials).
#
# It finishes with one live request that is followed through the client
# sidecar, the destination east-west gateway, and the server sidecar logs.
#
# Needs the sample workloads: run `make e2e-keep` first.
#
# Usage: validation/traceroute.sh [outposts-to-lz|lz-to-outposts|both] [--keep] [--no-aws]
#        (--keep leaves the nettrace Pods running)
# Env:   CTX_OUTPOSTS, CTX_LZ, TRACE_IMAGE (default nicolaka/netshoot:v0.13), MAX_HOPS (15),
#        MTR_CYCLES (10), AWS_REGION

set -euo pipefail
# shellcheck source=../scripts/lib/common.sh
source "$(dirname "$0")/../scripts/lib/common.sh"

require kubectl jq

DIRECTION=both
KEEP=0
USE_AWS=1
for arg in "$@"; do
  case "$arg" in
    outposts-to-lz | lz-to-outposts | both) DIRECTION=$arg ;;
    --keep) KEEP=1 ;;
    --no-aws) USE_AWS=0 ;;
    -h | --help) sed -n '5,26p' "$0"; exit 0 ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done

TRACE_IMAGE="${TRACE_IMAGE:-docker.io/nicolaka/netshoot:v0.13}"
MAX_HOPS="${MAX_HOPS:-15}"
MTR_CYCLES="${MTR_CYCLES:-10}"
NS=sample
SVC=helloworld
SVC_PORT=5000
GW_PORT=15443
GW_SELECTOR="edge-mesh.io/gateway=true"
ENVOY_CLUSTER="outbound|${SVC_PORT}||${SVC}.${NS}.svc.cluster.local"
MANIFEST="$REPO_ROOT/validation/manifests/nettrace.yaml.tpl"

HAVE_ISTIOCTL=0
command -v istioctl >/dev/null 2>&1 && HAVE_ISTIOCTL=1

if [[ $USE_AWS -eq 1 ]]; then
  if ! command -v aws >/dev/null 2>&1 || ! aws sts get-caller-identity >/dev/null 2>&1; then
    warn "AWS CLI missing or has no credentials; skipping the AWS layer (use --no-aws to silence)"
    USE_AWS=0
  fi
fi

USED_CTX=()
cleanup() {
  [[ $KEEP -eq 1 ]] && return 0
  for ctx in "${USED_CTX[@]:-}"; do
    [[ -n "$ctx" ]] || continue
    kubectl --context "$ctx" delete namespace nettrace --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

section() { printf '\n%s--- %s%s\n' "$_B" "$*" "$_N"; }
indent() { sed 's/^/    /'; }

node_ip() {
  kubectl --context "$1" get node "$2" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'
}

# providerID looks like aws:///us-east-1-mia-2a/i-0123456789abcdef0
node_instance() {
  kubectl --context "$1" get node "$2" -o jsonpath='{.spec.providerID}' | awk -F/ '{print $NF}'
}

region_from_node() {
  kubectl --context "$1" get node "$2" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/region}'
}

# ---------------------------------------------------------------------------
# AWS layer: where does this node live, and how does its subnet reach the peer?
aws_node_path() {
  local ctx=$1 node=$2 peer_ip=$3 region instance inst subnet vpc ip sub rtb
  region="${AWS_REGION:-$(region_from_node "$ctx" "$node")}"
  instance=$(node_instance "$ctx" "$node")
  [[ -n "$instance" ]] || { warn "no providerID on $node"; return 0; }

  inst=$(aws ec2 describe-instances --region "$region" --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].{subnet:SubnetId,vpc:VpcId,ip:PrivateIpAddress,type:InstanceType}' --output json)
  subnet=$(jq -r .subnet <<<"$inst"); vpc=$(jq -r .vpc <<<"$inst"); ip=$(jq -r .ip <<<"$inst")
  sub=$(aws ec2 describe-subnets --region "$region" --subnet-ids "$subnet" \
    --query 'Subnets[0].{cidr:CidrBlock,az:AvailabilityZone,outpost:OutpostArn}' --output json)
  printf '%s (%s) %s in %s %s, %s, AZ %s%s\n' "$node" "$ip" "$instance" "$vpc" "$subnet" \
    "$(jq -r .cidr <<<"$sub")" "$(jq -r .az <<<"$sub")" \
    "$(jq -r 'if .outpost then ", Outpost " + .outpost else "" end' <<<"$sub")"

  rtb=$(aws ec2 describe-route-tables --region "$region" \
    --filters "Name=association.subnet-id,Values=$subnet" --output json)
  if [[ $(jq '.RouteTables | length' <<<"$rtb") -eq 0 ]]; then
    rtb=$(aws ec2 describe-route-tables --region "$region" \
      --filters "Name=vpc-id,Values=$vpc" "Name=association.main,Values=true" --output json)
  fi
  echo "route table $(jq -r '.RouteTables[0].RouteTableId' <<<"$rtb"):"
  jq -r '.RouteTables[0].Routes[]
    | [(.DestinationCidrBlock // .DestinationPrefixListId // "-"),
       (.VpcPeeringConnectionId // .NatGatewayId // .GatewayId // .LocalGatewayId // .TransitGatewayId // .NetworkInterfaceId // "-"),
       .State] | @tsv' <<<"$rtb" | column -t | indent

  # Which route carries traffic to the peer IP? Pick the longest matching prefix.
  local match pcx
  match=$(jq -r --arg ip "$peer_ip" '
    def ip2n: split(".") | map(tonumber) | .[0]*16777216 + .[1]*65536 + .[2]*256 + .[3];
    ($ip | ip2n) as $t
    | [.RouteTables[0].Routes[] | select(.DestinationCidrBlock)
       | (.DestinationCidrBlock | split("/")) as $c
       | ($c[1] | tonumber) as $len
       | (if $len == 0 then 0 else pow(2; 32 - $len) end) as $size
       | select($len == 0 or (($t - ($t % $size)) == ($c[0] | ip2n)))
       | {cidr: .DestinationCidrBlock, len: $len,
          target: (.VpcPeeringConnectionId // .NatGatewayId // .GatewayId // .LocalGatewayId // .TransitGatewayId // "-")}]
    | max_by(.len) | "\(.cidr) -> \(.target)"' <<<"$rtb")
  echo "route used for $peer_ip: $match"
  pcx=$(grep -o 'pcx-[0-9a-f]*' <<<"$match" || true)
  if [[ -n "$pcx" ]]; then
    aws ec2 describe-vpc-peering-connections --region "$region" --vpc-peering-connection-ids "$pcx" \
      --query 'VpcPeeringConnections[0]' --output json \
      | jq -r --arg p "$pcx" '"peering \($p): requester \(.RequesterVpcInfo.VpcId) \(.RequesterVpcInfo.CidrBlock) <-> accepter \(.AccepterVpcInfo.VpcId) \(.AccepterVpcInfo.CidrBlock), \(.Status.Code)"'
  fi

  local lg
  lg=$(aws ec2 describe-flow-logs --region "$region" --filter "Name=resource-id,Values=$vpc" \
    --query 'FlowLogs[0].LogGroupName' --output text 2>/dev/null || true)
  if [[ -n "$lg" && "$lg" != "None" ]]; then
    echo "flow logs: $lg (CloudWatch Logs Insights, last 15 minutes):"
    printf "fields @timestamp, interfaceId, srcAddr, srcPort, dstAddr, dstPort, action\n| filter (srcAddr = '%s' and dstAddr = '%s') or (srcAddr = '%s' and dstAddr = '%s')\n| sort @timestamp desc | limit 20\n" \
      "$ip" "$peer_ip" "$peer_ip" "$ip" | indent
  fi
}

# ---------------------------------------------------------------------------
start_tracer() {
  local ctx=$1 node=$2
  USED_CTX+=("$ctx")
  kubectl --context "$ctx" -n nettrace delete pod nettrace --ignore-not-found --wait=true >/dev/null 2>&1 || true
  sed -e "s|\${NODE}|${node}|g" -e "s|\${IMAGE}|${TRACE_IMAGE}|g" "$MANIFEST" \
    | kubectl --context "$ctx" apply -f - >/dev/null
  kubectl --context "$ctx" -n nettrace wait --for=condition=Ready pod/nettrace --timeout=180s >/dev/null \
    || die "nettrace Pod did not start on $node in $ctx (image pull? kubectl --context $ctx -n nettrace describe pod nettrace)"
}

tracer() { kubectl --context "$1" -n nettrace exec nettrace -- "${@:2}" 2>&1 || true; }

trace_direction() {
  local src=$1 dst=$2 src_label=$3 dst_label=$4 remote_version=$5
  log "$src_label -> $dst_label  ($src -> $dst)"

  # -- 1. Mesh layer -------------------------------------------------------
  section "1. Mesh hops"
  local client="" client_ip="" client_node="" client_node_ip
  # jsonpath output has no trailing newline, so read returns 1 even when it filled the variables.
  read -r client client_ip client_node < <(kubectl --context "$src" -n "$NS" get pod -l app=sleep \
    -o jsonpath='{.items[0].metadata.name} {.items[0].status.podIP} {.items[0].spec.nodeName}' 2>/dev/null) || true
  [[ -n "${client:-}" ]] || die "no sleep Pod in $src/$NS; run 'make e2e-keep' first"
  client_node_ip=$(node_ip "$src" "$client_node")
  echo "client Pod:     $client  $client_ip  on $client_node ($client_node_ip)"

  local snat excl
  snat=$(kubectl --context "$src" -n kube-system get ds aws-node \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="aws-node")].env[?(@.name=="AWS_VPC_K8S_CNI_EXTERNALSNAT")].value}' 2>/dev/null || true)
  excl=$(kubectl --context "$src" -n kube-system get ds aws-node \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="aws-node")].env[?(@.name=="AWS_VPC_K8S_CNI_EXCLUDE_SNAT_CIDRS")].value}' 2>/dev/null || true)
  if [[ "${snat:-false}" != "true" && -z "$excl" ]]; then
    echo "VPC CNI SNAT:   on (peer VPC is outside this VPC's CIDR) -> packets leave as $client_node_ip"
  else
    echo "VPC CNI SNAT:   EXTERNALSNAT=${snat:-false} EXCLUDE_SNAT_CIDRS=${excl:-none} -> check whether packets leave as $client_ip"
  fi

  if [[ $HAVE_ISTIOCTL -eq 1 ]]; then
    echo "client sidecar endpoints for $ENVOY_CLUSTER (remote ones show the peer gateway on :$GW_PORT):"
    istioctl --context "$src" proxy-config endpoints "$client.$NS" --cluster "$ENVOY_CLUSTER" 2>&1 | indent
  else
    warn "istioctl not installed; skipping the client sidecar endpoint table"
  fi

  echo "meshNetworks gateways seen by $src istiod:"
  { kubectl --context "$src" -n istio-system get cm istio -o jsonpath='{.data.meshNetworks}' 2>/dev/null || true; echo; } \
    | sed '/^$/d' | indent

  local gw_nodes
  gw_nodes=$(kubectl --context "$dst" get nodes -l "$GW_SELECTOR" \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}')
  [[ -n "$gw_nodes" ]] || die "no nodes labelled $GW_SELECTOR in $dst"
  echo "$dst_label gateway nodes (hostPort $GW_PORT):"
  indent <<<"$gw_nodes"
  echo "$dst_label east-west gateway Pods (hostPort DNAT target):"
  kubectl --context "$dst" -n istio-system get pods -l app=istio-eastwestgateway \
    -o custom-columns='NAME:.metadata.name,POD_IP:.status.podIP,NODE:.spec.nodeName' | indent
  echo "$dst_label $SVC Pods (final hop):"
  kubectl --context "$dst" -n "$NS" get pods -l "app=$SVC" \
    -o custom-columns='NAME:.metadata.name,VERSION:.metadata.labels.version,POD_IP:.status.podIP,NODE:.spec.nodeName' | indent

  # -- 2. Network layer ----------------------------------------------------
  section "2. Network hops from $client_node (Pod network) to the $dst_label gateway"
  start_tracer "$src" "$client_node"
  local gw_node gw_ip
  while read -r gw_node gw_ip; do
    [[ -n "$gw_ip" ]] || continue
    echo "target $gw_node ($gw_ip)"
    echo "  ICMP traceroute:"
    tracer "$src" traceroute -n -I -q 3 -w 2 -m "$MAX_HOPS" "$gw_ip" | indent
    # netshoot's traceroute is BusyBox (no -T); tcptraceroute does TCP SYN probes.
    echo "  TCP SYN traceroute to :$GW_PORT (the port mesh traffic uses):"
    tracer "$src" tcptraceroute -n -q 3 -w 2 -m "$MAX_HOPS" "$gw_ip" "$GW_PORT" | indent
    echo "  mtr report, TCP :$GW_PORT, $MTR_CYCLES cycles (per-hop loss and latency):"
    tracer "$src" mtr -n -r -c "$MTR_CYCLES" -T -P "$GW_PORT" "$gw_ip" | indent
    echo "  path MTU:"
    tracer "$src" tracepath -n -m "$MAX_HOPS" "$gw_ip" | tail -n 3 | indent
    echo "  TCP connect:"
    tracer "$src" nc -vz -w 3 "$gw_ip" "$GW_PORT" | indent
  done <<<"$gw_nodes"

  # -- 3. AWS layer --------------------------------------------------------
  local first_gw_node first_gw_ip
  read -r first_gw_node first_gw_ip <<<"$(head -n 1 <<<"$gw_nodes")"
  if [[ $USE_AWS -eq 1 ]]; then
    section "3. AWS path: source node"
    aws_node_path "$src" "$client_node" "$first_gw_ip" | indent || warn "AWS lookup failed for $client_node"
    section "3. AWS path: destination gateway node (return route)"
    aws_node_path "$dst" "$first_gw_node" "$client_node_ip" | indent || warn "AWS lookup failed for $first_gw_node"
  fi

  # -- 4. A live request through every proxy -------------------------------
  section "4. Live request followed through the proxies"
  local tag="nettrace-$RANDOM$RANDOM" body="" i
  for i in $(seq 1 20); do
    body=$(kubectl --context "$src" -n "$NS" exec "$client" -c sleep -- \
      curl -sS --max-time 5 -A "$tag-$i" "$SVC.$NS:$SVC_PORT/hello" 2>/dev/null || true)
    [[ "$body" == *"version: $remote_version"* ]] && break
  done
  if [[ "$body" != *"version: $remote_version"* ]]; then
    warn "20 requests never reached $remote_version in $dst_label; see docs/troubleshooting.md"
    return 0
  fi
  echo "response: $body"
  sleep 2 # access logs are flushed asynchronously
  echo "client sidecar ($src, upstream should be <$dst_label gateway IP>:$GW_PORT):"
  kubectl --context "$src" -n "$NS" logs "$client" -c istio-proxy --since=2m 2>/dev/null \
    | grep -F "$tag-$i" | tail -n 1 | indent || true
  # The gateway proxies TLS as opaque TCP, so it writes an access log line only
  # when a connection closes. The client sidecar keeps its connection to the
  # gateway open, so show the gateway's connection counters for the SNI cluster
  # (proof the bytes went through it) plus the most recent closed connection.
  echo "east-west gateway ($dst, TLS passthrough, SNI outbound_.${SVC_PORT}_._.${SVC}.${NS}.svc.cluster.local):"
  local gw_pod line
  for gw_pod in $(kubectl --context "$dst" -n istio-system get pods -l app=istio-eastwestgateway -o name); do
    kubectl --context "$dst" -n istio-system exec "$gw_pod" -c istio-proxy -- \
      pilot-agent request GET "stats?filter=upstream_cx" 2>/dev/null \
      | grep -F "outbound_.${SVC_PORT}_._.${SVC}.${NS}." \
      | grep -E 'upstream_cx_(active|total|tx_bytes_total|rx_bytes_total):' \
      | sed "s|^|${gw_pod#pod/}: |" || true
    line=$(kubectl --context "$dst" -n istio-system logs "$gw_pod" --since=10m 2>/dev/null \
      | grep -F "${SVC}.${NS}" | tail -n 1 || true)
    if [[ -n "$line" ]]; then
      echo "${gw_pod#pod/}: last closed connection: $line"
    else
      echo "${gw_pod#pod/}: no closed connection logged in 10m (normal: the client keeps the mTLS connection open)"
    fi
  done | indent
  echo "server sidecar ($dst, inbound; downstream address is the gateway Pod IP):"
  local srv
  for srv in $(kubectl --context "$dst" -n "$NS" get pods -l "app=$SVC,version=$remote_version" -o name); do
    kubectl --context "$dst" -n "$NS" logs "$srv" -c istio-proxy --since=2m 2>/dev/null \
      | grep -F "$tag-$i" | tail -n 1 | sed "s|^|${srv#pod/}: |" || true
  done | indent
  echo
}

case "$DIRECTION" in
  outposts-to-lz) trace_direction "$CTX_OUTPOSTS" "$CTX_LZ" Outposts "Local Zone" v2 ;;
  lz-to-outposts) trace_direction "$CTX_LZ" "$CTX_OUTPOSTS" "Local Zone" Outposts v1 ;;
  both)
    trace_direction "$CTX_OUTPOSTS" "$CTX_LZ" Outposts "Local Zone" v2
    trace_direction "$CTX_LZ" "$CTX_OUTPOSTS" "Local Zone" Outposts v1
    ;;
esac
