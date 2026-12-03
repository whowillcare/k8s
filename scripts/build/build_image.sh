#!/usr/bin/env bash
# ==============================================================================
# Module b.5: Container Image Builder, SemVer Bumper, & Local Registry Pusher
# Location: ./scripts/build/build_image.sh
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../common/utils.sh"

TARGET_DIR=""
APP_NAME=""
PROJECT_NAME="library"
CUSTOM_TAG=""
BUMP_TYPE=""
USE_GIT_SHA=false
USE_TIMESTAMP=false
DO_PUSH=true
TAG_LATEST=true
CACHE_DIR="${PROJECT_ROOT}/.cache/repos"

show_usage() {
  cat << EOF
Usage: $(basename "$0") <target-dir> [options]

Arguments:
  <target-dir>             Path to folder containing package.yaml or Dockerfile/Containerfile

Packaging Directives:
  If 'package.yaml' (or 'package.yml') exists in <target-dir>, images and build locations
  are resolved declaratively from the manifest:
    location: <relative_path | git_url#branch>
    branch: <optional_branch_if_git>
    images:
      - name: <image_name>
        path: <relative_path_to_dockerfile>

Versioning Options:
  --bump <patch|minor|major>  Bump SemVer in VERSION or package.json
  --git-sha                   Use Git commit SHA for tag (e.g., git-8a22c87)
  --timestamp                 Use build timestamp for tag (e.g., build-20261025-1700)
  --tag <custom-tag>          Explicit image tag (e.g., v1.4.2)
  --no-latest                 Do not tag/push ':latest' pointer

Registry Options:
  --project <name>            Registry project/namespace (default: 'library')
  --no-push                   Build only, do not push to local registry
  -h, --help                  Show this help message

Examples:
  $(basename "$0") ./apps/user-service --bump patch
  $(basename "$0") ./examples/instance2-local-build --bump patch
  $(basename "$0") ./apps/monorepo --project core --push
EOF
}

# Determine build tool (docker, nerdctl, or podman)
detect_builder() {
  if has_cmd docker; then
    echo "docker"
  elif has_cmd nerdctl; then
    echo "nerdctl"
  elif has_cmd podman; then
    echo "podman"
  else
    log_error "No container builder found (docker, nerdctl, or podman required)."
    exit 1
  fi
}

# Version bumper logic
bump_semver() {
  local dir="$1"
  local type="$2"
  local version_file="${dir}/VERSION"
  local current="0.1.0"

  if [[ -f "${version_file}" ]]; then
    current="$(cat "${version_file}" | tr -d 'v \n\r')"
  elif [[ -f "${dir}/package.json" ]]; then
    current="$(jq -r '.version // "0.1.0"' "${dir}/package.json" 2>/dev/null | tr -d 'v')"
  fi

  local major minor patch
  IFS='.' read -r major minor patch <<< "${current}"
  major="${major:-0}"
  minor="${minor:-1}"
  patch="${patch:-0}"

  case "${type}" in
    major)
      major=$((major + 1))
      minor=0
      patch=0
      ;;
    minor)
      minor=$((minor + 1))
      patch=0
      ;;
    patch|*)
      patch=$((patch + 1))
      ;;
  esac

  local new_version="v${major}.${minor}.${patch}"
  echo "${new_version}" > "${version_file}" 2>/dev/null || true
  log_success "Bumped version from ${current} to ${new_version} (${version_file})"
  echo "${new_version}"
}

