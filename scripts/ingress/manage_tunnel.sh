#!/usr/bin/env bash
# ==============================================================================
# Module b.3+: Cloudflare Tunnel & DNS Automation Engine
# Location: ./scripts/ingress/manage_tunnel.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

CF_API_BASE="https://api.cloudflare.com/client/v4"
ACTION="${1:-status}"
shift || true

ENV_FILE=""
TUNNEL_NAME=""
TUNNEL_NAMESPACE="cloudflared"
REPLICAS=2
ROUTE_PATH=""
NEW_PATH=""
HAS_NEW_PATH=false
TO_DNS=""
NEW_SERVICE=""
NEW_PORT=""
NEW_SCHEME=""
NO_TLS_VERIFY=false
TLS_OVERRIDE=""
AUTO_INIT=false
KEEP_DNS=false
KEEP_OLD_DNS=false
PURGE_DNS=false
POS_ARGS=()

show_usage() {
  cat << EOF
Usage: $(basename "$0") <action> [args] [options]

Manage remotely-managed Cloudflare Tunnels (cloudflared) and proxied DNS CNAME
records using credentials from ./config/dns.env (or --env-file).

Actions:
  init                                  Create/reuse Cloudflare Tunnel and deploy cloudflared
  expose <hostname> <service-url>       Route hostname to K8s service and upsert DNS CNAME
  modify <hostname> [options]           Update route (target service, port, path, TLS, or --to-dns)
  unexpose | remove <hostname>          Remove route from tunnel and delete its DNS CNAME
  list | status                         Show cloudflared pods, tunnel ID, and active routes
  check                                 Verify CF_API_TOKEN, account ID, and accessible zones (read-only)
  delete                                Tear down cloudflared in K8s and delete tunnel in Cloudflare

Options:
  --name <tunnel-name>                  Cloudflare Tunnel name (default: CF_TUNNEL_NAME or 'k8s-platform-tunnel')
  -n, --namespace <ns>                  Kubernetes namespace for cloudflared (default: 'cloudflared')
  --replicas <N>                        Number of cloudflared pod replicas (default: 2)
  --path <path>                         URL path prefix to match (expose/modify/unexpose)
  --new-path <path>                     New URL path prefix when running 'modify'
  --to-dns <new-hostname>               Rename exposed DNS hostname when running 'modify'
  --service <service-url>               New origin service URL when running 'modify'
  --port <port>                         Override origin service port when running 'modify'
  --scheme <http|https>                 Override origin scheme when running 'modify'
  --no-tls-verify                       Disable TLS verification for HTTPS origins
  --tls-verify                          Re-enable TLS verification when running 'modify'
  --auto-init                           Automatically run 'init' during 'expose' if not yet initialized
  --keep-dns                            Keep DNS CNAME record when running 'unexpose'
  --keep-old-dns                        Keep old DNS CNAME record when renaming with 'modify --to-dns'
  --purge-dns                           Delete all CNAME records pointing to tunnel during 'delete'
  --env-file <path>                     Custom env file (default: ./config/dns.env)
  -h, --help                            Show this help message

Examples:
  $(basename "$0") check
  $(basename "$0") init --name k8s-platform-tunnel
  $(basename "$0") expose app.example.com http://app-svc.default.svc.cluster.local:80 --auto-init
  $(basename "$0") modify app.example.com --to-dns v2.example.com --port 8080
  $(basename "$0") list
  $(basename "$0") unexpose v2.example.com
  $(basename "$0") delete --purge-dns
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name)
        TUNNEL_NAME="$2"
        shift 2
        ;;
      -n|--namespace)
        TUNNEL_NAMESPACE="$2"
        shift 2
        ;;
      --replicas)
        REPLICAS="$2"
        shift 2
        ;;
      --path)
        ROUTE_PATH="$2"
        shift 2
        ;;
      --new-path)
        NEW_PATH="$2"
        HAS_NEW_PATH=true
        shift 2
        ;;
      --to-dns)
        TO_DNS="$2"
        shift 2
        ;;
      --service)
        NEW_SERVICE="$2"
        shift 2
        ;;
      --port)
        NEW_PORT="$2"
        shift 2
        ;;
      --scheme)
        NEW_SCHEME="$2"
        shift 2
        ;;
      --no-tls-verify)
        NO_TLS_VERIFY=true
        TLS_OVERRIDE="true"
        shift
        ;;
      --tls-verify)
        NO_TLS_VERIFY=false
        TLS_OVERRIDE="false"
        shift
        ;;
      --auto-init)
        AUTO_INIT=true
        shift
        ;;
      --keep-dns)
        KEEP_DNS=true
        shift
        ;;
      --keep-old-dns)
        KEEP_OLD_DNS=true
        shift
        ;;
      --purge-dns)
        PURGE_DNS=true
        shift
        ;;
      --env-file)
        ENV_FILE="$2"
        shift 2
        ;;
      -h|--help)
        show_usage
        exit 0
        ;;
      *)
        POS_ARGS+=("$1")
        shift
        ;;
    esac
  done
}

