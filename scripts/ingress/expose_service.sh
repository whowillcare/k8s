#!/usr/bin/env bash
# ==============================================================================
# Simple Running Service -> DNS Exposure Wrapper (Cloudflare Tunnel)
# Location: ./scripts/ingress/expose_service.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

SUBCMD=""
SVC_NAMESPACE="default"
PORT_ARG=""
SCHEME_ARG=""
ROUTE_PATH=""
NEW_PATH=""
HAS_NEW_PATH=false
TO_DNS=""
SVC_ARG=""
TLS_MODE=""
KEEP_DNS=false
KEEP_OLD_DNS=false
TUNNEL_NAME=""
TUNNEL_NAMESPACE=""
ENV_FILE=""
DRY_RUN=false
POS_ARGS=()

show_usage() {
  cat << EOF
Usage:
  $(basename "$0") <service> <dns> [options]          Expose a running K8s Service to DNS
  $(basename "$0") add <service> <dns> [options]      Expose a running K8s Service to DNS
  $(basename "$0") modify <dns> [options]             Modify target service, port, path, or rename DNS
  $(basename "$0") remove <dns> [options]             Remove tunnel route and Cloudflare DNS CNAME
  $(basename "$0") list                               List active exposed services and DNS routes

Service Formats:
  <service-name>          Uses '-n <namespace>' (default: 'default')
  <namespace>/<service>   Namespace-qualified service shorthand
  http(s)://...           Explicit origin URL

Options:
  -n, --namespace <ns>    Kubernetes namespace of the target Service (default: 'default')
  -p, --port <port|name>  Service port number or named port (auto-detected if omitted)
  --service <svc>         New target K8s Service (or URL) for 'modify'
  --to-dns <new-dns>      Rename the exposed DNS hostname during 'modify'
  --path <path>           URL path prefix to bind or match (optional)
  --new-path <path>       New URL path prefix during 'modify'
  --http | --https        Force origin scheme (auto: https on port 443, else http)
  --no-tls-verify         Disable origin TLS verification (default for internal https)
  --tls-verify            Enforce origin TLS verification
  --keep-dns              Keep DNS CNAME record on 'remove'
  --keep-old-dns          Keep previous DNS CNAME record on 'modify --to-dns'
  --tunnel <name>         Cloudflare Tunnel name (default from ./config/dns.env)
  --tunnel-ns <ns>        Kubernetes namespace for cloudflared (default: 'cloudflared')
  --env-file <path>       Custom env file (default: ./config/dns.env)
  --dry-run               Resolve service/DNS changes and preview without mutating Cloudflare
  -h, --help              Show this help message

Examples:
  $(basename "$0") longhorn-frontend longhorn.example.com -n longhorn-system
  $(basename "$0") registry/registry-service reg.example.com
  $(basename "$0") modify reg.example.com --to-dns registry.example.com --port 5000
  $(basename "$0") remove registry.example.com
  $(basename "$0") list
EOF
}

parse_args() {
  if [[ $# -eq 0 ]]; then
    show_usage
    exit 0
  fi

  case "$1" in
    add|modify|update|remove|rm|del|delete|unexpose|list|ls|status)
      SUBCMD="$1"
      shift
      ;;
    -h|--help)
      show_usage
      exit 0
      ;;
    *)
      SUBCMD="add"
      ;;
  esac

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--namespace)
        SVC_NAMESPACE="$2"
        shift 2
        ;;
      -p|--port)
        PORT_ARG="$2"
        shift 2
        ;;
      --service)
        SVC_ARG="$2"
        shift 2
        ;;
      --to-dns)
        TO_DNS="$2"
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
      --http)
        SCHEME_ARG="http"
        shift
        ;;
      --https)
        SCHEME_ARG="https"
        shift
        ;;
      --no-tls-verify)
        TLS_MODE="no-tls-verify"
        shift
        ;;
      --tls-verify)
        TLS_MODE="tls-verify"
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
      --tunnel)
        TUNNEL_NAME="$2"
        shift 2
        ;;
      --tunnel-ns)
        TUNNEL_NAMESPACE="$2"
        shift 2
        ;;
      --env-file)
        ENV_FILE="$2"
        shift 2
        ;;
      --dry-run)
        DRY_RUN=true
        shift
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

