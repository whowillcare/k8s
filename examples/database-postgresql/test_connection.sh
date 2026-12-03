#!/usr/bin/env bash
# ==============================================================================
# PostgreSQL Connection & Storage Verification Script
# Tests database health, executes queries against the Longhorn persistent volume,
# and verifies read/write integrity on Kubernetes.
# ==============================================================================
set -euo pipefail

NAMESPACE="${1:-default}"

# ANSI Colors
CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

log_step()    { echo -e "\n${CYAN}==>${NC} $1"; }
log_success() { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

echo -e "${CYAN}"
echo "  ____           _                        ____  ____  "
echo " |  _ \ ___  ___| |_ __ _ _ __ ___  ___ |  _ \| __ ) "
echo " | |_) / _ \/ __| __/ _\` | '__/ _ \/ __|| | | |  _ \ "
echo " |  __/ (_) \__ \ || (_| | | |  __/\__ \| |_| | |_) |"
echo " |_|   \___/|___/\__\__, |_|  \___||___/|____/|____/ "
echo "                    |___/                             "
echo " PostgreSQL Cluster Verification Suite"
echo -e "${NC}"

log_step "Locating PostgreSQL Pod in namespace [${NAMESPACE}]..."
POD_NAME="$(kubectl get pods -n "${NAMESPACE}" -l app=postgresql -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"

if [[ -z "${POD_NAME}" ]]; then
  log_error "No active PostgreSQL pod found in namespace: ${NAMESPACE}"
  echo "Ensure the database is deployed with: ./bin/k8s-ctl deploy ./examples/database-postgresql"
  exit 1
fi

NODE_NAME="$(kubectl get pod "${POD_NAME}" -n "${NAMESPACE}" -o jsonpath='{.spec.nodeName}')"
STATUS="$(kubectl get pod "${POD_NAME}" -n "${NAMESPACE}" -o jsonpath='{.status.phase}')"
PVC_NAME="$(kubectl get pod "${POD_NAME}" -n "${NAMESPACE}" -o jsonpath='{.spec.volumes[?(@.name=="data")].persistentVolumeClaim.claimName}')"

log_success "Discovered Pod: ${POD_NAME} (Node: ${NODE_NAME}, Status: ${STATUS})"
log_success "Bound PersistentVolumeClaim: ${PVC_NAME}"

log_step "Checking Database Readiness via pg_isready..."
kubectl exec -n "${NAMESPACE}" "${POD_NAME}" -c postgresql -- \
  sh -c 'pg_isready -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -h 127.0.0.1'
log_success "PostgreSQL server is accepting connections!"

log_step "Querying Seeded Tables (Initialized via ConfigMap)..."
echo -e "${YELLOW}--- Table: cluster_nodes ---${NC}"
kubectl exec -n "${NAMESPACE}" "${POD_NAME}" -c postgresql -- \
  sh -c 'psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -c "SELECT id, hostname, role, ip_address, status, created_at FROM cluster_nodes ORDER BY id ASC;"'

log_step "Testing Storage Persistence: Writing new transaction..."
TIMESTAMP="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
TEST_SERVICE="test-verifier-${RANDOM}"

kubectl exec -n "${NAMESPACE}" "${POD_NAME}" -c postgresql -- \
  sh -c "psql -U \"\${POSTGRES_USER}\" -d \"\${POSTGRES_DB}\" -c \"INSERT INTO application_events (service_name, event_type, payload) VALUES ('${TEST_SERVICE}', 'STORAGE_HEALTH_CHECK', '{\\\"timestamp\\\": \\\"${TIMESTAMP}\\\", \\\"persisted_on\\\": \\\"longhorn-pvc\\\"}'::jsonb);\"" >/dev/null

log_success "Inserted test record into application_events table."

log_step "Verifying Written Record from Longhorn Block Storage..."
echo -e "${YELLOW}--- Table: application_events (Latest 5 records) ---${NC}"
kubectl exec -n "${NAMESPACE}" "${POD_NAME}" -c postgresql -- \
  sh -c 'psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -c "SELECT event_id, service_name, event_type, payload, recorded_at FROM application_events ORDER BY event_id DESC LIMIT 5;"'

echo ""
log_success "PostgreSQL connection, ConfigMap schema init, and Longhorn storage verification PASSED!"
