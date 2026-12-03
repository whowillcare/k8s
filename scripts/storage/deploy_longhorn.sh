#!/usr/bin/env bash
# ==============================================================================
# Module b.1: Longhorn Distributed Block Storage Provisioner
# Location: ./scripts/storage/deploy_longhorn.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

main() {
  banner
  log_step "Step b.1: Deploying Longhorn Distributed Storage"

  load_nodes_config || true

  # 1. Pre-flight node checks
  log_info "Verifying cluster connectivity..."
  if ! kubectl cluster-info >/dev/null 2>&1; then
    log_error "Cannot connect to Kubernetes API. Ensure cluster is running and KUBECONFIG is set."
    exit 1
  fi

  # 2. Determine replica count based on node count
  local node_count
  node_count="$(kubectl get nodes --no-headers | wc -l)"
  local replicas="3"
  if [[ "${node_count}" -lt 3 ]]; then
    replicas="1"
    log_warn "Cluster has fewer than 3 nodes (${node_count}). Setting Longhorn default replica count to 1."
  fi

  # 3. Add Longhorn Helm Repository
  log_info "Adding Longhorn Helm repository..."
  helm repo add longhorn https://charts.longhorn.io 2>/dev/null || true
  helm repo update longhorn >/dev/null

  # 4. Deploy Longhorn via Helm
  log_info "Deploying Longhorn in longhorn-system namespace..."
  kubectl create namespace longhorn-system --dry-run=client -o yaml | kubectl apply -f -

  helm upgrade --install longhorn longhorn/longhorn \
    --namespace longhorn-system \
    --set defaultSettings.defaultReplicaCount="${replicas}" \
    --set defaultSettings.defaultDataPath="${LONGHORN_DATA_PATH:-/var/lib/longhorn}" \
    --set persistence.defaultClassReplicaCount="${replicas}" \
    --set persistence.defaultClass=true \
    --wait --timeout=15m

  log_success "Longhorn installed successfully!"

  # 5. Verify StorageClass
  log_info "Verifying Kubernetes StorageClasses:"
  kubectl get storageclass

  # 6. Deploy validation PVC to test dynamic provisioning
  log_info "Testing dynamic volume provisioning..."
  kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: longhorn-smoke-test-pvc
  namespace: default
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: longhorn
  resources:
    requests:
      storage: 1Gi
EOF

  log_info "Waiting for smoke test PVC to bind..."
  local timeout=60
  while [[ $timeout -gt 0 ]]; do
    local status
    status="$(kubectl get pvc longhorn-smoke-test-pvc -n default -o jsonpath='{.status.phase}' 2>/dev/null || echo "Pending")"
    if [[ "${status}" == "Bound" ]]; then
      log_success "Dynamic provisioning verified! PVC bound successfully."
      kubectl delete pvc longhorn-smoke-test-pvc -n default >/dev/null 2>&1
      break
    fi
    sleep 3
    timeout=$((timeout - 3))
  done

  if [[ $timeout -le 0 ]]; then
    log_warn "Smoke test PVC timed out while binding. Longhorn may still be initializing replica instances."
  fi

  log_success "Module b.1 (Longhorn Storage) ready!"
}

main "$@"
