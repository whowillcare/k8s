#!/usr/bin/env bash
# ==============================================================================
# Module b.3: Dual-Zone Ingress Rules (F5 NGINX Policy CRDs: mTLS + IP Whitelist)
# Location: ./scripts/ingress/setup_zones.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "Usage: $(basename "$0")"
  echo "Configures Dual-Zone Ingress rules for Longhorn and Registry dashboards using F5 NGINX Policy CRDs (mTLS + IP Whitelist)."
  exit 0
fi

build_allow_yaml() {
  local csv="$1"
  IFS=',' read -ra cidrs <<< "${csv}"
  for cidr in "${cidrs[@]}"; do
    cidr="$(echo "${cidr}" | xargs)"
    [[ -n "${cidr}" ]] && echo "      - \"${cidr}\""
  done
}

main() {
  banner
  log_step "Step b.3: Configuring Dual-Zone Ingress Security Gateway (F5 NGINX)"

  load_nodes_config || true

  local whitelist="${MGMT_IP_WHITELIST:-192.168.0.0/16,10.0.0.0/8,127.0.0.1/32}"
  local mgmt_suffix="${MGMT_DOMAIN_SUFFIX:-.mgmt.local}"
  local ca_dir="${PROJECT_ROOT}/config/certs/ca"
  local ca_cert="${ca_dir}/management-ca.crt"
  local ca_key="${ca_dir}/management-ca.key"
  local server_cert="${ca_dir}/mgmt-server.crt"
  local server_key="${ca_dir}/mgmt-server.key"
  local allow_yaml
  allow_yaml="$(build_allow_yaml "${whitelist}")"

  # Generate wildcard server TLS cert signed by Management CA (required by F5 ingressMTLS policy)
  if [[ -f "${ca_cert}" && -f "${ca_key}" && ! -f "${server_cert}" ]]; then
    log_info "Generating Management Server TLS certificate for *${mgmt_suffix}..."
    openssl genrsa -out "${server_key}" 2048 2>/dev/null
    openssl req -new -key "${server_key}" \
      -subj "/CN=*${mgmt_suffix}/O=K8s Platform Management" \
      -out "${ca_dir}/mgmt-server.csr" 2>/dev/null
    openssl x509 -req -in "${ca_dir}/mgmt-server.csr" \
      -CA "${ca_cert}" -CAkey "${ca_key}" -CAcreateserial \
      -out "${server_cert}" -days 1825 -sha256 \
      -extfile <(printf "subjectAltName=DNS:*%s,DNS:longhorn%s,DNS:registry%s\n" "${mgmt_suffix}" "${mgmt_suffix}" "${mgmt_suffix}") 2>/dev/null
    chmod 600 "${server_key}"
    rm -f "${ca_dir}/mgmt-server.csr"
  fi

  # Sync Management CA & Server TLS secrets into target namespaces
  if [[ -f "${ca_cert}" ]]; then
    for ns in longhorn-system registry; do
      kubectl create secret generic management-ca-secret -n "${ns}" \
        --from-file=ca.crt="${ca_cert}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      if [[ -f "${server_cert}" && -f "${server_key}" ]]; then
        kubectl create secret tls mgmt-server-tls -n "${ns}" \
          --cert="${server_cert}" --key="${server_key}" \
          --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      fi
    done
  fi

  log_info "Deploying Private Zone F5 Policies & Ingresses for Longhorn and Registry..."
  log_info "  - Enforcement: Client mTLS Certificate Verification + IP Whitelist (${whitelist})"

  kubectl apply -f - <<EOF
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: longhorn-mgmt-ingress-acl
  namespace: longhorn-system
spec:
  accessControl:
    allow:
${allow_yaml}
---
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: longhorn-mgmt-ingress-mtls
  namespace: longhorn-system
spec:
  ingressMTLS:
    clientCertSecret: management-ca-secret
    verifyClient: "on"
    verifyDepth: 1
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: longhorn-mgmt-ingress
  namespace: longhorn-system
  annotations:
    nginx.org/policies: "longhorn-mgmt-ingress-acl,longhorn-mgmt-ingress-mtls"
    nginx.org/redirect-to-https: "true"
spec:
  ingressClassName: "nginx"
  tls:
  - hosts:
    - "longhorn${mgmt_suffix}"
    secretName: mgmt-server-tls
  rules:
  - host: "longhorn${mgmt_suffix}"
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: longhorn-frontend
            port:
              number: 80
---
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: registry-mgmt-ingress-acl
  namespace: registry
spec:
  accessControl:
    allow:
${allow_yaml}
---
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: registry-mgmt-ingress-mtls
  namespace: registry
spec:
  ingressMTLS:
    clientCertSecret: management-ca-secret
    verifyClient: "on"
    verifyDepth: 1
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: registry-mgmt-ingress
  namespace: registry
  annotations:
    nginx.org/policies: "registry-mgmt-ingress-acl,registry-mgmt-ingress-mtls"
    nginx.org/redirect-to-https: "true"
spec:
  ingressClassName: "nginx"
  tls:
  - hosts:
    - "registry${mgmt_suffix}"
    secretName: mgmt-server-tls
  rules:
  - host: "registry${mgmt_suffix}"
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: registry-service
            port:
              number: 80
EOF

  # Remove any legacy community ingress-nginx annotations if migrating existing Ingresses
  for pair in "longhorn-system/longhorn-mgmt-ingress" "registry/registry-mgmt-ingress"; do
    local ns="${pair%%/*}"
    local name="${pair##*/}"
    kubectl annotate ingress "${name}" -n "${ns}" \
      "nginx.ingress.kubernetes.io/auth-tls-secret-" \
      "nginx.ingress.kubernetes.io/auth-tls-verify-client-" \
      "nginx.ingress.kubernetes.io/auth-tls-verify-depth-" \
      "nginx.ingress.kubernetes.io/whitelist-source-range-" \
      "nginx.ingress.kubernetes.io/ssl-redirect-" \
      "kubernetes.io/ingress.class-" >/dev/null 2>&1 || true
  done

  log_success "Private Management Ingress Rules Deployed (F5 NGINX):"
  echo "  - Longhorn Dashboard : https://longhorn${mgmt_suffix} (mTLS + IP Whitelist: ${whitelist})"
  echo "  - Registry Web UI    : https://registry${mgmt_suffix} (mTLS + IP Whitelist: ${whitelist})"
  echo ""
  log_info "Public Web Ingresses can be deployed into any namespace without mTLS policies."
}

main "$@"
