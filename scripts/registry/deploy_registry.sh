#!/usr/bin/env bash
# ==============================================================================
# Module b.2: Local Container Registry Deployment & Storage Persistence
# Location: ./scripts/registry/deploy_registry.sh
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
  log_step "Step b.2: Deploying Local Container Registry"

  load_nodes_config || true

  local reg_type="${REGISTRY_TYPE:-registry-v2}"
  local reg_host="${REGISTRY_HOST:-registry.local.cluster}"
  local reg_port="${REGISTRY_PORT:-5000}"

  log_info "Creating registry namespace..."
  kubectl create namespace registry --dry-run=client -o yaml | kubectl apply -f -

  if [[ "${reg_type}" == "harbor" ]]; then
    log_info "Deploying Harbor Registry via Helm..."
    helm repo add harbor https://helm.goharbor.io 2>/dev/null || true
    helm repo update harbor >/dev/null

    helm upgrade --install harbor harbor/harbor \
      --namespace registry \
      --set expose.type=clusterIP \
      --set persistence.defaultStorageClass=longhorn \
      --set externalURL="https://${reg_host}" \
      --wait --timeout=10m
    log_success "Harbor deployed successfully!"
  else
    log_info "Deploying Lightweight Registry v2 + Web UI with Longhorn persistence..."
    kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: registry-data-pvc
  namespace: registry
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: longhorn
  resources:
    requests:
      storage: 20Gi
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: local-registry
  namespace: registry
  labels:
    app: local-registry
spec:
  replicas: 1
  selector:
    matchLabels:
      app: local-registry
  template:
    metadata:
      labels:
        app: local-registry
    spec:
      containers:
      - name: registry
        image: registry:2
        ports:
        - containerPort: 5000
          name: registry-port
        env:
        - name: REGISTRY_STORAGE_DELETE_ENABLED
          value: "true"
        volumeMounts:
        - name: data
          mountPath: /var/lib/registry
      - name: registry-ui
        image: joxit/docker-registry-ui:main
        ports:
        - containerPort: 80
          name: ui-port
        env:
        - name: REGISTRY_URL
          value: "http://localhost:5000"
        - name: PULL_URL
          value: "${reg_host}:${reg_port}"
        - name: DELETE_IMAGES
          value: "true"
        - name: SHOW_CONTENT_DIGEST
          value: "true"
      volumes:
      - name: data
        persistentVolumeClaim:
          claimName: registry-data-pvc
---
apiVersion: v1
kind: Service
metadata:
  name: registry-service
  namespace: registry
spec:
  type: NodePort
  selector:
    app: local-registry
  ports:
  - name: registry
    port: 5000
    targetPort: 5000
    nodePort: 30500
  - name: ui
    port: 80
    targetPort: 80
EOF
    log_info "Waiting for registry rollout..."
    kubectl rollout status deployment/local-registry -n registry --timeout=180s
    log_success "Lightweight Registry v2 and Web UI deployed with Longhorn PVC!"
  fi

  log_success "Local Registry operational at service 'registry-service.registry.svc.cluster.local:5000'"
}

main "$@"