# Resolve <svc>, <ns/svc>, or URL into an internal cluster origin URL (and auto-set TLS_MODE for https)
resolve_k8s_service_url() {
  local svc_input="$1"
  local ns="${SVC_NAMESPACE}"

  if [[ "${svc_input}" =~ ^https?:// ]]; then
    echo "${svc_input}"
    return 0
  fi

  assert_cmds kubectl jq

  local svc_name="${svc_input}"
  if [[ "${svc_input}" == */* ]]; then
    ns="${svc_input%%/*}"
    svc_name="${svc_input#*/}"
  fi

  local svc_json
  if ! svc_json="$(kubectl get svc "${svc_name}" -n "${ns}" -o json 2>/dev/null)"; then
    log_error "Kubernetes Service '${svc_name}' not found in namespace '${ns}'."
    echo "Available services in namespace '${ns}':" >&2
    kubectl get svc -n "${ns}" --no-headers 2>/dev/null | awk '{print "  - " $1 " (ports: " $5 ")"}' >&2 || true
    return 1
  fi

  local port_count resolved_port
  port_count="$(echo "${svc_json}" | jq -r '.spec.ports | length')"
  if [[ "${port_count}" -eq 0 ]]; then
    log_error "Service '${ns}/${svc_name}' exposes no ports."
    return 1
  fi

  if [[ -z "${PORT_ARG}" ]]; then
    resolved_port="$(echo "${svc_json}" | jq -r '.spec.ports[0].port')"
    if [[ "${port_count}" -gt 1 ]]; then
      local all_ports
      all_ports="$(echo "${svc_json}" | jq -r '[.spec.ports[] | "\(.port)\(if .name then "/\(.name)" else "" end)"] | join(", ")')"
      log_info "Service '${ns}/${svc_name}' has multiple ports (${all_ports}); selected port ${resolved_port} (override with --port)."
    fi
  elif [[ "${PORT_ARG}" =~ ^[0-9]+$ ]]; then
    resolved_port="${PORT_ARG}"
  else
    resolved_port="$(echo "${svc_json}" | jq -r --arg pname "${PORT_ARG}" '.spec.ports[] | select(.name == $pname) | .port' | head -n 1)"
    if [[ -z "${resolved_port}" ]]; then
      log_error "Named port '${PORT_ARG}' not found on Service '${ns}/${svc_name}'."
      echo "Available ports: $(echo "${svc_json}" | jq -r '[.spec.ports[] | "\(.port)/\(.name // "unnamed")"] | join(", ")')" >&2
      return 1
    fi
  fi

  local scheme="${SCHEME_ARG}"
  if [[ -z "${scheme}" ]]; then
    if [[ "${resolved_port}" == "443" ]]; then
      scheme="https"
    else
      scheme="http"
    fi
  fi

  echo "${scheme}://${svc_name}.${ns}.svc.cluster.local:${resolved_port}"
}

build_tunnel_common_opts() {
  TUNNEL_OPTS=()
  if [[ -n "${TUNNEL_NAME}" ]]; then TUNNEL_OPTS+=(--name "${TUNNEL_NAME}"); fi
  if [[ -n "${TUNNEL_NAMESPACE}" ]]; then TUNNEL_OPTS+=(--namespace "${TUNNEL_NAMESPACE}"); fi
  if [[ -n "${ENV_FILE}" ]]; then TUNNEL_OPTS+=(--env-file "${ENV_FILE}"); fi
}

main() {
  parse_args "$@"
  build_tunnel_common_opts

  case "${SUBCMD}" in
    add)
      local svc_target="${POS_ARGS[0]:-}"
      local dns_host="${POS_ARGS[1]:-}"
      if [[ -z "${svc_target}" || -z "${dns_host}" ]]; then
        log_error "Usage: $(basename "$0") <service> <dns> [-n <namespace>] [--port <port>] [--dry-run]"
        exit 1
      fi

      local origin_url
      origin_url="$(resolve_k8s_service_url "${svc_target}")"
      if [[ "${origin_url}" == https://* && -z "${TLS_MODE}" ]]; then
        TLS_MODE="no-tls-verify"
      fi

      if [[ "${DRY_RUN}" == "true" ]]; then
        log_step "[DRY-RUN] Expose Service Preview"
        echo "  Service Origin : ${origin_url}"
        echo "  Public DNS     : https://${dns_host}${ROUTE_PATH}"
        echo "  TLS Verify     : ${TLS_MODE:-default}"
        return 0
      fi

      local opts=("${TUNNEL_OPTS[@]}" --auto-init)
      if [[ -n "${ROUTE_PATH}" ]]; then opts+=(--path "${ROUTE_PATH}"); fi
      if [[ "${TLS_MODE}" == "no-tls-verify" ]]; then opts+=(--no-tls-verify); fi

      "${PROJECT_ROOT}/scripts/ingress/manage_tunnel.sh" expose "${dns_host}" "${origin_url}" "${opts[@]}"
      ;;

    modify|update)
      local dns_host="${POS_ARGS[0]:-}"
      if [[ -z "${dns_host}" ]]; then
        log_error "Usage: $(basename "$0") modify <dns> [--to-dns <new-dns>] [--service <svc> [-n <ns>]] [--port <port>]"
        exit 1
      fi

      local resolved_svc=""
      if [[ -n "${SVC_ARG}" ]]; then
        resolved_svc="$(resolve_k8s_service_url "${SVC_ARG}")"
        if [[ "${resolved_svc}" == https://* && -z "${TLS_MODE}" ]]; then
          TLS_MODE="no-tls-verify"
        fi
      fi

      if [[ "${DRY_RUN}" == "true" ]]; then
        log_step "[DRY-RUN] Modify Exposed Service Preview"
        echo "  Current DNS    : ${dns_host}${ROUTE_PATH}"
        if [[ -n "${TO_DNS}" ]]; then echo "  New DNS        : ${TO_DNS}"; fi
        if [[ -n "${resolved_svc}" ]]; then echo "  New Service    : ${resolved_svc}"; fi
        if [[ -z "${resolved_svc}" && -n "${PORT_ARG}" ]]; then echo "  New Port       : ${PORT_ARG}"; fi
        if [[ -z "${resolved_svc}" && -n "${SCHEME_ARG}" ]]; then echo "  New Scheme     : ${SCHEME_ARG}"; fi
        if [[ "${HAS_NEW_PATH}" == "true" ]]; then echo "  New Path       : ${NEW_PATH:-/}"; fi
        if [[ -n "${TLS_MODE}" ]]; then echo "  TLS Mode       : ${TLS_MODE}"; fi
        return 0
      fi

      local opts=("${TUNNEL_OPTS[@]}")
      if [[ -n "${ROUTE_PATH}" ]]; then opts+=(--path "${ROUTE_PATH}"); fi
      if [[ "${HAS_NEW_PATH}" == "true" ]]; then opts+=(--new-path "${NEW_PATH}"); fi
      if [[ -n "${TO_DNS}" ]]; then opts+=(--to-dns "${TO_DNS}"); fi
      if [[ -n "${resolved_svc}" ]]; then opts+=(--service "${resolved_svc}"); fi
      if [[ -z "${resolved_svc}" ]]; then
        if [[ -n "${PORT_ARG}" ]]; then opts+=(--port "${PORT_ARG}"); fi
        if [[ -n "${SCHEME_ARG}" ]]; then opts+=(--scheme "${SCHEME_ARG}"); fi
      fi
      if [[ "${TLS_MODE}" == "no-tls-verify" ]]; then opts+=(--no-tls-verify); fi
      if [[ "${TLS_MODE}" == "tls-verify" ]]; then opts+=(--tls-verify); fi
      if [[ "${KEEP_OLD_DNS}" == "true" ]]; then opts+=(--keep-old-dns); fi

      "${PROJECT_ROOT}/scripts/ingress/manage_tunnel.sh" modify "${dns_host}" "${opts[@]}"
      ;;

    remove|rm|del|delete|unexpose)
      local dns_host="${POS_ARGS[0]:-}"
      if [[ -z "${dns_host}" ]]; then
        log_error "Usage: $(basename "$0") remove <dns> [--path <path>] [--keep-dns]"
        exit 1
      fi

      if [[ "${DRY_RUN}" == "true" ]]; then
        log_step "[DRY-RUN] Remove Exposed Service Preview"
        echo "  Target DNS     : ${dns_host}${ROUTE_PATH}"
        echo "  Delete CNAME   : $(if [[ "${KEEP_DNS}" == "true" ]]; then echo "no (--keep-dns)"; else echo "yes"; fi)"
        return 0
      fi

      local opts=("${TUNNEL_OPTS[@]}")
      if [[ -n "${ROUTE_PATH}" ]]; then opts+=(--path "${ROUTE_PATH}"); fi
      if [[ "${KEEP_DNS}" == "true" ]]; then opts+=(--keep-dns); fi

      "${PROJECT_ROOT}/scripts/ingress/manage_tunnel.sh" unexpose "${dns_host}" "${opts[@]}"
      ;;

    list|ls|status)
      "${PROJECT_ROOT}/scripts/ingress/manage_tunnel.sh" list "${TUNNEL_OPTS[@]}"
      ;;
  esac
}

main "$@"