# Parse package.yaml / package.yml manifest into standardized JSON
parse_package_yaml() {
  local pkg_file="$1"
  python3 -c "
import sys, yaml, json

pkg_file = sys.argv[1]
with open(pkg_file, 'r') as f:
    raw = f.read()

try:
    data = yaml.safe_load(raw)
except Exception:
    # Resilient handling for loose formatting: location: ... followed by sequence
    loc = '.'
    branch = ''
    lines = raw.splitlines()
    filtered = []
    for line in lines:
        stripped = line.strip()
        if stripped.startswith('location:'):
            loc = stripped.split('location:', 1)[1].strip().strip('\"\'')
        elif stripped.startswith('branch:'):
            branch = stripped.split('branch:', 1)[1].strip().strip('\"\'')
        else:
            filtered.append(line)
    parsed_seq = yaml.safe_load('\n'.join(filtered)) or []
    data = {'location': loc, 'branch': branch, 'images': parsed_seq}

if not isinstance(data, dict):
    if isinstance(data, list):
        data = {'location': '.', 'images': data}
    else:
        data = {'location': '.', 'images': []}

loc = data.get('location', '.')
branch = data.get('branch', '')
if '#' in loc and not loc.startswith('.'):
    loc, url_branch = loc.split('#', 1)
    if not branch:
        branch = url_branch

images = data.get('images') or data.get('packages') or data.get('targets') or []
if not isinstance(images, list):
    images = [images]

clean_images = []
for item in images:
    if isinstance(item, dict):
        clean_images.append({
            'name': item.get('name', ''),
            'path': item.get('path', '.'),
            'context': item.get('context', ''),
            'dockerfile': item.get('dockerfile', '')
        })
    elif isinstance(item, str):
        clean_images.append({'name': item, 'path': item, 'context': '', 'dockerfile': ''})

out = {
    'location': loc,
    'branch': branch,
    'project': data.get('project', ''),
    'k8s': data.get('k8s', '') or data.get('manifests', ''),
    'images': clean_images
}
print(json.dumps(out))
" "${pkg_file}"
}

