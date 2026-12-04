#!/usr/bin/env bash
# ==============================================================================
# Module c.1: Declarative Deployment Engine (Git/Folder Sync, On-Demand Build,
#             Kustomize/Helm Rollout, & Cloudflare Tunnel Exposure)
# Location: ./scripts/deploy/deploy_app.sh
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
EXPLICIT_BUILD=""
TUNNEL_OVERRIDE=""
HOSTNAME_OVERRIDE=""
ENV_FILE=""
HELM_VALUE_FILES=()
HELM_SET_ARGS=()
HELM_SET_STRING_ARGS=()
CACHE_DIR="${PROJECT_ROOT}/.cache/repos"

show_usage() {
  cat << EOF
Usage: $(basename "$0") <source-folder-or-git-url> [options]

Deploy an application from a local directory or Git repository using Kustomize
or Helm (via package.yaml directives), with optional on-demand image builds
and Cloudflare Tunnel + DNS exposure.

Arguments:
  <source>                Path to local project directory OR Git repository URL

Options:
  -b, --branch <branch>   Git branch to check out (default: 'main')
  -o, --overlay <name>    Kustomize overlay (or Helm values-<name>.yaml)
  -n, --namespace <ns>    Target Kubernetes namespace
  -f, --values <file>     Extra Helm values file (repeatable, e.g. values.override.yaml)
  --set <key=val>         Override Helm value on CLI (repeatable)
  --set-string <key=val>  Override Helm string value on CLI (repeatable)
  --build                 Force container image build and push before deploying
  --skip-build            Skip image build even if Dockerfile is detected
  --tunnel                Force Cloudflare Tunnel + DNS exposure after deploy
  --no-tunnel             Skip Cloudflare Tunnel + DNS exposure
  --hostname <fqdn>       Override first tunnel hostname defined in package.yaml
  --env-file <path>       Custom DNS/Cloudflare env file (default: ./config/dns.env)
  -h, --help              Show this help message

Examples:
  $(basename "$0") ./examples/instance2-local-build --build
  $(basename "$0") ./examples/instance3-helm-cloudflare-tunnel
  $(basename "$0") ~/Projects/freellmapi -f ./values.override.yaml --set env.PORT=3001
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
      -f|--values)
        HELM_VALUE_FILES+=("$2")
        shift 2
        ;;
      --set)
        HELM_SET_ARGS+=("$2")
        shift 2
        ;;
      --set-string)
        HELM_SET_STRING_ARGS+=("$2")
        shift 2
        ;;
      --build)
        EXPLICIT_BUILD=true
        shift
        ;;
      --skip-build)
        EXPLICIT_BUILD=false
        shift
        ;;
      --tunnel)
        TUNNEL_OVERRIDE=true
        shift
        ;;
      --no-tunnel)
        TUNNEL_OVERRIDE=false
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

# Check whether an image tag already exists in the cluster's private registry (v2 API)
image_exists_in_registry() {
  local reg_endpoint="$1"
  local project="$2"
  local img_name="$3"
  local tag="$4"
  local accept="Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json"

  if curl -sfI -o /dev/null --max-time 3 -H "${accept}" "http://${reg_endpoint}/v2/${project}/${img_name}/manifests/${tag}"; then
    return 0
  fi
  if curl -sfIk -o /dev/null --max-time 3 -H "${accept}" "https://${reg_endpoint}/v2/${project}/${img_name}/manifests/${tag}"; then
    return 0
  fi
  return 1
}

# Resolve expected version tag for an image context directory (mirrors build_image.sh priority)
resolve_expected_tag() {
  local ctx_dir="$1"
  if [[ -f "${ctx_dir}/VERSION" ]]; then
    tr -d ' \n\r' < "${ctx_dir}/VERSION"
  elif [[ -f "${ctx_dir}/package.json" ]]; then
    local pv
    pv="$(jq -r '.version // empty' "${ctx_dir}/package.json" 2>/dev/null || true)"
    [[ -n "${pv}" ]] && echo "v${pv#v}" || echo "v0.1.0"
  else
    echo "v0.1.0"
  fi
}

