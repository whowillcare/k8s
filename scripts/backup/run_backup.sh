#!/usr/bin/env bash
# ==============================================================================
# Platform Backup Runner (Kubernetes Config, Helm State, & Longhorn Storage)
# Location: ./scripts/backup/run_backup.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

KUBECONFIG_PATH="${PROJECT_ROOT}/config/kubeconfig.yaml"
if [[ -f "${KUBECONFIG_PATH}" ]]; then
  export KUBECONFIG="${KUBECONFIG_PATH}"
fi

ENV_FILE=""
NS_FILTER=""
OUTPUT_DIR=""
INCLUDE_PVC_DATA=""
SKIP_LONGHORN=false
INCLUDE_LOCAL_CONFIG=""
INCLUDE_HELM_SECRETS=""
ENCRYPT_ARCHIVE=false
PASSPHRASE=""
SCHEDULED_MODE=false
STAGE_ROOT=""

cleanup() {
  if [[ -n "${STAGE_ROOT}" && -d "${STAGE_ROOT}" ]]; then
    rm -rf "${STAGE_ROOT}"
  fi
}
trap cleanup EXIT

show_usage() {
  cat << EOF
Usage: $(basename "$0") [options]

Create a timestamped backup archive of Kubernetes configuration, Helm release
metadata, Longhorn storage state/backups, and optional live PVC filesystem data.

Options:
  -n, --namespace <ns1,ns2>   Comma-separated namespaces to back up (default: all non-system)
  -o, --output <dir>          Output directory for archives (default: BACKUP_LOCAL_DIR or ./backups)
  --include-pvc-data          Archive live PVC filesystem data inside the backup tarball
  --skip-longhorn             Skip triggering Longhorn native backups (still exports metadata)
  --include-local-config      Include ./config/{nodes.env,dns.env,backup.env,certs} in archive
  --include-helm-secrets      Include Helm release Secrets (for 'helm list' after fresh restore)
  --encrypt                   Encrypt output archive with AES-256-CBC (PBKDF2) -> .tar.gz.enc
  --passphrase <pass>         Passphrase for encryption (overrides BACKUP_ENCRYPTION_PASSPHRASE)
  --env-file <path>           Custom backup env file (default: ./config/backup.env)
  --scheduled                 Quiet marker for scheduled cron runs
  -h, --help                  Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") -n freellmapi --include-pvc-data
  $(basename "$0") --include-pvc-data --encrypt --passphrase "my-strong-pass"
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n|--namespace)
        NS_FILTER="$2"
        shift 2
        ;;
      -o|--output)
        OUTPUT_DIR="$2"
        shift 2
        ;;
      --include-pvc-data)
        INCLUDE_PVC_DATA="true"
        shift
        ;;
      --skip-longhorn)
        SKIP_LONGHORN=true
        shift
        ;;
      --include-local-config)
        INCLUDE_LOCAL_CONFIG="true"
        shift
        ;;
      --include-helm-secrets)
        INCLUDE_HELM_SECRETS="true"
        shift
        ;;
      --encrypt)
        ENCRYPT_ARCHIVE=true
        shift
        ;;
      --passphrase)
        PASSPHRASE="$2"
        ENCRYPT_ARCHIVE=true
        shift 2
        ;;
      --env-file)
        ENV_FILE="$2"
        shift 2
        ;;
      --scheduled)
        SCHEDULED_MODE=true
        shift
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

resolve_target_namespaces() {
  local include_csv="${NS_FILTER:-${BACKUP_INCLUDE_NAMESPACES:-}}"
  local exclude_csv="${BACKUP_EXCLUDE_NAMESPACES:-kube-system,kube-public,kube-node-lease,longhorn-system,cert-manager,nginx-ingress,k8s-backup}"

  python3 -c '
import json, subprocess, sys

inc = [x.strip() for x in sys.argv[1].split(",") if x.strip()]
exc = {x.strip() for x in sys.argv[2].split(",") if x.strip()}
raw = subprocess.check_output(["kubectl", "get", "namespaces", "-o", "json"], text=True)
items = json.loads(raw).get("items", [])
active = [i["metadata"]["name"] for i in items if i.get("status", {}).get("phase") != "Terminating"]

if inc:
    missing = [n for n in inc if n not in active]
    if missing:
        sys.stderr.write(f"[WARN] Requested namespace(s) not found or terminating: {missing}\n")
    selected = [n for n in inc if n in active]
else:
    selected = [n for n in active if n not in exc]

for n in selected:
    print(n)
' "${include_csv}" "${exclude_csv}"
}