require_cf_token() {
  if [[ -z "${CF_API_TOKEN:-}" || "${CF_API_TOKEN}" == "your-cloudflare-api-token" ]]; then
    log_error "CF_API_TOKEN is not configured."
    echo "Set CF_API_TOKEN in ${ENV_FILE:-${PROJECT_ROOT}/config/dns.env} (see ./config/dns.env.example)." >&2
    exit 1
  fi
}

# Execute Cloudflare API v4 call safely (passes Bearer token via curl stdin config, never ps/logs)
cf_api() {
  local method="$1"
  local endpoint="$2"
  local body="${3:-}"
  local resp

  if [[ -n "${body}" ]]; then
    resp="$(
      {
        printf 'header = "Authorization: Bearer %s"\n' "${CF_API_TOKEN}"
        printf 'header = "Content-Type: application/json"\n'
      } | curl -sS --fail-with-body -K - -X "${method}" "${CF_API_BASE}${endpoint}" --data-raw "${body}" 2>&1
    )" || {
      log_error "Cloudflare API request failed (${method} ${endpoint})."
      echo "${resp}" | jq -r '.errors[]? | "  [\(.code)] \(.message)"' 2>/dev/null || echo "${resp}" >&2
      return 1
    }
  else
    resp="$(
      {
        printf 'header = "Authorization: Bearer %s"\n' "${CF_API_TOKEN}"
        printf 'header = "Content-Type: application/json"\n'
      } | curl -sS --fail-with-body -K - -X "${method}" "${CF_API_BASE}${endpoint}" 2>&1
    )" || {
      log_error "Cloudflare API request failed (${method} ${endpoint})."
      echo "${resp}" | jq -r '.errors[]? | "  [\(.code)] \(.message)"' 2>/dev/null || echo "${resp}" >&2
      return 1
    }
  fi

  local ok
  ok="$(echo "${resp}" | jq -r '.success // false' 2>/dev/null || echo "false")"
  if [[ "${ok}" != "true" ]]; then
    log_error "Cloudflare API returned failure (${method} ${endpoint}):"
    echo "${resp}" | jq -r '.errors[]? | "  [\(.code)] \(.message)"' >&2 2>/dev/null || echo "${resp}" >&2
    return 1
  fi

  echo "${resp}"
}

# Discover Cloudflare Account ID from env, cluster ConfigMap, /zones, or /accounts
discover_account_id() {
  local hint_host="${1:-${CF_DOMAIN:-}}"

  if [[ -n "${CF_ACCOUNT_ID:-}" ]]; then
    echo "${CF_ACCOUNT_ID}"
    return 0
  fi

  if has_cmd kubectl; then
    local cm_acc
    cm_acc="$(kubectl get configmap cloudflared-state -n "${TUNNEL_NAMESPACE}" -o jsonpath='{.data.account_id}' 2>/dev/null || true)"
    if [[ -n "${cm_acc}" ]]; then
      echo "${cm_acc}"
      return 0
    fi
  fi

  local zones_resp acc_id=""
  zones_resp="$(cf_api GET "/zones?per_page=50" 2>/dev/null || true)"
  if [[ -n "${zones_resp}" ]]; then
    if [[ -n "${hint_host}" ]]; then
      acc_id="$(echo "${zones_resp}" | jq -r --arg h "${hint_host}" '
        [.result[] | .name as $zname | select($h == $zname or ($h | endswith("." + $zname)))]
        | sort_by(.name | length) | reverse | .[0].account.id // empty
      ')"
    fi
    if [[ -z "${acc_id}" ]]; then
      acc_id="$(echo "${zones_resp}" | jq -r '.result[0].account.id // empty')"
    fi
  fi

  if [[ -z "${acc_id}" ]]; then
    local accts_resp
    accts_resp="$(cf_api GET "/accounts?per_page=10" 2>/dev/null || true)"
    if [[ -n "${accts_resp}" ]]; then
      acc_id="$(echo "${accts_resp}" | jq -r '.result[0].id // empty')"
    fi
  fi

  if [[ -z "${acc_id}" ]]; then
    log_error "Could not auto-discover Cloudflare Account ID."
    echo "Ensure CF_API_TOKEN has Zone:Zone:Read or Account:Read permissions, or set CF_ACCOUNT_ID in ./config/dns.env." >&2
    return 1
  fi

  echo "${acc_id}"
}

