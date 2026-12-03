#!/usr/bin/env bash
# ==============================================================================
# Module b.4: Kubernetes Pod Operations with Regular Expression Matching
# Location: ./scripts/helper/k8s_pod.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

NAMESPACE="default"
EXPLICIT_NS=false
ALL_MATCHES=false
CONTAINER=""
FOLLOW=false
TAIL="100"
ACTION=""
PATTERN=""
EXTRA_ARGS=()

show_usage() {
  cat << EOF
Usage: $(basename "$0") <action> [regex-pattern] [options] [-- command...]

Actions:
  logs        Stream or view container logs
  exec | sh   Execute a command or start an interactive shell in a pod
  describe    Describe pod details and events
  restart     Trigger restart/deletion of the matching pod(s)
  delete      Delete matching pod(s)
  cp          Copy files/directories in or out of pod(s)
              (Syntax: k8s-ctl pod cp [regex] in <local> <pod-dest> OR out <pod-src> <local>)

Options:
  -n, --namespace <ns-regex>  Target namespace or regex pattern (default: 'default')
  -A, --all-namespaces       Target all namespaces across cluster (equivalent to -n '.*')
  -a, --all                  Execute against ALL matched pods instead of prompting
  -c, --container <name>     Container name within multi-container pod
  -f, --follow               Follow/stream log output (logs only)
  --tail <lines>             Number of recent log lines to display (default: 100)
  -h, --help                 Show this help message

Key Matching & Execution Rules:
  - Supports regular expressions for both namespace (-n) and pod name.
  - If 0 pods match: Displays an error (checks if namespaces exist or if pods were not found).
  - If 1 pod matches: Instantly executes against that pod without prompting.
  - If multiple pods match:
      - If -a is passed: Executes against ALL matched pods across all matching namespaces.
      - If -a is NOT passed: Renders an interactive numbered selection menu with namespaces.

Examples:
  $(basename "$0") logs -n "spider.*" "parser.*"
  $(basename "$0") logs -n "mariadb.*" -a --tail 50
  $(basename "$0") exec -n ".*" "redis.*" -- sh
  $(basename "$0") describe -n "kube-system" coredns
  $(basename "$0") cp "spider.*" in ./local.txt /tmp/remote.txt
  $(basename "$0") cp "spider.*" out /tmp/remote.txt ./local.txt
EOF
}