export_sanitized_manifests() {
  local stage_dir="$1"
  local include_helm_secrets="$2"
  shift 2
  local namespaces=("$@")

  local ns_csv
  ns_csv="$(IFS=,; echo "${namespaces[*]}")"

  python3 - "${stage_dir}" "${ns_csv}" "${include_helm_secrets}" << 'PYEOF'
import json, os, subprocess, sys, yaml

stage_dir = sys.argv[1]
namespaces = [x for x in sys.argv[2].split(",") if x]
include_helm_secrets = (sys.argv[3] == "true")

cluster_dir = os.path.join(stage_dir, "cluster")
ns_root = os.path.join(stage_dir, "namespaces")
os.makedirs(cluster_dir, exist_ok=True)
os.makedirs(ns_root, exist_ok=True)

STRIP_ANNOTATIONS = {
    "kubectl.kubernetes.io/last-applied-configuration",
    "deployment.kubernetes.io/revision",
    "pv.kubernetes.io/bind-completed",
    "pv.kubernetes.io/bound-by-controller",
    "volume.beta.kubernetes.io/storage-provisioner",
    "volume.kubernetes.io/storage-provisioner",
    "volume.kubernetes.io/selected-node",
}

def kubectl_json(args):
    try:
        out = subprocess.check_output(["kubectl"] + args + ["-o", "json"], stderr=subprocess.DEVNULL, text=True)
        return json.loads(out).get("items", [])
    except Exception:
        return []

def crd_exists(name):
    return subprocess.run(["kubectl", "get", "crd", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

def sanitize(obj):
    obj = json.loads(json.dumps(obj))
    obj.pop("status", None)
    meta = obj.get("metadata", {})
    for k in ("uid", "resourceVersion", "generation", "creationTimestamp", "managedFields", "selfLink", "deletionTimestamp", "deletionGracePeriodSeconds", "finalizers"):
        meta.pop(k, None)
    anns = meta.get("annotations") or {}
    for ak in list(anns.keys()):
        if ak in STRIP_ANNOTATIONS or ak.startswith("cni.projectcalico.org/"):
            anns.pop(ak, None)
    if not anns:
        meta.pop("annotations", None)
    else:
        meta["annotations"] = anns

    kind = obj.get("kind", "")
    spec = obj.get("spec")
    if isinstance(spec, dict):
        if kind == "PersistentVolumeClaim":
            spec.pop("volumeName", None)
        elif kind == "Service":
            if spec.get("clusterIP") != "None":
                spec.pop("clusterIP", None)
                spec.pop("clusterIPs", None)
        elif kind == "ServiceAccount":
            obj.pop("secrets", None)
    return obj

def write_yaml(path, docs):
    if not docs:
        return 0
    with open(path, "w") as f:
        yaml.safe_dump_all(docs, f, sort_keys=False)
    return len(docs)

counts = {"cluster": {}, "namespaces": {}}

# 1. Cluster-scoped resources
cluster_specs = [
    ("storageclasses.yaml", ["get", "storageclass"], None),
    ("ingressclasses.yaml", ["get", "ingressclass"], None),
    ("namespaces.yaml", ["get", "namespace"], lambda o: o["metadata"]["name"] in namespaces),
]
if crd_exists("clusterissuers.cert-manager.io"):
    cluster_specs.append(("clusterissuers.yaml", ["get", "clusterissuer"], None))

for fname, cmd, pred in cluster_specs:
    items = kubectl_json(cmd)
    if pred:
        items = [i for i in items if pred(i)]
    cleaned = [sanitize(i) for i in items]
    n = write_yaml(os.path.join(cluster_dir, fname), cleaned)
    if n:
        counts["cluster"][fname] = n

# 2. Namespaced resources
ns_specs = [
    ("serviceaccounts.yaml", ["get", "serviceaccount"], lambda o: o["metadata"]["name"] != "default"),
    ("roles.yaml", ["get", "role"], None),
    ("rolebindings.yaml", ["get", "rolebinding"], None),
    ("configmaps.yaml", ["get", "configmap"], lambda o: o["metadata"]["name"] not in ("kube-root-ca.crt", "istio-ca-root-cert")),
    ("secrets.yaml", ["get", "secret"], lambda o: o.get("type") not in ("kubernetes.io/service-account-token", "helm.sh/release.v1")),
    ("pvcs.yaml", ["get", "pvc"], None),
    ("services.yaml", ["get", "service"], lambda o: o["metadata"]["name"] != "kubernetes"),
    ("ingresses.yaml", ["get", "ingress"], None),
    ("deployments.yaml", ["get", "deployment"], None),
    ("statefulsets.yaml", ["get", "statefulset"], None),
    ("daemonsets.yaml", ["get", "daemonset"], None),
    ("cronjobs.yaml", ["get", "cronjob"], None),
]
if crd_exists("policies.k8s.nginx.org"):
    ns_specs.append(("policies.yaml", ["get", "policies.k8s.nginx.org"], None))
if crd_exists("certificates.cert-manager.io"):
    ns_specs.append(("certificates.yaml", ["get", "certificates.cert-manager.io"], None))
if include_helm_secrets:
    ns_specs.append(("helm-releases.yaml", ["get", "secret"], lambda o: o.get("type") == "helm.sh/release.v1"))

for ns in namespaces:
    ndir = os.path.join(ns_root, ns)
    os.makedirs(ndir, exist_ok=True)
    counts["namespaces"][ns] = {}
    for fname, cmd, pred in ns_specs:
        items = kubectl_json(cmd + ["-n", ns])
        if pred:
            items = [i for i in items if pred(i)]
        cleaned = [sanitize(i) for i in items]
        n = write_yaml(os.path.join(ndir, fname), cleaned)
        if n:
            counts["namespaces"][ns][fname] = n

with open(os.path.join(stage_dir, "_resource_counts.json"), "w") as f:
    json.dump(counts, f, indent=2)
PYEOF
}

export_helm_state() {
  local stage_dir="$1"
  shift
  local namespaces=("$@")
  local helm_dir="${stage_dir}/helm"
  mkdir -p "${helm_dir}"

  if ! has_cmd helm; then
    echo "[]" > "${helm_dir}/releases.json"
    return 0
  fi

  local all_releases
  all_releases="$(helm list -A -o json 2>/dev/null || echo "[]")"
  echo "${all_releases}" > "${helm_dir}/releases.json"

  local ns_csv
  ns_csv="$(IFS=,; echo "${namespaces[*]}")"
  while IFS=$'\t' read -r rel ns; do
    [[ -z "${rel}" || -z "${ns}" ]] && continue
    helm get values "${rel}" -n "${ns}" --all -o yaml > "${helm_dir}/${ns}__${rel}-values.yaml" 2>/dev/null || true
  done < <(echo "${all_releases}" | jq -r --arg nsc "${ns_csv}" '
    ($nsc | split(",")) as $allow |
    .[] | select(.namespace as $n | $allow | index($n)) | "\(.name)\t\(.namespace)"
  ')
}

export_and_trigger_longhorn() {
  local stage_dir="$1"
  local backup_id="$2"
  shift 2
  local namespaces=("$@")

  local lh_dir="${stage_dir}/longhorn"
  mkdir -p "${lh_dir}"

  if ! kubectl get namespace longhorn-system >/dev/null 2>&1; then
    echo "[]" > "${lh_dir}/volumes.json"
    return 0
  fi

  # Export Longhorn settings, recurringjobs, backuptargets (+ sanitized RecurringJobs for fresh restore)
  kubectl get settings.longhorn.io -n longhorn-system -o yaml > "${lh_dir}/settings.yaml" 2>/dev/null || true
  kubectl get recurringjobs.longhorn.io -n longhorn-system -o yaml > "${lh_dir}/recurringjobs.yaml" 2>/dev/null || true
  kubectl get backuptargets.longhorn.io -n longhorn-system -o yaml > "${lh_dir}/backuptargets.yaml" 2>/dev/null || true
  python3 - "${lh_dir}/recurringjobs.yaml" "${lh_dir}/recurringjobs-sanitized.yaml" << 'PYEOF' 2>/dev/null || true
import sys, yaml
src, dst = sys.argv[1], sys.argv[2]
with open(src) as f:
    raw = yaml.safe_load(f) or {}
items = raw.get("items") or []
cleaned = []
for obj in items:
    obj.pop("status", None)
    meta = obj.get("metadata", {})
    for k in ("uid", "resourceVersion", "generation", "creationTimestamp", "managedFields", "selfLink"):
        meta.pop(k, None)
    cleaned.append(obj)
if cleaned:
    with open(dst, "w") as out:
        yaml.safe_dump_all(cleaned, out, sort_keys=False)
PYEOF

  local target_avail target_url
  target_avail="$(kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.status.available}' 2>/dev/null || echo "false")"
  target_url="$(kubectl get backuptargets.longhorn.io default -n longhorn-system -o jsonpath='{.spec.backupTargetURL}' 2>/dev/null || true)"

  local ns_csv
  ns_csv="$(IFS=,; echo "${namespaces[*]}")"

  # Build PVC -> Longhorn Volume mapping
  python3 - "${lh_dir}/volumes.json" "${ns_csv}" "${target_url}" << 'PYEOF'
import json, subprocess, sys

out_path, ns_csv, target_url = sys.argv[1], sys.argv[2], sys.argv[3]
allow = {x for x in ns_csv.split(",") if x}

pvcs = json.loads(subprocess.check_output(["kubectl", "get", "pvc", "-A", "-o", "json"], text=True)).get("items", [])
pvs_raw = json.loads(subprocess.check_output(["kubectl", "get", "pv", "-o", "json"], text=True)).get("items", [])
lh_vols_raw = json.loads(subprocess.check_output(["kubectl", "get", "volumes.longhorn.io", "-n", "longhorn-system", "-o", "json"], text=True)).get("items", [])

pv_map = {pv["metadata"]["name"]: pv for pv in pvs_raw}
lh_map = {v["metadata"]["name"]: v for v in lh_vols_raw}

records = []
for pvc in pvcs:
    ns = pvc["metadata"]["namespace"]
    if ns not in allow:
        continue
    pvc_name = pvc["metadata"]["name"]
    pv_name = pvc.get("spec", {}).get("volumeName", "")
    pv = pv_map.get(pv_name, {})
    csi = pv.get("spec", {}).get("csi", {})
    if csi.get("driver") != "driver.longhorn.io":
        continue
    vol_name = csi.get("volumeHandle") or pv_name
    lh_v = lh_map.get(vol_name, {})
    lh_spec = lh_v.get("spec", {})
    records.append({
        "namespace": ns,
        "pvcName": pvc_name,
        "pvName": pv_name,
        "volumeName": vol_name,
        "storageClass": pvc.get("spec", {}).get("storageClassName", ""),
        "accessMode": (pvc.get("spec", {}).get("accessModes") or ["ReadWriteOnce"])[0],
        "size": str(lh_spec.get("size") or pvc.get("status", {}).get("capacity", {}).get("storage", "")),
        "numberOfReplicas": int(lh_spec.get("numberOfReplicas") or 1),
        "state": lh_v.get("status", {}).get("state", ""),
        "backupTargetURL": target_url,
        "backupName": "",
        "backupURL": "",
    })

with open(out_path, "w") as f:
    json.dump(records, f, indent=2)
PYEOF

  local vol_count
  vol_count="$(jq 'length' "${lh_dir}/volumes.json")"
  if [[ "${vol_count}" -eq 0 ]]; then
    log_info "No Longhorn-backed PVCs found in target namespace(s)."
    return 0
  fi

  if [[ "${target_avail}" == "true" && -n "${target_url}" && "${SKIP_LONGHORN}" == "false" ]]; then
    log_step "Triggering Native Longhorn Incremental Backups (${vol_count} volume(s))..."
    local vol_names
    vol_names="$(jq -r '.[].volumeName' "${lh_dir}/volumes.json")"
    local created_backups=()

    for vname in ${vol_names}; do
      local snap_name="k8sctl-${backup_id}-${vname:0:16}"
      local bkp_name="bkp-${backup_id}-${vname:0:16}"
      kubectl apply -f - >/dev/null <<EOF
apiVersion: longhorn.io/v1beta2
kind: Snapshot
metadata:
  name: ${snap_name}
  namespace: longhorn-system
spec:
  volume: ${vname}
  createSnapshot: true
---
apiVersion: longhorn.io/v1beta2
kind: Backup
metadata:
  name: ${bkp_name}
  namespace: longhorn-system
  labels:
    k8s-ctl-backup: "${backup_id}"
spec:
  snapshotName: ${snap_name}
  backupMode: incremental
EOF
      created_backups+=("${vname}:${bkp_name}")
    done

    # Wait for Longhorn backups to complete (up to 180s)
    local deadline=$((SECONDS + 180))
    while [[ ${SECONDS} -lt ${deadline} ]]; do
      local all_done=true
      for entry in "${created_backups[@]}"; do
        local bname="${entry#*:}"
        local st
        st="$(kubectl get backups.longhorn.io "${bname}" -n longhorn-system -o jsonpath='{.status.state}' 2>/dev/null || echo "")"
        if [[ "${st}" != "Completed" && "${st}" != "Error" ]]; then
          all_done=false
          break
        fi
      done
      [[ "${all_done}" == "true" ]] && break
      sleep 3
    done

    # Record backup URLs back into volumes.json
    for entry in "${created_backups[@]}"; do
      local vname="${entry%%:*}"
      local bname="${entry#*:}"
      local burl bstate
      bstate="$(kubectl get backups.longhorn.io "${bname}" -n longhorn-system -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")"
      burl="$(kubectl get backups.longhorn.io "${bname}" -n longhorn-system -o jsonpath='{.status.url}' 2>/dev/null || true)"
      [[ -z "${burl}" && -n "${target_url}" ]] && burl="${target_url}?backup=${bname}&volume=${vname}"
      if [[ "${bstate}" == "Completed" ]]; then
        log_success "Longhorn backup completed: ${vname} -> ${bname}"
      else
        log_warn "Longhorn backup '${bname}' state: ${bstate}"
      fi
      local tmp_v
      tmp_v="$(mktemp)"
      jq --arg vn "${vname}" --arg bn "${bname}" --arg bu "${burl}" --arg bs "${bstate}" '
        map(if .volumeName == $vn then . + {backupName: $bn, backupURL: $bu, backupState: $bs} else . end)
      ' "${lh_dir}/volumes.json" > "${tmp_v}" && mv "${tmp_v}" "${lh_dir}/volumes.json"
    done

    if [[ "${LONGHORN_SYSTEM_BACKUP_ENABLED:-true}" == "true" && -z "${NS_FILTER}" ]]; then
      local sys_bkp="sys-${backup_id}"
      log_info "Triggering Longhorn SystemBackup '${sys_bkp}'..."
      kubectl apply -f - >/dev/null <<EOF
apiVersion: longhorn.io/v1beta2
kind: SystemBackup
metadata:
  name: ${sys_bkp}
  namespace: longhorn-system
spec:
  volumeBackupPolicy: if-not-present
EOF
      echo "{\"systemBackupName\": \"${sys_bkp}\"}" > "${lh_dir}/system-backup.json"
    fi
  else
    log_info "Longhorn BackupTarget not configured/available (skipping native remote backup; metadata saved)."
  fi
}

archive_live_pvc_data() {
  local stage_dir="$1"
  shift
  local namespaces=("$@")
  local pvc_data_dir="${stage_dir}/pvc-data"
  mkdir -p "${pvc_data_dir}"
  echo "[]" > "${stage_dir}/_pvc_archives.json"

  local ns_csv
  ns_csv="$(IFS=,; echo "${namespaces[*]}")"

  # Inspect all Bound PVCs and any running pods mounting them (without subPath)
  local pvc_plan
  pvc_plan="$(python3 - "${ns_csv}" << 'PYEOF'
import json, subprocess, sys

allow = {x for x in sys.argv[1].split(",") if x}
pvcs = json.loads(subprocess.check_output(["kubectl", "get", "pvc", "-A", "-o", "json"], text=True)).get("items", [])
pods = json.loads(subprocess.check_output(["kubectl", "get", "pods", "-A", "-o", "json"], text=True)).get("items", [])

mounted = {}
for pod in pods:
    if pod.get("status", {}).get("phase") != "Running":
        continue
    ns = pod["metadata"]["namespace"]
    if ns not in allow:
        continue
    pod_name = pod["metadata"]["name"]
    node_name = pod.get("spec", {}).get("nodeName", "")
    vols = {v["name"]: v["persistentVolumeClaim"]["claimName"]
            for v in pod.get("spec", {}).get("volumes", [])
            if "persistentVolumeClaim" in v}
    for c in pod.get("spec", {}).get("containers", []):
        for vm in c.get("volumeMounts", []):
            claim = vols.get(vm["name"])
            if not claim:
                continue
            key = (ns, claim)
            entry = {
                "pod": pod_name,
                "container": c["name"],
                "mountPath": vm["mountPath"],
                "subPath": vm.get("subPath", ""),
                "nodeName": node_name,
            }
            if key not in mounted or (mounted[key]["subPath"] and not entry["subPath"]):
                mounted[key] = entry

plan = []
for pvc in pvcs:
    ns = pvc["metadata"]["namespace"]
    if ns not in allow:
        continue
    if pvc.get("status", {}).get("phase") != "Bound":
        continue
    name = pvc["metadata"]["name"]
    m = mounted.get((ns, name), {})
    plan.append({
        "namespace": ns,
        "pvcName": name,
        "pod": m.get("pod", ""),
        "container": m.get("container", ""),
        "mountPath": m.get("mountPath", ""),
        "subPath": m.get("subPath", ""),
        "nodeName": m.get("nodeName", ""),
    })
print(json.dumps(plan))
PYEOF
)"

  local count
  count="$(echo "${pvc_plan}" | jq 'length')"
  if [[ "${count}" -eq 0 ]]; then
    log_info "No Bound PVCs found to archive in target namespace(s)."
    return 0
  fi

  log_step "Archiving Live PVC Filesystem Data (${count} PVC(s))..."
  for ((i=0; i<count; i++)); do
    local ns pvc pod container mpath subpath node_name out_tar
    ns="$(jq -r ".[$i].namespace" <<< "${pvc_plan}")"
    pvc="$(jq -r ".[$i].pvcName" <<< "${pvc_plan}")"
    pod="$(jq -r ".[$i].pod" <<< "${pvc_plan}")"
    container="$(jq -r ".[$i].container" <<< "${pvc_plan}")"
    mpath="$(jq -r ".[$i].mountPath" <<< "${pvc_plan}")"
    subpath="$(jq -r ".[$i].subPath" <<< "${pvc_plan}")"
    node_name="$(jq -r ".[$i].nodeName" <<< "${pvc_plan}")"
    out_tar="${pvc_data_dir}/${ns}__${pvc}.tar.gz"

    local streamed=false
    if [[ -n "${pod}" && -z "${subpath}" ]]; then
      if kubectl exec -n "${ns}" "${pod}" -c "${container}" -- tar --version >/dev/null 2>&1; then
        log_info "Streaming ${ns}/${pvc} via running pod ${pod}:${mpath}..."
        kubectl exec -n "${ns}" "${pod}" -c "${container}" -- tar -C "${mpath}" -cf - . | gzip -c > "${out_tar}"
        streamed=true
      fi
    fi

    if [[ "${streamed}" == "false" ]]; then
      if [[ -n "${pod}" ]]; then
        log_warn "PVC ${ns}/${pvc} is mounted by '${pod}' without direct tar access (or uses subPath). Skipping helper pod to avoid RWO Multi-Attach conflict."
        continue
      fi
      local helper_pod="k8s-backup-reader-${RANDOM}"
      log_info "Streaming detached PVC ${ns}/${pvc} via temporary reader pod '${helper_pod}'..."
      kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${helper_pod}
  namespace: ${ns}
spec:
  restartPolicy: Never
  containers:
  - name: reader
    image: busybox:1.36
    command: ["sleep", "1800"]
    volumeMounts:
    - name: data
      mountPath: /backup-data
      readOnly: true
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: ${pvc}
EOF
      kubectl wait --for=condition=Ready "pod/${helper_pod}" -n "${ns}" --timeout=90s >/dev/null
      kubectl exec -n "${ns}" "${helper_pod}" -- tar -C /backup-data -cf - . | gzip -c > "${out_tar}"
      kubectl delete pod "${helper_pod}" -n "${ns}" --wait=true --ignore-not-found=true >/dev/null
      streamed=true
    fi

    if [[ "${streamed}" == "true" && -f "${out_tar}" ]]; then
      local sha fsize
      sha="$(sha256sum "${out_tar}" | awk '{print $1}')"
      fsize="$(wc -c < "${out_tar}" | xargs)"
      log_success "Archived ${ns}/${pvc} (${fsize} bytes, sha256:${sha:0:12}...)"
      local tmp_a
      tmp_a="$(mktemp)"
      jq --arg ns "${ns}" --arg pvc "${pvc}" --arg file "pvc-data/${ns}__${pvc}.tar.gz" --arg sha "${sha}" --argjson bytes "${fsize}" \
        '. + [{namespace: $ns, pvcName: $pvc, file: $file, sha256: $sha, bytes: $bytes}]' \
        "${stage_dir}/_pvc_archives.json" > "${tmp_a}" && mv "${tmp_a}" "${stage_dir}/_pvc_archives.json"
    fi
  done
}

main() {
  parse_args "$@"
  load_nodes_config || true
  load_dns_config || true
  load_backup_config "${ENV_FILE}" || true

  assert_cmds kubectl jq python3 tar gzip

  if ! kubectl cluster-info >/dev/null 2>&1; then
    log_error "Cannot connect to Kubernetes API. Check KUBECONFIG (${KUBECONFIG:-default})."
    exit 1
  fi

  local do_pvc_data="${INCLUDE_PVC_DATA:-${BACKUP_INCLUDE_PVC_DATA:-false}}"
  local do_local_cfg="${INCLUDE_LOCAL_CONFIG:-${BACKUP_INCLUDE_LOCAL_CONFIG:-false}}"
  local do_helm_secrets="${INCLUDE_HELM_SECRETS:-${BACKUP_INCLUDE_HELM_SECRETS:-false}}"
  local reg_endpoint="${REGISTRY_HOST:-registry.local.cluster}:${REGISTRY_PORT:-5000}"
  local effective_pass="${PASSPHRASE:-${BACKUP_ENCRYPTION_PASSPHRASE:-}}"
  [[ -n "${effective_pass}" ]] && ENCRYPT_ARCHIVE=true

  local out_dir="${OUTPUT_DIR:-${BACKUP_LOCAL_DIR:-${PROJECT_ROOT}/backups}}"
  [[ "${out_dir}" != /* ]] && out_dir="${PROJECT_ROOT}/${out_dir#./}"
  mkdir -p "${out_dir}"

  local timestamp backup_id
  timestamp="$(date -u +%Y%m%d-%H%M%S)"
  backup_id="$(date -u +%Y%m%d%H%M%S)"

  STAGE_ROOT="$(mktemp -d)"
  local bundle_name="k8s-backup-${timestamp}"
  local stage_dir="${STAGE_ROOT}/${bundle_name}"
  mkdir -p "${stage_dir}"

  banner
  log_step "Starting Kubernetes & Longhorn Backup (${timestamp} UTC)"

  local target_ns=()
  mapfile -t target_ns < <(resolve_target_namespaces)
  if [[ ${#target_ns[@]} -eq 0 ]]; then
    log_error "No active namespaces matched for backup."
    exit 1
  fi
  log_info "Target Namespaces (${#target_ns[@]}): ${target_ns[*]}"

  # 1. Export Sanitized K8s Manifests
  log_info "Exporting sanitized Kubernetes configuration manifests..."
  export_sanitized_manifests "${stage_dir}" "${do_helm_secrets}" "${target_ns[@]}"

  # 2. Export Helm Release Metadata
  log_info "Exporting Helm release values..."
  export_helm_state "${stage_dir}" "${target_ns[@]}"

  # 3. Export Longhorn Metadata & Trigger Native Backups (if BackupTarget available)
  export_and_trigger_longhorn "${stage_dir}" "${backup_id}" "${target_ns[@]}"

  # 4. Optional Live PVC Filesystem Data Export
  if [[ "${do_pvc_data}" == "true" ]]; then
    archive_live_pvc_data "${stage_dir}" "${target_ns[@]}"
  else
    echo "[]" > "${stage_dir}/_pvc_archives.json"
  fi

  # 5. Optional Local Platform Config Bundle
  if [[ "${do_local_cfg}" == "true" ]]; then
    if [[ "${ENCRYPT_ARCHIVE}" != "true" ]]; then
      log_warn "Bundling ./config/ into an UNENCRYPTED backup archive. Consider passing --encrypt."
    fi
    mkdir -p "${stage_dir}/local-config"
    for item in nodes.env dns.env backup.env certs; do
      if [[ -e "${PROJECT_ROOT}/config/${item}" ]]; then
        cp -a "${PROJECT_ROOT}/config/${item}" "${stage_dir}/local-config/"
      fi
    done
  fi

  # 6. Build manifest.json
  local k8s_ver
  k8s_ver="$(kubectl version -o json 2>/dev/null | jq -r '.serverVersion.gitVersion // "unknown"' || echo "unknown")"
  python3 - "${stage_dir}" "${timestamp}" "${k8s_ver}" "${ENCRYPT_ARCHIVE}" "${do_local_cfg}" "${do_helm_secrets}" "${reg_endpoint}" "${target_ns[*]}" << 'PYEOF'
import json, os, sys

stage_dir, ts, k8s_ver, enc, local_cfg, helm_sec, reg_ep, ns_str = sys.argv[1:9]
with open(os.path.join(stage_dir, "_resource_counts.json")) as f:
    res_counts = json.load(f)
with open(os.path.join(stage_dir, "_pvc_archives.json")) as f:
    pvc_archives = json.load(f)
with open(os.path.join(stage_dir, "longhorn", "volumes.json")) as f:
    lh_vols = json.load(f)
with open(os.path.join(stage_dir, "helm", "releases.json")) as f:
    helm_all = json.load(f)

ns_list = [x for x in ns_str.split() if x]
helm_rels = [{"name": r["name"], "namespace": r["namespace"], "chart": r.get("chart", ""), "app_version": r.get("app_version", "")}
             for r in helm_all if r.get("namespace") in ns_list]

manifest = {
    "schemaVersion": "1.1",
    "createdAtUTC": ts,
    "kubernetesVersion": k8s_ver,
    "registryEndpoint": reg_ep,
    "encrypted": (enc == "true"),
    "includesLocalConfig": (local_cfg == "true"),
    "includesHelmSecrets": (helm_sec == "true"),
    "namespaces": ns_list,
    "resourceCounts": res_counts,
    "helmReleases": helm_rels,
    "longhornVolumes": lh_vols,
    "pvcArchives": pvc_archives,
}
with open(os.path.join(stage_dir, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
os.remove(os.path.join(stage_dir, "_resource_counts.json"))
os.remove(os.path.join(stage_dir, "_pvc_archives.json"))
PYEOF

  # 7. Package (& Optionally Encrypt) Final Archive
  local raw_tar="${STAGE_ROOT}/${bundle_name}.tar.gz"
  tar -C "${STAGE_ROOT}" -czf "${raw_tar}" "${bundle_name}"

  local final_archive
  if [[ "${ENCRYPT_ARCHIVE}" == "true" ]]; then
    assert_cmds openssl
    if [[ -z "${effective_pass}" ]]; then
      if [[ "${SCHEDULED_MODE}" == "true" || ! -t 0 ]]; then
        log_error "--encrypt requires --passphrase or BACKUP_ENCRYPTION_PASSPHRASE in non-interactive mode."
        exit 1
      fi
      read -r -s -p "Enter backup encryption passphrase: " effective_pass
      echo "" >&2
    fi
    final_archive="${out_dir}/${bundle_name}.tar.gz.enc"
    BACKUP_PASS_TMP="${effective_pass}" openssl enc -aes-256-cbc -salt -pbkdf2 -iter 100000 \
      -in "${raw_tar}" -out "${final_archive}" -pass env:BACKUP_PASS_TMP
    chmod 600 "${final_archive}"
  else
    final_archive="${out_dir}/${bundle_name}.tar.gz"
    mv "${raw_tar}" "${final_archive}"
    chmod 600 "${final_archive}"
  fi

  local archive_size
  archive_size="$(du -h "${final_archive}" | awk '{print $1}')"
  log_success "Backup archive created: ${final_archive} (${archive_size})"

  # 8. Retention Pruning
  local retain="${BACKUP_RETENTION_COUNT:-7}"
  if [[ "${retain}" =~ ^[0-9]+$ && "${retain}" -gt 0 ]]; then
    local old_files
    old_files="$(ls -1t "${out_dir}"/k8s-backup-*.tar.gz* 2>/dev/null | tail -n +$((retain + 1)) || true)"
    for old_f in ${old_files}; do
      rm -f "${old_f}"
      log_info "Pruned expired local backup: $(basename "${old_f}")"
    done
  fi

  # 9. Optional Off-Host Archive Sync
  if [[ -n "${BACKUP_REMOTE_DIR:-}" ]]; then
    mkdir -p "${BACKUP_REMOTE_DIR}"
    cp -f "${final_archive}" "${BACKUP_REMOTE_DIR}/"
    log_success "Synced backup archive to remote directory: ${BACKUP_REMOTE_DIR}/$(basename "${final_archive}")"
  fi
  if [[ -n "${BACKUP_S3_URI:-}" ]] && has_cmd aws; then
    aws s3 cp "${final_archive}" "${BACKUP_S3_URI%/}/$(basename "${final_archive}")"
    log_success "Uploaded backup archive to S3: ${BACKUP_S3_URI%/}/$(basename "${final_archive}")"
  fi

  echo "${final_archive}"
}

main "$@"
