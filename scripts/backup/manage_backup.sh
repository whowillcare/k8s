#!/usr/bin/env bash
# ==============================================================================
# Pluggable Backup & Restore Manager (Schedule, Longhorn Target, & Lifecycle)
# Location: ./scripts/backup/manage_backup.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

ACTION="${1:-status}"
shift || true

CRON_TAG="# k8s-ctl-backup-schedule"
BACKUP_K8S_NS="k8s-backup"

show_usage() {
  cat << EOF
Usage: $(basename "$0") <action> [options]

Optional, pluggable backup and restore solution for Kubernetes configuration
and Longhorn persistent storage.

Actions:
  init | enable                 Plug in scheduled backups (host-cron / k8s-cronjob + Longhorn)
  disable | uninstall           Remove scheduled backup hooks cleanly
  run [options]                 Run an immediate backup (delegates to run_backup.sh)
  restore <file|latest> [opts]  Restore cluster config & volumes (delegates to restore_backup.sh)
  list | ls                     List local backup archives and Longhorn native backups
  inspect <file|latest> [opts]  Inspect contents of a backup archive (manifest.json)
  status                        Show scheduler state, Longhorn BackupTarget, & latest archive

Init / Disable Options:
  --scheduler <type>            host-cron | k8s-cronjob | none (default: BACKUP_SCHEDULER or host-cron)
  --schedule "<cron>"           5-field cron schedule (default: BACKUP_SCHEDULE or '0 2 * * *')
  --include-pvc-data            Include live PVC tarballs in scheduled host-cron runs
  --encrypt                     Encrypt scheduled host-cron archives (uses BACKUP_ENCRYPTION_PASSPHRASE)
  --purge-namespace             Delete '${BACKUP_K8S_NS}' namespace during 'disable'
  --remove-longhorn-jobs        Delete k8s-ctl Longhorn RecurringJobs during 'disable'
  --env-file <path>             Custom backup env file (default: ./config/backup.env)
  -h, --help                    Show this help message

Examples:
  $(basename "$0") init --scheduler host-cron --schedule "0 2 * * *" --include-pvc-data
  $(basename "$0") init --scheduler k8s-cronjob --schedule "0 3 * * *"
  $(basename "$0") run -n freellmapi --include-pvc-data --include-helm-secrets --encrypt
  $(basename "$0") inspect latest
  $(basename "$0") restore latest --dry-run
  $(basename "$0") restore ./backups/k8s-backup.tar.gz.enc --restore-local-config --rewrite-registry 192.0.2.10:30500=192.0.2.20:30500 --yes
  $(basename "$0") disable
EOF
}

