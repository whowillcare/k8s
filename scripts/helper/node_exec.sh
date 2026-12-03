#!/usr/bin/env bash
# ==============================================================================
# Module b.4: OS-Level Command Execution across Cluster Worker & Master Nodes
# Location: ./scripts/helper/node_exec.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/ssh.sh"

TARGET_ROLE="worker"
NODE_REGEX=""
COMMAND_ARGS=()

show_usage() {
  cat << EOF
Usage: $(basename "$0") [target-selector] -- <command...>

Target Selectors:
  --workers              Run against all worker nodes (default)
  --control-plane        Run against control-plane nodes
  --all                  Run against all cluster nodes (control plane & workers)
  -r, --regex <pattern>  Run against nodes whose hostname or IP matches regex pattern

Examples:
  $(basename "$0") --workers -- "df -h /var/lib/longhorn"
  $(basename "$0") --all -- "uptime"
  $(basename "$0") -r "worker-0[12]" -- "sudo systemctl restart containerd"
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --workers)
        TARGET_ROLE="worker"
        shift
        ;;
      --control-plane)
        TARGET_ROLE="control-plane"
        shift
        ;;
      --all)
        TARGET_ROLE="all"
        shift
        ;;
      -r|--regex)
        NODE_REGEX="$2"
        TARGET_ROLE="regex"
        shift 2
        ;;
      --)
        shift
        COMMAND_ARGS=("$@")
        break
        ;;
      -h|--help)
        show_usage
        exit 0
        ;;
      *)
        if [[ -z "${NODE_REGEX}" && "$1" =~ ^[a-zA-Z0-9_\.\-]+$ ]]; then
          NODE_REGEX="$1"
          TARGET_ROLE="regex"
          shift
        else
          COMMAND_ARGS+=("$1")
          shift
        fi
        ;;
    esac
  done

  if [[ ${#COMMAND_ARGS[@]} -eq 0 ]]; then
    log_error "No command specified. Provide a command after '--'."
    show_usage
    exit 1
  fi
}

main() {
  parse_args "$@"

  if ! load_nodes_config; then
    log_error "Configuration missing at ./config/nodes.env"
    exit 1
  fi

  local target_nodes=()

  for node_entry in "${CLUSTER_NODES[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"

    case "${TARGET_ROLE}" in
      worker)
        if is_worker_role "${role}"; then
          target_nodes+=("${node_entry}")
        fi
        ;;
      control-plane)
        if is_control_plane_role "${role}"; then
          target_nodes+=("${node_entry}")
        fi
        ;;
      manager)
        if is_local_or_manager "${ip}" "${host}" "${role}"; then
          target_nodes+=("${node_entry}")
        fi
        ;;
      all)
        target_nodes+=("${node_entry}")
        ;;
      regex)
        if [[ "${host}" =~ ${NODE_REGEX} || "${ip}" =~ ${NODE_REGEX} ]]; then
          target_nodes+=("${node_entry}")
        fi
        ;;
    esac
  done

  if [[ ${#target_nodes[@]} -eq 0 ]]; then
    log_error "No nodes matched target criteria: role=${TARGET_ROLE}, regex=${NODE_REGEX}"
    exit 1
  fi

  log_info "Executing OS command on ${#target_nodes[@]} node(s): ${COMMAND_ARGS[*]}"

  for node_entry in "${target_nodes[@]}"; do
    read -r ip host role <<< "$(parse_node_str "${node_entry}")"
    echo -e "\n${BOLD}${CYAN}=== Node: ${host} (${ip}) ===${RESET}"

    if is_local_or_manager "${ip}" "${host}" "${role}"; then
      bash -c "${COMMAND_ARGS[*]}" 2>&1 | sed "s/^/[${host}] /" || true
    else
      local target_user
      target_user="$(get_node_ssh_user "${ip}" "${host}" "${role}")"
      ssh_exec "${target_user}" "${ip}" "${SSH_PORT}" "${SSH_KEY_PATH}" "${COMMAND_ARGS[*]}" 2>&1 | sed "s/^/[${host}] /" || true
    fi
  done
}

main "$@"
