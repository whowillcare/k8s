#!/usr/bin/env bash
# ==============================================================================
# Ingress Access Control (ACL) & Security Management Engine (F5 NGINX Policies)
# Location: ./scripts/ingress/manage_acl.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

show_usage() {
  cat << EOF
Usage: $(basename "$0") <action> [options]

Manage F5 NGINX Ingress Controller Policy CRDs (accessControl & ingressMTLS)
attached to Kubernetes Ingress resources via 'nginx.org/policies'.

Actions:
  list                          List access control & mTLS rules for all Ingresses in cluster
  get <ingress>                 Show detailed security and ACL rules for a specific Ingress
  set <ingress> --whitelist <ips>
                                Replace IP whitelist CIDRs (comma-separated)
  add-ip <ingress> <cidr>       Add an IP / CIDR to an existing Ingress whitelist
  remove-ip <ingress> <cidr>    Remove an IP / CIDR from an existing Ingress whitelist
  set-mtls <ingress> <on|off>   Enable or disable client mTLS authentication

Options:
  -n, --namespace <ns>          Target Kubernetes namespace (defaults to 'default')
  -h, --help                    Show this help message

Examples:
  $(basename "$0") list
  $(basename "$0") get longhorn-mgmt-ingress -n longhorn-system
  $(basename "$0") set admin-ingress --whitelist "192.168.1.0/24,10.8.0.0/24" -n default
  $(basename "$0") add-ip admin-ingress 192.168.1.150/32 -n default
  $(basename "$0") remove-ip admin-ingress 10.8.0.0/24 -n default
  $(basename "$0") set-mtls internal-service on -n default
EOF
}

ACTION="${1:-list}"
shift || true

TARGET_INGRESS=""
NAMESPACE="default"
NEW_WHITELIST=""

# Parse flags
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--namespace)
      NAMESPACE="$2"
      shift 2
      ;;
    --whitelist)
      NEW_WHITELIST="$2"
      shift 2
      ;;
    -h|--help)
      show_usage
      exit 0
      ;;
    *)
      if [[ -z "${TARGET_INGRESS}" ]]; then
        TARGET_INGRESS="$1"
        shift
      else
        EXTRA_ARG="$1"
        shift
      fi
      ;;
  esac
done

require_kubectl() {
  if ! command -v kubectl >/dev/null 2>&1; then
    log_error "kubectl command not found. Please run on manager workstation."
    exit 1
  fi
}

