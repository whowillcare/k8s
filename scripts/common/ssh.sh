#!/usr/bin/env bash
# ==============================================================================
# Remote SSH & Node Communication Utilities
# Location: ./scripts/common/ssh.sh
# ==============================================================================

set -eo pipefail

SSH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SSH_LIB_DIR}/utils.sh"

# Default SSH Options for fast, reliable automation
SSH_OPTS=(
  -o "BatchMode=yes"
  -o "StrictHostKeyChecking=accept-new"
  -o "ConnectTimeout=7"
  -o "ServerAliveInterval=15"
  -o "LogLevel=ERROR"
)

# Parse node string formatted as IP:HOSTNAME:ROLE or IP:HOSTNAME or IP
parse_node_str() {
  local entry="$1"
  local ip host role
  IFS=':' read -r ip host role <<< "${entry}"
  host="${host:-$ip}"
  role="${role:-worker}"

  # Normalize role typos and aliases
  case "${role}" in
    woker) role="worker" ;;
    mgr) role="manager" ;;
    cp) role="control-plane" ;;
    both|all-in-one) role="dual" ;;
  esac

  echo "${ip} ${host} ${role}"
}

# Determine if a target node is the manager workstation or local host
is_local_or_manager() {
  local target_ip="$1"
  local target_host="${2:-}"
  local target_role="${3:-}"

  if [[ "${target_role}" == "manager" ]]; then
    return 0
  fi
  if [[ "${target_ip}" == "127.0.0.1" || "${target_ip}" == "localhost" ]]; then
    return 0
  fi
  if [[ -n "${target_host}" && "${target_host}" == "$(hostname)" ]]; then
    return 0
  fi
  if hostname -I 2>/dev/null | grep -qw "${target_ip}"; then
    return 0
  fi
  return 1
}

# Check if role functions as a Control-Plane server
is_control_plane_role() {
  local role="$1"
  case "${role}" in
    control-plane|dual|both|all-in-one) return 0 ;;
    *) return 1 ;;
  esac
}

# Check if role functions as a Worker agent
is_worker_role() {
  local role="$1"
  case "${role}" in
    worker|dual|both|all-in-one) return 0 ;;
    *) return 1 ;;
  esac
}

# Get appropriate SSH user for a node (manager uses SSH_INIT_USER/current user, cluster nodes use SSH_USER)
get_node_ssh_user() {
  local target_ip="$1"
  local target_host="${2:-}"
  local target_role="${3:-}"

  if is_local_or_manager "${target_ip}" "${target_host}" "${target_role}"; then
    echo "${SSH_INIT_USER:-${USER}}"
  else
    echo "${SSH_USER:-kubeadmin}"
  fi
}

# Run SSH command on target host
# Usage: ssh_exec <user> <ip> <port> <key_path> <command...>
ssh_exec() {
  local user="$1"
  local ip="$2"
  local port="${3:-22}"
  local key="$4"
  shift 4
  local cmd="$*"

  local key_arg=()
  if [[ -n "${key}" && -f "${key}" ]]; then
    key_arg=(-i "${key}")
  fi

  ssh "${SSH_OPTS[@]}" "${key_arg[@]}" -p "${port}" "${user}@${ip}" "${cmd}"
}

# Test if SSH connection succeeds with key
# Returns 0 on success, 1 on failure
ssh_test_key() {
  local user="$1"
  local ip="$2"
  local port="${3:-22}"
  local key="$4"

  local key_arg=()
  if [[ -n "${key}" && -f "${key}" ]]; then
    key_arg=(-i "${key}")
  fi

  ssh "${SSH_OPTS[@]}" "${key_arg[@]}" -p "${port}" "${user}@${ip}" "true" 2>/dev/null
}

# Copy file to remote node via scp
scp_to_node() {
  local user="$1"
  local ip="$2"
  local port="${3:-22}"
  local key="$4"
  local src="$5"
  local dest="$6"

  local key_arg=()
  if [[ -n "${key}" && -f "${key}" ]]; then
    key_arg=(-i "${key}")
  fi

  scp "${SSH_OPTS[@]}" "${key_arg[@]}" -P "${port}" "${src}" "${user}@${ip}:${dest}"
}
