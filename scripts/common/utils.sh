#!/usr/bin/env bash
# ==============================================================================
# Common Platform Utilities & Logging
# Location: ./scripts/common/utils.sh
# ==============================================================================

set -eo pipefail

# ANSI Color Codes
BOLD="\033[1m"
RESET="\033[0m"
GREEN="\033[0;32m"
BLUE="\033[0;34m"
CYAN="\033[0;36m"
YELLOW="\033[1;33m"
RED="\033[0;31m"
MAGENTA="\033[0;35m"

# Project Root Resolution (Relative to utils.sh directory; avoid clobbering caller's SCRIPT_DIR)
UTILS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${UTILS_DIR}/../.." && pwd)"

log_info() {
  echo -e "${BLUE}[INFO]${RESET} $*" >&2
}

log_success() {
  echo -e "${GREEN}[OK]${RESET} ${BOLD}$*${RESET}" >&2
}

log_warn() {
  echo -e "${YELLOW}[WARN]${RESET} $*" >&2
}

log_error() {
  echo -e "${RED}[ERROR]${RESET} ${BOLD}$*${RESET}" >&2
}

log_step() {
  echo -e "\n${CYAN}==>${RESET} ${BOLD}$*${RESET}" >&2
}

banner() {
  echo -e "${BOLD}${MAGENTA}" >&2
  cat << "EOF" >&2
  _    ___             _   _     
 | |  ( _ ) ___    ___| |_| |    
 | |/ / _ \/ __|  / __| __| |    
 |   < (_) \__ \ | (__| |_| |___ 
 |_|\_\___/|___/  \___|\__|_____|
  Kubernetes & K3s Platform Engine
EOF
  echo -e "${RESET}" >&2
}

# Load environment configuration file
load_nodes_config() {
  local env_file="${PROJECT_ROOT}/config/nodes.env"
  if [[ -f "${env_file}" ]]; then
    # shellcheck disable=SC1090
    source "${env_file}"
    return 0
  else
    return 1
  fi
}

# Load DNS / Cloudflare / ACME environment configuration file
load_dns_config() {
  local env_file="${1:-${DNS_ENV_FILE:-${PROJECT_ROOT}/config/dns.env}}"
  if [[ -f "${env_file}" ]]; then
    # shellcheck disable=SC1090
    source "${env_file}"
    return 0
  else
    return 1
  fi
}

# Load Backup & Restore configuration file
load_backup_config() {
  local env_file="${1:-${BACKUP_ENV_FILE:-${PROJECT_ROOT}/config/backup.env}}"
  if [[ -f "${env_file}" ]]; then
    # shellcheck disable=SC1090
    source "${env_file}"
    return 0
  else
    return 1
  fi
}

# Require root or passwordless sudo
require_sudo() {
  if [[ $EUID -ne 0 ]]; then
    if ! sudo -n true 2>/dev/null; then
      log_warn "This action requires sudo privileges. You may be prompted for your password."
      sudo true
    fi
  fi
}

# Check if command exists
has_cmd() {
  command -v "$1" >/dev/null 2>&1
}

# Assert required commands exist
assert_cmds() {
  local missing=()
  for cmd in "$@"; do
    if ! has_cmd "${cmd}"; then
      missing+=("${cmd}")
    fi
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    log_error "Missing required commands: ${missing[*]}"
    echo "Please install the missing tools and try again."
    return 1
  fi
}

# Expand ${VAR} placeholders in strings using active environment variables
expand_env_placeholders() {
  python3 -c '
import os, re, sys
s = sys.argv[1]
print(re.sub(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}", lambda m: os.environ.get(m.group(1), m.group(0)), s))
' "$1"
}

# Parse package.yaml / package.yml into normalized JSON for build, deploy (Kustomize/Helm), and tunnel
parse_package_manifest() {
  local pkg_file="$1"
  python3 -c '
import sys, yaml, json

pkg_file = sys.argv[1]
with open(pkg_file, "r") as f:
    raw = f.read()

try:
    data = yaml.safe_load(raw)
except Exception:
    loc, branch = ".", ""
    filtered = []
    for line in raw.splitlines():
        stripped = line.strip()
        if stripped.startswith("location:"):
            loc = stripped.split("location:", 1)[1].strip().strip("\"\x27")
        elif stripped.startswith("branch:"):
            branch = stripped.split("branch:", 1)[1].strip().strip("\"\x27")
        else:
            filtered.append(line)
    data = {"location": loc, "branch": branch, "images": yaml.safe_load("\n".join(filtered)) or []}

if not isinstance(data, dict):
    data = {"location": ".", "images": data if isinstance(data, list) else []}

loc = str(data.get("location", ".") or ".")
branch = str(data.get("branch", "") or "")
if "#" in loc and not loc.startswith("."):
    loc, url_branch = loc.split("#", 1)
    if not branch:
        branch = url_branch

images_raw = data.get("images") or data.get("packages") or data.get("targets") or []
if not isinstance(images_raw, list):
    images_raw = [images_raw]

clean_images = []
for item in images_raw:
    if isinstance(item, dict):
        clean_images.append({
            "name": str(item.get("name", "") or ""),
            "path": str(item.get("path", ".") or "."),
            "context": str(item.get("context", "") or ""),
            "dockerfile": str(item.get("dockerfile", "") or ""),
            "helm_image_key": str(item.get("helm_image_key", "") or "")
        })
    elif isinstance(item, str):
        clean_images.append({"name": item, "path": item, "context": "", "dockerfile": "", "helm_image_key": ""})

build_raw = data.get("build") or {}
if not isinstance(build_raw, dict):
    build_raw = {}

deploy_raw = data.get("deploy") or {}
if not isinstance(deploy_raw, dict):
    deploy_raw = {}

helm_raw = deploy_raw.get("helm") or {}
if not isinstance(helm_raw, dict):
    helm_raw = {}

vals = helm_raw.get("values") or []
if isinstance(vals, str):
    vals = [vals]

set_vals = helm_raw.get("set") or {}
if not isinstance(set_vals, dict):
    set_vals = {}

tunnel_raw = data.get("tunnel") or {}
if not isinstance(tunnel_raw, dict):
    tunnel_raw = {}

expose_raw = tunnel_raw.get("expose") or []
if isinstance(expose_raw, dict):
    expose_raw = [expose_raw]

clean_expose = []
for ex in expose_raw:
    if isinstance(ex, dict):
        clean_expose.append({
            "hostname": str(ex.get("hostname", "") or ""),
            "service": str(ex.get("service", "") or ""),
            "path": str(ex.get("path", "") or ""),
            "no_tls_verify": bool(ex.get("no_tls_verify", False))
        })

out = {
    "location": loc,
    "branch": branch,
    "project": str(data.get("project", "") or ""),
    "k8s": str(data.get("k8s", "") or data.get("manifests", "") or ""),
    "build": {
        "on_demand": build_raw.get("on_demand", None),
        "bump": str(build_raw.get("bump", "") or "")
    },
    "images": clean_images,
    "deploy": {
        "type": str(deploy_raw.get("type", "") or "").lower(),
        "namespace": str(deploy_raw.get("namespace", "") or ""),
        "helm": {
            "release": str(helm_raw.get("release", "") or ""),
            "chart": str(helm_raw.get("chart", "") or ""),
            "repo_name": str(helm_raw.get("repo_name", "") or ""),
            "repo_url": str(helm_raw.get("repo_url", "") or ""),
            "version": str(helm_raw.get("version", "") or ""),
            "values": [str(v) for v in vals],
            "set": {str(k): str(v) for k, v in set_vals.items()},
            "create_namespace": bool(helm_raw.get("create_namespace", True)),
            "wait": bool(helm_raw.get("wait", True)),
            "timeout": str(helm_raw.get("timeout", "5m") or "5m")
        }
    },
    "tunnel": {
        "enabled": bool(tunnel_raw.get("enabled", False)),
        "name": str(tunnel_raw.get("name", "") or ""),
        "namespace": str(tunnel_raw.get("namespace", "cloudflared") or "cloudflared"),
        "replicas": int(tunnel_raw.get("replicas", 2) or 2),
        "expose": clean_expose
    }
}
print(json.dumps(out))
' "${pkg_file}"
}

# Resolve git URL or local directory into a local path (clones/updates git repos into CACHE_DIR)
resolve_git_or_dir() {
  local input="$1"
  local branch="${2:-main}"
  local cache_dir="${3:-${PROJECT_ROOT}/.cache/repos}"
  local app_hint="${4:-}"

  if [[ "${input}" =~ ^(https?://|git@|ssh://) ]]; then
    local r_name local_path
    r_name="$(basename "${input}" .git)"
    if [[ -n "${app_hint}" && -d "${PROJECT_ROOT}/src/${app_hint}/.git" ]]; then
      local_path="${PROJECT_ROOT}/src/${app_hint}"
    elif [[ -d "${PROJECT_ROOT}/src/${r_name}/.git" ]]; then
      local_path="${PROJECT_ROOT}/src/${r_name}"
    else
      local_path="${cache_dir}/${r_name}"
      if [[ ! -d "${local_path}/.git" ]]; then
        mkdir -p "${cache_dir}"
        log_info "Cloning repository ${input} (branch: ${branch}) into cache..."
        git clone ${branch:+--branch "${branch}"} --depth 1 "${input}" "${local_path}" --quiet
      fi
    fi
    if [[ -d "${local_path}/.git" ]]; then
      git -C "${local_path}" fetch --quiet
      git -C "${local_path}" checkout --quiet "${branch}" 2>/dev/null || true
      git -C "${local_path}" pull --quiet origin "${branch}" 2>/dev/null || true
    fi
    echo "${local_path}"
  elif [[ -d "${input}" ]]; then
    echo "$(cd "${input}" && pwd)"
  elif [[ -d "${PROJECT_ROOT}/${input}" ]]; then
    echo "$(cd "${PROJECT_ROOT}/${input}" && pwd)"
  elif [[ -d "${PROJECT_ROOT}/examples/${input}" ]]; then
    echo "$(cd "${PROJECT_ROOT}/examples/${input}" && pwd)"
  else
    return 1
  fi
}
