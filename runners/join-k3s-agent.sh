#!/bin/bash
# Join an additional Ubuntu 24.04 bare-metal machine to an existing k3s cluster as a worker node.
#
# Run after ./bootstrap.sh (without --with-k3s) and `sudo tailscale up --ssh`.
# On the primary k3s server node, read the join token from:
#   sudo cat /var/lib/rancher/k3s/server/node-token
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: K3S_TOKEN=<node-token> ./runners/join-k3s-agent.sh --server https://<server-ip>:6443 [OPTIONS]

Required:
  --server URL          k3s server API URL (prefer the server's Tailscale IP, e.g. https://100.x.y.z:6443).
  K3S_TOKEN             Cluster node token from /var/lib/rancher/k3s/server/node-token on the server.

Options:
  --node-ip IP          Explicit node IP to advertise to the cluster (default: auto-detect tailscale0 IPv4).
  --flannel-iface IF    Network interface for pod VXLAN traffic (default: tailscale0 when available).
  --node-name NAME      Override Kubernetes node name (default: system hostname).
  --dry-run             Print the k3s agent config and commands without installing.
  -h, --help            Show this help message.
EOF
}

SERVER_URL=
NODE_IP=
FLANNEL_IFACE=
NODE_NAME=
DRY_RUN=0

while (( $# )); do
  case $1 in
    --server) shift; SERVER_URL=${1:-} ;;
    --server=*) SERVER_URL=${1#--server=} ;;
    --node-ip) shift; NODE_IP=${1:-} ;;
    --node-ip=*) NODE_IP=${1#--node-ip=} ;;
    --flannel-iface) shift; FLANNEL_IFACE=${1:-} ;;
    --flannel-iface=*) FLANNEL_IFACE=${1#--flannel-iface=} ;;
    --node-name) shift; NODE_NAME=${1:-} ;;
    --node-name=*) NODE_NAME=${1#--node-name=} ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 64 ;;
  esac
  shift
done

if [[ -z $SERVER_URL || $SERVER_URL != https://* ]]; then
  printf 'Error: --server must be an https://... URL (e.g. https://100.x.y.z:6443).\n' >&2
  exit 64
fi

if [[ -z $NODE_IP ]] && command -v tailscale >/dev/null 2>&1; then
  NODE_IP=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
fi
if [[ -z $FLANNEL_IFACE && -n $NODE_IP ]]; then
  FLANNEL_IFACE=tailscale0
fi

render_agent_config() {
  printf 'server: %s\n' "$SERVER_URL"
  [[ -n $NODE_IP ]] && printf 'node-ip: %s\n' "$NODE_IP"
  [[ -n $FLANNEL_IFACE ]] && printf 'flannel-iface: %s\n' "$FLANNEL_IFACE"
  [[ -n $NODE_NAME ]] && printf 'node-name: %s\n' "$NODE_NAME"
  return 0
}

if (( DRY_RUN )); then
  printf '# Dry run: /etc/rancher/k3s/config.yaml for k3s-agent\n'
  render_agent_config
  printf '# Would allow cni0 and flannel.1 in UFW (if enabled) and run get.k3s.io as agent.\n'
  exit 0
fi

if [[ -z ${K3S_TOKEN:-} ]]; then
  printf 'Error: set K3S_TOKEN from /var/lib/rancher/k3s/server/node-token on the k3s server.\n' >&2
  exit 64
fi

run_root() {
  if (( EUID == 0 )); then
    "$@"
  else
    sudo "$@"
  fi
}

if command -v ufw >/dev/null 2>&1 && run_root ufw status 2>/dev/null | grep -Fq 'Status: active'; then
  printf 'Allowing k3s CNI interfaces (cni0, flannel.1) in UFW...\n'
  run_root ufw allow in on cni0 >/dev/null
  run_root ufw allow in on flannel.1 >/dev/null
fi

printf 'Writing /etc/rancher/k3s/config.yaml...\n'
run_root mkdir -p /etc/rancher/k3s
render_agent_config | run_root tee /etc/rancher/k3s/config.yaml >/dev/null

printf 'Installing k3s agent and joining %s...\n' "$SERVER_URL"
work=$(mktemp -d "${TMPDIR:-/tmp}/ci-up-k3s-agent.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
curl -fsSL https://get.k3s.io -o "$work/k3s-install.sh"
run_root env K3S_URL="$SERVER_URL" K3S_TOKEN="$K3S_TOKEN" /bin/sh "$work/k3s-install.sh" agent

printf '\nJoined cluster. Next steps on this worker node:\n'
printf '  1. Build and import the runner image locally: ./runners/build-runner-image.sh\n'
printf '  2. On the server node, verify with:           kubectl get nodes -o wide\n'
printf '  3. On the server node, raise --max-runners via ./runners/setup-arc.sh\n'