# Discover Cloudflare Zone ID for a given FQDN (longest suffix match)
discover_zone_id() {
  local hostname="$1"
  if [[ -n "${CF_ZONE_ID:-}" ]]; then
    echo "${CF_ZONE_ID}"
    return 0
  fi

  local zones_resp zone_id
  zones_resp="$(cf_api GET "/zones?per_page=50")"
  zone_id="$(echo "${zones_resp}" | jq -r --arg h "${hostname}" '
    [.result[] | .name as $zname | select($h == $zname or ($h | endswith("." + $zname)))]
    | sort_by(.name | length) | reverse | .[0].id // empty
  ')"

  if [[ -z "${zone_id}" ]]; then
    log_error "No matching Cloudflare DNS zone found for hostname '${hostname}'."
    echo "Accessible zones in this account:" >&2
    echo "${zones_resp}" | jq -r '.result[] | "  - \(.name) (\(.id))"' >&2
    return 1
  fi

  echo "${zone_id}"
}

# Lookup existing tunnel ID by name; returns empty if not found
find_tunnel_id() {
  local account_id="$1"
  local tunnel_name="$2"
  local resp
  resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel?name=${tunnel_name}&is_deleted=false")"
  echo "${resp}" | jq -r '.result[0].id // empty'
}

# Resolve active tunnel_id + account_id from K8s state or Cloudflare API
resolve_active_tunnel() {
  local account_id="" tunnel_id=""
  if has_cmd kubectl; then
    account_id="$(kubectl get configmap cloudflared-state -n "${TUNNEL_NAMESPACE}" -o jsonpath='{.data.account_id}' 2>/dev/null || true)"
    tunnel_id="$(kubectl get configmap cloudflared-state -n "${TUNNEL_NAMESPACE}" -o jsonpath='{.data.tunnel_id}' 2>/dev/null || true)"
    if [[ -z "${TUNNEL_NAME}" ]]; then
      TUNNEL_NAME="$(kubectl get configmap cloudflared-state -n "${TUNNEL_NAMESPACE}" -o jsonpath='{.data.tunnel_name}' 2>/dev/null || true)"
    fi
  fi

  TUNNEL_NAME="${TUNNEL_NAME:-${CF_TUNNEL_NAME:-k8s-platform-tunnel}}"
  [[ -z "${account_id}" ]] && account_id="$(discover_account_id "${1:-}")"
  [[ -z "${tunnel_id}" ]] && tunnel_id="$(find_tunnel_id "${account_id}" "${TUNNEL_NAME}")"

  echo "${account_id}|${tunnel_id}"
}

deploy_cloudflared_k8s() {
  local account_id="$1"
  local tunnel_id="$2"
  local tunnel_name="$3"
  local tunnel_token="$4"

  assert_cmds kubectl

  kubectl create namespace "${TUNNEL_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  # Store connector token securely without echoing it
  kubectl create secret generic cloudflared-tunnel-token \
    --namespace "${TUNNEL_NAMESPACE}" \
    --from-literal=token="${tunnel_token}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: cloudflared-state
  namespace: ${TUNNEL_NAMESPACE}
data:
  account_id: "${account_id}"
  tunnel_id: "${tunnel_id}"
  tunnel_name: "${tunnel_name}"
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: cloudflared
  namespace: ${TUNNEL_NAMESPACE}
  labels:
    app: cloudflared
spec:
  replicas: ${REPLICAS}
  selector:
    matchLabels:
      app: cloudflared
  template:
    metadata:
      labels:
        app: cloudflared
    spec:
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
      - name: cloudflared
        image: cloudflare/cloudflared:latest
        imagePullPolicy: IfNotPresent
        args:
        - tunnel
        - --no-autoupdate
        - --metrics
        - 0.0.0.0:2000
        - run
        env:
        - name: TUNNEL_TOKEN
          valueFrom:
            secretKeyRef:
              name: cloudflared-tunnel-token
              key: token
        ports:
        - name: metrics
          containerPort: 2000
          protocol: TCP
        livenessProbe:
          httpGet:
            path: /ready
            port: 2000
          initialDelaySeconds: 10
          periodSeconds: 10
          failureThreshold: 3
        readinessProbe:
          httpGet:
            path: /ready
            port: 2000
          initialDelaySeconds: 5
          periodSeconds: 10
          failureThreshold: 3
        securityContext:
          allowPrivilegeEscalation: false
          runAsNonRoot: true
          runAsUser: 65532
          capabilities:
            drop:
            - ALL
        resources:
          requests:
            cpu: 50m
            memory: 64Mi
          limits:
            cpu: 500m
            memory: 256Mi
EOF

  log_info "Waiting for cloudflared deployment rollout in namespace '${TUNNEL_NAMESPACE}'..."
  kubectl rollout status deployment/cloudflared -n "${TUNNEL_NAMESPACE}" --timeout=120s
}