# Parse Command-Line Arguments
parse_args() {
  if [[ $# -eq 0 || "$1" == "-h" || "$1" == "--help" ]]; then
    show_usage
    exit 0
  fi

  ACTION="$1"
  shift

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--namespace)
        NAMESPACE="$2"
        EXPLICIT_NS=true
        shift 2
        ;;
      -A|--all-namespaces)
        NAMESPACE=".*"
        EXPLICIT_NS=true
        shift
        ;;
      -a|--all)
        ALL_MATCHES=true
        shift
        ;;
      -c|--container)
        CONTAINER="$2"
        shift 2
        ;;
      -f|--follow)
        FOLLOW=true
        shift
        ;;
      --tail)
        TAIL="$2"
        shift 2
        ;;
      -h|--help)
        show_usage
        exit 0
        ;;
      --)
        shift
        EXTRA_ARGS=("$@")
        break
        ;;
      *)
        if [[ -z "${PATTERN}" ]]; then
          PATTERN="$1"
          shift
        else
          EXTRA_ARGS+=("$1")
          shift
        fi
        ;;
    esac
  done

  # Handle cp argument normalizing if user called: cp in <src> <dest> or cp <src> :<dest>
  if [[ "${ACTION}" == "cp" ]]; then
    if [[ "${PATTERN}" == "in" || "${PATTERN}" == "out" || "${PATTERN}" == "upload" || "${PATTERN}" == "download" || "${PATTERN}" == :* ]]; then
      EXTRA_ARGS=("${PATTERN}" "${EXTRA_ARGS[@]}")
      PATTERN=".*"
    elif [[ ${#EXTRA_ARGS[@]} -eq 1 && ( "${EXTRA_ARGS[0]}" == :* || "${PATTERN}" == :* ) ]]; then
      EXTRA_ARGS=("${PATTERN}" "${EXTRA_ARGS[@]}")
      PATTERN=".*"
    fi
  fi

  # Normalize wildcard inputs
  if [[ "${NAMESPACE}" == "*" || "${NAMESPACE}" == "all" ]]; then
    NAMESPACE=".*"
  fi
  if [[ "${PATTERN}" == "*" || "${PATTERN}" == "all" ]]; then
    PATTERN=".*"
  fi
  PATTERN="${PATTERN:-.*}"
}

# Query pods across namespaces matching regex patterns
find_matching_pods() {
  local raw_pods
  raw_pods="$(kubectl get pods -A --no-headers 2>/dev/null || true)"

  if [[ -z "${raw_pods}" ]]; then
    echo ""
    return
  fi

  local ns_filter="${NAMESPACE}"

  # If user did NOT explicitly pass -n, check default namespace first
  if [[ "${EXPLICIT_NS}" != "true" ]]; then
    local default_matches
    default_matches="$(echo "${raw_pods}" | awk -v pod_pat="${PATTERN}" '$1 == "default" && $2 ~ pod_pat {print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $NF}')"
    if [[ -n "${default_matches}" ]]; then
      echo "${default_matches}"
      return
    fi
    # If no pods in 'default' match, broaden search across all namespaces
    ns_filter=".*"
  fi

  # Filter lines where namespace ($1) matches ns_filter and pod name ($2) matches PATTERN
  echo "${raw_pods}" | awk -v ns_pat="${ns_filter}" -v pod_pat="${PATTERN}" '
    $1 ~ ns_pat && $2 ~ pod_pat {
      print $1 "\t" $2 "\t" $3 "\t" $4 "\t" $NF
    }
  '
}

# Execute action against a single pod in its specific namespace
execute_single_pod() {
  local pod="$1"
  local ns="$2"
  local container_opt=()
  if [[ -n "${CONTAINER}" ]]; then
    container_opt=(-c "${CONTAINER}")
  fi

  case "${ACTION}" in
    logs)
      local follow_opt=()
      if [[ "${FOLLOW}" == "true" ]]; then
        follow_opt=(-f)
      fi
      log_info "Fetching logs for pod: ${pod} (namespace: ${ns})..."
      kubectl logs -n "${ns}" "${pod}" "${container_opt[@]}" "${follow_opt[@]}" --tail="${TAIL}" "${EXTRA_ARGS[@]}"
      ;;

    exec|sh)
      local cmd=("sh")
      if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
        cmd=("${EXTRA_ARGS[@]}")
      fi
      log_info "Connecting to pod: ${pod} (namespace: ${ns})..."
      if [[ -t 0 ]]; then
        kubectl exec -n "${ns}" -it "${pod}" "${container_opt[@]}" -- "${cmd[@]}"
      else
        kubectl exec -n "${ns}" -i "${pod}" "${container_opt[@]}" -- "${cmd[@]}"
      fi
      ;;

    describe)
      kubectl describe pod -n "${ns}" "${pod}"
      ;;

    restart)
      log_info "Triggering restart for pod: ${pod} (namespace: ${ns})..."
      kubectl delete pod -n "${ns}" "${pod}"
      ;;

    delete)
      log_warn "Deleting pod: ${pod} (namespace: ${ns})..."
      kubectl delete pod -n "${ns}" "${pod}" "${EXTRA_ARGS[@]}"
      ;;

    cp)
      if [[ ${#EXTRA_ARGS[@]} -lt 2 ]]; then
        log_error "cp requires source and destination arguments."
        echo "Usage: $(basename "$0") cp [pod-regex] in <local-src> <pod-dest>"
        echo "   or: $(basename "$0") cp [pod-regex] out <pod-src> <local-dest>"
        echo "   or: $(basename "$0") cp [pod-regex] <local-src> :<pod-dest>"
        echo "   or: $(basename "$0") cp [pod-regex] :<pod-src> <local-dest>"
        exit 1
      fi

      local mode=""
      local src=""
      local dest=""

      if [[ "${EXTRA_ARGS[0]}" == "in" || "${EXTRA_ARGS[0]}" == "upload" ]]; then
        mode="in"
        src="${EXTRA_ARGS[1]}"
        dest="${EXTRA_ARGS[2]}"
      elif [[ "${EXTRA_ARGS[0]}" == "out" || "${EXTRA_ARGS[0]}" == "download" ]]; then
        mode="out"
        src="${EXTRA_ARGS[1]}"
        dest="${EXTRA_ARGS[2]}"
      elif [[ "${EXTRA_ARGS[0]}" == :* ]]; then
        mode="out"
        src="${EXTRA_ARGS[0]#:}"
        dest="${EXTRA_ARGS[1]}"
      elif [[ "${EXTRA_ARGS[1]}" == :* ]]; then
        mode="in"
        src="${EXTRA_ARGS[0]}"
        dest="${EXTRA_ARGS[1]#:}"
      else
        log_error "Could not determine cp direction. Use 'in'/'out' or ':' prefix (e.g. :remote/path)."
        exit 1
      fi

      if [[ "${mode}" == "in" ]]; then
        log_info "Copying [Local] ${src} -> [Pod: ${ns}/${pod}] ${dest}..."
        if ! kubectl cp "${src}" "${ns}/${pod}:${dest}" "${container_opt[@]}"; then
          log_warn "kubectl cp failed. If the container lacks 'tar', you can stream via kubectl exec:"
          log_warn "  cat ${src} | kubectl exec -i -n ${ns} ${pod} ${container_opt[*]} -- sh -c 'cat > ${dest}'"
          return 1
        fi
        log_success "Successfully copied ${src} to ${ns}/${pod}:${dest}"
      else
        local actual_dest="${dest}"
        if [[ "${ALL_MATCHES}" == "true" && -d "${dest}" ]]; then
          actual_dest="${dest}/${pod}_$(basename "${src}")"
        fi
        log_info "Copying [Pod: ${ns}/${pod}] ${src} -> [Local] ${actual_dest}..."
        if ! kubectl cp "${ns}/${pod}:${src}" "${actual_dest}" "${container_opt[@]}"; then
          log_warn "kubectl cp failed. If the container lacks 'tar', you can stream via kubectl exec:"
          log_warn "  kubectl exec -i -n ${ns} ${pod} ${container_opt[*]} -- cat ${src} > ${actual_dest}"
          return 1
        fi
        log_success "Successfully copied ${ns}/${pod}:${src} to ${actual_dest}"
      fi
      ;;

    *)
      log_error "Unknown action: ${ACTION}"
      show_usage
      exit 1
      ;;
  esac
}

main() {
  parse_args "$@"

  local matched_lines
  matched_lines="$(find_matching_pods)"

  # Handle 0 matches with diagnostics
  if [[ -z "${matched_lines}" ]]; then
    local all_ns
    all_ns="$(kubectl get namespaces -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)"
    local matched_ns=()
    for n in ${all_ns}; do
      if [[ "${n}" =~ ${NAMESPACE} ]]; then
        matched_ns+=("${n}")
      fi
    done

    if [[ ${#matched_ns[@]} -eq 0 ]]; then
      log_error "No namespaces in cluster matched regex pattern: '${NAMESPACE}'"
      echo -e "\nAvailable namespaces:\n  $(echo "${all_ns}" | tr ' ' '\n' | sort | paste -sd ', ' -)"
    else
      log_error "No pods matched regex pattern '${PATTERN}' across matched namespace(s): $(echo "${matched_ns[*]}" | tr ' ' ', ')"
    fi
    exit 1
  fi

  # Read matching pods into structured arrays
  local pod_namespaces=()
  local pod_names=()
  local pod_readys=()
  local pod_statuses=()
  local pod_ages=()

  while IFS=$'\t' read -r ns name ready status age; do
    [[ -z "${ns}" || -z "${name}" ]] && continue
    pod_namespaces+=("${ns}")
    pod_names+=("${name}")
    pod_readys+=("${ready}")
    pod_statuses+=("${status}")
    pod_ages+=("${age}")
  done <<< "${matched_lines}"

  local count="${#pod_names[@]}"

  # Rule 1: Exactly 1 pod matched -> Execute immediately
  if [[ "${count}" -eq 1 ]]; then
    log_success "Found 1 matching pod: [${pod_namespaces[0]}] ${pod_names[0]}"
    execute_single_pod "${pod_names[0]}" "${pod_namespaces[0]}"
    exit 0
  fi

  # Rule 2: Multiple pods matched and -a was passed -> Batch execute against all
  if [[ "${ALL_MATCHES}" == "true" ]]; then
    log_step "Executing '${ACTION}' against ALL ${count} matched pods across namespace(s) '${NAMESPACE}'..."
    for i in "${!pod_names[@]}"; do
      local p="${pod_names[$i]}"
      local ns="${pod_namespaces[$i]}"
      echo -e "\n${BOLD}${CYAN}=== Target Pod: [${ns}] ${p} ===${RESET}"
      execute_single_pod "${p}" "${ns}" || log_warn "Execution failed for pod: ${p} in namespace: ${ns}"
    done
    exit 0
  fi

  # Rule 3: Multiple pods matched and -a was NOT passed -> Show interactive selection menu
  echo -e "\n${YELLOW}[!] Multiple pods (${count}) matched pattern '${PATTERN}' across namespace(s) '${NAMESPACE}':${RESET}"
  echo "-----------------------------------------------------------------------------------------------------------------------"
  printf "  %-4s %-26s %-45s %-8s %-12s %-8s\n" "NUM" "NAMESPACE" "POD NAME" "READY" "STATUS" "AGE"
  echo "-----------------------------------------------------------------------------------------------------------------------"
  for i in "${!pod_names[@]}"; do
    local idx=$((i + 1))
    printf "  [%2d] %-26s %-45s %-8s %-12s %-8s\n" "${idx}" "${pod_namespaces[$i]}" "${pod_names[$i]}" "${pod_readys[$i]}" "${pod_statuses[$i]}" "${pod_ages[$i]}"
  done
  echo "-----------------------------------------------------------------------------------------------------------------------"

  read -r -p "Select a pod [1-${count}, or 'q' to quit]: " selection || selection=""
  if [[ "${selection}" =~ ^[0-9]+$ ]] && [[ "${selection}" -ge 1 && "${selection}" -le "${count}" ]]; then
    local chosen_idx=$((selection - 1))
    local chosen_pod="${pod_names[${chosen_idx}]}"
    local chosen_ns="${pod_namespaces[${chosen_idx}]}"
    echo ""
    log_success "Selected pod: [${chosen_ns}] ${chosen_pod}"
    execute_single_pod "${chosen_pod}" "${chosen_ns}"
  else
    log_info "Operation cancelled."
    exit 0
  fi
}

main "$@"
