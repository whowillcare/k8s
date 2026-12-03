#!/usr/bin/env bash
# ==============================================================================
# Declarative Undeployment Engine (Remove/Undo Kustomize, Helm, & Tunnel Routes)
# Location: ./scripts/deploy/undeploy_app.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

SOURCE_INPUT=""
GIT_BRANCH="main"
OVERLAY=""
NAMESPACE=""
KEEP_TUNNEL=false
HOSTNAME_OVERRIDE=""
ENV_FILE=""
CACHE_DIR="${PROJECT_ROOT}/.cache/repos"

show_usage() {
  cat << EOF
Usage: $(basename "$0") <source-folder-or-git-url> [options]

Removes / tears down Kubernetes resources (Kustomize or Helm) and any
Cloudflare Tunnel routes & DNS records associated with the package.

Arguments:
  <source>                Path to local project directory OR Git repository URL

Options:
  -b, --branch <branch>   Git branch (default: 'main')
  -o, --overlay <name>    Kustomize overlay (e.g., 'dev', 'staging', 'prod')
  -n, --namespace <ns>    Target Kubernetes namespace
  --keep-tunnel           Keep Cloudflare Tunnel route and DNS CNAME intact
  --hostname <fqdn>       Override first tunnel hostname to unexpose
  --env-file <path>       Custom DNS/Cloudflare env file (default: ./config/dns.env)
  -h, --help              Show this help message

Examples:
  $(basename "$0") ./examples/instance2-local-build
  $(basename "$0") ./examples/instance3-helm-cloudflare-tunnel
  $(basename "$0") ./examples/instance3-helm-cloudflare-tunnel --keep-tunnel
  $(basename "$0") https://github.com/myorg/web-service.git --branch main -o staging
EOF
}

parse_args() {
  if [[ $# -eq 0 || "$1" == "-h" || "$1" == "--help" ]]; then
    show_usage
    exit 0
  fi

  SOURCE_INPUT="$1"
  shift

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -b|--branch)
        GIT_BRANCH="$2"
        shift 2
        ;;
      -o|--overlay)
        OVERLAY="$2"
        shift 2
        ;;
      -n|--namespace)
        NAMESPACE="$2"
        shift 2
        ;;
      --keep-tunnel)
        KEEP_TUNNEL=true
        shift
        ;;
      --hostname)
        HOSTNAME_OVERRIDE="$2"
        shift 2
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
        log_error "Unknown option: $1"
        show_usage
        exit 1
        ;;
    esac
  done
}

resolve_source() {
  local resolved
  if resolved="$(resolve_git_or_dir "${SOURCE_INPUT}" "${GIT_BRANCH}" "${CACHE_DIR}")"; then
    echo "${resolved}"
    return 0
  fi

  log_error "Source does not exist: ${SOURCE_INPUT}" >&2
  local query="${SOURCE_INPUT##*/}"
  local token="${query%%-*}"
  local suggestions
  suggestions="$(find "${PROJECT_ROOT}/examples" -maxdepth 1 -mindepth 1 -type d -exec basename {} \; 2>/dev/null | grep -i "${token}" || true)"
  if [[ -n "${suggestions}" ]]; then
    echo -e "\nDid you mean one of these examples?" >&2
    for s in ${suggestions}; do
      echo -e "  ./examples/${s}" >&2
    done
  fi
  exit 1
}

unexpose_tunnel_routes() {
  local pkg_json="$1"
  [[ "${KEEP_TUNNEL}" == "true" ]] && return 0

  local exp_count
  exp_count="$(jq -r '.tunnel.expose | length' <<< "${pkg_json}")"
  [[ "${exp_count}" -eq 0 ]] && return 0

  local t_name t_ns
  t_name="$(jq -r '.tunnel.name // empty' <<< "${pkg_json}")"
  t_ns="$(jq -r '.tunnel.namespace // "cloudflared"' <<< "${pkg_json}")"

  local common_opts=(--namespace "${t_ns}")
  [[ -n "${t_name}" ]] && common_opts+=(--name "${t_name}")
  [[ -n "${ENV_FILE}" ]] && common_opts+=(--env-file "${ENV_FILE}")

  for ((i=0; i<exp_count; i++)); do
    local raw_host t_path host
    raw_host="$(jq -r ".tunnel.expose[${i}].hostname // empty" <<< "${pkg_json}")"
    t_path="$(jq -r ".tunnel.expose[${i}].path // empty" <<< "${pkg_json}")"

    if [[ ${i} -eq 0 && -n "${HOSTNAME_OVERRIDE}" ]]; then
      host="${HOSTNAME_OVERRIDE}"
    else
      host="$(expand_env_placeholders "${raw_host}")"
    fi

    if [[ -z "${host}" || "${host}" == *'${'* || "${host}" == .* || "${host}" == *. ]]; then
      log_warn "Skipping tunnel unexpose for unresolved hostname '${raw_host}' (use --hostname <fqdn> if needed)."
      continue
    fi

    local opts=("${common_opts[@]}")
    [[ -n "${t_path}" ]] && opts+=(--path "${t_path}")
    "${SCRIPT_DIR}/../ingress/manage_tunnel.sh" unexpose "${host}" "${opts[@]}" || true
  done
}