cmd_check() {
  require_cf_token
  banner
  log_step "Verifying Cloudflare API Credentials & Accessible Zones (Read-Only)"

  local verify_resp status
  verify_resp="$(cf_api GET "/user/tokens/verify" 2>/dev/null || true)"
  if [[ -n "${verify_resp}" ]]; then
    status="$(echo "${verify_resp}" | jq -r '.result.status // "unknown"')"
    log_success "Cloudflare API token verified (status: ${status})."
  fi

  local account_id
  account_id="$(discover_account_id)"
  log_info "Discovered Account ID: ${account_id}"

  local zones_resp
  zones_resp="$(cf_api GET "/zones?per_page=50")"
  echo -e "\n${BOLD}Accessible DNS Zones:${RESET}"
  echo "${zones_resp}" | jq -r '.result[] | "  - \(.name) (zone_id: \(.id), status: \(.status))"'

  local t_name="${TUNNEL_NAME:-${CF_TUNNEL_NAME:-k8s-platform-tunnel}}"
  local existing_tid
  existing_tid="$(find_tunnel_id "${account_id}" "${t_name}" || true)"
  if [[ -n "${existing_tid}" ]]; then
    log_info "Existing tunnel '${t_name}' found: ${existing_tid}"
  else
    log_info "Tunnel '${t_name}' does not exist yet (will be created on 'init')."
  fi
}

cmd_init() {
  require_cf_token
  assert_cmds kubectl jq curl
  banner
  log_step "Initializing Cloudflare Tunnel & cloudflared Connector"

  local t_name="${TUNNEL_NAME:-${CF_TUNNEL_NAME:-k8s-platform-tunnel}}"
  local account_id
  account_id="$(discover_account_id)"
  log_info "Cloudflare Account ID : ${account_id}"
  log_info "Target Tunnel Name    : ${t_name}"

  local tunnel_id tunnel_token
  tunnel_id="$(find_tunnel_id "${account_id}" "${t_name}")"

  if [[ -n "${tunnel_id}" ]]; then
    log_info "Reusing existing remotely-managed tunnel (ID: ${tunnel_id})"
    local tok_resp
    tok_resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/token")"
    tunnel_token="$(echo "${tok_resp}" | jq -r '.result')"
  else
    log_info "Creating new remotely-managed Cloudflare Tunnel '${t_name}'..."
    local create_body create_resp
    create_body="$(jq -nc --arg name "${t_name}" '{name: $name, config_src: "cloudflare"}')"
    create_resp="$(cf_api POST "/accounts/${account_id}/cfd_tunnel" "${create_body}")"
    tunnel_id="$(echo "${create_resp}" | jq -r '.result.id')"
    tunnel_token="$(echo "${create_resp}" | jq -r '.result.token')"
    log_success "Created Cloudflare Tunnel '${t_name}' (ID: ${tunnel_id})"
  fi

  if [[ -z "${tunnel_id}" || -z "${tunnel_token}" || "${tunnel_token}" == "null" ]]; then
    log_error "Failed to obtain Cloudflare Tunnel ID or connector token."
    exit 1
  fi

  # Ensure remote ingress configuration has at least the catch-all 404 rule
  local cfg_resp ingress_len
  cfg_resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations")"
  ingress_len="$(echo "${cfg_resp}" | jq -r '(.result.config.ingress // []) | length')"
  if [[ "${ingress_len}" -eq 0 ]]; then
    log_info "Initializing default tunnel ingress configuration (http_status:404 catch-all)..."
    cf_api PUT "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations" \
      '{"config":{"ingress":[{"service":"http_status:404"}]}}' >/dev/null
  fi

  deploy_cloudflared_k8s "${account_id}" "${tunnel_id}" "${t_name}" "${tunnel_token}"
  log_success "cloudflared is running in namespace '${TUNNEL_NAMESPACE}' (Tunnel ID: ${tunnel_id})."
}

