#!/usr/bin/env bash
# ==============================================================================
# Module b.3: Automated ACME / Let's Encrypt TLS Certificate Issuance
# Location: ./scripts/ingress/setup_acme.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

EMAIL=""
TARGET="all"
STATUS_ONLY=false
CF_TOKEN=""

load_dns_config || true
EMAIL="${ACME_EMAIL:-}"
CF_TOKEN="${CF_API_TOKEN:-}"

show_usage() {
  cat << EOF
Usage: $(basename "$0") [options]

Configure Let's Encrypt ACME ClusterIssuers for automated TLS certificate management.

Options:
  -e, --email <email>        ACME registration and certificate expiration email (Required for deploy)
  --staging                  Deploy only Let's Encrypt Staging ClusterIssuer
  --prod                     Deploy only Let's Encrypt Production ClusterIssuer
  --all                      Deploy both Staging and Production ClusterIssuers (default)
  --dns-cf-token <token>     Deploy Cloudflare DNS-01 ClusterIssuer for wildcard (*.domain) certs
  --status                   Check current status of ClusterIssuers, Certificates, and ACME Challenges
  -h, --help                 Show this help message

Examples:
  $(basename "$0") --email ops@example.com
  $(basename "$0") --email ops@example.com --prod
  $(basename "$0") --email ops@example.com --dns-cf-token "my-cf-token"
  $(basename "$0") --status
EOF
}

check_cert_manager() {
  if ! kubectl get namespace cert-manager >/dev/null 2>&1; then
    log_error "cert-manager namespace not found. Please run './bin/k8s-ctl ingress deploy' first."
    exit 1
  fi
  local ready_pods
  ready_pods="$(kubectl get pods -n cert-manager --no-headers 2>/dev/null | grep -c "Running" || true)"
  if [[ "${ready_pods}" -eq 0 ]]; then
    log_warn "No running cert-manager pods found. Please ensure cert-manager is running."
  fi
}

show_status() {
  banner
  log_step "Cert-Manager & ACME Status Overview"

  echo -e "\n${BOLD}${CYAN}=== 1. Cluster Issuers ===${RESET}"
  kubectl get clusterissuers -o wide 2>/dev/null || echo "No ClusterIssuers found."

  echo -e "\n${BOLD}${CYAN}=== 2. Issued Certificates ===${RESET}"
  kubectl get certificates -A -o wide 2>/dev/null || echo "No Certificates found."

  echo -e "\n${BOLD}${CYAN}=== 3. In-flight ACME Orders & Challenges ===${RESET}"
  kubectl get orders,challenges -A 2>/dev/null || echo "No active Orders or Challenges."
  echo ""
}

apply_http01_issuers() {
  local email="$1"
  local mode="$2"

  if [[ "${mode}" == "staging" || "${mode}" == "all" ]]; then
    log_info "Applying 'letsencrypt-staging' ClusterIssuer (HTTP-01 Ingress-NGINX)..."
    cat <<EOF | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-staging
spec:
  acme:
    server: https://acme-staging-v02.api.letsencrypt.org/directory
    email: ${email}
    privateKeySecretRef:
      name: letsencrypt-staging-account-key
    solvers:
    - http01:
        ingress:
          class: nginx
EOF
    log_success "Applied ClusterIssuer: letsencrypt-staging"
  fi

  if [[ "${mode}" == "prod" || "${mode}" == "all" ]]; then
    log_info "Applying 'letsencrypt-prod' ClusterIssuer (HTTP-01 Ingress-NGINX)..."
    cat <<EOF | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${email}
    privateKeySecretRef:
      name: letsencrypt-prod-account-key
    solvers:
    - http01:
        ingress:
          class: nginx
EOF
    log_success "Applied ClusterIssuer: letsencrypt-prod"
  fi
}

apply_dns01_cf_issuer() {
  local email="$1"
  local token="$2"

  log_info "Creating Cloudflare API Token Secret in cert-manager namespace..."
  kubectl create secret generic cloudflare-api-token-secret \
    --namespace cert-manager \
    --from-literal=api-token="${token}" \
    --dry-run=client -o yaml | kubectl apply -f -

  log_info "Applying 'letsencrypt-dns-prod' ClusterIssuer (Cloudflare DNS-01)..."
  cat <<EOF | kubectl apply -f -
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-dns-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ${email}
    privateKeySecretRef:
      name: letsencrypt-dns-prod-account-key
    solvers:
    - dns01:
        cloudflare:
          apiTokenSecretRef:
            name: cloudflare-api-token-secret
            key: api-token
EOF
  log_success "Applied ClusterIssuer: letsencrypt-dns-prod (Cloudflare DNS-01)"
}

# Parse options
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e|--email)
      EMAIL="$2"
      shift 2
      ;;
    --staging)
      TARGET="staging"
      shift
      ;;
    --prod)
      TARGET="prod"
      shift
      ;;
    --all)
      TARGET="all"
      shift
      ;;
    --dns-cf-token)
      CF_TOKEN="$2"
      shift 2
      ;;
    --status)
      STATUS_ONLY=true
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

if [[ "${STATUS_ONLY}" == "true" ]]; then
  check_cert_manager
  show_status
  exit 0
fi

if [[ -z "${EMAIL}" ]]; then
  log_error "ACME registration email is required. Specify with -e or --email <email>"
  echo "Example: $(basename "$0") --email ops@example.com"
  exit 1
fi

check_cert_manager

banner
log_step "Deploying Let's Encrypt ACME ClusterIssuer(s) [Email: ${EMAIL}]"

apply_http01_issuers "${EMAIL}" "${TARGET}"

if [[ -n "${CF_TOKEN}" ]]; then
  apply_dns01_cf_issuer "${EMAIL}" "${CF_TOKEN}"
fi

echo ""
log_success "ACME ClusterIssuer configuration completed successfully!"
echo -e "\n${BOLD}${CYAN}How to use in your Ingress resources:${RESET}"
cat << 'EOF'
Add the following annotations to your Ingress metadata:

  metadata:
    annotations:
      cert-manager.io/cluster-issuer: "letsencrypt-prod"
      nginx.org/redirect-to-https: "true"
  spec:
    tls:
    - hosts:
      - yourdomain.com
      secretName: yourdomain-com-tls

cert-manager will automatically fulfill the challenge, generate the TLS secret,
and keep it renewed 30 days before expiration.
EOF
echo ""
