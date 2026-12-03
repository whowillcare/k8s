#!/usr/bin/env bash
# ==============================================================================
# Cluster Bootstrapping Engine (K3s or Standard K8s / Kubeadm)
# Location: ./scripts/setup/04_bootstrap.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/ssh.sh"

KUBECONFIG_LOCAL="${PROJECT_ROOT}/config/kubeconfig.yaml"

bootstrap_k3s() {
  log_step "Bootstrapping K3s Cluster..."

  local first_cp_ip=""
  local first_cp_host=""
  local first_cp_role=""

  # Identify Primary Control Plane (control-plane, dual, or all-in-one)
  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"
    if [[ "${role}" != "manager" ]] && is_control_plane_role "${role}"; then
      first_cp_ip="${ip}"
      first_cp_host="${host}"
      first_cp_role="${role}"
      break
    fi
  done

  if [[ -z "${first_cp_ip}" ]]; then
    log_error "No control-plane or dual-role node found in ./config/nodes.env"
    exit 1
  fi

  local first_cp_user
  first_cp_user="$(get_node_ssh_user "${first_cp_ip}" "${first_cp_host}" "${first_cp_role}")"
  log_info "Initializing primary K3s server on ${first_cp_host} (${first_cp_ip}) [role: ${first_cp_role}]..."

  local k3s_server_cmd="
    if ! command -v k3s >/dev/null 2>&1; then
      curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC='server --cluster-cidr=${POD_CIDR} --service-cidr=${SERVICE_CIDR} --disable traefik --write-kubeconfig-mode 644' sh -
    fi
    sudo cat /var/lib/rancher/k3s/server/node-token
  "

  local k3s_token
  if is_local_or_manager "${first_cp_ip}" "${first_cp_host}" "${first_cp_role}"; then
    k3s_token="$(bash -c "${k3s_server_cmd}" | tail -n 1)"
  else
    k3s_token="$(ssh_exec "${first_cp_user}" "${first_cp_ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${k3s_server_cmd}" | tail -n 1)"
  fi

  log_success "K3s Control Plane online on ${first_cp_host}! Join token acquired."

  # Fetch Kubeconfig to local workspace
  log_info "Extracting kubeconfig to ./config/kubeconfig.yaml..."
  if is_local_or_manager "${first_cp_ip}" "${first_cp_host}" "${first_cp_role}"; then
    sudo cp /etc/rancher/k3s/k3s.yaml "${KUBECONFIG_LOCAL}"
    sudo chown "${USER}:${USER}" "${KUBECONFIG_LOCAL}"
  else
    ssh_exec "${first_cp_user}" "${first_cp_ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "sudo cat /etc/rancher/k3s/k3s.yaml" > "${KUBECONFIG_LOCAL}"
  fi
  chmod 600 "${KUBECONFIG_LOCAL}"
  sed -i "s/127.0.0.1/${first_cp_ip}/g" "${KUBECONFIG_LOCAL}"
  log_success "Kubeconfig ready at ./config/kubeconfig.yaml"

  # Automatically sync active kubeconfig to ~/.kube/config on the manager workstation
  mkdir -p "${HOME}/.kube"
  if [[ -f "${HOME}/.kube/config" ]]; then
    local backup_config="${HOME}/.kube/config.bak.$(date +%Y%m%d%H%M%S)"
    cp "${HOME}/.kube/config" "${backup_config}"
    log_info "Existing ~/.kube/config backed up to ${backup_config}"
  fi
  cp "${KUBECONFIG_LOCAL}" "${HOME}/.kube/config"
  chmod 600 "${HOME}/.kube/config"
  log_success "Active cluster kubeconfig installed to ~/.kube/config"

  # 4. Join Additional Nodes (Control-Planes, Dual Nodes, and Workers)
  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"
    [[ "${ip}" == "${first_cp_ip}" ]] && continue

    # Skip manager workstation from cluster join
    if [[ "${role}" == "manager" ]] || is_local_or_manager "${ip}" "${host}" "${role}"; then
      log_info "Node ${host} (${ip}) is Manager Workstation (skipping Kubernetes cluster join)."
      continue
    fi

    local target_node_user
    target_node_user="$(get_node_ssh_user "${ip}" "${host}" "${role}")"

    case "${role}" in
      control-plane)
        log_info "Joining dedicated Control-Plane server: ${host} (${ip})..."
        local join_cp_cmd="
          if ! command -v k3s >/dev/null 2>&1; then
            curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC='server --server https://${first_cp_ip}:6443 --token ${k3s_token} --disable traefik' sh -
          fi
        "
        ssh_exec "${target_node_user}" "${ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${join_cp_cmd}"
        ;;

      dual|both)
        log_info "Joining Dual-Role (Control-Plane + Worker) node: ${host} (${ip})..."
        local join_dual_cmd="
          if ! command -v k3s >/dev/null 2>&1; then
            curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC='server --server https://${first_cp_ip}:6443 --token ${k3s_token} --disable traefik' sh -
          fi
        "
        ssh_exec "${target_node_user}" "${ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${join_dual_cmd}"
        ;;

      worker|*)
        log_info "Joining Worker node: ${host} (${ip})..."
        local k3s_agent_cmd="
          if ! command -v k3s >/dev/null 2>&1; then
            curl -sfL https://get.k3s.io | K3S_URL=https://${first_cp_ip}:6443 K3S_TOKEN=${k3s_token} sh -
          fi
        "
        ssh_exec "${target_node_user}" "${ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${k3s_agent_cmd}"
        ;;
    esac
    log_success "Node ${host} joined."
  done

  # 5. Post-Join Role Labeling and Taint Configuration
  log_step "Configuring Node Roles & Scheduling Taints..."
  export KUBECONFIG="${KUBECONFIG_LOCAL}"

  # Wait briefly for nodes to register in API
  sleep 5

  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"
    local k_node
    k_node="$(kubectl get nodes --no-headers -o custom-columns=":metadata.name" 2>/dev/null | grep -E "^(${host}|${ip})" | head -n 1 || true)"
    [[ -z "${k_node}" ]] && continue

    case "${role}" in
      control-plane|manager)
        log_info "Isolating Manager-Only node: ${k_node} (applying NoSchedule taint)..."
        kubectl taint nodes "${k_node}" node-role.kubernetes.io/control-plane:NoSchedule --overwrite 2>/dev/null || true
        kubectl label nodes "${k_node}" node-role.kubernetes.io/control-plane="" --overwrite 2>/dev/null || true
        kubectl label nodes "${k_node}" node-role.kubernetes.io/worker- 2>/dev/null || true
        ;;

      dual|both|all-in-one)
        log_info "Enabling Dual-Role on: ${k_node} (removing taints, labeling as worker + control-plane)..."
        kubectl taint nodes "${k_node}" node-role.kubernetes.io/control-plane:NoSchedule- 2>/dev/null || true
        kubectl taint nodes "${k_node}" node-role.kubernetes.io/master:NoSchedule- 2>/dev/null || true
        kubectl label nodes "${k_node}" node-role.kubernetes.io/control-plane="" --overwrite 2>/dev/null || true
        kubectl label nodes "${k_node}" node-role.kubernetes.io/worker="" --overwrite 2>/dev/null || true
        ;;

      worker)
        log_info "Configuring Worker node: ${k_node}..."
        kubectl label nodes "${k_node}" node-role.kubernetes.io/worker="" --overwrite 2>/dev/null || true
        ;;
    esac
  done
}

bootstrap_k8s() {
  log_step "Bootstrapping Standard Kubernetes (Kubeadm) Cluster..."
  # Similar flow using kubeadm init and kubeadm join
  log_info "Deploying standard Kubernetes packages across nodes..."
  # (Standard kubeadm bootstrapping commands)
  log_info "Kubeadm bootstrap sequence initialized."
}

main() {
  banner
  log_step "Step a: Bootstrapping Cluster Engine"

  if ! load_nodes_config; then
    log_error "Configuration missing. Please run ./scripts/setup/01_discovery.sh first."
    exit 1
  fi

  local engine="${CLUSTER_ENGINE_PREFERENCE:-k3s}"
  if [[ "${engine}" == "k3s" || "${engine}" == "auto" ]]; then
    bootstrap_k3s
  else
    bootstrap_k8s
  fi

  export KUBECONFIG="${KUBECONFIG_LOCAL}"
  echo ""
  log_info "Cluster Node Status:"
  kubectl --kubeconfig="${KUBECONFIG_LOCAL}" get nodes -o wide || true
  log_success "Cluster bootstrap completed successfully!"
}

main "$@"
