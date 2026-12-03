#!/usr/bin/env bash
# ==============================================================================
# Module b.2: Local Registry Lifecycle Management & Pruning Tool
# Location: ./scripts/registry/registry_prune.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

REGISTRY_POD=""
REGISTRY_URL=""
PF_PID=""

cleanup() {
  if [[ -n "${PF_PID}" ]]; then
    kill "${PF_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

get_registry_pod() {
  if [[ -n "${REGISTRY_POD}" ]]; then
    return 0
  fi
  REGISTRY_POD="$(kubectl get pods -n registry -l app=local-registry -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  if [[ -z "${REGISTRY_POD}" ]]; then
    REGISTRY_POD="$(kubectl get pods -n registry -l app.kubernetes.io/name=harbor-core -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  fi

  if [[ -z "${REGISTRY_POD}" ]]; then
    log_error "Could not find active registry pod in namespace 'registry'."
    exit 1
  fi
}

resolve_registry_endpoints() {
  load_nodes_config || true
  REG_HOST_EFF="${REGISTRY_HOST:-registry.local.cluster}"
  REG_PORT_EFF="${REGISTRY_PORT:-5000}"
  MGMT_SUFFIX_EFF="${MGMT_DOMAIN_SUFFIX:-.mgmt.local}"
  REG_UI_PORT_EFF="${REGISTRY_UI_PORT:-}"
  if [[ -z "${REG_UI_PORT_EFF}" ]] && has_cmd kubectl; then
    REG_UI_PORT_EFF="$(kubectl get svc registry-service -n registry -o jsonpath='{.spec.ports[?(@.name=="ui")].nodePort}' 2>/dev/null || true)"
  fi
}

init_registry_connection() {
  if [[ -n "${REGISTRY_URL}" ]]; then
    return 0
  fi

  resolve_registry_endpoints
  local host="${REG_HOST_EFF}"
  local port="${REG_PORT_EFF}"

  if curl -s -m 2 -I "http://${host}:${port}/v2/" >/dev/null 2>&1; then
    REGISTRY_URL="http://${host}:${port}"
  else
    log_info "Direct NodePort unreachable. Establishing tunnel to registry-service..."
    local local_port=35000
    kubectl port-forward -n registry svc/registry-service "${local_port}:5000" >/dev/null 2>&1 &
    PF_PID=$!
    sleep 1
    REGISTRY_URL="http://127.0.0.1:${local_port}"
  fi
}

# Run curl command against the Registry v2 API
registry_api_call() {
  local method="$1"
  local endpoint="$2"
  shift 2
  init_registry_connection
  curl -s -X "${method}" "$@" "${REGISTRY_URL}${endpoint}"
}

# List all repositories and their tags
list_registry() {
  log_step "Querying Registry Catalog (${REGISTRY_URL:-local registry})..."

  local catalog
  catalog="$(registry_api_call GET "/v2/_catalog")"
  local repos
  repos="$(echo "${catalog}" | jq -r '.repositories[]?' 2>/dev/null || true)"

  if [[ -z "${repos}" ]]; then
    log_info "Registry is currently empty."
    return
  fi

  echo "=========================================================================================="
  printf "%-35s %-50s\n" "REPOSITORY" "TAGS"
  echo "------------------------------------------------------------------------------------------"
  while IFS= read -r repo; do
    [[ -z "${repo}" ]] && continue
    local tags_json
    tags_json="$(registry_api_call GET "/v2/${repo}/tags/list")"
    local tags
    tags="$(echo "${tags_json}" | jq -r '.tags[]?' 2>/dev/null | tr '\n' ' ')"
    tags="${tags:-[none]}"
    printf "%-35s %-50s\n" "${repo}" "${tags}"
  done <<< "${repos}"
  echo "=========================================================================================="
}

# Delete a specific tag from a repository
delete_tag() {
  local target="$1"
  local repo="${target%:*}"
  local tag="${target##*:}"

  if [[ "${target}" != *:* ]]; then
    log_error "Invalid target format. Expected: <repository>:<tag> (e.g. library/instance2-local-build:v0.1.2)"
    exit 1
  fi

  init_registry_connection
  log_step "Deleting image ${repo}:${tag} from registry..."

  # Get Manifest Digest
  local digest
  digest="$(curl -s -I -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
    "${REGISTRY_URL}/v2/${repo}/manifests/${tag}" | grep -i "Docker-Content-Digest:" | awk '{print $2}' | tr -d '\r')"

  if [[ -z "${digest}" ]]; then
    log_error "Could not retrieve digest for ${repo}:${tag}. Check if tag exists."
    return 1
  fi

  log_info "Manifest Digest: ${digest}"
  curl -s -X DELETE "${REGISTRY_URL}/v2/${repo}/manifests/${digest}" >/dev/null

  log_success "Tag ${repo}:${tag} deleted from registry."
  log_info "To reclaim the disk space freed by this deletion, run:"
  echo "  ./bin/k8s-ctl registry gc"
}

