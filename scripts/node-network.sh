#!/usr/bin/env bash
# Check, or repair and pin, the addresses of the kind nodes and their pods.
#
#   check  read-only: does every node, and every pod on it, use that node's own pod range?
#          Waits for a cluster that is still starting, for example after a host reboot.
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
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-180}"

# What check returns when it is not 0.
WRONG=1
STARTING=2
STOPPED=3

kube() {
  kubectl --context "kind-$CLUSTER_NAME" --request-timeout=5s "$@"
}

endpoint() {
  docker inspect "$1" --format "{{with index .NetworkSettings.Networks \"$NETWORK\"}}{{$2}}{{end}}"
}

fixed_address() {
  endpoint "$1" 'with .IPAMConfig}}{{.IPv4Address}}{{end'
}

# Asks containerd rather than the API, which right after a restart still shows the addresses
# from before it. inspectp gets one pod at a time because its output has another shape for one
# pod than for several. Pods on the host network have no address of their own.
pod_addresses() {
  # shellcheck disable=SC2016 # $0 is the template, for the shell inside the node
  docker exec "$1" bash -o pipefail -c \
    'crictl pods -q -s ready | xargs -r -n1 crictl inspectp -o go-template --template "$0"' \
    '{{.status.metadata.namespace}}/{{.status.metadata.name}} {{.status.network.ip}}' 2>/dev/null
}

check() {
  local node ranges range address fixed started written cni pods pod ip wrong=0 starting=0
  local -a stopped=()

  for node in "${nodes[@]}"; do
    [[ "$(docker inspect "$node" --format '{{.State.Status}}')" == running ]] || stopped+=("$node")
  done
  if ((${#stopped[@]} > 0)); then
    echo "Some nodes are stopped. Start them with: docker start ${stopped[*]}"
    return "$STOPPED"
  fi

  if ! ranges="$(kube get nodes \
    -o jsonpath='{range .items[*]}{.metadata.name} {.spec.podCIDR}{"\n"}{end}' 2>&1)"; then
    echo "still starting: the API server gives no answer yet: ${ranges##*$'\n'}"
    return "$STARTING"
  fi

  printf '%-24s %-15s %-6s %-16s %s\n' NODE ADDRESS FIXED "POD RANGE" "CNI CONFIG"
  for node in "${nodes[@]}"; do
    range="$(awk -v node="$node" '$1 == node { print $2 }' <<<"$ranges")"
    started="$(docker inspect "$node" --format '{{.State.StartedAt}}')"
    address="$(endpoint "$node" .IPAddress)"
    fixed=no
    [[ -n "$(fixed_address "$node")" ]] && fixed=yes
    # kindnet writes the file each time it starts. Until then it is the one from before the
    # restart, which says nothing about this one, whether its range is right or wrong. The time
    # is read before the range: kindnet can replace the file between the two.
    written="$(docker exec "$node" date -u -r "$CNI_CONFIG" +%FT%TZ 2>/dev/null)" || written=""
    cni="$(docker exec "$node" sed -n 's/.*"subnet": "\([^"]*\)".*/\1/p' "$CNI_CONFIG" 2>/dev/null)" || cni=missing
    printf '%-24s %-15s %-6s %-16s %s\n' "$node" "$address" "$fixed" "$range" "$cni"
    if [[ -z "$range" ]]; then
      echo "still starting: $node has no pod range yet"
      starting=1
      continue
    fi

    # Both times are UTC in the same format, so they compare as text.
    if [[ "$written" < "$started" ]]; then
      echo "still starting: kindnet has not written the CNI config of $node since the node started"
      starting=1
    elif [[ "$cni" != "$range" ]]; then
      echo "wrong CNI config: new pods on $node would not get an address from its range"
      wrong=1
    fi

    if ! pods="$(pod_addresses "$node")"; then
      echo "still starting: containerd does not list the pods of $node yet"
      starting=1
    fi
    while read -r pod ip; do
      # kind gives every node a /24, so the first three octets identify the range.
      if [[ -n "$ip" && "${ip%.*}.0/24" != "$range" ]]; then
        echo "wrong range: $pod on $node has $ip"
        wrong=1
      fi
    done <<<"$pods"
  done

  # A wrong address does not get better by waiting for the rest.
  ((wrong == 0)) || return "$WRONG"
  ((starting == 0)) || return "$STARTING"
}

# Prints and returns the result of check, after giving a starting cluster time to finish.
check_when_started() {
  local report status announced=no deadline=$((SECONDS + TIMEOUT_SECONDS))
  while true; do
    status=0
    report="$(check)" || status=$?
    ((status == STARTING && SECONDS < deadline)) || break
    [[ "$announced" == yes ]] || echo "The cluster is still starting. Waiting up to ${TIMEOUT_SECONDS}s for it..."
    announced=yes
    sleep 2
  done
  echo "$report"
  return "$status"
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

  # The first run changes the addresses, so kindnet may be running with the previous one. It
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
    status=0
    check_when_started || status=$?
    case "$status" in
      0) echo "OK: every pod address is from its own node's range." ;;
      "$WRONG") echo "Wrong addresses found. Repair them with: make pin-node-ips" >&2 ;;
      "$STARTING")
        echo "The cluster has not finished starting after ${TIMEOUT_SECONDS}s, and no wrong address was found." >&2
        echo "See what is missing with make status, then run make check-network again." >&2
        ;;
    esac
    ((status == 0)) || exit 1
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