# Resolve location: local relative path OR remote git repository
resolve_package_location() {
  local base_dir="$1"
  local location="$2"
  local git_branch="${3:-main}"

  if [[ "${location}" =~ ^(https?://|git@|ssh://) ]]; then
    log_step "Fetching Git Repository for Build Location: ${location} (branch: ${git_branch})"
    mkdir -p "${CACHE_DIR}"
    local repo_name
    repo_name="$(basename "${location}" .git)"
    local local_repo_path="${CACHE_DIR}/${repo_name}"

    if [[ -d "${local_repo_path}/.git" ]]; then
      log_info "Updating cached repository: ./.cache/repos/${repo_name}"
      git -C "${local_repo_path}" fetch --quiet
      git -C "${local_repo_path}" checkout --quiet "${git_branch}" 2>/dev/null || true
      git -C "${local_repo_path}" pull --quiet origin "${git_branch}" 2>/dev/null || true
    else
      log_info "Cloning into local cache: ./.cache/repos/${repo_name}"
      git clone ${git_branch:+--branch "${git_branch}"} --depth 1 "${location}" "${local_repo_path}" --quiet
    fi
    echo "${local_repo_path}"
  elif [[ -d "${base_dir}/${location}" ]]; then
    echo "$(cd "${base_dir}/${location}" && pwd)"
  elif [[ -d "${location}" ]]; then
    echo "$(cd "${location}" && pwd)"
  else
    log_error "Location path does not exist: ${location} (relative to ${base_dir})"
    exit 1
  fi
}

# Build and push a single container image
build_single_image() {
  local context_dir="$1"
  local image_name="$2"
  local reg_endpoint="$3"
  local explicit_dockerfile="$4"

  local dockerfile="${context_dir}/Dockerfile"
  if [[ -n "${explicit_dockerfile}" && -f "${explicit_dockerfile}" ]]; then
    dockerfile="${explicit_dockerfile}"
  elif [[ ! -f "${dockerfile}" && -f "${context_dir}/Containerfile" ]]; then
    dockerfile="${context_dir}/Containerfile"
  fi

  if [[ ! -f "${dockerfile}" ]]; then
    log_error "No Dockerfile or Containerfile found in ${context_dir}"
    exit 1
  fi

  # Determine Version/Tag
  local tag=""
  if [[ -n "${CUSTOM_TAG}" ]]; then
    tag="${CUSTOM_TAG}"
  elif [[ -n "${BUMP_TYPE}" ]]; then
    if [[ -f "${context_dir}/VERSION" || -f "${context_dir}/package.json" ]]; then
      tag="$(bump_semver "${context_dir}" "${BUMP_TYPE}")"
    else
      # Auto-generated initial bump when VERSION is not yet present
      tag="v0.1.1"
      echo "${tag}" > "${context_dir}/VERSION" 2>/dev/null || true
      log_success "Auto-generated initial version: ${tag} (${context_dir}/VERSION)"
    fi
  elif [[ -f "${context_dir}/VERSION" ]]; then
    # Leverage specified VERSION under path
    tag="$(cat "${context_dir}/VERSION" | tr -d ' \n\r')"
  elif [[ -f "${context_dir}/package.json" ]]; then
    local pkg_ver
    pkg_ver="$(jq -r '.version // empty' "${context_dir}/package.json" 2>/dev/null || true)"
    if [[ -n "${pkg_ver}" ]]; then
      tag="v${pkg_ver#v}"
    fi
  elif [[ "${USE_GIT_SHA}" == "true" ]]; then
    local sha
    sha="$(git -C "${context_dir}" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
    tag="git-${sha}"
  elif [[ "${USE_TIMESTAMP}" == "true" ]]; then
    tag="build-$(date +%Y%m%d-%H%M%S)"
  fi

  # Fallback to auto-generated version if still unset
  if [[ -z "${tag}" ]]; then
    tag="v0.1.0"
    log_info "No VERSION specified in ${context_dir}. Auto-generated tag: ${tag}"
  fi

  local full_image="${reg_endpoint}/${PROJECT_NAME}/${image_name}:${tag}"
  local latest_image="${reg_endpoint}/${PROJECT_NAME}/${image_name}:latest"
  local builder
  builder="$(detect_builder)"

  log_step "Building Container Image [${image_name}] using ${builder^^}"
  log_info "Context Directory: ${context_dir}"
  log_info "Target Image Tag : ${full_image}"

  "${builder}" build -t "${full_image}" -f "${dockerfile}" "${context_dir}" >&2

  if [[ "${TAG_LATEST}" == "true" ]]; then
    "${builder}" tag "${full_image}" "${latest_image}" >&2
  fi

  log_success "Image built successfully: ${full_image}"

  if [[ "${DO_PUSH}" == "true" ]]; then
    log_step "Pushing Image to Local Registry (${reg_endpoint})..."
    "${builder}" push "${full_image}" >&2
    if [[ "${TAG_LATEST}" == "true" ]]; then
      "${builder}" push "${latest_image}" >&2
    fi
    log_success "Image pushed to local registry!"
  fi

  echo "${full_image}"
}

parse_args() {
  if [[ $# -eq 0 || "$1" == "-h" || "$1" == "--help" ]]; then
    show_usage
    exit 0
  fi

  TARGET_DIR="$1"
  shift

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bump)
        BUMP_TYPE="$2"
        shift 2
        ;;
      --git-sha)
        USE_GIT_SHA=true
        shift
        ;;
      --timestamp)
        USE_TIMESTAMP=true
        shift
        ;;
      --tag)
        CUSTOM_TAG="$2"
        shift 2
        ;;
      --project)
        PROJECT_NAME="$2"
        shift 2
        ;;
      --no-push)
        DO_PUSH=false
        shift
        ;;
      --no-latest)
        TAG_LATEST=false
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

