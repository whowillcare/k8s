#!/usr/bin/env bash
# Generate TLS Secret for Instance 1
set -eo pipefail

DOMAIN="as-is.mgmt.local"
SECRET_NAME="instance1-as-is-tls"
NAMESPACE="default"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout "${TMP_DIR}/tls.key" \
  -out "${TMP_DIR}/tls.crt" \
  -subj "/CN=${DOMAIN}/O=Instance 1 As-Is Service" \
  -addext "subjectAltName=DNS:${DOMAIN}" 2>/dev/null

kubectl create secret tls "${SECRET_NAME}" \
  --namespace "${NAMESPACE}" \
  --cert="${TMP_DIR}/tls.crt" \
  --key="${TMP_DIR}/tls.key" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "[OK] Secret '${SECRET_NAME}' ready for '${DOMAIN}'."
