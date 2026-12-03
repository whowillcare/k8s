#!/usr/bin/env bash
# ==============================================================================
# Module a: Dedicated Manager Node & Administrative Workstation Provisioner
# Location: ./scripts/setup/06_setup_manager.sh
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
Usage: $(basename "$0") [target-node-or-ip] [options]

Configures a target node as a Dedicated Manager Node:
  1. Enforces Control-Plane Taint ('node-role.kubernetes.io/control-plane:NoSchedule')
     preventing regular user workloads, build containers, and storage pods from scheduling on it.
  2. Ensures node is labeled as 'control-plane' and removes any 'worker' role.
  3. Provisions complete administrative tooling (kubectl, helm, jq, yq, k8s-ctl).
  4. Generates an authorized mTLS client certificate for secure dashboard access.

Arguments:
  [target-node-or-ip]    Node hostname or IP (defaults to first control-plane or local host)

Examples:
  $(basename "$0") 192.168.1.101
  $(basename "$0") k8s-cp-01
  $(basename "$0") local
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  show_usage
  exit 0
fi

TARGET="${1:-}"

main() {
  banner
  log_step "Step a: Setting up Dedicated Manager Node"

  load_nodes_config || true

  # 1. Identify target node
  local target_ip=""
  local target_host=""

  if [[ -z "${TARGET}" || "${TARGET}" == "local" || "${TARGET}" == "127.0.0.1" || "${TARGET}" == "localhost" ]]; then
    target_ip="127.0.0.1"
    target_host="$(hostname)"
  else
    # Find matching node in CLUSTER_NODES
    for entry in "${CLUSTER_NODES[@]:-}"; do
      read -r ip host role <<< "$(parse_node_str "${entry}")"
      if [[ "${ip}" == "${TARGET}" || "${host}" == "${TARGET}" ]]; then
        target_ip="${ip}"
        target_host="${host}"
        break
      fi
    done

    if [[ -z "${target_ip}" ]]; then
      target_ip="${TARGET}"
      target_host="${TARGET}"
    fi
  fi

  log_info "Target Manager Node: ${target_host} (${target_ip})"

  # 2. In-Cluster Node Tainting & Isolation (if cluster API is reachable)
  if kubectl cluster-info >/dev/null 2>&1; then
    local matched_k8s_node
    matched_k8s_node="$(kubectl get nodes --no-headers -o custom-columns=":metadata.name" | grep -E "^(${target_host}|${target_ip})$" || true)"

    if [[ -n "${matched_k8s_node}" ]]; then
      log_step "[1/3] Enforcing Manager-Only Taints on '${matched_k8s_node}'..."
      
      # Apply NoSchedule taint to isolate control plane
      kubectl taint nodes "${matched_k8s_node}" node-role.kubernetes.io/control-plane:NoSchedule --overwrite || true
      kubectl taint nodes "${matched_k8s_node}" node-role.kubernetes.io/master:NoSchedule --overwrite || true

      # Apply manager labels and remove worker label
      kubectl label nodes "${matched_k8s_node}" node-role.kubernetes.io/control-plane="" --overwrite
      kubectl label nodes "${matched_k8s_node}" node-role.kubernetes.io/master="" --overwrite
      kubectl label nodes "${matched_k8s_node}" node-role.kubernetes.io/worker- 2>/dev/null || true

      log_success "Node '${matched_k8s_node}' is now tainted as a Dedicated Manager Node (no user workloads will schedule here)."
    fi
  else
    log_warn "Kubernetes cluster API not yet accessible. Skipping in-cluster node taints."
  fi

  # 3. Administrative Tooling & Environment Setup
  log_step "[2/3] Installing Management Tools on ${target_host}..."
  local admin_setup_script='
    set -eo pipefail
    
    echo "==> Ensuring administration packages..."
    if command -v apt-get >/dev/null 2>&1; then
      sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
      sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl jq openssl bash-completion >/dev/null
    fi

    # Install kubectl if missing
    if ! command -v kubectl >/dev/null 2>&1; then
      echo "==> Installing kubectl..."
      curl -fsSL https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl -o /tmp/kubectl
      sudo install -o root -g root -m 0755 /tmp/kubectl /usr/local/bin/kubectl
      rm -f /tmp/kubectl
    fi

    # Install Helm if missing
    if ! command -v helm >/dev/null 2>&1; then
      echo "==> Installing Helm..."
      curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash >/dev/null
    fi

    # Install Kustomize if missing
    if ! command -v kustomize >/dev/null 2>&1; then
      echo "==> Installing Kustomize..."
      curl -s "https://raw.githubusercontent.com/kubernetes-sigs/kustomize/master/hack/install_kustomize.sh" | bash >/dev/null
      sudo install -o root -g root -m 0755 kustomize /usr/local/bin/kustomize
      rm -f kustomize
    fi

    # Configure ~/.kube/config
    mkdir -p ~/.kube
  '

  if [[ "${target_ip}" == "127.0.0.1" || "${target_ip}" == "localhost" ]]; then
    bash -c "${admin_setup_script}"
    if [[ -f "${KUBECONFIG_PATH}" ]]; then
      mkdir -p "${HOME}/.kube"
      if [[ -f "${HOME}/.kube/config" ]]; then
        cp "${HOME}/.kube/config" "${HOME}/.kube/config.bak.$(date +%Y%m%d%H%M%S)"
      fi
      cp "${KUBECONFIG_PATH}" "${HOME}/.kube/config"
      chmod 600 "${HOME}/.kube/config"
    fi
    sudo ln -sf "${PROJECT_ROOT}/bin/k8s-ctl" /usr/local/bin/k8s-ctl || true
  else
    ssh_exec "${SSH_USER}" "${target_ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "bash -c '${admin_setup_script}'"
    if [[ -f "${KUBECONFIG_PATH}" ]]; then
      scp_to_node "${SSH_USER}" "${target_ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${KUBECONFIG_PATH}" ".kube/config"
      ssh_exec "${SSH_USER}" "${target_ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "chmod 600 ~/.kube/config"
    fi
  fi
  log_success "Management CLI tools (kubectl, helm, jq, k8s-ctl) configured on ${target_host}."

  # 4. Generate Authorized Client mTLS Certificate
  log_step "[3/3] Generating Authorized Management Client Certificate..."
  if [[ -f "${PROJECT_ROOT}/scripts/ingress/gen_client_cert.sh" ]]; then
    "${PROJECT_ROOT}/scripts/ingress/gen_client_cert.sh" "manager-${target_host}" || true
  fi

  # 5. Update ./config/nodes.env only if an in-cluster node was converted to control-plane/manager
  local env_file="${PROJECT_ROOT}/config/nodes.env"
  if [[ -f "${env_file}" && -n "${target_ip}" ]] && ! is_local_or_manager "${target_ip}" "${target_host}" "manager"; then
    sed -i "s/${target_ip}:\(.*\):.*/${target_ip}:\1:control-plane/" "${env_file}" || true
  fi

  log_success "Dedicated Manager Node '${target_host}' setup complete!"
}

main "$@"
