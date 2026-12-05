#!/usr/bin/env bash
# ==============================================================================
# Platform Restore Engine (Kubernetes Config & Longhorn Persistent Volumes)
# Location: ./scripts/backup/restore_backup.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

BACKUP_FILE=""
ENV_FILE=""
NS_FILTER=""
CONFIG_ONLY=false
VOLUMES_ONLY=false
PASSPHRASE=""
DRY_RUN=false
AUTO_YES=false
REWRITE_REGISTRY=""
NO_REWRITE_REGISTRY=false
RESTORE_LOCAL_CONFIG=false
LOCAL_CONFIG_DEST=""
EXTRACT_ROOT=""

cleanup() {
  if [[ -n "${EXTRACT_ROOT}" && -d "${EXTRACT_ROOT}" ]]; then
    rm -rf "${EXTRACT_ROOT}"
  fi
}
trap cleanup EXIT

show_usage() {
  cat << EOF
Usage: $(basename "$0") <backup-file|latest> [options]

Restore Kubernetes configuration, Helm namespaces, and Longhorn persistent
volumes (from native Longhorn backups or embedded PVC archives).

Arguments:
  <backup-file|latest>        Path to .tar.gz or .tar.gz.enc archive, or 'latest'

Options:
  -n, --namespace <ns1,ns2>   Restore only specific namespace(s) from the archive
  --config-only               Restore Kubernetes manifests only (skip PVC/Longhorn restore)
  --volumes-only              Restore Longhorn volumes / PVC data only (skip manifests)
  --passphrase <pass>         Decryption passphrase for .tar.gz.enc archives
  --rewrite-registry <o>=<n>  Remap private registry URL in workload images (auto-detected if omitted)
  --no-rewrite-registry       Disable automatic registry URL rewriting
  --restore-local-config      Restore ./config/{dns.env,backup.env,certs} from archive (keeps nodes.env)
  --local-config-dest <dir>   Target directory for --restore-local-config (default: ./config)
  --dry-run                   Validate manifests & preview restore plan without applying
  -y, --yes                   Skip interactive confirmation prompt
  --env-file <path>           Custom backup env file (default: ./config/backup.env)
  -h, --help                  Show this help message

Examples:
  $(basename "$0") latest --dry-run
  $(basename "$0") ./backups/k8s-backup-20261204-020000.tar.gz --yes
  $(basename "$0") ./backups/k8s-backup-20261204-020000.tar.gz.enc --restore-local-config --yes
  $(basename "$0") ./backups/k8s-backup-20261204-020000.tar.gz.enc -n freellmapi --passphrase "..."
EOF
}

parse_args() {
  if [[ $# -eq 0 || "$1" == "-h" || "$1" == "--help" ]]; then
    show_usage
    exit 0
  fi

  BACKUP_FILE="$1"
  shift

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--namespace)
        NS_FILTER="$2"
        shift 2
        ;;
      --config-only)
        CONFIG_ONLY=true
        shift
        ;;
      --volumes-only)
        VOLUMES_ONLY=true
        shift
        ;;
      --passphrase)
        PASSPHRASE="$2"
        shift 2
        ;;
      --rewrite-registry)
        REWRITE_REGISTRY="$2"
        shift 2
        ;;
      --no-rewrite-registry)
        NO_REWRITE_REGISTRY=true
        shift
        ;;
      --restore-local-config)
        RESTORE_LOCAL_CONFIG=true
        shift
        ;;
      --local-config-dest)
        LOCAL_CONFIG_DEST="$2"
        shift 2
        ;;
      --dry-run)
        DRY_RUN=true
        shift
        ;;
      -y|--yes)
        AUTO_YES=true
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
        log_error "Unknown option: $1"
        show_usage
        exit 1
        ;;
    esac
  done
}