main() {
  banner
  parse_args "$@"
  load_nodes_config || true
  load_dns_config "${ENV_FILE}" || true

  local work_dir
  work_dir="$(resolve_source)"
  log_step "Initiating Teardown / Undeployment from: ${work_dir}"

  local has_package_yaml=false pkg_file="" pkg_json="{}"
  if [[ -f "${work_dir}/package.yaml" ]]; then
    has_package_yaml=true
    pkg_file="${work_dir}/package.yaml"
  elif [[ -f "${work_dir}/package.yml" ]]; then
    has_package_yaml=true
    pkg_file="${work_dir}/package.yml"
  fi

  local resolved_pkg_root="${work_dir}"
  if [[ "${has_package_yaml}" == "true" ]]; then
    pkg_json="$(parse_package_manifest "${pkg_file}")"
    local loc branch app_hint
    loc="$(jq -r '.location // "."' <<< "${pkg_json}")"
    branch="$(jq -r '.branch // empty' <<< "${pkg_json}")"
    app_hint="$(basename "${work_dir}")"
    if [[ "${loc}" != "." && "${loc}" != "./" ]]; then
      resolved_pkg_root="$(resolve_git_or_dir "${loc}" "${branch:-main}" "${CACHE_DIR}" "${app_hint}" || true)"
      if [[ -z "${resolved_pkg_root}" && -d "${work_dir}/${loc}" ]]; then
        resolved_pkg_root="$(cd "${work_dir}/${loc}" && pwd)"
      fi
    fi

    # 1. Remove any exposed Cloudflare Tunnel routes & DNS records
    unexpose_tunnel_routes "${pkg_json}"
  fi

  # 2. Determine Helm vs Kustomize Teardown
  local deploy_type helm_chart
  deploy_type="$(jq -r '.deploy.type // empty' <<< "${pkg_json}")"
  helm_chart="$(jq -r '.deploy.helm.chart // empty' <<< "${pkg_json}")"

  if [[ "${deploy_type}" == "helm" || -n "${helm_chart}" || ( -z "${deploy_type}" && ( -f "${resolved_pkg_root}/Chart.yaml" || -f "${resolved_pkg_root}/chart/Chart.yaml" || -f "${resolved_pkg_root}/helm/Chart.yaml" ) ) ]]; then
    local helm_ns release
    helm_ns="${NAMESPACE:-$(jq -r '.deploy.namespace // empty' <<< "${pkg_json}")}"
    helm_ns="${helm_ns:-default}"
    release="$(jq -r '.deploy.helm.release // empty' <<< "${pkg_json}")"
    release="${release:-$(basename "${work_dir}")}"

    if helm status "${release}" -n "${helm_ns}" >/dev/null 2>&1; then
      log_info "Uninstalling Helm release '${release}' in namespace '${helm_ns}'..."
      helm uninstall "${release}" -n "${helm_ns}" --wait
      log_success "Helm release '${release}' uninstalled!"
    else
      log_warn "Helm release '${release}' not found in namespace '${helm_ns}'."
    fi
    return 0
  fi

  # 3. Kustomize / Manifest Teardown
  local target_dir="${work_dir}"
  local custom_k8s=""
  [[ -n "${pkg_json}" ]] && custom_k8s="$(jq -r '.k8s // empty' <<< "${pkg_json}")"

  if [[ "${has_package_yaml}" == "true" && ! -d "${work_dir}/k8s" && ! -d "${work_dir}/manifests" && ! -d "${work_dir}/deploy" ]]; then
    if [[ -n "${resolved_pkg_root}" && -d "${resolved_pkg_root}" ]]; then
      if [[ -n "${custom_k8s}" && -d "${resolved_pkg_root}/${custom_k8s}" ]]; then
        target_dir="${resolved_pkg_root}/${custom_k8s}"
      elif [[ -d "${resolved_pkg_root}/k8s" ]]; then
        target_dir="${resolved_pkg_root}/k8s"
      elif [[ -d "${resolved_pkg_root}/manifests" ]]; then
        target_dir="${resolved_pkg_root}/manifests"
      elif [[ -d "${resolved_pkg_root}/deploy" ]]; then
        target_dir="${resolved_pkg_root}/deploy"
      else
        target_dir="${resolved_pkg_root}"
      fi
      log_info "Resolved Target from package manifest: ${target_dir}"
    fi
  elif [[ -n "${OVERLAY}" ]]; then
    if [[ -d "${work_dir}/overlays/${OVERLAY}" ]]; then
      target_dir="${work_dir}/overlays/${OVERLAY}"
    elif [[ -d "${work_dir}/deploy/overlays/${OVERLAY}" ]]; then
      target_dir="${work_dir}/deploy/overlays/${OVERLAY}"
    elif [[ -d "${work_dir}/manifests/overlays/${OVERLAY}" ]]; then
      target_dir="${work_dir}/manifests/overlays/${OVERLAY}"
    fi
  elif [[ -d "${work_dir}/manifests" ]]; then
    target_dir="${work_dir}/manifests"
  elif [[ -d "${work_dir}/deploy" ]]; then
    target_dir="${work_dir}/deploy"
  elif [[ -d "${work_dir}/k8s" ]]; then
    target_dir="${work_dir}/k8s"
  fi

  local ns_flag=()
  if [[ -n "${NAMESPACE}" ]]; then
    ns_flag=(-n "${NAMESPACE}")
  fi

  if [[ -f "${target_dir}/kustomization.yaml" || -f "${target_dir}/kustomization.yml" ]]; then
    log_info "Deleting resources via Kustomize: ${target_dir}..."
    kubectl delete -k "${target_dir}" "${ns_flag[@]}" --ignore-not-found=true
  else
    log_info "Deleting resources via Manifests: ${target_dir}..."
    kubectl delete -f "${target_dir}" "${ns_flag[@]}" --ignore-not-found=true
  fi

  log_success "Undeployment complete! Target resources removed from cluster."
}

main "$@"
