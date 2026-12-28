#!/usr/bin/env bash
# Check, or repair and pin, the addresses of the kind nodes and their pods.
#
#   check  read-only: does every node, and every pod on it, use that node's own pod range?
#   pin    restart the nodes with fixed Docker addresses, then check
#
# Docker hands out container addresses again on every host restart, so the nodes can swap
# them. kindnet finds its own Node object by address, and the kubelet can start it with the
# address from before the restart: it then takes a neighbour for itself and writes the
# neighbour's pod range to the node's CNI config. That file outlives the restart, so pods get
# wrong, often duplicate, addresses on that boot or the next one. Nothing in the Kubernetes
# API reports it. With fixed addresses the old one is always the right one.
#
# Requires: docker, kind, kubectl.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-homelab}"
# kind's own variable for using a network other than "kind".
NETWORK="${KIND_EXPERIMENTAL_DOCKER_NETWORK:-kind}"
CNI_CONFIG=/etc/cni/net.d/10-kindnet.conflist
TIMEOUT_SECONDS=180

kube() {
  kubectl --context "kind-$CLUSTER_NAME" --request-timeout=5s "$@"
}

endpoint() {
  docker inspect "$1" --format "{{with index .NetworkSettings.Networks \"$NETWORK\"}}{{$2}}{{end}}"
}

fixed_address() {
  endpoint "$1" 'with .IPAMConfig}}{{.IPv4Address}}{{end'
}

check() {
  local node address fixed range cni pods namespace pod host_network ip failed=0
  local -A ranges=()

  printf '%-24s %-15s %-6s %-16s %s\n' NODE ADDRESS FIXED "POD RANGE" "CNI CONFIG"
  for node in "${nodes[@]}"; do
    address="$(endpoint "$node" .IPAddress)"
    [[ "$address" == *.* ]] || address=stopped
    fixed=no
    [[ -n "$(fixed_address "$node")" ]] && fixed=yes
    range="$(kube get node "$node" -o jsonpath='{.spec.podCIDR}')" || return 1
    cni="$(docker exec "$node" sed -n 's/.*"subnet": "\([^"]*\)".*/\1/p' "$CNI_CONFIG" 2>/dev/null)" || cni=missing
    ranges[$node]="$range"
    printf '%-24s %-15s %-6s %-16s %s\n' "$node" "$address" "$fixed" "$range" "$cni"
    if [[ -z "$range" || "$cni" != "$range" ]]; then
      echo "wrong CNI config: new pods on $node would not get an address from its range"
      failed=1
    fi
  done

  # Finished pods keep showing an address they no longer hold.
  pods="$(kube get pods -A --no-headers \
    --field-selector=status.phase!=Succeeded,status.phase!=Failed \
    -o custom-columns=:.metadata.namespace,:.metadata.name,:.spec.nodeName,:.spec.hostNetwork,:.status.podIP)" || return 1
  while read -r namespace pod node host_network ip; do
    [[ -z "$pod" || "$host_network" == true || "$ip" == "<none>" ]] && continue
    # kind gives every node a /24, so the first three octets identify the range.
    if [[ "${ip%.*}.0/24" != "${ranges[$node]:-}" ]]; then
      echo "wrong range: $namespace/$pod on $node has $ip"
      failed=1
    fi
  done <<<"$pods"

  return "$failed"
}

# Prints one address per node, the last ones of the network. Docker hands out the
# lowest free address, and a node whose fixed address went to another container first would
# not start at all.
last_addresses() {
  local subnet a b c d bits broadcast i address
  subnet="$(docker network inspect "$NETWORK" \
    --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' | grep -vE ':|^$')"
  IFS=./ read -r a b c d bits <<<"$subnet"
  broadcast=$((((a << 24) + (b << 16) + (c << 8) + d) | ((1 << (32 - bits)) - 1)))
  for ((i = 1; i <= ${#nodes[@]}; i++)); do
    address=$((broadcast - i))
    echo "$((address >> 24)).$((address >> 16 & 255)).$((address >> 8 & 255)).$((address & 255))"
  done
}

nodes_report_fixed_addresses() {
  local node
  for node in "${nodes[@]}"; do
    [[ "$(kube get node "$node" \
      -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null)" \
      == "$(fixed_address "$node")" ]] || return 1
  done
}

wait_until() {
  local deadline=$((SECONDS + TIMEOUT_SECONDS))
  until "$@" >/dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      echo "Timed out after ${TIMEOUT_SECONDS}s waiting for: $*" >&2
      return 1
    fi
    sleep 2
  done
}

pin() {
  local i node
  local -a addresses
  mapfile -t addresses < <(last_addresses)
  if ((${#addresses[@]} != ${#nodes[@]})); then
    echo "Could not work out addresses from the IPv4 subnet of Docker network $NETWORK." >&2
    return 1
  fi

  echo "Restarting ${nodes[*]} with fixed addresses..."
  docker start "${nodes[@]}" >/dev/null
  # containerd starts no pod until a CNI config exists, so without the old file every pod
  # waits for the one kindnet writes on this boot.
  for node in "${nodes[@]}"; do
    docker exec "$node" rm -f "$CNI_CONFIG"
  done
  docker stop "${nodes[@]}" >/dev/null
  for i in "${!nodes[@]}"; do
    node="${nodes[$i]}"
    [[ -n "$(fixed_address "$node")" ]] && continue
    # Docker only takes a fixed address when a container joins a network.
    docker network disconnect "$NETWORK" "$node"
    docker network connect --ip "${addresses[$i]}" "$NETWORK" "$node"
  done
  docker start "${nodes[@]}" >/dev/null

  # This one time the address did change, so kindnet may be running with the previous one. It
  # only reads it at start: replace it once the Node objects have the fixed addresses.
  wait_until nodes_report_fixed_addresses
  kube delete pod -n kube-system -l app=kindnet --request-timeout=0 --timeout=60s >/dev/null
  kube rollout status daemonset/kindnet -n kube-system --request-timeout=0 --timeout=60s >/dev/null

  wait_until check || { check; return 1; }
  check
}

mapfile -t nodes < <(kind get nodes --name "$CLUSTER_NAME" 2>/dev/null | sort)
if ((${#nodes[@]} == 0)); then
  echo "No kind cluster named $CLUSTER_NAME." >&2
  exit 1
fi

case "${1:-}" in
  check)
    if check; then
      echo "OK: every pod has an address from its own node's range."
    else
      echo "The pod network is not healthy. Repair it with: make pin-node-ips" >&2
      exit 1
    fi
    ;;
  pin)
    pin
    echo "OK: node addresses are fixed. Pods may need another minute to become Ready."
    ;;
  *)
    echo "Usage: $0 check|pin" >&2
    exit 2
    ;;
esac