resolve_backup_file() {
  local input="$1"
  if [[ "${input}" == "latest" ]]; then
    local dir="${BACKUP_LOCAL_DIR:-${PROJECT_ROOT}/backups}"
    [[ "${dir}" != /* ]] && dir="${PROJECT_ROOT}/${dir#./}"
    local newest
    newest="$(ls -1t "${dir}"/k8s-backup-*.tar.gz* 2>/dev/null | head -n 1 || true)"
    if [[ -z "${newest}" ]]; then
      log_error "No backup archives found in ${dir}."
      exit 1
    fi
    echo "${newest}"
    return 0
  fi

  if [[ -f "${input}" ]]; then
    echo "$(cd "$(dirname "${input}")" && pwd)/$(basename "${input}")"
  elif [[ -f "${PROJECT_ROOT}/${input}" ]]; then
    echo "$(cd "$(dirname "${PROJECT_ROOT}/${input}")" && pwd)/$(basename "${input}")"
  else
    log_error "Backup file not found: ${input}"
    exit 1
  fi
}

extract_archive() {
  local archive="$1"
  EXTRACT_ROOT="$(mktemp -d)"

  local tar_input="${archive}"
  if [[ "${archive}" == *.enc ]]; then
    assert_cmds openssl
    local effective_pass="${PASSPHRASE:-${BACKUP_ENCRYPTION_PASSPHRASE:-}}"
    if [[ -z "${effective_pass}" ]]; then
      if [[ ! -t 0 ]]; then
        log_error "Encrypted archive requires --passphrase or BACKUP_ENCRYPTION_PASSPHRASE."
        exit 1
      fi
      read -r -s -p "Enter backup decryption passphrase: " effective_pass
      echo "" >&2
    fi
    tar_input="${EXTRACT_ROOT}/decrypted.tar.gz"
    if ! BACKUP_PASS_TMP="${effective_pass}" openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 \
      -in "${archive}" -out "${tar_input}" -pass env:BACKUP_PASS_TMP 2>/dev/null; then
      log_error "Failed to decrypt archive (wrong passphrase or corrupted file)."
      exit 1
    fi
  fi

  tar -C "${EXTRACT_ROOT}" -xzf "${tar_input}"
  local bundle_dir
  bundle_dir="$(find "${EXTRACT_ROOT}" -mindepth 1 -maxdepth 2 -name "manifest.json" -exec dirname {} \; | head -n 1 || true)"
  if [[ -z "${bundle_dir}" || ! -f "${bundle_dir}/manifest.json" ]]; then
    log_error "Invalid backup archive: manifest.json not found."
    exit 1
  fi
  echo "${bundle_dir}"
}

restore_longhorn_from_backup() {
  local ns="$1"
  local pvc="$2"
  local pv_name="$3"
  local vol_name="$4"
  local size="$5"
  local access_mode="$6"
  local replicas="$7"
  local sc="$8"
  local backup_url="$9"

  local restored_vol="restore-${vol_name:0:36}"
  local new_pv="${pv_name:-pvc-${restored_vol}}"

  log_info "Restoring Longhorn volume '${restored_vol}' for ${ns}/${pvc} from native backup..."
  kubectl apply -f - >/dev/null <<EOF
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: ${restored_vol}
  namespace: longhorn-system
spec:
  fromBackup: "${backup_url}"
  size: "${size}"
  numberOfReplicas: ${replicas}
  accessMode: "$( [[ "${access_mode}" == "ReadWriteMany" ]] && echo "rwx" || echo "rwo" )"
EOF

  local deadline=$((SECONDS + 300))
  while [[ ${SECONDS} -lt ${deadline} ]]; do
    local st req
    st="$(kubectl get volumes.longhorn.io "${restored_vol}" -n longhorn-system -o jsonpath='{.status.state}' 2>/dev/null || echo "")"
    req="$(kubectl get volumes.longhorn.io "${restored_vol}" -n longhorn-system -o jsonpath='{.status.restoreRequired}' 2>/dev/null || echo "true")"
    if [[ "${st}" == "detached" && "${req}" == "false" ]]; then
      break
    fi
    sleep 3
  done

  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: ${new_pv}
spec:
  capacity:
    storage: "${size}"
  volumeMode: Filesystem
  accessModes:
    - ${access_mode}
  persistentVolumeReclaimPolicy: Delete
  storageClassName: ${sc:-longhorn}
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: ${restored_vol}
    volumeAttributes:
      numberOfReplicas: "${replicas}"
      staleReplicaTimeout: "30"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvc}
  namespace: ${ns}
spec:
  accessModes:
    - ${access_mode}
  storageClassName: ${sc:-longhorn}
  volumeName: ${new_pv}
  resources:
    requests:
      storage: "${size}"
EOF
  log_success "Restored Longhorn volume & bound PVC ${ns}/${pvc} -> ${restored_vol}"
}

restore_embedded_pvc_data() {
  local ns="$1"
  local pvc="$2"
  local tar_file="$3"
  local expected_sha="$4"

  if [[ -n "${expected_sha}" ]]; then
    local actual_sha
    actual_sha="$(sha256sum "${tar_file}" | awk '{print $1}')"
    if [[ "${actual_sha}" != "${expected_sha}" ]]; then
      log_error "SHA-256 mismatch for ${tar_file} (expected ${expected_sha}, got ${actual_sha})."
      exit 1
    fi
  fi

  log_info "Waiting for PVC ${ns}/${pvc} to become Bound..."
  local deadline=$((SECONDS + 90))
  while [[ ${SECONDS} -lt ${deadline} ]]; do
    local phase
    phase="$(kubectl get pvc "${pvc}" -n "${ns}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")"
    [[ "${phase}" == "Bound" ]] && break
    sleep 2
  done

  local phase
  phase="$(kubectl get pvc "${pvc}" -n "${ns}" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")"
  if [[ "${phase}" != "Bound" ]]; then
    log_error "PVC ${ns}/${pvc} did not bind within 90s (current phase: ${phase})."
    exit 1
  fi

  local helper_pod="k8s-restore-writer-${RANDOM}"
  log_info "Restoring filesystem data into ${ns}/${pvc} via helper pod '${helper_pod}'..."
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${helper_pod}
  namespace: ${ns}
spec:
  restartPolicy: Never
  containers:
  - name: writer
    image: busybox:1.36
    command: ["sleep", "1800"]
    volumeMounts:
    - name: data
      mountPath: /restore-data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: ${pvc}
EOF

  kubectl wait --for=condition=Ready "pod/${helper_pod}" -n "${ns}" --timeout=90s >/dev/null
  kubectl exec -n "${ns}" "${helper_pod}" -- sh -c 'find /restore-data -mindepth 1 -maxdepth 1 ! -name "lost+found" -exec rm -rf {} +'
  gunzip -c "${tar_file}" | kubectl exec -i -n "${ns}" "${helper_pod}" -- tar -C /restore-data -xf -
  kubectl delete pod "${helper_pod}" -n "${ns}" --wait=true --ignore-not-found=true >/dev/null
  log_success "Restored PVC filesystem data for ${ns}/${pvc}"
}

apply_yaml_if_exists() {
  local file="$1"
  local ns="${2:-}"
  [[ ! -f "${file}" ]] && return 0
  if [[ -n "${ns}" ]]; then
    kubectl apply -n "${ns}" -f "${file}"
  else
    kubectl apply -f "${file}"
  fi
}

# Apply cluster-scoped immutable resources (StorageClass, IngressClass) only when missing
apply_cluster_create_missing() {
  local yaml_file="$1"
  [[ ! -f "${yaml_file}" ]] && return 0

  python3 - "${yaml_file}" << 'PYEOF'
import subprocess, sys, yaml

with open(sys.argv[1]) as f:
    docs = [d for d in yaml.safe_load_all(f) if isinstance(d, dict)]

for doc in docs:
    kind = doc.get("kind", "")
    name = (doc.get("metadata") or {}).get("name", "")
    if not kind or not name:
        continue
    res = subprocess.run(["kubectl", "get", kind.lower(), name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if res.returncode == 0:
        print(f"[INFO] Skipping existing {kind}/{name} (immutable cluster resource).", file=sys.stderr)
        continue
    raw = yaml.safe_dump(doc, sort_keys=False)
    subprocess.run(["kubectl", "apply", "-f", "-"], input=raw, text=True, check=True)
PYEOF
}

# Rewrite container image prefixes from old cluster registry to new cluster registry in workload YAMLs
rewrite_workload_registries() {
  local bundle_dir="$1"
  local old_reg="$2"
  local new_reg="$3"

  [[ -z "${old_reg}" || -z "${new_reg}" || "${old_reg}" == "${new_reg}" ]] && return 0

  local count
  count="$(python3 - "${bundle_dir}" "${old_reg}" "${new_reg}" << 'PYEOF'
import glob, os, sys, yaml

bundle_dir, old_reg, new_reg = sys.argv[1], sys.argv[2], sys.argv[3]
prefix = old_reg.rstrip("/") + "/"
new_prefix = new_reg.rstrip("/") + "/"
rewrites = 0

def rewrite_obj(obj):
    global rewrites
    if isinstance(obj, dict):
        img = obj.get("image")
        if isinstance(img, str) and img.startswith(prefix):
            obj["image"] = new_prefix + img[len(prefix):]
            rewrites += 1
        for v in obj.values():
            rewrite_obj(v)
    elif isinstance(obj, list):
        for item in obj:
            rewrite_obj(item)

for pat in ("deployments.yaml", "statefulsets.yaml", "daemonsets.yaml", "cronjobs.yaml"):
    for ypath in glob.glob(os.path.join(bundle_dir, "namespaces", "*", pat)):
        with open(ypath) as f:
            docs = [d for d in yaml.safe_load_all(f) if d is not None]
        before = rewrites
        for d in docs:
            rewrite_obj(d)
        if rewrites > before:
            with open(ypath, "w") as out:
                yaml.safe_dump_all(docs, out, sort_keys=False)

print(rewrites)
PYEOF
)"
  if [[ "${count}" -gt 0 ]]; then
    log_info "Rewrote ${count} workload image reference(s): ${old_reg} -> ${new_reg}"
  fi
}

# Restore ./config/{dns.env,backup.env,certs} while preserving the new cluster's nodes.env & kubeconfig.yaml
restore_local_config() {
  local bundle_dir="$1"
  local dest_dir="${2:-${PROJECT_ROOT}/config}"
  local src_dir="${bundle_dir}/local-config"

  if [[ ! -d "${src_dir}" ]]; then
    log_warn "Archive has no local-config/ directory (was not created with --include-local-config)."
    return 0
  fi

  mkdir -p "${dest_dir}"
  log_step "Restoring Platform Local Config into ${dest_dir}..."

  for env_name in dns.env backup.env; do
    if [[ -f "${src_dir}/${env_name}" ]]; then
      cp -f "${src_dir}/${env_name}" "${dest_dir}/${env_name}"
      chmod 600 "${dest_dir}/${env_name}"
      log_success "Restored ${env_name} (mode 0600)"
    fi
  done

  if [[ -f "${src_dir}/nodes.env" ]]; then
    if [[ -f "${dest_dir}/nodes.env" ]]; then
      cp -f "${src_dir}/nodes.env" "${dest_dir}/nodes.env.restored-ref"
      chmod 600 "${dest_dir}/nodes.env.restored-ref"
      log_info "Preserved existing nodes.env (archived copy saved as nodes.env.restored-ref)"
    else
      cp -f "${src_dir}/nodes.env" "${dest_dir}/nodes.env"
      chmod 600 "${dest_dir}/nodes.env"
      log_success "Restored nodes.env (mode 0600)"
    fi
  fi

  if [[ -d "${src_dir}/certs" ]]; then
    mkdir -p "${dest_dir}/certs"
    cp -a "${src_dir}/certs/." "${dest_dir}/certs/"
    chmod 700 "${dest_dir}/certs"
    find "${dest_dir}/certs" -type f -exec chmod 600 {} +
    log_success "Restored CA & client certificates into ${dest_dir}/certs/"
  fi
}

# Ensure Longhorn BackupTarget/default is configured when restoring native Longhorn fromBackup volumes
ensure_longhorn_backup_target_ready() {
  local bundle_dir="$1"

  local avail
  avail="$(kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.status.available}' 2>/dev/null || echo "false")"
  [[ "${avail}" == "true" ]] && return 0

  local target_env="${ENV_FILE}"
  if [[ -z "${LONGHORN_BACKUP_TARGET_URL:-}" && -f "${bundle_dir}/local-config/backup.env" ]]; then
    load_backup_config "${bundle_dir}/local-config/backup.env" || true
    target_env="${bundle_dir}/local-config/backup.env"
  fi

  if [[ -n "${LONGHORN_BACKUP_TARGET_URL:-}" ]]; then
    log_step "Initializing Longhorn BackupTarget on fresh cluster before volume restore..."
    local init_args=(init --scheduler none)
    [[ -n "${target_env}" ]] && init_args+=(--env-file "${target_env}")
    "${SCRIPT_DIR}/manage_backup.sh" "${init_args[@]}"

    local deadline=$((SECONDS + 30))
    while [[ ${SECONDS} -lt ${deadline} ]]; do
      avail="$(kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.status.available}' 2>/dev/null || echo "false")"
      [[ "${avail}" == "true" ]] && break
      sleep 2
    done
    if [[ "${avail}" != "true" ]]; then
      log_warn "Longhorn BackupTarget/default did not report available=true within 30s; continuing restore attempt."
    fi
  else
    log_warn "Longhorn BackupTarget/default is unavailable and LONGHORN_BACKUP_TARGET_URL is unset; native fromBackup volume restores may fail."
  fi
}

main() {
  parse_args "$@"
  load_nodes_config || true
  load_backup_config "${ENV_FILE}" || true

  assert_cmds kubectl jq tar gzip python3

  if [[ "${CONFIG_ONLY}" == "true" && "${VOLUMES_ONLY}" == "true" ]]; then
    log_error "Cannot combine --config-only and --volumes-only."
    exit 1
  fi

  local resolved_file
  resolved_file="$(resolve_backup_file "${BACKUP_FILE}")"

  banner
  log_step "Preparing Restore from: $(basename "${resolved_file}")"

  local bundle_dir
  bundle_dir="$(extract_archive "${resolved_file}")"
  local manifest="${bundle_dir}/manifest.json"

  local created_at k8s_ver src_registry target_ns=()
  created_at="$(jq -r '.createdAtUTC // "unknown"' "${manifest}")"
  k8s_ver="$(jq -r '.kubernetesVersion // "unknown"' "${manifest}")"
  src_registry="$(jq -r '.registryEndpoint // empty' "${manifest}")"
  mapfile -t target_ns < <(python3 - "${manifest}" "${NS_FILTER}" << 'PYEOF'
import json, sys
m = json.load(open(sys.argv[1]))
avail = m.get("namespaces", [])
flt = [x.strip() for x in sys.argv[2].split(",") if x.strip()]
if flt:
    selected = [ns for ns in flt if ns in avail]
    for ns in flt:
        if ns not in avail:
            sys.stderr.write(f"[WARN] Namespace '{ns}' not present in backup archive.\n")
else:
    selected = list(avail)
# Restore 'registry' namespace first so private images are available before app pods pull
if "registry" in selected:
    selected = ["registry"] + [ns for ns in selected if ns != "registry"]
for ns in selected:
    print(ns)
PYEOF
)

  if [[ ${#target_ns[@]} -eq 0 ]]; then
    log_error "No matching namespaces found in backup archive."
    exit 1
  fi

  local old_reg="" new_reg=""
  local active_reg="${REGISTRY_HOST:-registry.local.cluster}:${REGISTRY_PORT:-5000}"
  if [[ "${NO_REWRITE_REGISTRY}" == "false" ]]; then
    if [[ -n "${REWRITE_REGISTRY}" && "${REWRITE_REGISTRY}" == *=* ]]; then
      old_reg="${REWRITE_REGISTRY%%=*}"
      new_reg="${REWRITE_REGISTRY#*=}"
    elif [[ -n "${src_registry}" && "${src_registry}" != "${active_reg}" ]]; then
      old_reg="${src_registry}"
      new_reg="${active_reg}"
    fi
  fi

  echo -e "${BOLD}Backup Created (UTC):${RESET} ${created_at}"
  echo -e "${BOLD}Source K8s Version  :${RESET} ${k8s_ver}"
  [[ -n "${src_registry}" ]] && echo -e "${BOLD}Source Registry     :${RESET} ${src_registry}"
  [[ -n "${old_reg}" && -n "${new_reg}" && "${old_reg}" != "${new_reg}" ]] && echo -e "${BOLD}Registry Rewrite    :${RESET} ${old_reg} -> ${new_reg}"
  echo -e "${BOLD}Target Namespaces   :${RESET} ${target_ns[*]}"
  echo -e "${BOLD}Restore Config      :${RESET} $([[ "${VOLUMES_ONLY}" == "true" ]] && echo "no (--volumes-only)" || echo "yes")"
  echo -e "${BOLD}Restore Volumes     :${RESET} $([[ "${CONFIG_ONLY}" == "true" ]] && echo "no (--config-only)" || echo "yes")"
  echo -e "${BOLD}Restore Local Config:${RESET} $([[ "${RESTORE_LOCAL_CONFIG}" == "true" ]] && echo "yes" || echo "no")"
  echo ""

  if [[ -n "${old_reg}" && -n "${new_reg}" && "${old_reg}" != "${new_reg}" ]]; then
    rewrite_workload_registries "${bundle_dir}" "${old_reg}" "${new_reg}"
  fi

  if [[ "${DRY_RUN}" == "true" ]]; then
    log_step "[DRY-RUN] Validating Backup Manifests Against Cluster API"
    if [[ "${VOLUMES_ONLY}" == "false" && -z "${NS_FILTER}" ]]; then
      for cf in storageclasses.yaml ingressclasses.yaml clusterissuers.yaml; do
        if [[ -f "${bundle_dir}/cluster/${cf}" ]]; then
          kubectl apply --dry-run=client -f "${bundle_dir}/cluster/${cf}" >/dev/null && log_success "Validated cluster/${cf}"
        fi
      done
    fi
    for ns in "${target_ns[@]}"; do
      local ndir="${bundle_dir}/namespaces/${ns}"
      for yf in "${ndir}"/*.yaml; do
        [[ -f "${yf}" ]] || continue
        kubectl apply --dry-run=client -n "${ns}" -f "${yf}" >/dev/null
        log_success "Validated ${ns}/$(basename "${yf}")"
      done
    done
    log_step "[DRY-RUN] Volume / PVC Restore Plan"
    jq -r --arg nsc "$(IFS=,; echo "${target_ns[*]}")" '
      ($nsc | split(",")) as $allow |
      (.pvcArchives // [])[] | select(.namespace as $n | $allow | index($n)) |
      "  - [Embedded PVC Data] \(.namespace)/\(.pvcName) <- \(.file) (\(.bytes) bytes)"
    ' "${manifest}"
    jq -r --arg nsc "$(IFS=,; echo "${target_ns[*]}")" '
      ($nsc | split(",")) as $allow |
      (.longhornVolumes // [])[] | select((.namespace as $n | $allow | index($n)) and (.backupURL // "") != "") |
      "  - [Longhorn Backup]   \(.namespace)/\(.pvcName) <- \(.backupURL)"
    ' "${manifest}"
    return 0
  fi

  if [[ "${AUTO_YES}" == "false" ]]; then
    read -r -p "Proceed with restore into cluster? [y/N]: " confirm
    if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
      log_warn "Restore cancelled."
      exit 0
    fi
  fi

  # 0. Optional Local Platform Config Restore
  if [[ "${RESTORE_LOCAL_CONFIG}" == "true" ]]; then
    restore_local_config "${bundle_dir}" "${LOCAL_CONFIG_DEST}"
  fi

  # 1. Cluster-scoped resources (only when full restore)
  if [[ "${VOLUMES_ONLY}" == "false" && -z "${NS_FILTER}" ]]; then
    log_step "Restoring Cluster-Scoped Configuration..."
    apply_cluster_create_missing "${bundle_dir}/cluster/storageclasses.yaml"
    apply_cluster_create_missing "${bundle_dir}/cluster/ingressclasses.yaml"
    apply_yaml_if_exists "${bundle_dir}/cluster/clusterissuers.yaml"
    if [[ -f "${bundle_dir}/longhorn/recurringjobs-sanitized.yaml" ]] && kubectl get namespace longhorn-system >/dev/null 2>&1; then
      apply_yaml_if_exists "${bundle_dir}/longhorn/recurringjobs-sanitized.yaml" "longhorn-system"
    fi
  fi

  # 1b. Ensure Longhorn BackupTarget is ready if restoring native fromBackup volumes
  if [[ "${CONFIG_ONLY}" == "false" ]]; then
    local needs_lh_target
    needs_lh_target="$(jq --arg nsc "$(IFS=,; echo "${target_ns[*]}")" '
      ($nsc | split(",")) as $allow |
      [(.longhornVolumes // [])[] | select((.namespace as $n | $allow | index($n)) and (.backupURL // "") != "")] | length
    ' "${manifest}")"
    if [[ "${needs_lh_target}" -gt 0 ]] && kubectl get namespace longhorn-system >/dev/null 2>&1; then
      ensure_longhorn_backup_target_ready "${bundle_dir}"
    fi
  fi

  # 2. Per-namespace restore
  for ns in "${target_ns[@]}"; do
    local ndir="${bundle_dir}/namespaces/${ns}"
    log_step "Restoring Namespace: ${ns}"
    kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

    if [[ "${VOLUMES_ONLY}" == "false" ]]; then
      for base_f in serviceaccounts.yaml roles.yaml rolebindings.yaml configmaps.yaml secrets.yaml helm-releases.yaml; do
        apply_yaml_if_exists "${ndir}/${base_f}" "${ns}"
      done
    fi

    if [[ "${CONFIG_ONLY}" == "false" ]]; then
      # Scale down existing workloads if restoring embedded data onto existing RWO PVCs
      local has_pvc_data
      has_pvc_data="$(jq --arg ns "${ns}" '[(.pvcArchives // [])[] | select(.namespace == $ns)] | length' "${manifest}")"
      if [[ "${has_pvc_data}" -gt 0 ]]; then
        for kind in deployment statefulset; do
          for wname in $(kubectl get "${kind}" -n "${ns}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
            kubectl scale "${kind}/${wname}" -n "${ns}" --replicas=0 >/dev/null 2>&1 || true
          done
        done
      fi

      # Restore Longhorn native fromBackup volumes for PVCs that do not exist yet & lack embedded tarballs
      while IFS=$'\t' read -r pvc pv_name vol_name sz acc rep sc burl; do
        [[ -z "${pvc}" || -z "${burl}" ]] && continue
        if [[ -f "${bundle_dir}/pvc-data/${ns}__${pvc}.tar.gz" ]]; then
          continue
        fi
        if ! kubectl get pvc "${pvc}" -n "${ns}" >/dev/null 2>&1; then
          restore_longhorn_from_backup "${ns}" "${pvc}" "${pv_name}" "${vol_name}" "${sz}" "${acc}" "${rep}" "${sc}" "${burl}"
        fi
      done < <(jq -r --arg ns "${ns}" '
        (.longhornVolumes // [])[] | select(.namespace == $ns and (.backupURL // "") != "") |
        "\(.pvcName)\t\(.pvName)\t\(.volumeName)\t\(.size)\t\(.accessMode)\t\(.numberOfReplicas)\t\(.storageClass)\t\(.backupURL)"
      ' "${manifest}")

      # Apply remaining PVCs from pvcs.yaml (kubectl apply handles missing PVCs cleanly; existing Bound PVCs remain untouched)
      if [[ -f "${ndir}/pvcs.yaml" ]]; then
        apply_yaml_if_exists "${ndir}/pvcs.yaml" "${ns}"
      fi

      # Stream embedded PVC tarballs back into Bound PVCs
      while IFS=$'\t' read -r pvc rel_file sha; do
        [[ -z "${pvc}" ]] && continue
        restore_embedded_pvc_data "${ns}" "${pvc}" "${bundle_dir}/${rel_file}" "${sha}"
      done < <(jq -r --arg ns "${ns}" '
        (.pvcArchives // [])[] | select(.namespace == $ns) | "\(.pvcName)\t\(.file)\t\(.sha256 // "")"
      ' "${manifest}")
    fi

    if [[ "${VOLUMES_ONLY}" == "false" ]]; then
      for net_f in services.yaml policies.yaml certificates.yaml ingresses.yaml; do
        apply_yaml_if_exists "${ndir}/${net_f}" "${ns}"
      done
      for wk_f in deployments.yaml statefulsets.yaml daemonsets.yaml cronjobs.yaml; do
        apply_yaml_if_exists "${ndir}/${wk_f}" "${ns}"
      done

      for dep in $(kubectl get deployment -n "${ns}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
        log_info "Waiting for deployment/${dep} rollout in '${ns}'..."
        kubectl rollout status "deployment/${dep}" -n "${ns}" --timeout=120s
      done
      for sts in $(kubectl get statefulset -n "${ns}" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true); do
        log_info "Waiting for statefulset/${sts} rollout in '${ns}'..."
        kubectl rollout status "statefulset/${sts}" -n "${ns}" --timeout=120s
      done
    fi
  done

  echo ""
  log_success "Restore completed cleanly for namespace(s): ${target_ns[*]}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