main() {
  parse_args "$@"

  if [[ ! -d "${TARGET_DIR}" ]]; then
    log_error "Target directory does not exist: ${TARGET_DIR}"
    exit 1
  fi

  load_nodes_config || true
  local reg_host="${REGISTRY_HOST:-registry.local.cluster}"
  local reg_port="${REGISTRY_PORT:-5000}"
  local reg_endpoint="${reg_host}:${reg_port}"

  local package_file=""
  if [[ -f "${TARGET_DIR}/package.yaml" ]]; then
    package_file="${TARGET_DIR}/package.yaml"
  elif [[ -f "${TARGET_DIR}/package.yml" ]]; then
    package_file="${TARGET_DIR}/package.yml"
  fi

  local built_images=()

  # ============================================================================
  # Case A: package.yaml manifest is present
  # ============================================================================
  if [[ -n "${package_file}" ]]; then
    log_step "Discovered packaging manifest: ${package_file}"
    local pkg_json
    pkg_json="$(parse_package_yaml "${package_file}")"

    local location
    location="$(jq -r '.location // "."' <<< "${pkg_json}")"
    local branch
    branch="$(jq -r '.branch // empty' <<< "${pkg_json}")"

    local pkg_project
    pkg_project="$(jq -r '.project // empty' <<< "${pkg_json}")"
    if [[ -n "${pkg_project}" && "${PROJECT_NAME}" == "library" ]]; then
      PROJECT_NAME="${pkg_project}"
      log_info "Applying registry project namespace from package manifest: ${PROJECT_NAME}"
    fi

    local resolved_root
    resolved_root="$(resolve_package_location "${TARGET_DIR}" "${location}" "${branch}")"
    log_info "Resolved Base Build Location: ${resolved_root}"

    local img_count
    img_count="$(jq -r '.images | length' <<< "${pkg_json}")"

    if [[ "${img_count}" -eq 0 ]]; then
      log_warn "No images specified in ${package_file}. Building root location..."
      local default_name
      default_name="$(basename "$(cd "${TARGET_DIR}" && pwd)")"
      local img
      img="$(build_single_image "${resolved_root}" "${default_name}" "${reg_endpoint}")"
      built_images+=("${img}")
    else
      for ((i=0; i<img_count; i++)); do
        local img_name img_path img_ctx img_df
        img_name="$(jq -r ".images[${i}].name // empty" <<< "${pkg_json}")"
        img_path="$(jq -r ".images[${i}].path // \".\"" <<< "${pkg_json}")"
        img_ctx="$(jq -r ".images[${i}].context // empty" <<< "${pkg_json}")"
        img_df="$(jq -r ".images[${i}].dockerfile // empty" <<< "${pkg_json}")"

        local build_context="${resolved_root}/${img_path}"
        local build_dockerfile=""

        if [[ -n "${img_ctx}" ]]; then
          build_context="${resolved_root}/${img_ctx}"
          if [[ -n "${img_df}" ]]; then
            build_dockerfile="${resolved_root}/${img_df}"
          elif [[ -f "${resolved_root}/${img_path}/Dockerfile" ]]; then
            build_dockerfile="${resolved_root}/${img_path}/Dockerfile"
          elif [[ -f "${resolved_root}/${img_path}" ]]; then
            build_dockerfile="${resolved_root}/${img_path}"
          fi
        elif [[ -n "${img_df}" ]]; then
          build_dockerfile="${resolved_root}/${img_df}"
        fi

        if [[ ! -d "${build_context}" ]]; then
          log_error "Build context does not exist: ${build_context}"
          exit 1
        fi

        if [[ -z "${img_name}" ]]; then
          img_name="$(basename "$(cd "${build_context}" && pwd)")"
        fi

        local img
        img="$(build_single_image "${build_context}" "${img_name}" "${reg_endpoint}" "${build_dockerfile}")"
        built_images+=("${img}")
      done
    fi

  # ============================================================================
  # Case B: package.yaml is missing - fallback to current single-image rule
  # ============================================================================
  else
    local app_name="${APP_NAME:-$(basename "$(cd "${TARGET_DIR}" && pwd)")}"
    local img
    img="$(build_single_image "${TARGET_DIR}" "${app_name}" "${reg_endpoint}")"
    built_images+=("${img}")
  fi

  # Save built image metadata to target directory
  printf "%s\n" "${built_images[@]}" > "${TARGET_DIR}/.last_built_image"

  # Emit built image names to stdout
  for b_img in "${built_images[@]}"; do
    echo "${b_img}"
  done
}

main "$@"