# Helper: update nginx.org/policies annotation (action: add|remove, policy_name)
update_policy_annotation() {
  local ing_name="$1"
  local ns="$2"
  local op="$3"
  local pol_name="$4"

  local current
  current="$(kubectl get ingress "${ing_name}" -n "${ns}" -o jsonpath='{.metadata.annotations.nginx\.org/policies}' 2>/dev/null || true)"

  local result=()
  local found=0
  if [[ -n "${current}" ]]; then
    IFS=',' read -ra items <<< "${current}"
    for item in "${items[@]}"; do
      item="$(echo "${item}" | xargs)"
      [[ -z "${item}" ]] && continue
      if [[ "${item}" == "${pol_name}" ]]; then
        found=1
        [[ "${op}" == "remove" ]] && continue
      fi
      result+=("${item}")
    done
  fi

  if [[ "${op}" == "add" && ${found} -eq 0 ]]; then
    result+=("${pol_name}")
  fi

  if [[ ${#result[@]} -eq 0 ]]; then
    kubectl annotate ingress "${ing_name}" -n "${ns}" "nginx.org/policies-" >/dev/null 2>&1 || true
  else
    local joined
    joined="$(IFS=,; echo "${result[*]}")"
    kubectl annotate ingress "${ing_name}" -n "${ns}" "nginx.org/policies=${joined}" --overwrite >/dev/null
  fi
}

apply_acl_policy() {
  local ing_name="$1"
  local ns="$2"
  local cidrs="$3"
  local pol_name="${ing_name}-acl"

  local allow_yaml=""
  IFS=',' read -ra list <<< "${cidrs}"
  for cidr in "${list[@]}"; do
    cidr="$(echo "${cidr}" | xargs)"
    [[ -n "${cidr}" ]] && allow_yaml+="      - \"${cidr}\""$'\n'
  done

  kubectl apply -f - >/dev/null <<EOF
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: ${pol_name}
  namespace: ${ns}
spec:
  accessControl:
    allow:
${allow_yaml}
EOF

  update_policy_annotation "${ing_name}" "${ns}" add "${pol_name}"
}

get_active_whitelist() {
  local ing_name="$1"
  local ns="$2"
  local pol_name="${ing_name}-acl"

  local allow_csv
  allow_csv="$(kubectl get policy "${pol_name}" -n "${ns}" -o json 2>/dev/null | jq -r '(.spec.accessControl.allow // []) | join(",")' 2>/dev/null || true)"
  echo "${allow_csv}"
}

list_all_acls() {
  require_kubectl
  banner
  log_step "Current Ingress Security Gateway & Access Control Policies (F5 NGINX)"

  local ing_json pol_json
  ing_json="$(kubectl get ingress -A -o json 2>/dev/null || true)"
  pol_json="$(kubectl get policy -A -o json 2>/dev/null || echo '{"items":[]}')"

  if [[ -z "${ing_json}" || "$(echo "${ing_json}" | jq '.items | length')" -eq 0 ]]; then
    log_warn "No Ingress resources found in the cluster."
    exit 0
  fi

  printf "%-22s %-28s %-26s %-12s %s\n" "NAMESPACE" "INGRESS NAME" "HOST" "mTLS" "IP WHITELIST (ACL)"
  printf "%-22s %-28s %-26s %-12s %s\n" "---------" "------------" "----" "----" "------------------"

  jq -rn --argjson ings "${ing_json}" --argjson pols "${pol_json}" '
    ($pols.items // [] | map({key: "\(.metadata.namespace)/\(.metadata.name)", value: .spec}) | from_entries) as $pmap |
    $ings.items[] |
    .metadata.namespace as $ns |
    .metadata.name as $name |
    ((.spec.rules // [])[0].host // "all-hosts") as $host |
    ((.metadata.annotations["nginx.org/policies"] // "") | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $plist |
    ([$plist[] | $pmap["\($ns)/\(.)"] | select(. != null) | .ingressMTLS.verifyClient? | select(. != null)] | first // "off") as $mtls |
    ([$plist[] | $pmap["\($ns)/\(.)"] | select(. != null) | .accessControl.allow? | select(. != null) | join(",")] | first // "") as $f5_wl |
    (if ($f5_wl | length) > 0 then $f5_wl
     elif (.metadata.annotations["nginx.ingress.kubernetes.io/whitelist-source-range"] // "") != "" then
       "(legacy annotation: \(.metadata.annotations["nginx.ingress.kubernetes.io/whitelist-source-range"]))"
     else "(open: 0.0.0.0/0)" end) as $whitelist |
    "\($ns)\t\($name)\t\($host)\t\($mtls)\t\($whitelist)"
  ' | while IFS=$'\t' read -r ns name host mtls whitelist; do
    local mtls_display
    if [[ "${mtls}" == "on" ]]; then
      mtls_display="${GREEN}ENFORCED${RESET}"
    else
      mtls_display="${YELLOW}DISABLED${RESET}"
    fi

    local acl_display
    if [[ "${whitelist}" == "(open: 0.0.0.0/0)" ]]; then
      acl_display="${CYAN}${whitelist}${RESET}"
    elif [[ "${whitelist}" == "(legacy annotation:"* ]]; then
      acl_display="${YELLOW}${whitelist}${RESET}"
    else
      acl_display="${BOLD}${whitelist}${RESET}"
    fi

    printf "%-22s %-28s %-26s %-21b %b\n" "${ns}" "${name}" "${host}" "${mtls_display}" "${acl_display}"
  done
  echo ""
}

get_ingress_acl() {
  require_kubectl
  local ing_name="$1"
  local ns="$2"

  if [[ -z "${ing_name}" ]]; then
    log_error "Please specify an Ingress name to inspect. Example: $(basename "$0") get my-ingress -n my-ns"
    exit 1
  fi

  if ! kubectl get ingress "${ing_name}" -n "${ns}" >/dev/null 2>&1; then
    log_error "Ingress '${ing_name}' not found in namespace '${ns}'."
    exit 1
  fi

  local ing_data
  ing_data="$(kubectl get ingress "${ing_name}" -n "${ns}" -o json)"

  banner
  log_step "Access Control Details for Ingress: ${ns}/${ing_name}"

  local host tls_secret policies ssl_redirect whitelist mtls_status mtls_ca
  host="$(echo "${ing_data}" | jq -r '(.spec.rules // [])[0].host // "none"')"
  tls_secret="$(echo "${ing_data}" | jq -r '(.spec.tls // [])[0].secretName // "none"')"
  policies="$(echo "${ing_data}" | jq -r '.metadata.annotations["nginx.org/policies"] // "none"')"
  ssl_redirect="$(echo "${ing_data}" | jq -r '.metadata.annotations["nginx.org/redirect-to-https"] // "false"')"

  whitelist="$(get_active_whitelist "${ing_name}" "${ns}")"
  [[ -z "${whitelist}" ]] && whitelist="open (0.0.0.0/0)"

  mtls_status="$(kubectl get policy "${ing_name}-mtls" -n "${ns}" -o jsonpath='{.spec.ingressMTLS.verifyClient}' 2>/dev/null || echo "off")"
  mtls_ca="$(kubectl get policy "${ing_name}-mtls" -n "${ns}" -o jsonpath='{.spec.ingressMTLS.clientCertSecret}' 2>/dev/null || echo "none")"

  echo -e "${BOLD}Target Domain (Host) :${RESET} ${CYAN}${host}${RESET}"
  echo -e "${BOLD}SSL Server TLS Secret:${RESET} ${tls_secret}"
  echo -e "${BOLD}SSL HTTPS Redirect   :${RESET} ${ssl_redirect}"
  echo -e "${BOLD}F5 Attached Policies :${RESET} ${policies}"
  echo -e "${BOLD}IP Whitelist (ACL)   :${RESET} ${YELLOW}${whitelist}${RESET}"
  echo -e "${BOLD}Client mTLS Auth     :${RESET} ${mtls_status} (CA Secret: ${mtls_ca})"
  echo ""
}

set_ingress_whitelist() {
  require_kubectl
  local ing_name="$1"
  local ns="$2"
  local cidrs="$3"

  if [[ -z "${ing_name}" || -z "${cidrs}" ]]; then
    log_error "Usage: $(basename "$0") set <ingress-name> --whitelist \"<cidr1,cidr2>\" -n <namespace>"
    exit 1
  fi

  log_step "Updating F5 NGINX IP Whitelist Policy for Ingress '${ns}/${ing_name}'..."
  apply_acl_policy "${ing_name}" "${ns}" "${cidrs}"
  log_success "IP Whitelist updated to: ${cidrs}"
}

add_ingress_ip() {
  require_kubectl
  local ing_name="$1"
  local ns="$2"
  local new_cidr="${EXTRA_ARG:-}"

  if [[ -z "${ing_name}" || -z "${new_cidr}" ]]; then
    log_error "Usage: $(basename "$0") add-ip <ingress-name> <cidr> -n <namespace>"
    exit 1
  fi

  local current_whitelist
  current_whitelist="$(get_active_whitelist "${ing_name}" "${ns}")"

  if [[ -z "${current_whitelist}" ]]; then
    apply_acl_policy "${ing_name}" "${ns}" "${new_cidr}"
    log_success "Created initial F5 ACL policy with: ${new_cidr}"
    return 0
  fi

  IFS=',' read -ra current_list <<< "${current_whitelist}"
  for item in "${current_list[@]}"; do
    if [[ "$(echo "${item}" | xargs)" == "${new_cidr}" ]]; then
      log_warn "CIDR '${new_cidr}' already exists in whitelist."
      return 0
    fi
  done

  local updated_whitelist="${current_whitelist},${new_cidr}"
  apply_acl_policy "${ing_name}" "${ns}" "${updated_whitelist}"
  log_success "Appended '${new_cidr}'. Active whitelist: ${updated_whitelist}"
}

remove_ingress_ip() {
  require_kubectl
  local ing_name="$1"
  local ns="$2"
  local remove_cidr="${EXTRA_ARG:-}"

  if [[ -z "${ing_name}" || -z "${remove_cidr}" ]]; then
    log_error "Usage: $(basename "$0") remove-ip <ingress-name> <cidr> -n <namespace>"
    exit 1
  fi

  local current_whitelist
  current_whitelist="$(get_active_whitelist "${ing_name}" "${ns}")"

  if [[ -z "${current_whitelist}" ]]; then
    log_warn "Ingress '${ing_name}' currently has no F5 ACL whitelist policy."
    return 0
  fi

  local remaining=()
  local found=0
  IFS=',' read -ra current_list <<< "${current_whitelist}"
  for item in "${current_list[@]}"; do
    item_clean="$(echo "${item}" | xargs)"
    if [[ "${item_clean}" == "${remove_cidr}" ]]; then
      found=1
    elif [[ -n "${item_clean}" ]]; then
      remaining+=("${item_clean}")
    fi
  done

  if [[ ${found} -eq 0 ]]; then
    log_warn "CIDR '${remove_cidr}' was not found in active whitelist: ${current_whitelist}"
    return 0
  fi

  if [[ ${#remaining[@]} -eq 0 ]]; then
    update_policy_annotation "${ing_name}" "${ns}" remove "${ing_name}-acl"
    kubectl delete policy "${ing_name}-acl" -n "${ns}" --ignore-not-found=true >/dev/null
    log_success "Removed '${remove_cidr}'. Ingress whitelist is now completely open."
  else
    local updated_whitelist
    updated_whitelist="$(IFS=,; echo "${remaining[*]}")"
    apply_acl_policy "${ing_name}" "${ns}" "${updated_whitelist}"
    log_success "Removed '${remove_cidr}'. Active whitelist: ${updated_whitelist}"
  fi
}

set_ingress_mtls() {
  require_kubectl
  local ing_name="$1"
  local ns="$2"
  local mode="${EXTRA_ARG:-}"
  local pol_name="${ing_name}-mtls"

  if [[ -z "${ing_name}" || ("${mode}" != "on" && "${mode}" != "off") ]]; then
    log_error "Usage: $(basename "$0") set-mtls <ingress-name> <on|off> -n <namespace>"
    exit 1
  fi

  if [[ "${mode}" == "on" ]]; then
    log_step "Enabling Client mTLS Authentication (F5 Policy) on Ingress '${ns}/${ing_name}'..."
    local ca_cert="${PROJECT_ROOT}/config/certs/ca/management-ca.crt"
    if [[ -f "${ca_cert}" ]]; then
      kubectl create secret generic management-ca-secret -n "${ns}" \
        --from-file=ca.crt="${ca_cert}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    fi
    kubectl apply -f - >/dev/null <<EOF
apiVersion: k8s.nginx.org/v1
kind: Policy
metadata:
  name: ${pol_name}
  namespace: ${ns}
spec:
  ingressMTLS:
    clientCertSecret: management-ca-secret
    verifyClient: "on"
    verifyDepth: 1
EOF
    update_policy_annotation "${ing_name}" "${ns}" add "${pol_name}"
    log_success "Client mTLS Authentication is now ENFORCED on '${ns}/${ing_name}'."
  else
    log_step "Disabling Client mTLS Authentication on Ingress '${ns}/${ing_name}'..."
    update_policy_annotation "${ing_name}" "${ns}" remove "${pol_name}"
    kubectl delete policy "${pol_name}" -n "${ns}" --ignore-not-found=true >/dev/null
    log_success "Client mTLS Authentication is now DISABLED on '${ns}/${ing_name}'."
  fi
}

main() {
  case "${ACTION}" in
    list)
      list_all_acls
      ;;
    get)
      get_ingress_acl "${TARGET_INGRESS}" "${NAMESPACE}"
      ;;
    set)
      set_ingress_whitelist "${TARGET_INGRESS}" "${NAMESPACE}" "${NEW_WHITELIST}"
      ;;
    add-ip)
      add_ingress_ip "${TARGET_INGRESS}" "${NAMESPACE}"
      ;;
    remove-ip)
      remove_ingress_ip "${TARGET_INGRESS}" "${NAMESPACE}"
      ;;
    set-mtls)
      set_ingress_mtls "${TARGET_INGRESS}" "${NAMESPACE}"
      ;;
    -h|--help)
      show_usage
      exit 0
      ;;
    *)
      log_error "Unknown action: ${ACTION}"
      show_usage
      exit 1
      ;;
  esac
}

main "$@"