# Upsert proxied Cloudflare DNS CNAME record -> <tunnel_id>.cfargotunnel.com
upsert_dns_cname() {
  local hostname="$1"
  local tunnel_id="$2"

  local zone_id cname_target dns_resp rec_count dns_payload
  zone_id="$(discover_zone_id "${hostname}")"
  cname_target="${tunnel_id}.cfargotunnel.com"
  dns_resp="$(cf_api GET "/zones/${zone_id}/dns_records?name=${hostname}")"
  rec_count="$(echo "${dns_resp}" | jq -r '.result | length')"

  dns_payload="$(jq -nc --arg name "${hostname}" --arg content "${cname_target}" \
    '{type: "CNAME", name: $name, content: $content, ttl: 1, proxied: true}')"

  if [[ "${rec_count}" -gt 0 ]]; then
    local rec_id rec_type
    rec_id="$(echo "${dns_resp}" | jq -r '.result[0].id')"
    rec_type="$(echo "${dns_resp}" | jq -r '.result[0].type')"
    if [[ "${rec_type}" != "CNAME" ]]; then
      log_error "Conflicting DNS record exists for '${hostname}' (type: ${rec_type}, id: ${rec_id}). Remove it in Cloudflare before binding a tunnel CNAME."
      exit 1
    fi
    cf_api PUT "/zones/${zone_id}/dns_records/${rec_id}" "${dns_payload}" >/dev/null
    log_success "Updated DNS CNAME: ${hostname} -> ${cname_target} (proxied)"
  else
    cf_api POST "/zones/${zone_id}/dns_records" "${dns_payload}" >/dev/null
    log_success "Created DNS CNAME: ${hostname} -> ${cname_target} (proxied)"
  fi
}

# Delete proxied Cloudflare DNS CNAME record pointing to <tunnel_id>.cfargotunnel.com
delete_dns_cname() {
  local hostname="$1"
  local tunnel_id="$2"

  local zone_id cname_target dns_resp rec_ids
  zone_id="$(discover_zone_id "${hostname}" 2>/dev/null || true)"
  cname_target="${tunnel_id}.cfargotunnel.com"
  if [[ -n "${zone_id}" ]]; then
    dns_resp="$(cf_api GET "/zones/${zone_id}/dns_records?name=${hostname}&type=CNAME")"
    rec_ids="$(echo "${dns_resp}" | jq -r --arg tgt "${cname_target}" '.result[] | select(.content == $tgt) | .id')"
    for rid in ${rec_ids}; do
      cf_api DELETE "/zones/${zone_id}/dns_records/${rid}" >/dev/null
      log_success "Deleted DNS CNAME record for '${hostname}' (id: ${rid})."
    done
  fi
}

