#!/usr/bin/env bash
# ==============================================================================
# Module a.3: OS Tuning, Kernel Modules, Container Runtime, & Longhorn Prereqs
# Location: ./scripts/setup/03_prereqs.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/ssh.sh"

apply_node_prereqs() {
  local ip="$1"
  local host="$2"
  local role="$3"

  log_step "Configuring OS & Runtime Prerequisites on: ${host} (${ip})"

  local remote_script='
    set -eo pipefail

    echo "==> [1/6] Disabling Swap..."
    sudo swapoff -a || true
    sudo sed -ri "/\sswap\s/s/^#?/#/" /etc/fstab || true

    echo "==> [2/6] Loading Kernel Modules..."
    sudo tee /etc/modules-load.d/k8s-platform.conf >/dev/null <<EOF
overlay
br_netfilter
iscsi_tcp
dm_crypt
EOF
    sudo modprobe overlay || true
    sudo modprobe br_netfilter || true
    sudo modprobe iscsi_tcp || true

    echo "==> [3/6] Configuring Sysctl Network Parameters..."
    sudo tee /etc/sysctl.d/99-k8s-platform.conf >/dev/null <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
fs.inotify.max_user_watches         = 524288
fs.inotify.max_user_instances       = 8192
EOF
    sudo sysctl --system >/dev/null

    echo "==> [4/6] Installing Storage Packages for Longhorn..."
    if command -v apt-get >/dev/null 2>&1; then
      sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        open-iscsi nfs-common util-linux cryptsetup curl jq socat conntrack ipset iptables >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
      sudo dnf install -y -q iscsi-initiator-utils nfs-utils util-linux cryptsetup curl jq socat conntrack ipset iptables >/dev/null
    fi
    sudo systemctl enable --now iscsid || true

    echo "==> [5/6] Ensuring Container Runtime (containerd)..."
    if ! command -v containerd >/dev/null 2>&1; then
      if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get install -y -qq containerd.io || sudo apt-get install -y -qq containerd
      elif command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y -q containerd.io || sudo dnf install -y -q containerd
      fi
    fi

    # Configure containerd with SystemdCgroup
    if command -v containerd >/dev/null 2>&1; then
      sudo mkdir -p /etc/containerd
      if [[ ! -f /etc/containerd/config.toml ]] || ! grep -q "SystemdCgroup = true" /etc/containerd/config.toml; then
        containerd config default 2>/dev/null | sed "s/SystemdCgroup = false/SystemdCgroup = true/" | sudo tee /etc/containerd/config.toml >/dev/null || true
        sudo systemctl restart containerd || true
      fi
      sudo systemctl enable containerd >/dev/null 2>&1 || true
    fi

    echo "==> [6/6] Node Prerequisites Ready."
  '

  if [[ "${role}" == "manager" ]]; then
    log_info "Node ${host} is the Manager Workstation (skipping cluster CRI/swap tuning)."
    log_info "Run './bin/k8s-ctl setup manager' to install administrative CLI tools on ${host}."
    return 0
  fi

  if is_local_or_manager "${ip}" "${host}" "${role}"; then
    bash -c "${remote_script}"
  else
    ssh_exec "${SSH_USER}" "${ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "bash -c '${remote_script}'"
  fi

  log_success "Prerequisites successfully configured on ${host}"
}

main() {
  banner
  log_step "Step a.3: Installing Required Software & Applying OS Configurations"

  if ! load_nodes_config; then
    log_error "Configuration missing. Please run ./scripts/setup/01_discovery.sh first."
    exit 1
  fi

  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"
    apply_node_prereqs "${ip}" "${host}" "${role}"
  done

  log_success "All cluster nodes meet software and OS configuration requirements!"
}

main "$@"