configure_longhorn_backup_target() {
  local target_url="${LONGHORN_BACKUP_TARGET_URL:-}"
  [[ -z "${target_url}" ]] && return 0

  if ! kubectl get namespace longhorn-system >/dev/null 2>&1; then
    log_warn "longhorn-system namespace not found; skipping Longhorn BackupTarget setup."
    return 0
  fi

  log_step "Configuring Longhorn BackupTarget & RecurringJobs..."
  local cred_secret=""

  if [[ "${target_url}" == s3://* && -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]]; then
    cred_secret="longhorn-backup-secret"
    local sec_args=(
      create secret generic "${cred_secret}"
      --namespace longhorn-system
      "--from-literal=AWS_ACCESS_KEY_ID=${AWS_ACCESS_KEY_ID}"
      "--from-literal=AWS_SECRET_ACCESS_KEY=${AWS_SECRET_ACCESS_KEY}"
      --dry-run=client -o yaml
    )
    [[ -n "${AWS_ENDPOINTS:-}" ]] && sec_args+=("--from-literal=AWS_ENDPOINTS=${AWS_ENDPOINTS}")
    [[ -n "${AWS_CERT:-}" ]] && sec_args+=("--from-literal=AWS_CERT=${AWS_CERT}")
    kubectl "${sec_args[@]}" | kubectl apply -f - >/dev/null
    log_success "Configured S3 credential secret 'longhorn-system/${cred_secret}'."
  elif [[ "${target_url}" == cifs://* && -n "${CIFS_USERNAME:-}" && -n "${CIFS_PASSWORD:-}" ]]; then
    cred_secret="longhorn-backup-secret"
    kubectl create secret generic "${cred_secret}" \
      --namespace longhorn-system \
      "--from-literal=CIFS_USERNAME=${CIFS_USERNAME}" \
      "--from-literal=CIFS_PASSWORD=${CIFS_PASSWORD}" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    log_success "Configured CIFS credential secret 'longhorn-system/${cred_secret}'."
  fi

  kubectl patch backuptargets.longhorn.io default -n longhorn-system --type=merge -p "$(jq -nc \
    --arg url "${target_url}" \
    --arg sec "${cred_secret}" \
    --arg poll "${LONGHORN_BACKUP_POLL_INTERVAL:-5m0s}" \
    '{spec: {backupTargetURL: $url, credentialSecret: $sec, pollInterval: $poll}}')" >/dev/null
  log_success "Updated Longhorn BackupTarget/default -> ${target_url}"

  local lh_bkp_cron="${LONGHORN_BACKUP_SCHEDULE:-0 2 * * *}"
  local lh_bkp_retain="${LONGHORN_BACKUP_RETAIN:-7}"
  kubectl apply -f - >/dev/null <<EOF
apiVersion: longhorn.io/v1beta2
kind: RecurringJob
metadata:
  name: k8s-ctl-daily-backup
  namespace: longhorn-system
spec:
  name: k8s-ctl-daily-backup
  task: backup
  cron: "${lh_bkp_cron}"
  retain: ${lh_bkp_retain}
  concurrency: 2
  groups:
    - default
  labels:
    managed-by: k8s-ctl
EOF
  log_success "Applied Longhorn RecurringJob 'k8s-ctl-daily-backup' (${lh_bkp_cron}, retain ${lh_bkp_retain})."

  if [[ -n "${LONGHORN_SNAPSHOT_SCHEDULE:-}" ]]; then
    local lh_snap_retain="${LONGHORN_SNAPSHOT_RETAIN:-6}"
    kubectl apply -f - >/dev/null <<EOF
apiVersion: longhorn.io/v1beta2
kind: RecurringJob
metadata:
  name: k8s-ctl-hourly-snapshot
  namespace: longhorn-system
spec:
  name: k8s-ctl-hourly-snapshot
  task: snapshot
  cron: "${LONGHORN_SNAPSHOT_SCHEDULE}"
  retain: ${lh_snap_retain}
  concurrency: 2
  groups:
    - default
  labels:
    managed-by: k8s-ctl
EOF
    log_success "Applied Longhorn RecurringJob 'k8s-ctl-hourly-snapshot' (${LONGHORN_SNAPSHOT_SCHEDULE}, retain ${lh_snap_retain})."
  fi
}

install_host_cron() {
  local schedule="$1"
  local inc_pvc="$2"
  local encrypt="$3"
  local env_file="$4"

  assert_cmds crontab

  local flags="--scheduled"
  [[ "${inc_pvc}" == "true" ]] && flags+=" --include-pvc-data"
  [[ "${encrypt}" == "true" ]] && flags+=" --encrypt"
  [[ -n "${env_file}" ]] && flags+=" --env-file \"${env_file}\""

  local log_dir="${BACKUP_LOCAL_DIR:-${PROJECT_ROOT}/backups}"
  [[ "${log_dir}" != /* ]] && log_dir="${PROJECT_ROOT}/${log_dir#./}"
  mkdir -p "${log_dir}"

  local cron_line="${schedule} \"${PROJECT_ROOT}/bin/k8s-ctl\" backup run ${flags} >> \"${log_dir}/backup-cron.log\" 2>&1 ${CRON_TAG}"
  local existing
  existing="$(crontab -l 2>/dev/null | grep -vF "${CRON_TAG}" || true)"
  {
    [[ -n "${existing}" ]] && printf "%s\n" "${existing}"
    printf "%s\n" "${cron_line}"
  } | crontab -

  log_success "Installed host crontab schedule: ${schedule}"
  echo "  Command : ${PROJECT_ROOT}/bin/k8s-ctl backup run ${flags}"
  echo "  Log File: ${log_dir}/backup-cron.log"
}

install_k8s_cronjob() {
  local schedule="$1"
  local image="${BACKUP_CRONJOB_IMAGE:-alpine/k8s:1.31.4}"
  local retain="${BACKUP_RETENTION_COUNT:-7}"
  local exc_ns="${BACKUP_EXCLUDE_NAMESPACES:-kube-system,kube-public,kube-node-lease,longhorn-system,cert-manager,nginx-ingress,k8s-backup}"

  log_step "Deploying In-Cluster Backup CronJob in namespace '${BACKUP_K8S_NS}'..."
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${BACKUP_K8S_NS}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: k8s-backup-runner
  namespace: ${BACKUP_K8S_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: k8s-backup-reader
rules:
  - apiGroups: [""]
    resources: ["namespaces", "configmaps", "secrets", "serviceaccounts", "persistentvolumeclaims", "persistentvolumes", "services"]
    verbs: ["get", "list"]
  - apiGroups: ["apps"]
    resources: ["deployments", "statefulsets", "daemonsets"]
    verbs: ["get", "list"]
  - apiGroups: ["batch"]
    resources: ["cronjobs"]
    verbs: ["get", "list"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["ingresses", "ingressclasses"]
    verbs: ["get", "list"]
  - apiGroups: ["storage.k8s.io"]
    resources: ["storageclasses"]
    verbs: ["get", "list"]
  - apiGroups: ["rbac.authorization.k8s.io"]
    resources: ["roles", "rolebindings"]
    verbs: ["get", "list"]
  - apiGroups: ["longhorn.io", "k8s.nginx.org", "cert-manager.io"]
    resources: ["*"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: k8s-backup-reader-binding
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: k8s-backup-reader
subjects:
  - kind: ServiceAccount
    name: k8s-backup-runner
    namespace: ${BACKUP_K8S_NS}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: k8s-backup-archives
  namespace: ${BACKUP_K8S_NS}
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: longhorn
  resources:
    requests:
      storage: 10Gi
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: k8s-backup-script
  namespace: ${BACKUP_K8S_NS}
data:
  run.sh: |
    #!/usr/bin/env bash
    set -eo pipefail
    TS="\$(date -u +%Y%m%d-%H%M%S)"
    OUT_DIR="/backups"
    STAGE="/tmp/k8s-backup-\${TS}"
    mkdir -p "\${STAGE}/cluster" "\${STAGE}/namespaces" "\${STAGE}/longhorn"
    kubectl get storageclass,ingressclass -o yaml > "\${STAGE}/cluster/cluster.yaml" 2>/dev/null || true
    kubectl get settings.longhorn.io,recurringjobs.longhorn.io,backuptargets.longhorn.io,volumes.longhorn.io -n longhorn-system -o yaml > "\${STAGE}/longhorn/longhorn.yaml" 2>/dev/null || true
    EXC=",${exc_ns},"
    for ns in \$(kubectl get ns -o jsonpath='{.items[*].metadata.name}'); do
      case "\${EXC}" in
        *,"\${ns}",*) continue ;;
      esac
      mkdir -p "\${STAGE}/namespaces/\${ns}"
      kubectl get serviceaccounts,roles,rolebindings,configmaps,secrets,pvc,services,ingresses,deployments,statefulsets,daemonsets,cronjobs -n "\${ns}" -o yaml > "\${STAGE}/namespaces/\${ns}/all.yaml" 2>/dev/null || true
    done
    tar -C /tmp -czf "\${OUT_DIR}/k8s-backup-\${TS}.tar.gz" "k8s-backup-\${TS}"
    rm -rf "\${STAGE}"
    ls -1t "\${OUT_DIR}"/k8s-backup-*.tar.gz 2>/dev/null | tail -n +$((retain + 1)) | xargs -r rm -f
    echo "[OK] In-cluster backup created: \${OUT_DIR}/k8s-backup-\${TS}.tar.gz"
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: k8s-platform-backup
  namespace: ${BACKUP_K8S_NS}
spec:
  schedule: "${schedule}"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      template:
        spec:
          serviceAccountName: k8s-backup-runner
          restartPolicy: OnFailure
          containers:
          - name: backup
            image: ${image}
            command: ["bash", "/scripts/run.sh"]
            volumeMounts:
            - name: script
              mountPath: /scripts
              readOnly: true
            - name: archives
              mountPath: /backups
          volumes:
          - name: script
            configMap:
              name: k8s-backup-script
              defaultMode: 0755
          - name: archives
            persistentVolumeClaim:
              claimName: k8s-backup-archives
EOF
  log_success "Deployed in-cluster CronJob '${BACKUP_K8S_NS}/k8s-platform-backup' (${schedule})."
}

cmd_init() {
  local scheduler="" schedule="" inc_pvc="" encrypt=false env_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --scheduler) scheduler="$2"; shift 2 ;;
      --schedule) schedule="$2"; shift 2 ;;
      --include-pvc-data) inc_pvc="true"; shift ;;
      --encrypt) encrypt=true; shift ;;
      --env-file) env_file="$2"; shift 2 ;;
      -h|--help) show_usage; exit 0 ;;
      *) log_error "Unknown option for init: $1"; exit 1 ;;
    esac
  done

  load_backup_config "${env_file}" || true
  scheduler="${scheduler:-${BACKUP_SCHEDULER:-host-cron}}"
  schedule="${schedule:-${BACKUP_SCHEDULE:-0 2 * * *}}"
  inc_pvc="${inc_pvc:-${BACKUP_INCLUDE_PVC_DATA:-false}}"
  [[ -n "${BACKUP_ENCRYPTION_PASSPHRASE:-}" ]] && encrypt=true

  banner
  log_step "Initializing Pluggable Backup Solution (Scheduler: ${scheduler}, Schedule: ${schedule})"

  configure_longhorn_backup_target

  case "${scheduler}" in
    host-cron)
      install_host_cron "${schedule}" "${inc_pvc}" "${encrypt}" "${env_file}"
      ;;
    k8s-cronjob)
      install_k8s_cronjob "${schedule}"
      ;;
    none)
      log_info "Skipping periodic cron setup (--scheduler none)."
      ;;
    *)
      log_error "Invalid --scheduler '${scheduler}'. Expected: host-cron, k8s-cronjob, or none."
      exit 1
      ;;
  esac
}

cmd_disable() {
  local purge_ns=false rm_lh=false env_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --purge-namespace) purge_ns=true; shift ;;
      --remove-longhorn-jobs) rm_lh=true; shift ;;
      --env-file) env_file="$2"; shift 2 ;;
      -h|--help) show_usage; exit 0 ;;
      *) log_error "Unknown option for disable: $1"; exit 1 ;;
    esac
  done

  load_backup_config "${env_file}" || true
  banner
  log_step "Disabling Scheduled Backups"

  if has_cmd crontab; then
    local existing
    existing="$(crontab -l 2>/dev/null || true)"
    if echo "${existing}" | grep -qF "${CRON_TAG}"; then
      echo "${existing}" | grep -vF "${CRON_TAG}" | crontab - || true
      log_success "Removed scheduled backup entry from host crontab."
    fi
  fi

  if kubectl get cronjob k8s-platform-backup -n "${BACKUP_K8S_NS}" >/dev/null 2>&1; then
    kubectl delete cronjob k8s-platform-backup -n "${BACKUP_K8S_NS}" --ignore-not-found=true >/dev/null
    log_success "Deleted in-cluster CronJob '${BACKUP_K8S_NS}/k8s-platform-backup'."
  fi

  if [[ "${purge_ns}" == "true" ]]; then
    kubectl delete clusterrolebinding k8s-backup-reader-binding --ignore-not-found=true >/dev/null
    kubectl delete clusterrole k8s-backup-reader --ignore-not-found=true >/dev/null
    kubectl delete namespace "${BACKUP_K8S_NS}" --ignore-not-found=true >/dev/null
    log_success "Purged namespace '${BACKUP_K8S_NS}' and RBAC."
  fi

  if [[ "${rm_lh}" == "true" ]] && kubectl get namespace longhorn-system >/dev/null 2>&1; then
    kubectl delete recurringjobs.longhorn.io k8s-ctl-daily-backup k8s-ctl-hourly-snapshot -n longhorn-system --ignore-not-found=true >/dev/null
    log_success "Removed k8s-ctl Longhorn RecurringJobs."
  fi

  log_success "Backup schedule disabled cleanly (existing backup archives preserved)."
}

cmd_list() {
  local env_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env-file) env_file="$2"; shift 2 ;;
      -h|--help) show_usage; exit 0 ;;
      *) shift ;;
    esac
  done
  load_backup_config "${env_file}" || true

  banner
  log_step "Available Platform Backups"

  local dir="${BACKUP_LOCAL_DIR:-${PROJECT_ROOT}/backups}"
  [[ "${dir}" != /* ]] && dir="${PROJECT_ROOT}/${dir#./}"

  echo -e "${BOLD}${CYAN}=== 1. Local Backup Archives (${dir}) ===${RESET}"
  if [[ -d "${dir}" ]] && ls "${dir}"/k8s-backup-*.tar.gz* >/dev/null 2>&1; then
    printf "%-42s %-10s %-12s %s\n" "ARCHIVE" "SIZE" "ENCRYPTED" "MODIFIED"
    printf "%-42s %-10s %-12s %s\n" "-------" "----" "---------" "--------"
    ls -1t "${dir}"/k8s-backup-*.tar.gz* | while read -r f; do
      local sz enc mtime
      sz="$(du -h "${f}" | awk '{print $1}')"
      enc="$([[ "${f}" == *.enc ]] && echo "yes" || echo "no")"
      mtime="$(date -r "${f}" "+%Y-%m-%d %H:%M:%S")"
      printf "%-42s %-10s %-12s %s\n" "$(basename "${f}")" "${sz}" "${enc}" "${mtime}"
    done
  else
    echo "No local backup archives found."
  fi
  echo ""

  if kubectl get namespace longhorn-system >/dev/null 2>&1; then
    echo -e "${BOLD}${CYAN}=== 2. Longhorn Native Volume Backups ===${RESET}"
    kubectl get backups.longhorn.io -n longhorn-system 2>/dev/null || echo "No Longhorn backups."
    echo ""
  fi
}

cmd_inspect() {
  local target="${1:-latest}"
  shift || true
  local pass="" env_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --passphrase) pass="$2"; shift 2 ;;
      --env-file) env_file="$2"; shift 2 ;;
      -h|--help) show_usage; exit 0 ;;
      *) shift ;;
    esac
  done

  load_backup_config "${env_file}" || true
  local dir="${BACKUP_LOCAL_DIR:-${PROJECT_ROOT}/backups}"
  [[ "${dir}" != /* ]] && dir="${PROJECT_ROOT}/${dir#./}"

  local archive="${target}"
  if [[ "${target}" == "latest" ]]; then
    archive="$(ls -1t "${dir}"/k8s-backup-*.tar.gz* 2>/dev/null | head -n 1 || true)"
  elif [[ ! -f "${archive}" && -f "${PROJECT_ROOT}/${archive}" ]]; then
    archive="${PROJECT_ROOT}/${archive}"
  fi

  if [[ -z "${archive}" || ! -f "${archive}" ]]; then
    log_error "Backup archive not found: ${target}"
    exit 1
  fi

  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "'"${tmp_dir}"'"' RETURN

  local tar_in="${archive}"
  if [[ "${archive}" == *.enc ]]; then
    local eff_pass="${pass:-${BACKUP_ENCRYPTION_PASSPHRASE:-}}"
    if [[ -z "${eff_pass}" ]]; then
      read -r -s -p "Enter decryption passphrase: " eff_pass
      echo "" >&2
    fi
    tar_in="${tmp_dir}/dec.tar.gz"
    BACKUP_PASS_TMP="${eff_pass}" openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 \
      -in "${archive}" -out "${tar_in}" -pass env:BACKUP_PASS_TMP
  fi

  tar -C "${tmp_dir}" -xzf "${tar_in}"
  local mf
  mf="$(find "${tmp_dir}" -mindepth 1 -maxdepth 2 -name "manifest.json" | head -n 1)"

  banner
  log_step "Backup Archive Summary: $(basename "${archive}")"
  python3 - "${mf}" << 'PYEOF'
import json, sys
m = json.load(open(sys.argv[1]))
print(f"Schema Version   : {m.get('schemaVersion')}")
print(f"Created (UTC)    : {m.get('createdAtUTC')}")
print(f"K8s Version      : {m.get('kubernetesVersion')}")
print(f"Source Registry  : {m.get('registryEndpoint') or 'unknown'}")
print(f"Encrypted        : {m.get('encrypted')}")
print(f"Local Config Incl: {m.get('includesLocalConfig')}")
print(f"Helm Secrets Incl: {m.get('includesHelmSecrets', False)}")
print(f"Namespaces       : {', '.join(m.get('namespaces', []))}")
print(f"Helm Releases    : {len(m.get('helmReleases', []))}")
for h in m.get("helmReleases", []):
    print(f"  - {h['namespace']}/{h['name']} ({h['chart']})")
print(f"Longhorn Volumes : {len(m.get('longhornVolumes', []))}")
for v in m.get("longhornVolumes", []):
    print(f"  - {v['namespace']}/{v['pvcName']} -> {v['volumeName']} ({v['size']}) backup={v.get('backupName') or 'metadata-only'}")
print(f"Embedded PVC Data: {len(m.get('pvcArchives', []))}")
for p in m.get("pvcArchives", []):
    print(f"  - {p['namespace']}/{p['pvcName']} ({p['bytes']} bytes, sha256:{p['sha256'][:12]}...)")
print("\nResource Counts by Namespace:")
for ns, counts in m.get("resourceCounts", {}).get("namespaces", {}).items():
    summary = ", ".join(f"{k.replace('.yaml','')}:{v}" for k, v in counts.items())
    print(f"  - {ns}: {summary or '(empty)'}")
PYEOF
}

cmd_status() {
  local env_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --env-file) env_file="$2"; shift 2 ;;
      -h|--help) show_usage; exit 0 ;;
      *) shift ;;
    esac
  done
  load_backup_config "${env_file}" || true

  banner
  log_step "Backup & Restore Subsystem Status"

  echo -e "${BOLD}${CYAN}=== 1. Host Crontab Schedule ===${RESET}"
  local host_cron
  host_cron="$(crontab -l 2>/dev/null | grep -F "${CRON_TAG}" || true)"
  if [[ -n "${host_cron}" ]]; then
    echo "${host_cron}"
  else
    echo "Not configured (run './bin/k8s-ctl backup init --scheduler host-cron' to enable)."
  fi
  echo ""

  echo -e "${BOLD}${CYAN}=== 2. In-Cluster CronJob (${BACKUP_K8S_NS}) ===${RESET}"
  kubectl get cronjob,jobs,pvc -n "${BACKUP_K8S_NS}" 2>/dev/null || echo "Not deployed (optional)."
  echo ""

  echo -e "${BOLD}${CYAN}=== 3. Longhorn BackupTarget & RecurringJobs ===${RESET}"
  if kubectl get namespace longhorn-system >/dev/null 2>&1; then
    kubectl get backuptargets.longhorn.io,recurringjobs.longhorn.io -n longhorn-system 2>/dev/null || true
  else
    echo "longhorn-system namespace not found."
  fi
  echo ""

  local dir="${BACKUP_LOCAL_DIR:-${PROJECT_ROOT}/backups}"
  [[ "${dir}" != /* ]] && dir="${PROJECT_ROOT}/${dir#./}"
  echo -e "${BOLD}${CYAN}=== 4. Latest Local Backup Archive ===${RESET}"
  ls -lh "${dir}"/k8s-backup-*.tar.gz* 2>/dev/null | tail -n 5 || echo "No local archives in ${dir}."
  echo ""
}

main() {
  case "${ACTION}" in
    init|enable) cmd_init "$@" ;;
    disable|uninstall) cmd_disable "$@" ;;
    run) "${SCRIPT_DIR}/run_backup.sh" "$@" ;;
    restore) "${SCRIPT_DIR}/restore_backup.sh" "$@" ;;
    list|ls) cmd_list "$@" ;;
    inspect) cmd_inspect "$@" ;;
    status) cmd_status "$@" ;;
    -h|--help) show_usage; exit 0 ;;
    *)
      log_error "Unknown backup action: ${ACTION}"
      show_usage
      exit 1
      ;;
  esac
}

main "$@"
