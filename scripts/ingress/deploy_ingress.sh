#!/usr/bin/env bash
# ==============================================================================
# Module b.3: F5 NGINX Ingress Controller & Security CA Setup
# Location: ./scripts/ingress/deploy_ingress.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

INGRESS_NAMESPACE="nginx-ingress"
INGRESS_RELEASE="nginx-ingress"
INGRESS_CHART="oci://ghcr.io/nginx/charts/nginx-ingress"
CHART_VERSION=""
IMAGE_REPO=""
IMAGE_TAG=""
SKIP_CERT_MANAGER=false

show_usage() {
  cat << EOF
Usage: $(basename "$0") [options]

Deploy or upgrade F5 NGINX Ingress Controller (oci://ghcr.io/nginx/charts/nginx-ingress),
Cert-Manager, and the internal Management CA for mTLS.

Options:
  --version <ver>       Pin a specific F5 NGINX Ingress Helm chart version (default: latest)
  --image-repo <repo>   Override controller image repository (e.g. nginx/nginx-ingress)
  --image-tag <tag>     Override controller image tag
  --skip-cert-manager   Skip Cert-Manager install/upgrade (faster controller-only upgrades)
  -h, --help            Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") --version 2.9.0
  $(basename "$0") --version 2.9.0 --skip-cert-manager
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      CHART_VERSION="$2"
      shift 2
      ;;
    --image-repo)
      IMAGE_REPO="$2"
      shift 2
      ;;
    --image-tag)
      IMAGE_TAG="$2"
      shift 2
      ;;
    --skip-cert-manager)
      SKIP_CERT_MANAGER=true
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

migrate_from_legacy_ingress_nginx() {
  if helm status ingress-nginx -n ingress-nginx >/dev/null 2>&1; then
    log_warn "Detected retired community 'ingress-nginx' release. Uninstalling before installing F5 NGINX Ingress Controller..."
    helm uninstall ingress-nginx -n ingress-nginx --wait || true
  fi

  # Remove legacy IngressClass/nginx if owned by k8s.io/ingress-nginx so F5 controller can claim it
  local existing_controller
  existing_controller="$(kubectl get ingressclass nginx -o jsonpath='{.spec.controller}' 2>/dev/null || true)"
  if [[ "${existing_controller}" == "k8s.io/ingress-nginx" ]]; then
    log_info "Removing legacy IngressClass 'nginx' (controller: k8s.io/ingress-nginx)..."
    kubectl delete ingressclass nginx --ignore-not-found=true
  fi
}

main() {
  banner
  log_step "Step b.3: Deploying F5 NGINX Ingress Controller & Cert-Manager"

  load_nodes_config || true

  # 0. Cleanly remove retired community ingress-nginx if present
  migrate_from_legacy_ingress_nginx

  # 1. Create Ingress & Cert-Manager Namespaces
  kubectl create namespace "${INGRESS_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
  kubectl create namespace cert-manager --dry-run=client -o yaml | kubectl apply -f -

  # 2. Deploy F5 NGINX Ingress Controller via OCI Helm Chart
  log_info "Installing/Upgrading F5 NGINX Ingress Controller (${INGRESS_CHART})..."
  local helm_args=(
    upgrade --install "${INGRESS_RELEASE}" "${INGRESS_CHART}"
    --namespace "${INGRESS_NAMESPACE}"
    --set controller.ingressClass.name="nginx"
    --set controller.ingressClass.create=true
    --set controller.ingressClass.setAsDefaultIngress=true
    --set controller.enableCustomResources=true
    --set controller.enableSnippets=true
    --set controller.service.type=LoadBalancer
    --set controller.podSecurityContext.appArmorProfile.type=Unconfined
    --set controller.securityContext.allowPrivilegeEscalation=false
    --set controller.securityContext.runAsNonRoot=true
    --set controller.securityContext.runAsUser=101
    --set "controller.securityContext.capabilities.drop[0]=ALL"
    --set "controller.securityContext.capabilities.add[0]=NET_BIND_SERVICE"
    --set "controller.securityContext.capabilities.add[1]=KILL"
    --wait --timeout=8m
  )

  if [[ -n "${CHART_VERSION}" ]]; then
    log_info "Pinning Helm chart version: ${CHART_VERSION}"
    helm_args+=(--version "${CHART_VERSION}")
  fi
  if [[ -n "${IMAGE_REPO}" ]]; then
    helm_args+=(--set "controller.image.repository=${IMAGE_REPO}")
  fi
  if [[ -n "${IMAGE_TAG}" ]]; then
    helm_args+=(--set "controller.image.tag=${IMAGE_TAG}")
  fi

  helm "${helm_args[@]}"

  log_success "F5 NGINX Ingress Controller deployed in namespace '${INGRESS_NAMESPACE}'!"

  # 3. Deploy Cert-Manager
  if [[ "${SKIP_CERT_MANAGER}" == "false" ]]; then
    log_info "Installing/Upgrading Cert-Manager for TLS automation..."
    helm repo add jetstack https://charts.jetstack.io 2>/dev/null || true
    helm repo update jetstack >/dev/null

    helm upgrade --install cert-manager jetstack/cert-manager \
      --namespace cert-manager \
      --set installCRDs=true \
      --wait --timeout=8m

    log_success "Cert-Manager deployed!"
  fi

  # 4. Generate Internal Management CA for mTLS client authorization
  local ca_dir="${PROJECT_ROOT}/config/certs/ca"
  mkdir -p "${ca_dir}"

  if [[ ! -f "${ca_dir}/management-ca.key" ]]; then
    log_info "Generating Management Root Certificate Authority (CA) for mTLS..."
    openssl req -x509 -sha256 -new -nodes \
      -keyout "${ca_dir}/management-ca.key" \
      -out "${ca_dir}/management-ca.crt" \
      -days 3650 \
      -subj "/CN=K8s Platform Management Root CA/O=K8s Platform"
    chmod 600 "${ca_dir}/management-ca.key"
    log_success "Created Management CA at ./config/certs/ca/"
  fi

  # Store Management CA in nginx-ingress namespace (Opaque secret with ca.crt key for F5 Policy ingressMTLS)
  log_info "Synchronizing Management CA to ${INGRESS_NAMESPACE} namespace..."
  kubectl delete secret management-ca-secret --namespace "${INGRESS_NAMESPACE}" --ignore-not-found=true >/dev/null
  kubectl create secret generic management-ca-secret \
    --namespace "${INGRESS_NAMESPACE}" \
    --from-file=ca.crt="${ca_dir}/management-ca.crt" \
    --dry-run=client -o yaml | kubectl apply -f -

  log_success "Management CA secret configured for mTLS enforcement."
}

main "$@"