cmd_expose() {
  require_cf_token
  assert_cmds kubectl jq curl

  local hostname="${POS_ARGS[0]:-}"
  local service_url="${POS_ARGS[1]:-}"
  if [[ -z "${hostname}" || -z "${service_url}" ]]; then
    log_error "Usage: $(basename "$0") expose <hostname> <service-url> [--path <path>] [--no-tls-verify] [--auto-init]"
    exit 1
  fi

  banner
  log_step "Exposing Internal Service via Cloudflare Tunnel & DNS"
  log_info "Public Hostname : ${hostname}${ROUTE_PATH:+${ROUTE_PATH}}"
  log_info "Internal Origin : ${service_url}"

  local resolved account_id tunnel_id
  resolved="$(resolve_active_tunnel "${hostname}")"
  account_id="${resolved%%|*}"
  tunnel_id="${resolved##*|}"

  local deploy_exists=true
  kubectl get deployment cloudflared -n "${TUNNEL_NAMESPACE}" >/dev/null 2>&1 || deploy_exists=false

  if [[ -z "${tunnel_id}" || "${deploy_exists}" == "false" ]]; then
    if [[ "${AUTO_INIT}" == "true" ]]; then
      cmd_init
      resolved="$(resolve_active_tunnel "${hostname}")"
      account_id="${resolved%%|*}"
      tunnel_id="${resolved##*|}"
    else
      log_error "Tunnel or cloudflared deployment is not initialized. Run '$(basename "$0") init' first or pass --auto-init."
      exit 1
    fi
  fi

  # 1. Fetch & update remote tunnel ingress configuration
  local cfg_resp updated_cfg
  cfg_resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations")"
  updated_cfg="$(echo "${cfg_resp}" | jq -c \
    --arg host "${hostname}" \
    --arg svc "${service_url}" \
    --arg path "${ROUTE_PATH}" \
    --argjson notls "${NO_TLS_VERIFY}" '
    (.result.config // {}) as $base |
    ($base.ingress // []) as $all |
    [$all[] | select((.hostname // "") != "" or (.path // "") != "")] as $regular |
    [$all[] | select((.hostname // "") == "" and (.path // "") == "")] as $catchall |
    [$regular[] | select(((.hostname // "") == $host and (.path // "") == $path) | not)] as $filtered |
    ({hostname: $host, service: $svc}
      + (if $path != "" then {path: $path} else {} end)
      + (if $notls then {originRequest: {noTLSVerify: true}} else {} end)) as $new_rule |
    (if ($catchall | length) > 0 then $catchall else [{service: "http_status:404"}] end) as $tail |
    {config: ($base + {ingress: ($filtered + [$new_rule] + $tail)})}
  ')"

  cf_api PUT "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations" "${updated_cfg}" >/dev/null
  log_success "Updated Cloudflare Tunnel ingress routing for '${hostname}'."

  # 2. Upsert proxied Cloudflare DNS CNAME record -> <tunnel_id>.cfargotunnel.com
  upsert_dns_cname "${hostname}" "${tunnel_id}"

  echo ""
  log_success "Public endpoint ready: https://${hostname}${ROUTE_PATH}"
}

cmd_modify() {
  require_cf_token
  assert_cmds jq curl python3

  local hostname="${POS_ARGS[0]:-}"
  if [[ -z "${hostname}" ]]; then
    log_error "Usage: $(basename "$0") modify <hostname> [--to-dns <new-host>] [--service <url>] [--port <port>] [--scheme <http|https>] [--new-path <path>]"
    exit 1
  fi

  banner
  log_step "Modifying Cloudflare Tunnel Route & DNS for '${hostname}'"

  local resolved account_id tunnel_id
  resolved="$(resolve_active_tunnel "${TO_DNS:-${hostname}}")"
  account_id="${resolved%%|*}"
  tunnel_id="${resolved##*|}"

  if [[ -z "${tunnel_id}" ]]; then
    log_error "No active tunnel found for '${TUNNEL_NAME}'. Run '$(basename "$0") init' first."
    exit 1
  fi

  local cfg_resp existing_rule
  cfg_resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations")"
  existing_rule="$(echo "${cfg_resp}" | jq -c --arg host "${hostname}" --arg path "${ROUTE_PATH}" '
    [(.result.config.ingress // [])[] | select((.hostname // "") == $host and (.path // "") == $path)] | .[0] // empty
  ')"

  if [[ -z "${existing_rule}" ]]; then
    log_error "No tunnel route found matching '${hostname}${ROUTE_PATH}'."
    echo "Currently exposed routes:" >&2
    echo "${cfg_resp}" | jq -r '(.result.config.ingress // [])[] | select(.hostname != null) | "  - \(.hostname)\(.path // "") -> \(.service)"' >&2
    exit 1
  fi

  local cur_service cur_path cur_no_tls
  cur_service="$(echo "${existing_rule}" | jq -r '.service')"
  cur_path="$(echo "${existing_rule}" | jq -r '.path // ""')"
  cur_no_tls="$(echo "${existing_rule}" | jq -r '.originRequest.noTLSVerify // false')"

  local target_host="${TO_DNS:-${hostname}}"
  local target_service="${NEW_SERVICE:-${cur_service}}"
  if [[ -z "${NEW_SERVICE}" && ( -n "${NEW_PORT}" || -n "${NEW_SCHEME}" ) ]]; then
    target_service="$(python3 -c '
import sys
from urllib.parse import urlparse, urlunparse
u = urlparse(sys.argv[1])
scheme = sys.argv[2] or u.scheme or "http"
port = sys.argv[3]
host = u.hostname or ""
if ":" in host and not host.startswith("["):
    host = f"[{host}]"
netloc = f"{host}:{port}" if port else (f"{host}:{u.port}" if u.port else host)
print(urlunparse((scheme, netloc, u.path, u.params, u.query, u.fragment)))
' "${cur_service}" "${NEW_SCHEME}" "${NEW_PORT}")"
  fi

  local target_path="${cur_path}"
  [[ "${HAS_NEW_PATH}" == "true" ]] && target_path="${NEW_PATH}"

  local target_no_tls="${cur_no_tls}"
  [[ -n "${TLS_OVERRIDE}" ]] && target_no_tls="${TLS_OVERRIDE}"

  log_info "Target Hostname : ${target_host}${target_path}"
  log_info "Target Origin   : ${target_service} (noTLSVerify=${target_no_tls})"

  local updated_cfg
  updated_cfg="$(echo "${cfg_resp}" | jq -c \
    --arg old_host "${hostname}" \
    --arg old_path "${ROUTE_PATH}" \
    --arg new_host "${target_host}" \
    --arg new_svc "${target_service}" \
    --arg new_path "${target_path}" \
    --argjson notls "${target_no_tls}" '
    (.result.config // {}) as $base |
    ($base.ingress // []) as $all |
    [$all[] | select((.hostname // "") != "" or (.path // "") != "")] as $regular |
    [$all[] | select((.hostname // "") == "" and (.path // "") == "")] as $catchall |
    [$regular[] | select(
      (((.hostname // "") == $old_host and (.path // "") == $old_path) or
       ((.hostname // "") == $new_host and (.path // "") == $new_path)) | not
    )] as $filtered |
    ({hostname: $new_host, service: $new_svc}
      + (if $new_path != "" then {path: $new_path} else {} end)
      + (if $notls then {originRequest: {noTLSVerify: true}} else {} end)) as $new_rule |
    (if ($catchall | length) > 0 then $catchall else [{service: "http_status:404"}] end) as $tail |
    {config: ($base + {ingress: ($filtered + [$new_rule] + $tail)})}
  ')"

  cf_api PUT "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations" "${updated_cfg}" >/dev/null
  log_success "Updated Cloudflare Tunnel route: ${target_host}${target_path} -> ${target_service}"

  upsert_dns_cname "${target_host}" "${tunnel_id}"

  if [[ "${target_host}" != "${hostname}" && "${KEEP_OLD_DNS}" == "false" ]]; then
    delete_dns_cname "${hostname}" "${tunnel_id}"
  fi

  echo ""
  log_success "Modified endpoint ready: https://${target_host}${target_path}"
}

cmd_unexpose() {
  require_cf_token
  assert_cmds jq curl

  local hostname="${POS_ARGS[0]:-}"
  if [[ -z "${hostname}" ]]; then
    log_error "Usage: $(basename "$0") unexpose <hostname> [--path <path>] [--keep-dns]"
    exit 1
  fi

  banner
  log_step "Removing Cloudflare Tunnel Route & DNS Entry for '${hostname}'"

  local resolved account_id tunnel_id
  resolved="$(resolve_active_tunnel "${hostname}")"
  account_id="${resolved%%|*}"
  tunnel_id="${resolved##*|}"

  if [[ -z "${tunnel_id}" ]]; then
    log_warn "No active tunnel found for '${TUNNEL_NAME}'. Nothing to unexpose."
    exit 0
  fi

  local cfg_resp updated_cfg
  cfg_resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations")"
  updated_cfg="$(echo "${cfg_resp}" | jq -c \
    --arg host "${hostname}" \
    --arg path "${ROUTE_PATH}" '
    (.result.config // {}) as $base |
    ($base.ingress // []) as $all |
    [$all[] | select((.hostname // "") != "" or (.path // "") != "")] as $regular |
    [$all[] | select((.hostname // "") == "" and (.path // "") == "")] as $catchall |
    [$regular[] | select(((.hostname // "") == $host and (.path // "") == $path) | not)] as $filtered |
    (if ($catchall | length) > 0 then $catchall else [{service: "http_status:404"}] end) as $tail |
    {config: ($base + {ingress: ($filtered + $tail)})}
  ')"

  cf_api PUT "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations" "${updated_cfg}" >/dev/null
  log_success "Removed tunnel ingress route for '${hostname}'."

  if [[ "${KEEP_DNS}" == "false" ]]; then
    delete_dns_cname "${hostname}" "${tunnel_id}"
  fi
}

cmd_list() {
  require_cf_token
  assert_cmds jq curl
  banner
  log_step "Cloudflare Tunnel & Connector Status"

  if has_cmd kubectl; then
    echo -e "${BOLD}${CYAN}=== 1. Kubernetes cloudflared Pods (${TUNNEL_NAMESPACE}) ===${RESET}"
    kubectl get pods -n "${TUNNEL_NAMESPACE}" -o wide 2>/dev/null || echo "No pods in namespace ${TUNNEL_NAMESPACE}."
    echo ""
  fi

  local resolved account_id tunnel_id
  resolved="$(resolve_active_tunnel)"
  account_id="${resolved%%|*}"
  tunnel_id="${resolved##*|}"

  echo -e "${BOLD}${CYAN}=== 2. Cloudflare Remote Tunnel Configuration ===${RESET}"
  if [[ -z "${tunnel_id}" ]]; then
    log_warn "Tunnel '${TUNNEL_NAME}' not found in account ${account_id}."
    return 0
  fi

  echo -e "${BOLD}Tunnel Name :${RESET} ${TUNNEL_NAME}"
  echo -e "${BOLD}Tunnel ID   :${RESET} ${tunnel_id}"
  echo -e "${BOLD}Account ID  :${RESET} ${account_id}"
  echo -e "${BOLD}CNAME Target:${RESET} ${tunnel_id}.cfargotunnel.com"
  echo ""

  local cfg_resp
  cfg_resp="$(cf_api GET "/accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations")"
  printf "%-38s %-14s %s\n" "HOSTNAME" "PATH" "ORIGIN SERVICE"
  printf "%-38s %-14s %s\n" "--------" "----" "--------------"
  echo "${cfg_resp}" | jq -r '
    (.result.config.ingress // [])[] |
    "\(.hostname // "(catch-all)")\t\(.path // "/")\t\(.service)"
  ' | while IFS=$'\t' read -r h p s; do
    printf "%-38s %-14s %s\n" "${h}" "${p}" "${s}"
  done
  echo ""
}

cmd_delete() {
  require_cf_token
  assert_cmds kubectl jq curl
  banner
  log_step "Deleting Cloudflare Tunnel & Removing cloudflared Connector"

  local resolved account_id tunnel_id
  resolved="$(resolve_active_tunnel)"
  account_id="${resolved%%|*}"
  tunnel_id="${resolved##*|}"

  if [[ "${PURGE_DNS}" == "true" && -n "${tunnel_id}" ]]; then
    local cname_target="${tunnel_id}.cfargotunnel.com"
    local zones_resp zone_ids
    zones_resp="$(cf_api GET "/zones?per_page=50" 2>/dev/null || true)"
    zone_ids="$(echo "${zones_resp}" | jq -r '.result[].id // empty' 2>/dev/null || true)"
    for zid in ${zone_ids}; do
      local recs
      recs="$(cf_api GET "/zones/${zid}/dns_records?type=CNAME&content=${cname_target}" 2>/dev/null || true)"
      for rid in $(echo "${recs}" | jq -r '.result[].id // empty' 2>/dev/null || true); do
        cf_api DELETE "/zones/${zid}/dns_records/${rid}" >/dev/null || true
        log_info "Purged CNAME record ${rid} pointing to ${cname_target}"
      done
    done
  fi

  log_info "Removing Kubernetes resources in namespace '${TUNNEL_NAMESPACE}'..."
  kubectl delete deployment cloudflared -n "${TUNNEL_NAMESPACE}" --ignore-not-found=true >/dev/null
  kubectl delete configmap cloudflared-state -n "${TUNNEL_NAMESPACE}" --ignore-not-found=true >/dev/null
  kubectl delete secret cloudflared-tunnel-token -n "${TUNNEL_NAMESPACE}" --ignore-not-found=true >/dev/null

  if [[ -n "${tunnel_id}" ]]; then
    log_info "Deleting Cloudflare Tunnel '${TUNNEL_NAME}' (ID: ${tunnel_id})..."
    cf_api DELETE "/accounts/${account_id}/cfd_tunnel/${tunnel_id}?cascade=true" >/dev/null
    log_success "Deleted Cloudflare Tunnel '${TUNNEL_NAME}'."
  else
    log_warn "No Cloudflare Tunnel '${TUNNEL_NAME}' found to delete."
  fi
}

main() {
  parse_args "$@"
  load_nodes_config || true
  load_dns_config "${ENV_FILE}" || true

  case "${ACTION}" in
    init)
      cmd_init
      ;;
    expose)
      cmd_expose
      ;;
    modify|update)
      cmd_modify
      ;;
    unexpose|remove|rm|del)
      cmd_unexpose
      ;;
    list|status)
      cmd_list
      ;;
    check)
      cmd_check
      ;;
    delete)
      cmd_delete
      ;;
    -h|--help)
      show_usage
      exit 0
      ;;
    *)
      log_error "Unknown tunnel action: ${ACTION}"
      show_usage
      exit 1
      ;;
  esac
}

main "$@"
