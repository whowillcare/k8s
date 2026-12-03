#!/usr/bin/env bash
# Generate TLS Secret for Instance 2
set -eo pipefail

DOMAIN="local-build.mgmt.local"
SECRET_NAME="instance2-local-build-tls"
NAMESPACE="default"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout "${TMP_DIR}/tls.key" \
  -out "${TMP_DIR}/tls.crt" \
  -subj "/CN=${DOMAIN}/O=Instance 2 Local Build Service" \
  -addext "subjectAltName=DNS:${DOMAIN}" 2>/dev/null

kubectl create secret tls "${SECRET_NAME}" \
  --namespace "${NAMESPACE}" \
  --cert="${TMP_DIR}/tls.crt" \
  --key="${TMP_DIR}/tls.key" \
  --dry-run=client -o yaml | kubectl apply -f -

echo "[OK] Secret '${SECRET_NAME}' ready for '${DOMAIN}'."
