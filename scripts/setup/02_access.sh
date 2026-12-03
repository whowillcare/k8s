#!/usr/bin/env bash
# ==============================================================================
# Module a.2: User Access, SSH Key Infrastructure, & Passwordless Sudo Setup
# Location: ./scripts/setup/02_access.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/ssh.sh"

# Securely execute remote command via initial bootstrap user using temporary password
run_init_bootstrap_cmd() {
  local init_user="$1"
  local pass="$2"
  local ip="$3"
  local port="$4"
  local remote_script="$5"

  local ssh_opts=(
    -o "StrictHostKeyChecking=accept-new"
    -o "ConnectTimeout=10"
    -o "LogLevel=ERROR"
    -p "${port}"
  )

  if has_cmd sshpass; then
    sshpass -p "${pass}" ssh "${ssh_opts[@]}" "${init_user}@${ip}" \
      "echo '${pass}' | sudo -S -p '' bash -c \"${remote_script}\" 2>/dev/null || bash -c \"${remote_script}\""
  else
    log_info "Connecting via SSH for ${init_user}@${ip}..."
    ssh "${ssh_opts[@]}" -t "${init_user}@${ip}" "sudo bash -c \"${remote_script}\""
  fi
}

main() {
  banner
  log_step "Step a.2: Remote Node Access & Passwordless Sudo Automation"

  if ! load_nodes_config; then
    log_error "Configuration missing. Please run ./scripts/setup/01_discovery.sh first."
    exit 1
  fi

  local admin_user="${SSH_USER:-kubeadmin}"
  local init_user="${SSH_INIT_USER:-ubuntu}"
  local ssh_port="${SSH_PORT:-22}"

  # 1. Resolve Local Administrative SSH Key
  local key_path="${SSH_KEY_PATH:-${PROJECT_ROOT}/config/certs/k8s_admin_ed25519}"
  if [[ "${key_path}" != /* ]]; then
    key_path="${PROJECT_ROOT}/${key_path#./}"
  fi
  local pub_key="${key_path}.pub"

  if [[ ! -f "${key_path}" ]]; then
    log_info "No administrative SSH key found at ${key_path}."
    log_info "Generating a dedicated Ed25519 cluster key (git-ignored)..."
    mkdir -p "$(dirname "${key_path}")"
    chmod 700 "$(dirname "${key_path}")"
    ssh-keygen -t ed25519 -N "" -f "${key_path}" -C "k8s-cluster-admin"
    chmod 600 "${key_path}"
    chmod 644 "${pub_key}"
    log_success "Generated local administrative key: ${key_path}"
  else
    log_info "Using local administrative key: ${key_path}"
  fi

  local pub_key_content
  pub_key_content="$(cat "${pub_key}")"

  # 2. Check which remote nodes require bootstrap
  local nodes_to_bootstrap=()

  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"

    # Check if this node is the Manager Workstation / local machine
    if is_local_or_manager "${ip}" "${host}" "${role}"; then
      log_info "Node ${host} (${ip}) is the Manager Workstation [role: ${role}]."
      log_info "  -> Retaining current user '${USER}' (SSH_USER '${admin_user}' will NOT be created on manager)."
      log_info "  -> Current user already owns and uses the administrative SSH key: ${key_path}"

      # Ensure manager's current user has passwordless sudo
      if ! sudo -n true 2>/dev/null; then
        log_info "Configuring passwordless sudo for manager user '${USER}'..."
        echo "${USER} ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/99-k8s-admin >/dev/null
        sudo chmod 0440 /etc/sudoers.d/99-k8s-admin
        sudo visudo -c -f /etc/sudoers.d/99-k8s-admin
      fi

      # Ensure public key is authorized locally for loopback / internal management
      mkdir -p "${HOME}/.ssh" && chmod 700 "${HOME}/.ssh"
      echo "${pub_key_content}" >> "${HOME}/.ssh/authorized_keys"
      sort -u "${HOME}/.ssh/authorized_keys" -o "${HOME}/.ssh/authorized_keys"
      chmod 600 "${HOME}/.ssh/authorized_keys"
      log_success "Manager Workstation (${host}) configured for user '${USER}'."
      continue
    fi

    # Remote Node: Test if admin user (SSH_USER) already exists and has passwordless SSH + sudo
    if ssh_test_key "${admin_user}" "${ip}" "${ssh_port}" "${key_path}"; then
      local sudo_status
      sudo_status="$(ssh_exec "${admin_user}" "${ip}" "${ssh_port}" "${key_path}" "sudo -n true 2>/dev/null && echo 'OK' || echo 'FAIL'")"
      if [[ "${sudo_status}" == "OK" ]]; then
        log_success "Node ${host} (${ip}) is already configured with passwordless sudo for '${admin_user}'."
        continue
      fi
    fi

    nodes_to_bootstrap+=("${node_entry}")
  done

  # 3. If nodes need bootstrap, prompt user for temporary password
  local temp_password=""
  if [[ ${#nodes_to_bootstrap[@]} -gt 0 ]]; then
    echo ""
    log_warn "${#nodes_to_bootstrap[@]} node(s) require initial access bootstrapping."
    echo -e "${BOLD}An initial user ('${init_user}') temporary password is required to create '${admin_user}', configure sudoers, and inject SSH keys.${RESET}"
    echo -e "${YELLOW}Note: This password is held ONLY in memory and will be purged immediately after provisioning.${RESET}"
    echo ""
    read -r -s -p "Enter temporary bootstrap password for ${init_user}@nodes: " temp_password
    echo ""

    if [[ -z "${temp_password}" ]]; then
      log_error "No bootstrap password provided. Cannot provision remote nodes."
      exit 1
    fi

    # 4. Bootstrap each node
    for node_entry in "${nodes_to_bootstrap[@]}"; do
      read -r ip host role <<< "$(parse_node_str "${node_entry}")"
      log_step "Bootstrapping access on node: ${host} (${ip}) using '${init_user}'..."

      # Remote script executed as root on target node
      local bootstrap_remote_script="
        set -eo pipefail
        
        # 1. Create permanent admin user if not present
        if ! id -u '${admin_user}' >/dev/null 2>&1; then
          echo '==> Creating administrative user ${admin_user}...'
          useradd -m -s /bin/bash '${admin_user}'
        fi

        # 2. Add to sudo group
        if getent group sudo >/dev/null 2>&1; then
          usermod -aG sudo '${admin_user}'
        elif getent group wheel >/dev/null 2>&1; then
          usermod -aG wheel '${admin_user}'
        fi

        # 3. Configure passwordless sudoers drop-in
        echo '==> Configuring /etc/sudoers.d/99-k8s-admin...'
        echo '${admin_user} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/99-k8s-admin
        chmod 0440 /etc/sudoers.d/99-k8s-admin
        visudo -c -f /etc/sudoers.d/99-k8s-admin

        # 4. Inject administrative public SSH key
        echo '==> Injecting cluster admin SSH key...'
        mkdir -p '/home/${admin_user}/.ssh'
        echo '${pub_key_content}' >> '/home/${admin_user}/.ssh/authorized_keys'
        sort -u '/home/${admin_user}/.ssh/authorized_keys' -o '/home/${admin_user}/.ssh/authorized_keys'
        chown -R '${admin_user}:${admin_user}' '/home/${admin_user}/.ssh'
        chmod 700 '/home/${admin_user}/.ssh'
        chmod 600 '/home/${admin_user}/.ssh/authorized_keys'
      "

      run_init_bootstrap_cmd "${init_user}" "${temp_password}" "${ip}" "${ssh_port}" "${bootstrap_remote_script}"

      # 5. Verify passwordless access as SSH_USER
      log_info "Verifying passwordless SSH key access for ${admin_user}@${ip}..."
      if ! ssh_test_key "${admin_user}" "${ip}" "${ssh_port}" "${key_path}"; then
        log_error "Failed to verify key-based access for ${admin_user}@${ip}."
        exit 1
      fi

      log_info "Verifying passwordless sudo for ${admin_user}@${ip}..."
      local verify_sudo
      verify_sudo="$(ssh_exec "${admin_user}" "${ip}" "${ssh_port}" "${key_path}" "sudo -n true 2>/dev/null && echo 'OK' || echo 'FAIL'")"
      if [[ "${verify_sudo}" != "OK" ]]; then
        log_error "Passwordless sudo verification failed on ${host}."
        exit 1
      fi

      log_success "Node ${host} (${ip}) successfully provisioned with '${admin_user}'!"
    done
  fi

  # 6. Purge Temporary Password from Memory & Ensure No Password Stored on Disk
  temp_password=""
  unset temp_password
  if [[ -f "${PROJECT_ROOT}/config/nodes.env" ]]; then
    sed -i '/SSH_PASS=/d' "${PROJECT_ROOT}/config/nodes.env" 2>/dev/null || true
    sed -i '/SSH_INIT_PASS=/d' "${PROJECT_ROOT}/config/nodes.env" 2>/dev/null || true
  fi

  log_step "Security Cleanup Complete"
  log_success "Temporary bootstrap credentials safely purged from memory and disk."
  log_success "All cluster nodes are now fully manageable via passwordless SSH key: ${key_path}"
}

main "$@"
