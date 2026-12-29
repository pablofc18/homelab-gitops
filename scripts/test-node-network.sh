#!/usr/bin/env bash
# Test what `node-network.sh check` concludes. The bug behind it: run right after a host
# reboot, it called a cluster that was still starting broken and recommended a repair that
# takes every site down.
#
# Stand-ins for docker, kubectl and kind answer with readings of the homelab cluster, taken
# after a real reboot, that each case changes. The stand-in for sleep is what happens in the
# cluster while the check waits.
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export READINGS="$work/readings"
mkdir "$work/bin"

cat >"$work/bin/kind" <<'STANDIN'
#!/usr/bin/env bash
printf '%s\n' homelab-control-plane homelab-worker homelab-worker2
STANDIN

cat >"$work/bin/kubectl" <<'STANDIN'
#!/usr/bin/env bash
if [[ -e "$READINGS/api-error" ]]; then
  cat "$READINGS/api-error" >&2
  exit 1
fi
printf '%s\n' 'homelab-control-plane 10.244.0.0/24' 'homelab-worker 10.244.1.0/24' 'homelab-worker2 10.244.2.0/24'
STANDIN

# Commands on the CNI config really run, on the file of that node in the readings.
cat >"$work/bin/docker" <<'STANDIN'
#!/usr/bin/env bash
node="$READINGS/$2"
case "$*" in
  inspect*State.Status*) cat "$node/status" ;;
  inspect*State.StartedAt*) echo 2026-12-29T13:09:48.20267457Z ;;
  inspect*) echo 172.21.255.254 ;;
  exec*crictl*) cat "$node/pods" ;;
  exec*) shift 2; "${@/#\/etc\/cni\/net.d/$node}" ;;
esac
STANDIN

cat >"$work/bin/sleep" <<'STANDIN'
#!/usr/bin/env bash
source "$READINGS/while-waiting"
STANDIN

chmod +x "$work"/bin/*

BEFORE_REBOOT=2026-12-28T17:46:30Z
AFTER_REBOOT=2026-12-29T13:10:07Z

# cni_config <file> <range> <time written>
cni_config() {
  printf '{ "ranges": [\n[ { "subnet": "%s" } ]\n] }\n' "$2" >"$1"
  touch -d "$3" "$1"
}

healthy_cluster() {
  local node i=0
  rm -rf "$READINGS"
  for node in homelab-control-plane homelab-worker homelab-worker2; do
    mkdir -p "$READINGS/$node"
    echo running >"$READINGS/$node/status"
    cni_config "$READINGS/$node/10-kindnet.conflist" "10.244.$i.0/24" "$AFTER_REBOOT"
    i=$((i + 1))
  done
  printf '%s\n' 'traefik/traefik-67546b4946-lng6s 10.244.0.3' >"$READINGS/homelab-control-plane/pods"
  printf '%s\n' 'kube-system/kindnet-hrb8d ' 'whoami/whoami-67dc795cd9-9gkhb 10.244.1.3' >"$READINGS/homelab-worker/pods"
  printf '%s\n' 'vaultwarden/vaultwarden-0 10.244.2.6' >"$READINGS/homelab-worker2/pods"
}

failures=0
# expect <exit status> <text in the output> <recommends the repair: yes|no>
expect() {
  local output status=0 repair=no
  output="$(PATH="$work/bin:$PATH" TIMEOUT_SECONDS="${timeout:-5}" ./scripts/node-network.sh check 2>&1)" || status=$?
  [[ "$output" != *pin-node-ips* ]] || repair=yes
  if [[ "$status" == "$1" && "$output" == *"$2"* && "$repair" == "$3" ]]; then
    echo "ok: $case"
  else
    echo "FAILED: $case"
    echo "  expected: exit $1, repair recommended: $3, output with: $2"
    printf '  got: exit %s, repair recommended: %s, output:\n%s\n' "$status" "$repair" "$output"
    failures=$((failures + 1))
  fi
}

case="waits for an API server that is still starting"
healthy_cluster
echo 'Error from server (Forbidden): nodes is forbidden: User "kubernetes-admin" cannot list resource "nodes" in API group "" at the cluster scope' >"$READINGS/api-error"
echo "rm '$READINGS/api-error'" >"$READINGS/while-waiting"
expect 0 "OK:" no

case="recommends no repair when the API server never answers"
healthy_cluster
echo 'The connection to the server 127.0.0.1:37251 was refused - did you specify the right host or port?' >"$READINGS/api-error"
timeout=0 expect 1 "has not finished starting" no

case="waits for kindnet to replace a wrong range from before the reboot"
healthy_cluster
cni_config "$READINGS/homelab-worker/10-kindnet.conflist" 10.244.2.0/24 "$BEFORE_REBOOT"
cni_config "$READINGS/next" 10.244.1.0/24 "$AFTER_REBOOT"
echo "mv '$READINGS/next' '$READINGS/homelab-worker/10-kindnet.conflist'" >"$READINGS/while-waiting"
expect 0 "OK:" no

case="does not trust a right range from before the reboot"
healthy_cluster
cni_config "$READINGS/homelab-worker/10-kindnet.conflist" 10.244.1.0/24 "$BEFORE_REBOOT"
cni_config "$READINGS/next" 10.244.2.0/24 "$AFTER_REBOOT"
echo "mv '$READINGS/next' '$READINGS/homelab-worker/10-kindnet.conflist'" >"$READINGS/while-waiting"
expect 1 "wrong CNI config: new pods on homelab-worker " yes

case="recommends the repair for a pod with an address from another node's range"
healthy_cluster
echo 'whoami/whoami-67dc795cd9-9gkhb 10.244.2.3' >"$READINGS/homelab-worker/pods"
expect 1 "wrong range: whoami/whoami-67dc795cd9-9gkhb on homelab-worker has 10.244.2.3" yes

case="says how to start a stopped node instead of recommending the repair"
healthy_cluster
echo exited >"$READINGS/homelab-worker/status"
expect 1 "docker start homelab-worker" no

((failures == 0))
