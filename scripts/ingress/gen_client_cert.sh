#!/usr/bin/env bash
# ==============================================================================
# Module b.3: Generate Authorized Client Certificates for Private mTLS Access
# Location: ./scripts/ingress/gen_client_cert.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

CA_DIR="${PROJECT_ROOT}/config/certs/ca"
CLIENT_DIR="${PROJECT_ROOT}/config/certs/clients"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "Usage: $(basename "$0") <client-name>"
  echo "Generates an authorized mTLS client certificate (.crt, .key, and browser .p12) for private management dashboards."
  exit 0
fi

CLIENT_NAME="${1:-admin}"

main() {
  log_step "Generating Authorized Client mTLS Certificate for '${CLIENT_NAME}'"

  if [[ ! -f "${CA_DIR}/management-ca.key" || ! -f "${CA_DIR}/management-ca.crt" ]]; then
    log_error "Management CA not found. Please run ./scripts/ingress/deploy_ingress.sh first."
    exit 1
  fi

  mkdir -p "${CLIENT_DIR}/${CLIENT_NAME}"
  local target_dir="${CLIENT_DIR}/${CLIENT_NAME}"

  # 1. Generate client private key
  openssl genrsa -out "${target_dir}/client.key" 2048 2>/dev/null

  # 2. Generate Certificate Signing Request (CSR)
  openssl req -new -key "${target_dir}/client.key" \
    -out "${target_dir}/client.csr" \
    -subj "/CN=${CLIENT_NAME}/O=Platform Administrators"

  # 3. Sign CSR with Management CA
  openssl x509 -req -in "${target_dir}/client.csr" \
    -CA "${CA_DIR}/management-ca.crt" \
    -CAkey "${CA_DIR}/management-ca.key" \
    -CAcreateserial \
    -out "${target_dir}/client.crt" \
    -days 365 -sha256 2>/dev/null

  # 4. Export PKCS#12 bundle (.p12) for browser import
  local p12_pass="${CLIENT_P12_PASSWORD:-$(openssl rand -base64 16 | tr -d '/+=')}"
  P12_PASS_TMP="${p12_pass}" openssl pkcs12 -export -clcerts \
    -in "${target_dir}/client.crt" \
    -inkey "${target_dir}/client.key" \
    -out "${target_dir}/client.p12" \
    -passout env:P12_PASS_TMP 2>/dev/null

  printf "%s\n" "${p12_pass}" > "${target_dir}/client.p12.pass"
  chmod 600 "${target_dir}/client.key" "${target_dir}/client.p12" "${target_dir}/client.p12.pass"

  rm -f "${target_dir}/client.csr"

  log_success "Client certificates successfully generated in: ./config/certs/clients/${CLIENT_NAME}/"
  echo ""
  echo "Generated files:"
  echo "  - Client Certificate : ./config/certs/clients/${CLIENT_NAME}/client.crt"
  echo "  - Client Private Key : ./config/certs/clients/${CLIENT_NAME}/client.key"
  echo "  - Browser P12 Bundle : ./config/certs/clients/${CLIENT_NAME}/client.p12 (Import password saved in ./config/certs/clients/${CLIENT_NAME}/client.p12.pass)"
  echo ""
  echo "Usage with curl:"
  echo "  curl --cert ./config/certs/clients/${CLIENT_NAME}/client.crt \\"
  echo "       --key  ./config/certs/clients/${CLIENT_NAME}/client.key \\"
  echo "       --cacert ./config/certs/ca/management-ca.crt \\"
  echo "       https://longhorn.mgmt.local"
}

main "$@"
