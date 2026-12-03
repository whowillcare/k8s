#!/usr/bin/env bash
# ==============================================================================
# Cluster Scaling Engine: Dynamic Node Expansion & Shrinkage (Add / Remove Nodes)
# Location: ./scripts/setup/05_scale_nodes.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/ssh.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

show_usage() {
  cat << EOF
Usage: $(basename "$0") <action> [options]

Actions:
  add <ip[:hostname[:role]]>     Expand cluster by provisioning and joining a new node
                                 (role can be 'worker' or 'control-plane', defaults to 'worker')
  remove <hostname-or-ip>        Shrink cluster by safely draining, resetting, and deleting a node
  list                           List current cluster node status and inventory sync

Examples:
  $(basename "$0") add 192.168.1.104:k8s-worker-03:worker
  $(basename "$0") remove k8s-worker-03
  $(basename "$0") list
EOF
}

# Fetch primary control plane node IP
get_primary_cp() {
  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"
    if [[ "${role}" != "manager" ]] && is_control_plane_role "${role}"; then
      echo "${ip} ${host}"
      return 0
    fi
  done
  log_error "No control-plane or dual node found in ./config/nodes.env"
  exit 1
}

# Expand cluster: Add node
add_node() {
  local raw_entry="$1"
  read -r ip host role <<< "$(parse_node_str "${raw_entry}")"
  role="${role:-worker}"
  host="${host:-$ip}"

  banner
  log_step "Cluster Expansion: Adding new ${role} node '${host}' (${ip})"

  load_nodes_config || {
    log_error "Missing configuration. Run setup discovery first."
    exit 1
  }

  # Check if node already exists in nodes.env
  for existing in "${CLUSTER_NODES[@]}"; do
    read -r e_ip e_host e_role <<< "$(parse_node_str "${existing}")"
    if [[ "${e_ip}" == "${ip}" || "${e_host}" == "${host}" ]]; then
      log_warn "Node ${host} (${ip}) is already registered in ./config/nodes.env"
    fi
  done

  # 1. Access Setup (SSH key & passwordless sudo)
  log_step "[1/4] Configuring Remote Access for ${host} (${ip})..."
  local admin_user="${SSH_USER:-kubeadmin}"
  local init_user="${SSH_INIT_USER:-ubuntu}"
  local key_path="${SSH_KEY_PATH:-${PROJECT_ROOT}/config/certs/k8s_admin_ed25519}"
  if [[ "${key_path}" != /* ]]; then
    key_path="${PROJECT_ROOT}/${key_path#./}"
  fi
  local pub_key="${key_path}.pub"

  if ! ssh_test_key "${admin_user}" "${ip}" "${SSH_PORT}" "${key_path}"; then
    log_warn "Access not yet active for '${admin_user}' on ${ip}."
    echo -e "${YELLOW}An initial temporary password for '${init_user}' is required to provision '${admin_user}'.${RESET}"
    read -r -s -p "Enter temporary bootstrap password for ${init_user}@${ip}: " temp_node_pass
    echo ""

    local pub_key_content
    pub_key_content="$(cat "${pub_key}")"
    local bootstrap_remote_script="
      set -eo pipefail
      if ! id -u '${admin_user}' >/dev/null 2>&1; then
        useradd -m -s /bin/bash '${admin_user}'
      fi
      if getent group sudo >/dev/null 2>&1; then
        usermod -aG sudo '${admin_user}'
      elif getent group wheel >/dev/null 2>&1; then
        usermod -aG wheel '${admin_user}'
      fi
      echo '${admin_user} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/99-k8s-admin
      chmod 0440 /etc/sudoers.d/99-k8s-admin
      visudo -c -f /etc/sudoers.d/99-k8s-admin
      mkdir -p '/home/${admin_user}/.ssh'
      echo '${pub_key_content}' >> '/home/${admin_user}/.ssh/authorized_keys'
      sort -u '/home/${admin_user}/.ssh/authorized_keys' -o '/home/${admin_user}/.ssh/authorized_keys'
      chown -R '${admin_user}:${admin_user}' '/home/${admin_user}/.ssh'
      chmod 700 '/home/${admin_user}/.ssh'
      chmod 600 '/home/${admin_user}/.ssh/authorized_keys'
    "

    if has_cmd sshpass; then
      sshpass -p "${temp_node_pass}" ssh -o StrictHostKeyChecking=accept-new -p "${SSH_PORT}" "${init_user}@${ip}" \
        "echo '${temp_node_pass}' | sudo -S -p '' bash -c \"${bootstrap_remote_script}\" 2>/dev/null || bash -c \"${bootstrap_remote_script}\""
    else
      ssh -o StrictHostKeyChecking=accept-new -p "${SSH_PORT}" -t "${init_user}@${ip}" \
        "sudo bash -c \"${bootstrap_remote_script}\""
    fi

    # Purge password from memory immediately
    temp_node_pass=""
    unset temp_node_pass
    log_success "Temporary bootstrap credentials purged."
  fi

  if ! ssh_test_key "${admin_user}" "${ip}" "${SSH_PORT}" "${key_path}"; then
    log_error "Failed to authenticate to ${admin_user}@${ip} with SSH key."
    exit 1
  fi
  log_success "Passwordless SSH key access and sudoers verified for ${admin_user}@${ip}."

  # 2. Operating System & Software Prerequisites
  log_step "[2/4] Applying OS & Container Runtime Tuning on ${host}..."
  "${SCRIPT_DIR}/03_prereqs.sh"

  # 3. Join Node to Cluster
  log_step "[3/4] Joining ${host} to Kubernetes Cluster..."
  read -r cp_ip cp_host <<< "$(get_primary_cp)"
  local engine="${CLUSTER_ENGINE_PREFERENCE:-k3s}"

  if [[ "${engine}" == "k3s" || "${engine}" == "auto" ]]; then
    local token_cmd="sudo cat /var/lib/rancher/k3s/server/node-token"
    local k3s_token
    if [[ "${cp_ip}" == "127.0.0.1" || "${cp_ip}" == "localhost" ]]; then
      k3s_token="$(bash -c "${token_cmd}")"
    else
      k3s_token="$(ssh_exec "${SSH_USER}" "${cp_ip}" "${SSH_PORT}" "${key_path}" "${token_cmd}")"
    fi

    case "${role}" in
      control-plane|manager)
        log_info "Joining as Dedicated Manager Node..."
        local join_cmd="curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC='server --server https://${cp_ip}:6443 --token ${k3s_token} --disable traefik' sh -"
        ;;
      dual|both)
        log_info "Joining as Dual-Role (Control-Plane + Worker) node..."
        local join_cmd="curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC='server --server https://${cp_ip}:6443 --token ${k3s_token} --disable traefik' sh -"
        ;;
      worker|*)
        log_info "Joining as Worker agent..."
        local join_cmd="curl -sfL https://get.k3s.io | K3S_URL=https://${cp_ip}:6443 K3S_TOKEN=${k3s_token} sh -"
        ;;
    esac
    ssh_exec "${SSH_USER}" "${ip}" "${SSH_PORT}" "${key_path}" "${join_cmd}"
  else
    # Standard K8s / Kubeadm Join
    log_info "Generating Kubeadm join token from control plane..."
    local join_token_cmd="sudo kubeadm token create --print-join-command"
    local k8s_join
    if [[ "${cp_ip}" == "127.0.0.1" || "${cp_ip}" == "localhost" ]]; then
      k8s_join="$(bash -c "${join_token_cmd}")"
    else
      k8s_join="$(ssh_exec "${SSH_USER}" "${cp_ip}" "${SSH_PORT}" "${key_path}" "${join_token_cmd}")"
    fi
    ssh_exec "${SSH_USER}" "${ip}" "${SSH_PORT}" "${key_path}" "sudo ${k8s_join}"
  fi

  # 4. Wait for node to be Ready in cluster
  log_step "[4/4] Verifying Node Status in Cluster..."
  local timeout=90
  local ready=false
  while [[ $timeout -gt 0 ]]; do
    local k_status
    k_status="$(kubectl get nodes --no-headers 2>/dev/null | grep -E "(${host}|${ip})" | awk '{print $2}' || true)"
    if [[ "${k_status}" == *"Ready"* ]]; then
      ready=true
      break
    fi
    sleep 3
    timeout=$((timeout - 3))
  done

  # Apply Role-specific Taints and Labels
  local real_node_name
  real_node_name="$(kubectl get nodes --no-headers -o custom-columns=":metadata.name" 2>/dev/null | grep -E "^(${host}|${ip})" | head -n 1 || true)"
  if [[ -n "${real_node_name}" ]]; then
    case "${role}" in
      control-plane|manager)
        log_info "Applying Manager-Only taint (NoSchedule) to ${real_node_name}..."
        kubectl taint nodes "${real_node_name}" node-role.kubernetes.io/control-plane:NoSchedule --overwrite 2>/dev/null || true
        kubectl label nodes "${real_node_name}" node-role.kubernetes.io/control-plane="" --overwrite 2>/dev/null || true
        kubectl label nodes "${real_node_name}" node-role.kubernetes.io/worker- 2>/dev/null || true
        ;;
      dual|both)
        log_info "Configuring Dual-Role on ${real_node_name} (untainting for workloads, labeling dual)..."
        kubectl taint nodes "${real_node_name}" node-role.kubernetes.io/control-plane:NoSchedule- 2>/dev/null || true
        kubectl taint nodes "${real_node_name}" node-role.kubernetes.io/master:NoSchedule- 2>/dev/null || true
        kubectl label nodes "${real_node_name}" node-role.kubernetes.io/control-plane="" --overwrite 2>/dev/null || true
        kubectl label nodes "${real_node_name}" node-role.kubernetes.io/worker="" --overwrite 2>/dev/null || true
        ;;
      worker|*)
        kubectl label nodes "${real_node_name}" node-role.kubernetes.io/worker="" --overwrite 2>/dev/null || true
        ;;
    esac
  fi

  if [[ "${ready}" == "true" ]]; then
    log_success "Node '${host}' joined and is Ready!"
  else
    log_warn "Node joined but is still in NotReady state. Check kubelet logs on ${host}."
  fi

  # 5. Persist to ./config/nodes.env
  local env_file="${PROJECT_ROOT}/config/nodes.env"
  if ! grep -q "${ip}" "${env_file}"; then
    log_info "Appending ${host} (${ip}) to ./config/nodes.env..."
    sed -i "/CLUSTER_NODES=(/a \  \"${ip}:${host}:${role}\"" "${env_file}"
  fi

  echo ""
  log_info "Updated Cluster Node Inventory:"
  kubectl get nodes -o wide
}

# Shrink cluster: Remove node safely
remove_node() {
  local target="$1"

  banner
  log_step "Cluster Shrinkage: Safely removing node '${target}'"

  load_nodes_config || {
    log_error "Missing configuration at ./config/nodes.env"
    exit 1
  }

  # Identify matched node from kubectl
  local real_node_name
  real_node_name="$(kubectl get nodes --no-headers -o custom-columns=":metadata.name" | grep -E "^${target}$" || true)"

  if [[ -z "${real_node_name}" ]]; then
    # Search by IP
    real_node_name="$(kubectl get nodes -o wide --no-headers | awk -v pat="${target}" '$0 ~ pat {print $1}' | head -n 1 || true)"
  fi

  if [[ -z "${real_node_name}" ]]; then
    log_error "Node '${target}' not found in active Kubernetes cluster."
    exit 1
  fi

  # Guard against removing primary / sole control plane
  local cp_count
  cp_count="$(kubectl get nodes -l node-role.kubernetes.io/control-plane --no-headers 2>/dev/null | wc -l || true)"
  local is_cp
  is_cp="$(kubectl get node "${real_node_name}" --show-labels | grep -E "control-plane|master" || true)"

  if [[ -n "${is_cp}" && "${cp_count}" -le 1 ]]; then
    log_error "Refusing to remove '${real_node_name}' as it is the only remaining Control Plane node."
    exit 1
  fi

  # 1. Cordon Node
  log_step "[1/4] Cordoning node '${real_node_name}'..."
  kubectl cordon "${real_node_name}"

  # 2. Drain Node
  log_step "[2/4] Draining workloads from '${real_node_name}'..."
  kubectl drain "${real_node_name}" \
    --ignore-daemonsets \
    --delete-emptydir-data \
    --force \
    --timeout=180s || log_warn "Drain completed with warnings (some daemonsets remained)."

  # 3. Remote Node Reset / Teardown
  log_step "[3/4] Resetting Kubernetes agent on remote node..."
  local node_ip=""
  for existing in "${CLUSTER_NODES[@]}"; do
    read -r e_ip e_host e_role <<< "$(parse_node_str "${existing}")"
    if [[ "${e_host}" == "${real_node_name}" || "${e_ip}" == "${target}" ]]; then
      node_ip="${e_ip}"
      break
    fi
  done

  if [[ -n "${node_ip}" ]]; then
    local reset_cmd="
      if command -v /usr/local/bin/k3s-agent-uninstall.sh >/dev/null 2>&1; then
        sudo /usr/local/bin/k3s-agent-uninstall.sh
      elif command -v /usr/local/bin/k3s-uninstall.sh >/dev/null 2>&1; then
        sudo /usr/local/bin/k3s-uninstall.sh
      elif command -v kubeadm >/dev/null 2>&1; then
        sudo kubeadm reset -f
        sudo systemctl stop kubelet containerd || true
      fi
    "
    if [[ "${node_ip}" != "127.0.0.1" && "${node_ip}" != "localhost" ]]; then
      ssh_exec "${SSH_USER}" "${node_ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${reset_cmd}" || log_warn "Remote uninstall script finished with warnings."
    fi
  fi

  # 4. Delete Node Object from Cluster
  log_step "[4/4] Removing node from Kubernetes API..."
  kubectl delete node "${real_node_name}"

  # 5. Remove from ./config/nodes.env
  local env_file="${PROJECT_ROOT}/config/nodes.env"
  if [[ -f "${env_file}" ]]; then
    sed -i "/${real_node_name}/d" "${env_file}"
    if [[ -n "${node_ip}" ]]; then
      sed -i "/${node_ip}/d" "${env_file}"
    fi
    log_success "Removed node from ./config/nodes.env"
  fi

  log_success "Node '${real_node_name}' successfully removed and decommissioned!"
  echo ""
  log_info "Remaining Cluster Nodes:"
  kubectl get nodes -o wide
}

list_nodes() {
  banner
  log_step "Current Cluster Nodes & Inventory Synchronization"
  load_nodes_config || true

  echo "==> Registered in ./config/nodes.env:"
  if [[ -n "${CLUSTER_NODES[*]:-}" ]]; then
    for n in "${CLUSTER_NODES[@]}"; do
      echo "  - ${n}"
    done
  else
    echo "  [No nodes configured]"
  fi

  echo ""
  echo "==> Active in Kubernetes Cluster API:"
  kubectl get nodes -o wide || true
}

main() {
  if [[ $# -eq 0 || "$1" == "-h" || "$1" == "--help" ]]; then
    show_usage
    exit 0
  fi

  local action="$1"
  shift

  case "${action}" in
    add)
      if [[ $# -eq 0 ]]; then
        log_error "Specify node to add (e.g., 192.168.1.104:k8s-worker-03:worker)"
        exit 1
      fi
      add_node "$1"
      ;;
    remove|rm|del)
      if [[ $# -eq 0 ]]; then
        log_error "Specify hostname or IP of node to remove"
        exit 1
      fi
      remove_node "$1"
      ;;
    list|ls)
      list_nodes
      ;;
    *)
      log_error "Unknown scaling action: ${action}"
      show_usage
      exit 1
      ;;
  esac
}

main "$@"