# Detect whether CLI --set/--set-string or override YAML files specify an external image/registry
detect_external_image_override() {
  local work_dir="$1"
  local resolved_pkg_root="$2"
  local pkg_json="$3"
  local reg_endpoint="$4"

  local img_keys=("image")
  if [[ -n "${pkg_json}" && "${pkg_json}" != "{}" ]]; then
    while IFS= read -r hk; do
      if [[ -n "${hk}" && " ${img_keys[*]} " != *" ${hk} "* ]]; then
        img_keys+=("${hk}")
      fi
    done < <(jq -r '.images[]?.helm_image_key // empty' <<< "${pkg_json}" 2>/dev/null || true)
  fi

  # 1. Check CLI --set and --set-string arguments
  local set_item
  for set_item in "${HELM_SET_ARGS[@]}" "${HELM_SET_STRING_ARGS[@]}"; do
    [[ "${set_item}" != *=* ]] && continue
    local k="${set_item%%=*}"
    local v="${set_item#*=}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    [[ -z "${v}" ]] && continue

    if [[ "${k}" == "global.imageRegistry" && "${v}" != "${reg_endpoint}" ]]; then
      echo "${v}"
      return 0
    fi

    local ik
    for ik in "${img_keys[@]}"; do
      if [[ "${k}" == "${ik}.registry" && "${v}" != "${reg_endpoint}" ]]; then
        echo "${v}"
        return 0
      fi
      if [[ "${k}" == "${ik}.repository" && "${v}" == */* ]]; then
        local first_seg="${v%%/*}"
        if [[ ("${first_seg}" == *.* || "${first_seg}" == *:* || "${first_seg}" == "localhost") && "${first_seg}" != "${reg_endpoint}" ]]; then
          echo "${v}"
          return 0
        fi
      fi
    done
  done

  # 2. Check -f/--values override files and auto-detected values.override.yaml
  local chart_path=""
  if [[ -n "${pkg_json}" && "${pkg_json}" != "{}" ]]; then
    local cfg_chart
    cfg_chart="$(jq -r '.deploy.helm.chart // empty' <<< "${pkg_json}" 2>/dev/null || true)"
    if [[ -n "${cfg_chart}" && ! "${cfg_chart}" =~ ^oci:// ]]; then
      if [[ -d "${work_dir}/${cfg_chart}" ]]; then
        chart_path="$(cd "${work_dir}/${cfg_chart}" && pwd)"
      elif [[ -d "${resolved_pkg_root}/${cfg_chart}" ]]; then
        chart_path="$(cd "${resolved_pkg_root}/${cfg_chart}" && pwd)"
      fi
    fi
  fi

  local yaml_files=()
  local cand_ov
  for cand_ov in "${work_dir}/values.override.yaml" "${chart_path:+${chart_path}/values.override.yaml}"; do
    [[ -n "${cand_ov}" && -f "${cand_ov}" ]] && yaml_files+=("${cand_ov}")
  done
  local vf
  for vf in "${HELM_VALUE_FILES[@]}"; do
    if [[ -f "${vf}" ]]; then
      yaml_files+=("${vf}")
    elif [[ -f "${work_dir}/${vf}" ]]; then
      yaml_files+=("${work_dir}/${vf}")
    elif [[ -n "${chart_path}" && -f "${chart_path}/${vf}" ]]; then
      yaml_files+=("${chart_path}/${vf}")
    fi
  done

  if [[ ${#yaml_files[@]} -gt 0 ]]; then
    local ext_from_yaml
    ext_from_yaml="$(python3 -c '
import sys, yaml

reg_endpoint = sys.argv[1]
keys_csv = sys.argv[2]
img_keys = [k for k in keys_csv.split(",") if k]
files = sys.argv[3:]

def get_path(d, path):
    cur = d
    for part in path.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur

for path in files:
    try:
        with open(path, "r") as f:
            data = yaml.safe_load(f) or {}
    except Exception:
        continue
    if not isinstance(data, dict):
        continue
    greg = str(get_path(data, "global.imageRegistry") or "").strip()
    if greg and greg != reg_endpoint:
        print(greg)
        sys.exit(0)
    for ik in img_keys:
        reg = str(get_path(data, f"{ik}.registry") or "").strip()
        if reg and reg != reg_endpoint:
            print(reg)
            sys.exit(0)
        repo = str(get_path(data, f"{ik}.repository") or "").strip()
        if "/" in repo:
            first = repo.split("/", 1)[0]
            if ("." in first or ":" in first or first == "localhost") and first != reg_endpoint:
                print(repo)
                sys.exit(0)
sys.exit(1)
' "${reg_endpoint}" "$(IFS=,; echo "${img_keys[*]}")" "${yaml_files[@]}" 2>/dev/null || true)"
    if [[ -n "${ext_from_yaml}" ]]; then
      echo "${ext_from_yaml}"
      return 0
    fi
  fi

  return 1
}

# Run container image build (supports on-demand registry check when build.on_demand: true)
execute_build_phase() {
  local work_dir="$1"
  local resolved_pkg_root="$2"
  local pkg_json="$3"
  local has_dockerfile="$4"
  local has_package_yaml="$5"

  local reg_host="${REGISTRY_HOST:-registry.local.cluster}"
  local reg_port="${REGISTRY_PORT:-5000}"
  local reg_endpoint="${reg_host}:${reg_port}"

  local on_demand="" build_bump="" pkg_project="library"
  if [[ "${has_package_yaml}" == "true" && -n "${pkg_json}" ]]; then
    on_demand="$(jq -r '.build.on_demand // empty' <<< "${pkg_json}")"
    build_bump="$(jq -r '.build.bump // empty' <<< "${pkg_json}")"
    local p_proj
    p_proj="$(jq -r '.project // empty' <<< "${pkg_json}")"
    [[ -n "${p_proj}" ]] && pkg_project="${p_proj}"
  fi

  local should_build=false
  local bump_args=()
  local ext_override=""

  if [[ "${EXPLICIT_BUILD}" == "false" ]]; then
    log_info "Skipping container image build (--skip-build)."
    return 0
  elif [[ "${EXPLICIT_BUILD}" == "true" ]]; then
    should_build=true
    if [[ "${build_bump}" == "patch" || "${build_bump}" == "minor" || "${build_bump}" == "major" ]]; then
      bump_args=(--bump "${build_bump}")
    elif [[ "${build_bump}" != "none" ]]; then
      bump_args=(--bump patch)
    fi
  elif ext_override="$(detect_external_image_override "${work_dir}" "${resolved_pkg_root}" "${pkg_json}" "${reg_endpoint}")"; then
    log_info "External image override detected (${ext_override}); skipping local build (use --build to force rebuild)."
    return 0
  elif [[ "${on_demand}" == "true" && "${has_package_yaml}" == "true" ]]; then
    local img_count all_present=true existing_refs=()
    img_count="$(jq -r '.images | length' <<< "${pkg_json}")"
    if [[ "${img_count}" -eq 0 ]]; then
      all_present=false
    else
      for ((i=0; i<img_count; i++)); do
        local i_name i_path i_ctx ctx_dir tag
        i_name="$(jq -r ".images[${i}].name // empty" <<< "${pkg_json}")"
        i_path="$(jq -r ".images[${i}].path // \".\"" <<< "${pkg_json}")"
        i_ctx="$(jq -r ".images[${i}].context // empty" <<< "${pkg_json}")"
        ctx_dir="${resolved_pkg_root}/${i_ctx:-${i_path}}"
        [[ -z "${i_name}" && -d "${ctx_dir}" ]] && i_name="$(basename "$(cd "${ctx_dir}" && pwd)")"
        tag="$(resolve_expected_tag "${ctx_dir}")"
        if image_exists_in_registry "${reg_endpoint}" "${pkg_project}" "${i_name}" "${tag}"; then
          existing_refs+=("${reg_endpoint}/${pkg_project}/${i_name}:${tag}")
        else
          all_present=false
        fi
      done
    fi

    if [[ "${all_present}" == "true" && ${#existing_refs[@]} -gt 0 ]]; then
      log_info "On-demand check: image(s) already present in local registry (${reg_endpoint}); skipping build (use --build to force rebuild)."
      BUILT_IMAGES=("${existing_refs[@]}")
      return 0
    fi

    log_step "On-Demand Build Triggered (image tag missing in local registry ${reg_endpoint})..."
    should_build=true
    if [[ "${build_bump}" == "patch" || "${build_bump}" == "minor" || "${build_bump}" == "major" ]]; then
      bump_args=(--bump "${build_bump}")
    fi
  elif [[ "${has_dockerfile}" == "true" || "${has_package_yaml}" == "true" ]]; then
    local img_count=0
    [[ -n "${pkg_json}" ]] && img_count="$(jq -r '.images | length' <<< "${pkg_json}")"
    if [[ "${has_dockerfile}" == "true" || "${img_count}" -gt 0 ]]; then
      should_build=true
      bump_args=(--bump patch)
    fi
  fi

  if [[ "${should_build}" == "true" ]]; then
    log_step "Triggering Pre-Deployment Container Build..."
    local build_output
    build_output="$("${SCRIPT_DIR}/../build/build_image.sh" "${work_dir}" "${bump_args[@]}")"
    while IFS= read -r line; do
      local trimmed
      trimmed="$(echo "${line}" | tr -d '\r \t')"
      if [[ "${trimmed}" =~ ^[a-zA-Z0-9._/-]+(:[0-9]+)?/[a-zA-Z0-9._/-]+:[a-zA-Z0-9._-]+$ ]]; then
        BUILT_IMAGES+=("${trimmed}")
      fi
    done <<< "${build_output}"
    for b_img in "${BUILT_IMAGES[@]}"; do
      log_success "Build complete: ${b_img}"
    done
  fi
}

deploy_helm_release() {
  local work_dir="$1"
  local resolved_root="$2"
  local pkg_json="$3"

  assert_cmds helm kubectl

  local helm_ns release chart repo_name repo_url chart_ver create_ns wait_flag timeout_val
  helm_ns="${NAMESPACE:-$(jq -r '.deploy.namespace // empty' <<< "${pkg_json}")}"
  helm_ns="${helm_ns:-default}"
  release="$(jq -r '.deploy.helm.release // empty' <<< "${pkg_json}")"
  release="${release:-$(basename "${work_dir}")}"
  chart="$(jq -r '.deploy.helm.chart // empty' <<< "${pkg_json}")"
  repo_name="$(jq -r '.deploy.helm.repo_name // empty' <<< "${pkg_json}")"
  repo_url="$(jq -r '.deploy.helm.repo_url // empty' <<< "${pkg_json}")"
  chart_ver="$(jq -r '.deploy.helm.version // empty' <<< "${pkg_json}")"
  create_ns="$(jq -r '.deploy.helm.create_namespace // true' <<< "${pkg_json}")"
  wait_flag="$(jq -r '.deploy.helm.wait // true' <<< "${pkg_json}")"
  timeout_val="$(jq -r '.deploy.helm.timeout // "5m"' <<< "${pkg_json}")"

  # Auto-detect local Chart.yaml if chart was omitted
  if [[ -z "${chart}" ]]; then
    for candidate in "${resolved_root}" "${resolved_root}/chart" "${resolved_root}/helm" "${work_dir}/chart" "${work_dir}/helm"; do
      if [[ -f "${candidate}/Chart.yaml" ]]; then
        chart="${candidate}"
        break
      fi
    done
  elif [[ ! "${chart}" =~ ^oci:// ]]; then
    if [[ -d "${work_dir}/${chart}" ]]; then
      chart="$(cd "${work_dir}/${chart}" && pwd)"
    elif [[ -d "${resolved_root}/${chart}" ]]; then
      chart="$(cd "${resolved_root}/${chart}" && pwd)"
    fi
  fi

  if [[ -z "${chart}" ]]; then
    log_error "Helm deployment configured but no chart path or repo chart could be resolved."
    exit 1
  fi

  if [[ -n "${repo_name}" && -n "${repo_url}" ]]; then
    log_info "Adding/updating Helm repo '${repo_name}' (${repo_url})..."
    helm repo add "${repo_name}" "${repo_url}" 2>/dev/null || true
    helm repo update "${repo_name}" >/dev/null
  fi

  log_step "Deploying Helm Release '${release}' (chart: ${chart}, namespace: ${helm_ns})..."
  local helm_args=(upgrade --install "${release}" "${chart}" --namespace "${helm_ns}")
  [[ "${create_ns}" == "true" ]] && helm_args+=(--create-namespace)
  [[ -n "${chart_ver}" ]] && helm_args+=(--version "${chart_ver}")

  local val_count
  val_count="$(jq -r '.deploy.helm.values | length' <<< "${pkg_json}")"
  for ((i=0; i<val_count; i++)); do
    local vf
    vf="$(jq -r ".deploy.helm.values[${i}]" <<< "${pkg_json}")"
    if [[ -f "${work_dir}/${vf}" ]]; then
      helm_args+=(-f "${work_dir}/${vf}")
    elif [[ -f "${resolved_root}/${vf}" ]]; then
      helm_args+=(-f "${resolved_root}/${vf}")
    elif [[ -f "${vf}" ]]; then
      helm_args+=(-f "${vf}")
    fi
  done

  if [[ -n "${OVERLAY}" ]]; then
    for ov_f in "${chart}/values-${OVERLAY}.yaml" "${work_dir}/values-${OVERLAY}.yaml" "${work_dir}/overlays/${OVERLAY}/values.yaml"; do
      if [[ -f "${ov_f}" ]]; then
        log_info "Applying overlay Helm values: ${ov_f}"
        helm_args+=(-f "${ov_f}")
        break
      fi
    done
  fi

  # Auto-load values.override.yaml from chart/ or project root if present
  local auto_override_files=()
  for cand_ov in "${chart}/values.override.yaml" "${work_dir}/values.override.yaml"; do
    if [[ -f "${cand_ov}" ]]; then
      local abs_ov
      abs_ov="$(cd "$(dirname "${cand_ov}")" && pwd)/$(basename "${cand_ov}")"
      if [[ " ${auto_override_files[*]} " != *" ${abs_ov} "* ]]; then
        auto_override_files+=("${abs_ov}")
      fi
    fi
  done

  # Resolve explicit CLI -f / --values files
  local cli_value_files=()
  for vf in "${HELM_VALUE_FILES[@]}"; do
    local resolved_vf=""
    if [[ -f "${vf}" ]]; then
      resolved_vf="$(cd "$(dirname "${vf}")" && pwd)/$(basename "${vf}")"
    elif [[ -f "${work_dir}/${vf}" ]]; then
      resolved_vf="$(cd "$(dirname "${work_dir}/${vf}")" && pwd)/$(basename "${vf}")"
    elif [[ -f "${chart}/${vf}" ]]; then
      resolved_vf="$(cd "$(dirname "${chart}/${vf}")" && pwd)/$(basename "${vf}")"
    else
      log_error "Helm values override file not found: ${vf}"
      exit 1
    fi
    cli_value_files+=("${resolved_vf}")
  done

  for ov_file in "${auto_override_files[@]}"; do
    if [[ " ${cli_value_files[*]} " != *" ${ov_file} "* ]]; then
      log_info "Auto-applying Helm override file: ${ov_file}"
      helm_args+=(-f "${ov_file}")
    fi
  done

  for cli_vf in "${cli_value_files[@]}"; do
    log_info "Applying CLI Helm values file: ${cli_vf}"
    helm_args+=(-f "${cli_vf}")
  done

  # Inject cluster global.imageRegistry from ./config/nodes.env before explicit overrides
  local reg_host="${REGISTRY_HOST:-registry.local.cluster}"
  local reg_port="${REGISTRY_PORT:-5000}"
  local reg_endpoint="${reg_host}:${reg_port}"
  log_info "Inheriting platform global.imageRegistry=${reg_endpoint}"
  helm_args+=(--set "global.imageRegistry=${reg_endpoint}")

  while IFS= read -r kv; do
    [[ -n "${kv}" ]] && helm_args+=(--set "${kv}")
  done < <(jq -r '.deploy.helm.set | to_entries[]? | "\(.key)=\(.value)"' <<< "${pkg_json}")

  # Inject built/resolved image repository + tag into Helm values
  if [[ ${#BUILT_IMAGES[@]} -gt 0 ]]; then
    for ((i=0; i<${#BUILT_IMAGES[@]}; i++)); do
      local img="${BUILT_IMAGES[$i]}"
      local repo="${img%:*}"
      local tag="${img##*:}"
      local helm_key=""
      helm_key="$(jq -r ".images[${i}].helm_image_key // empty" <<< "${pkg_json}")"
      if [[ -z "${helm_key}" && ${#BUILT_IMAGES[@]} -eq 1 && -f "${chart}/values.yaml" ]] && grep -q '^image:' "${chart}/values.yaml"; then
        helm_key="image"
      fi
      if [[ -n "${helm_key}" ]]; then
        log_info "Setting Helm image (${helm_key}): ${repo}:${tag}"
        helm_args+=(--set "${helm_key}.repository=${repo}" --set "${helm_key}.tag=${tag}")
      fi
    done
  fi

  # Apply CLI --set and --set-string last for highest precedence (do not echo secret values)
  for s_arg in "${HELM_SET_ARGS[@]}"; do
    helm_args+=(--set "${s_arg}")
  done
  for ss_arg in "${HELM_SET_STRING_ARGS[@]}"; do
    helm_args+=(--set-string "${ss_arg}")
  done

  if [[ "${wait_flag}" == "true" ]]; then
    helm_args+=(--wait --timeout "${timeout_val}")
  fi

  helm "${helm_args[@]}"
  log_success "Helm release '${release}' deployed cleanly in namespace '${helm_ns}'!"
}

deploy_kustomize_release() {
  local work_dir="$1"
  local resolved_root="$2"
  local pkg_json="$3"
  local has_package_yaml="$4"

  local kustomize_target="${work_dir}"
  local custom_k8s=""
  [[ -n "${pkg_json}" ]] && custom_k8s="$(jq -r '.k8s // empty' <<< "${pkg_json}")"

  if [[ "${has_package_yaml}" == "true" && ! -d "${work_dir}/k8s" && ! -d "${work_dir}/manifests" && ! -d "${work_dir}/deploy" ]]; then
    if [[ -n "${resolved_root}" && -d "${resolved_root}" ]]; then
      if [[ -n "${custom_k8s}" && -d "${resolved_root}/${custom_k8s}" ]]; then
        kustomize_target="${resolved_root}/${custom_k8s}"
      elif [[ -d "${resolved_root}/k8s" ]]; then
        kustomize_target="${resolved_root}/k8s"
      elif [[ -d "${resolved_root}/manifests" ]]; then
        kustomize_target="${resolved_root}/manifests"
      elif [[ -d "${resolved_root}/deploy" ]]; then
        kustomize_target="${resolved_root}/deploy"
      else
        kustomize_target="${resolved_root}"
      fi
      log_info "Resolved Kustomize Target from package manifest: ${kustomize_target}"
    fi
  elif [[ -n "${OVERLAY}" ]]; then
    if [[ -d "${work_dir}/overlays/${OVERLAY}" ]]; then
      kustomize_target="${work_dir}/overlays/${OVERLAY}"
    elif [[ -d "${work_dir}/deploy/overlays/${OVERLAY}" ]]; then
      kustomize_target="${work_dir}/deploy/overlays/${OVERLAY}"
    elif [[ -d "${work_dir}/manifests/overlays/${OVERLAY}" ]]; then
      kustomize_target="${work_dir}/manifests/overlays/${OVERLAY}"
    fi
  elif [[ -d "${work_dir}/manifests" ]]; then
    kustomize_target="${work_dir}/manifests"
  elif [[ -d "${work_dir}/deploy" ]]; then
    kustomize_target="${work_dir}/deploy"
  elif [[ -d "${work_dir}/k8s" ]]; then
    kustomize_target="${work_dir}/k8s"
  fi

  if [[ ! -f "${kustomize_target}/kustomization.yaml" && ! -f "${kustomize_target}/kustomization.yml" ]]; then
    log_warn "No kustomization.yaml found in ${kustomize_target}. Generating standard kustomization file..."
    cat << EOF > "${kustomize_target}/kustomization.yaml"
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
$(for f in "${kustomize_target}"/*.yaml "${kustomize_target}"/*.yml; do
    if [[ -f "$f" && "$(basename "$f")" != "kustomization.yaml" && "$(basename "$f")" != "kustomization.yml" && "$(basename "$f")" != *.example ]]; then
      echo "  - $(basename "$f")"
    fi
  done)
EOF
  fi

  if [[ ${#BUILT_IMAGES[@]} -gt 0 ]]; then
    for built_img in "${BUILT_IMAGES[@]}"; do
      local raw_name="${built_img%:*}"
      local img_name
      img_name="$(basename "${raw_name}")"
      log_info "Updating Kustomize target with image: ${img_name} => ${built_img}..."

      if command -v kustomize >/dev/null 2>&1; then
        (cd "${kustomize_target}" && kustomize edit set image "${img_name}=${built_img}")
      else
        sed -i -E "s|image: .*${img_name}(:[^ ]+)?|image: ${built_img}|g" "${kustomize_target}"/*.yaml 2>/dev/null || true
      fi
    done
  fi

  log_step "Running Pre-Flight Dry-Run Verification..."
  if [[ -z "${NAMESPACE}" ]]; then
    local detected_ns
    detected_ns="$(awk '/^namespace:/{print $2}' "${kustomize_target}/kustomization.yaml" 2>/dev/null | tr -d '"\x27' || true)"
    if [[ -n "${detected_ns}" ]]; then
      NAMESPACE="${detected_ns}"
      log_info "Detected target namespace from kustomization.yaml: ${NAMESPACE}"
    fi
  fi

  local ns_flag=()
  if [[ -n "${NAMESPACE}" ]]; then
    ns_flag=(-n "${NAMESPACE}")
    if ! kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1; then
      log_info "Creating missing namespace: ${NAMESPACE}..."
      kubectl create namespace "${NAMESPACE}"
    fi
  fi

  kubectl apply --dry-run=client -k "${kustomize_target}" "${ns_flag[@]}" >/dev/null
  log_success "Pre-flight validation passed!"

  log_step "Deploying Resources to Cluster via Kustomize..."
  kubectl apply -k "${kustomize_target}" "${ns_flag[@]}"

  log_step "Verifying Workload Rollout Status..."
  local target_deployments
  target_deployments="$(kubectl kustomize "${kustomize_target}" 2>/dev/null | awk '/^kind: Deployment/{found=1; next} found && /^  name:/{print $2; found=0}' || true)"

  for dep in ${target_deployments}; do
    log_info "Checking rollout for deployment: ${dep}..."
    if ! kubectl rollout status "deployment/${dep}" "${ns_flag[@]}" --timeout=120s; then
      log_error "Deployment ${dep} failed rollout!"
      log_warn "Initiating automated rollback to previous revision..."
      kubectl rollout undo "deployment/${dep}" "${ns_flag[@]}"
      exit 1
    fi
  done

  log_success "Application deployed successfully and all workloads are healthy!"
}

expose_tunnel_routes() {
  local pkg_json="$1"

  local tunnel_enabled
  tunnel_enabled="$(jq -r '.tunnel.enabled // false' <<< "${pkg_json}")"
  if [[ "${TUNNEL_OVERRIDE}" == "true" ]]; then
    tunnel_enabled="true"
  elif [[ "${TUNNEL_OVERRIDE}" == "false" ]]; then
    tunnel_enabled="false"
  fi

  if [[ "${tunnel_enabled}" != "true" ]]; then
    return 0
  fi

  local t_name t_ns t_replicas exp_count
  t_name="$(jq -r '.tunnel.name // empty' <<< "${pkg_json}")"
  t_ns="$(jq -r '.tunnel.namespace // "cloudflared"' <<< "${pkg_json}")"
  t_replicas="$(jq -r '.tunnel.replicas // 2' <<< "${pkg_json}")"
  exp_count="$(jq -r '.tunnel.expose | length' <<< "${pkg_json}")"

  local common_opts=(--namespace "${t_ns}")
  [[ -n "${t_name}" ]] && common_opts+=(--name "${t_name}")
  [[ -n "${ENV_FILE}" ]] && common_opts+=(--env-file "${ENV_FILE}")

  log_step "Enabling Cloudflare Tunnel & DNS Exposure..."
  "${SCRIPT_DIR}/../ingress/manage_tunnel.sh" init "${common_opts[@]}" --replicas "${t_replicas}"

  local exposed_urls=()
  for ((i=0; i<exp_count; i++)); do
    local raw_host svc t_path no_tls host
    raw_host="$(jq -r ".tunnel.expose[${i}].hostname // empty" <<< "${pkg_json}")"
    svc="$(jq -r ".tunnel.expose[${i}].service // empty" <<< "${pkg_json}")"
    t_path="$(jq -r ".tunnel.expose[${i}].path // empty" <<< "${pkg_json}")"
    no_tls="$(jq -r ".tunnel.expose[${i}].no_tls_verify // false" <<< "${pkg_json}")"

    if [[ ${i} -eq 0 && -n "${HOSTNAME_OVERRIDE}" ]]; then
      host="${HOSTNAME_OVERRIDE}"
    else
      host="$(expand_env_placeholders "${raw_host}")"
    fi

    if [[ -z "${host}" || "${host}" == *'${'* || "${host}" == .* || "${host}" == *. ]]; then
      log_error "Unresolved or invalid tunnel hostname '${host}' (from '${raw_host}')."
      echo "Set CF_DOMAIN in ${ENV_FILE:-./config/dns.env} or pass --hostname <fqdn>." >&2
      exit 1
    fi

    if [[ -z "${svc}" ]]; then
      log_error "Missing internal 'service' URL for tunnel hostname '${host}'."
      exit 1
    fi

    local exp_opts=("${common_opts[@]}")
    [[ -n "${t_path}" ]] && exp_opts+=(--path "${t_path}")
    [[ "${no_tls}" == "true" ]] && exp_opts+=(--no-tls-verify)

    "${SCRIPT_DIR}/../ingress/manage_tunnel.sh" expose "${host}" "${svc}" "${exp_opts[@]}"
    exposed_urls+=("https://${host}${t_path}")
  done

  if [[ ${#exposed_urls[@]} -gt 0 ]]; then
    echo ""
    log_success "Application is reachable via Cloudflare Tunnel DNS:"
    for u in "${exposed_urls[@]}"; do
      echo "  -> ${u}"
    done
  fi
}

main() {
  banner
  parse_args "$@"
  load_nodes_config || true
  load_dns_config "${ENV_FILE}" || true

  local work_dir
  work_dir="$(resolve_source)"
  log_info "Active Working Directory: ${work_dir}"

  local has_dockerfile=false has_package_yaml=false pkg_file="" pkg_json="{}"
  if [[ -f "${work_dir}/Dockerfile" || -f "${work_dir}/Containerfile" ]]; then
    has_dockerfile=true
  fi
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
  fi

  # 1. Build Verification (On-Demand, Forced, or Legacy)
  BUILT_IMAGES=()
  execute_build_phase "${work_dir}" "${resolved_pkg_root}" "${pkg_json}" "${has_dockerfile}" "${has_package_yaml}"

  # 2. Determine Deployment Mode (Helm vs Kustomize)
  local deploy_type helm_chart
  deploy_type="$(jq -r '.deploy.type // empty' <<< "${pkg_json}")"
  helm_chart="$(jq -r '.deploy.helm.chart // empty' <<< "${pkg_json}")"

  if [[ "${deploy_type}" == "helm" || -n "${helm_chart}" ]]; then
    deploy_helm_release "${work_dir}" "${resolved_pkg_root}" "${pkg_json}"
  elif [[ -z "${deploy_type}" && ( -f "${resolved_pkg_root}/Chart.yaml" || -f "${resolved_pkg_root}/chart/Chart.yaml" || -f "${resolved_pkg_root}/helm/Chart.yaml" ) ]]; then
    deploy_helm_release "${work_dir}" "${resolved_pkg_root}" "${pkg_json}"
  else
    deploy_kustomize_release "${work_dir}" "${resolved_pkg_root}" "${pkg_json}" "${has_package_yaml}"
  fi

  # 3. Enable cloudflared & Expose Package via Cloudflare Tunnel + DNS
  if [[ "${has_package_yaml}" == "true" ]]; then
    expose_tunnel_routes "${pkg_json}"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