# Keep only the newest N tags per repository, deleting older ones
keep_last_n() {
  local n="$1"
  init_registry_connection
  log_step "Enforcing retention policy: keeping last ${n} tags per repository..."

  local catalog
  catalog="$(registry_api_call GET "/v2/_catalog")"
  local repos
  repos="$(echo "${catalog}" | jq -r '.repositories[]?' 2>/dev/null || true)"

  while IFS= read -r repo; do
    [[ -z "${repo}" ]] && continue
    local tags_json
    tags_json="$(registry_api_call GET "/v2/${repo}/tags/list")"
    local count
    count="$(echo "${tags_json}" | jq -r '.tags | length' 2>/dev/null || echo 0)"

    if [[ "${count}" -gt "${n}" ]]; then
      local to_delete_count=$((count - n))
      log_info "Repository '${repo}' has ${count} tags. Deleting oldest ${to_delete_count} tags..."
      local tags_to_delete
      tags_to_delete="$(echo "${tags_json}" | jq -r ".tags[:${to_delete_count}][]")"

      while IFS= read -r tag; do
        [[ -z "${tag}" ]] && continue
        delete_tag "${repo}:${tag}"
      done <<< "${tags_to_delete}"
    else
      log_info "Repository '${repo}' has ${count} tags (within retention limit of ${n})."
    fi
  done <<< "${repos}"

  log_success "Retention pruning completed."
  log_info "Run './bin/k8s-ctl registry gc' to finalize disk space reclamation."
}

# Run container registry garbage collection to free disk space
run_garbage_collection() {
  get_registry_pod
  log_step "Triggering Registry Garbage Collection (reclaiming disk space)..."

  kubectl exec -i "${REGISTRY_POD}" -n registry -c registry -- \
    registry garbage-collect /etc/docker/registry/config.yml -m

  log_success "Garbage collection completed. Freed unreferenced storage blocks."
}

# Show detailed registry info
show_info() {
  init_registry_connection
  get_registry_pod

  log_step "Local Container Registry Status & Information"

  local pvc_status pvc_size
  pvc_status="$(kubectl get pvc registry-data-pvc -n registry -o jsonpath='{.status.phase}' 2>/dev/null || echo 'Unknown')"
  pvc_size="$(kubectl get pvc registry-data-pvc -n registry -o jsonpath='{.status.capacity.storage}' 2>/dev/null || echo '20Gi')"

  local df_info
  df_info="$(kubectl exec -i "${REGISTRY_POD}" -n registry -c registry -- df -h /var/lib/registry 2>/dev/null | awk 'END{print $2 " used / " $1 " total (" $4 " full)"}' || echo 'N/A')"

  local repo_count
  repo_count="$(registry_api_call GET "/v2/_catalog" | jq -r '.repositories | length' 2>/dev/null || echo 0)"

  resolve_registry_endpoints
  local ui_line="Not configured (no NodePort on registry-service)"
  if [[ -n "${REG_UI_PORT_EFF}" ]]; then
    ui_line="http://${REG_HOST_EFF}:${REG_UI_PORT_EFF}"
  fi

  echo "=========================================================================================="
  echo "Registry API URL    : ${REGISTRY_URL}"
  echo "Registry Pod        : ${REGISTRY_POD} (namespace: registry)"
  echo "Active Storage PVC  : registry-data-pvc (Status: ${pvc_status}, Capacity: ${pvc_size})"
  echo "Disk Usage (Longhorn): ${df_info}"
  echo "Total Repositories  : ${repo_count}"
  echo ""
  echo "Web Management UI   : https://registry${MGMT_SUFFIX_EFF}"
  echo "Direct Web UI Port  : ${ui_line}"
  echo "Docker Push/Pull URL: ${REG_HOST_EFF}:${REG_PORT_EFF}/<repo>:<tag>"
  echo "=========================================================================================="
}

show_ui() {
  resolve_registry_endpoints
  echo ""
  echo "Registry Web UI is accessible at:"
  echo "  - Ingress Domain : https://registry${MGMT_SUFFIX_EFF}"
  if [[ -n "${REG_UI_PORT_EFF}" ]]; then
    echo "  - Direct NodePort: http://${REG_HOST_EFF}:${REG_UI_PORT_EFF}"
  else
    echo "  - Port-Forward   : kubectl port-forward -n registry svc/registry-service 8080:80"
  fi
  echo ""
  echo "Features available in the Web UI:"
  echo "  * Search and browse all repositories"
  echo "  * View image tags, layer history, and sizes"
  echo "  * Delete tags and untagged images directly from your browser"
  echo ""
}

show_usage() {
  echo "Usage: $(basename "$0") [options]"
  echo ""
  echo "Options:"
  echo "  -l, --list                  List all repositories and tags"
  echo "  -i, --info                  Show registry status, storage usage, and endpoints"
  echo "  -d, --delete <repo:tag>     Delete a specific image tag"
  echo "  -k, --keep-last <N>         Keep the latest N tags per repo and delete older ones"
  echo "  -g, --gc                    Run registry garbage collection to reclaim disk space"
  echo "  -u, --ui                    Display Web UI access URLs and capabilities"
  echo "  -h, --help                  Show this help message"
}

main() {
  if [[ $# -eq 0 ]]; then
    show_usage
    exit 0
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -l|--list)
        list_registry
        shift
        ;;
      -i|--info)
        show_info
        shift
        ;;
      -d|--delete)
        delete_tag "$2"
        shift 2
        ;;
      -k|--keep-last)
        keep_last_n "$2"
        shift 2
        ;;
      -g|--gc)
        run_garbage_collection
        shift
        ;;
      -u|--ui)
        show_ui
        shift
        ;;
      -h|--help)
        show_usage
        exit 0
        ;;
      *)
        log_error "Unknown option: $1"
        show_usage
        exit 1
        ;;
    esac
  done
}

main "$@"
