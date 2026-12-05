#!/usr/bin/env bash
# ==============================================================================
# milk-that-vertex-10 — One-Click GCP Cloud Run Free-Tier Deployment Script
# Squeezes every penny of your $10 monthly Vertex AI credit with $0 infra cost.
# ==============================================================================
set -euo pipefail

# Colors for readable terminal output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { printf "${CYAN}[INFO]${NC} %s\n" "$*"; }
ok()    { printf "${GREEN}[OK]${NC}   %s\n" "$*"; }
warn()  { printf "${YELLOW}[WARN]${NC} %s\n" "$*"; }
err()   { printf "${RED}[ERR]${NC}  %s\n" "$*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}"

# Portable temp directory cleanup (XXXXXX at end works on both macOS BSD & Linux GNU mktemp)
TMP_DIR=""
cleanup_tmp() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup_tmp EXIT

# Track which runtime settings were explicitly provided via shell env / .env / CLI flags
# so re-runs and --update-env-only preserve all other existing Cloud Run env vars!
LOCATION_EXPLICIT=false
ALIASES_EXPLICIT=false
READ_TIMEOUT_EXPLICIT=false
CLOUD_RUN_TIMEOUT_EXPLICIT=false
DISABLE_DEFAULTS_EXPLICIT=false
STRICT_MODELS_EXPLICIT=false
MAX_REQUEST_BYTES_EXPLICIT=false
MAX_COMPLETION_N_EXPLICIT=false

[[ -n "${GCP_LOCATION+x}" ]]            && LOCATION_EXPLICIT=true
[[ -n "${MODEL_ALIASES+x}" ]]           && ALIASES_EXPLICIT=true
[[ -n "${UPSTREAM_READ_TIMEOUT+x}" ]]   && READ_TIMEOUT_EXPLICIT=true
[[ -n "${CLOUD_RUN_TIMEOUT+x}" ]]       && CLOUD_RUN_TIMEOUT_EXPLICIT=true
[[ -n "${DISABLE_DEFAULT_ALIASES+x}" ]] && DISABLE_DEFAULTS_EXPLICIT=true
[[ -n "${STRICT_MODELS+x}" ]]           && STRICT_MODELS_EXPLICIT=true
[[ -n "${MAX_REQUEST_BYTES+x}" ]]       && MAX_REQUEST_BYTES_EXPLICIT=true
[[ -n "${MAX_COMPLETION_N+x}" ]]        && MAX_COMPLETION_N_EXPLICIT=true

# Crash-proof .env loader (handles missing EOF newline, CRLF, 'export ', quotes, inline comments)
trim_ws() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s}"
}

if [[ -f ".env" ]]; then
  info "Loading defaults from local .env file..."
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    trimmed="$(trim_ws "${line}")"
    [[ -z "${trimmed}" || "${trimmed}" == \#* ]] && continue
    if [[ "${trimmed}" =~ ^export[[:space:]]+(.*)$ ]]; then
      trimmed="${BASH_REMATCH[1]}"
    fi
    [[ "${trimmed}" == *=* ]] || continue
    k="$(trim_ws "${trimmed%%=*}")"
    v="$(trim_ws "${trimmed#*=}")"
    [[ "${k}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    case "${k}" in
      PROJECT_ID|GCP_PROJECT_ID|REGION|GCP_LOCATION|SERVICE_NAME|SA_NAME|BUILD_SA_NAME|RUNTIME_ROLE_ID|SECRET_NAME|MAX_INSTANCES|CONCURRENCY|UPSTREAM_READ_TIMEOUT|CLOUD_RUN_TIMEOUT|MODEL_ALIASES|EXTRA_MODEL_ALIASES|DISABLE_DEFAULT_ALIASES|STRICT_MODELS|MAX_REQUEST_BYTES|MAX_COMPLETION_N|PROXY_API_KEY)
        ;;
      *)
        warn "Ignoring unsupported .env variable: ${k}"
        continue
        ;;
    esac
    if [[ -z "${!k+x}" ]]; then
      if [[ "${v}" =~ ^\"(.*)\"$ ]]; then
        v="${BASH_REMATCH[1]}"
      elif [[ "${v}" =~ ^\'(.*)\'$ ]]; then
        v="${BASH_REMATCH[1]}"
      else
        v="$(trim_ws "${v%%[[:space:]]#*}")"
      fi
      export "${k}=${v}"
      case "${k}" in
        GCP_LOCATION)            LOCATION_EXPLICIT=true ;;
        MODEL_ALIASES)           ALIASES_EXPLICIT=true ;;
        UPSTREAM_READ_TIMEOUT)   READ_TIMEOUT_EXPLICIT=true ;;
        CLOUD_RUN_TIMEOUT)       CLOUD_RUN_TIMEOUT_EXPLICIT=true ;;
        DISABLE_DEFAULT_ALIASES) DISABLE_DEFAULTS_EXPLICIT=true ;;
        STRICT_MODELS)           STRICT_MODELS_EXPLICIT=true ;;
        MAX_REQUEST_BYTES)       MAX_REQUEST_BYTES_EXPLICIT=true ;;
        MAX_COMPLETION_N)        MAX_COMPLETION_N_EXPLICIT=true ;;
      esac
    fi
  done < ".env"
fi

# Configurable defaults (used on initial deploy or when explicitly overridden)
PROJECT_ID="${PROJECT_ID:-${GCP_PROJECT_ID:-}}"
REGION="${REGION:-us-central1}"
GCP_LOCATION="${GCP_LOCATION:-global}"
SERVICE_NAME="${SERVICE_NAME:-vertex-openai-proxy}"
SA_NAME="${SA_NAME:-vertex-proxy-sa}"
BUILD_SA_NAME="${BUILD_SA_NAME:-vertex-proxy-build-sa}"
RUNTIME_ROLE_ID="${RUNTIME_ROLE_ID:-vertexOpenAIProxyPredictor}"
SECRET_NAME="${SECRET_NAME:-vertex-proxy-key}"
MAX_INSTANCES="${MAX_INSTANCES:-1}"
CONCURRENCY="${CONCURRENCY:-20}"
UPSTREAM_READ_TIMEOUT="${UPSTREAM_READ_TIMEOUT:-600}"
CLOUD_RUN_TIMEOUT="${CLOUD_RUN_TIMEOUT:-1800}"
MODEL_ALIASES="${MODEL_ALIASES:-}"
DISABLE_DEFAULT_ALIASES="${DISABLE_DEFAULT_ALIASES:-false}"
STRICT_MODELS="${STRICT_MODELS:-true}"
MAX_REQUEST_BYTES="${MAX_REQUEST_BYTES:-8388608}"
MAX_COMPLETION_N="${MAX_COMPLETION_N:-1}"

ROTATE_KEY=false
FORCE_REBUILD=false
UPDATE_ENV_ONLY=false
CLEAR_ALIASES=false
LIST_MODELS=false
SET_MODELS_RAW=""
REMOVE_MODELS_RAW=""
ALLOW_ORG_BYPASS=false
TEARDOWN=false
AUTO_YES=false
SHOW_EXISTING_KEY=false
NO_PRINT_KEY=false

usage() {
  cat <<EOF
Usage: ./deploy.sh [OPTIONS]

Options:
  -p, --project ID          GCP Project ID (auto-detected from gcloud if omitted)
  -r, --region REGION       Cloud Run region (default: us-central1 for 100% Free Tier)
  -l, --location LOC        Vertex AI endpoint location (default: global — recommended)
  -s, --service NAME        Cloud Run service name (default: vertex-openai-proxy)
      --set-model K=V       Add/update a model alias in 3s, e.g. --set-model r1=deepseek-ai/deepseek-r1-0528-maas
      --remove-model ALIAS  Remove a custom model alias in 3s, e.g. --remove-model r1
      --list-models         List all currently active model aliases on Cloud Run
  -a, --aliases STR         Replace full custom alias string, e.g. "ds=deepseek-ai/...;fast=google/..."
      --clear-aliases       Clear all custom aliases and revert to built-in defaults
      --strict-models       Allow ONLY models listed in aliases (default — blocks arbitrary models)
      --no-strict-models    Allow any valid Vertex publisher/model ID (disables allowlist)
      --max-instances N     Max Cloud Run instances (default: 1)
      --concurrency N       Max concurrent requests per instance (default: 20)
      --read-timeout SEC    Max idle seconds between upstream chunks / thinking TTFB (default: 600)
      --timeout SEC         Cloud Run max total request wall-clock seconds, up to 3600 (default: 1800)
      --update-env-only     Fast-update specified env vars without rebuilding image (preserves others)
      --rotate-key          Generate a new API key (fast 3s update if deployed; destroys old versions)
      --rebuild             Force full Docker rebuild when combined with --set-model / --rotate-key
      --allow-org-bypass    Permit '--no-invoker-iam-check' if Org Policy blocks 'allUsers'
      --show-key            Read and print existing API key from Secret Manager
      --no-print-key        Never print plaintext API key to stdout (auto-enabled with --yes / non-TTY)
      --teardown            Delete all proxy resources (Cloud Run, Secret, Image, SAs, Custom Role, AR rules)
  -y, --yes                 Non-interactive mode (skip confirmation prompts)
  -h, --help                Show this help message
EOF
}

require_arg() {
  if [[ $# -lt 2 ]]; then
    err "Option '$1' requires a value."
    usage
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--project)         require_arg "$@"; PROJECT_ID="$2"; shift 2 ;;
    -r|--region)          require_arg "$@"; REGION="$2"; shift 2 ;;
    -l|--location)        require_arg "$@"; GCP_LOCATION="$2"; LOCATION_EXPLICIT=true; shift 2 ;;
    -s|--service)         require_arg "$@"; SERVICE_NAME="$2"; shift 2 ;;
    --set-model)
      require_arg "$@"
      if [[ "$2" != *=* || -z "${2%%=*}" || -z "${2#*=}" ]]; then
        err "'--set-model' expects ALIAS=PUBLISHER/MODEL (got '$2')."
        exit 1
      fi
      [[ "${2#*=}" != */* ]] && warn "Model '${2#*=}' has no 'publisher/' prefix (Vertex AI usually expects e.g. 'google/...' or 'deepseek-ai/...')."
      SET_MODELS_RAW="${SET_MODELS_RAW}${SET_MODELS_RAW:+$'\n'}$2"
      shift 2
      ;;
    --remove-model)
      require_arg "$@"
      REMOVE_MODELS_RAW="${REMOVE_MODELS_RAW}${REMOVE_MODELS_RAW:+$'\n'}$2"
      shift 2
      ;;
    --list-models)        LIST_MODELS=true; shift ;;
    -a|--aliases)         require_arg "$@"; MODEL_ALIASES="$2"; ALIASES_EXPLICIT=true; shift 2 ;;
    --clear-aliases)      MODEL_ALIASES=""; ALIASES_EXPLICIT=true; CLEAR_ALIASES=true; shift ;;
    --strict-models)      STRICT_MODELS="true"; STRICT_MODELS_EXPLICIT=true; shift ;;
    --no-strict-models)   STRICT_MODELS="false"; STRICT_MODELS_EXPLICIT=true; shift ;;
    --max-instances)      require_arg "$@"; MAX_INSTANCES="$2"; shift 2 ;;
    --concurrency)        require_arg "$@"; CONCURRENCY="$2"; shift 2 ;;
    --read-timeout)       require_arg "$@"; UPSTREAM_READ_TIMEOUT="$2"; READ_TIMEOUT_EXPLICIT=true; shift 2 ;;
    --timeout)            require_arg "$@"; CLOUD_RUN_TIMEOUT="$2"; CLOUD_RUN_TIMEOUT_EXPLICIT=true; shift 2 ;;
    --update-env-only)    UPDATE_ENV_ONLY=true; shift ;;
    --rotate-key)         ROTATE_KEY=true; shift ;;
    --rebuild)            FORCE_REBUILD=true; shift ;;
    --allow-org-bypass)   ALLOW_ORG_BYPASS=true; shift ;;
    --show-key)           SHOW_EXISTING_KEY=true; shift ;;
    --no-print-key)       NO_PRINT_KEY=true; shift ;;
    --teardown)           TEARDOWN=true; shift ;;
    -y|--yes)             AUTO_YES=true; shift ;;
    -h|--help)            usage; exit 0 ;;
    *) err "Unknown option: $1"; usage; exit 1 ;;
  esac
done

# Validate location & timeout values up front before calling GCP APIs
GCP_LOCATION="$(printf '%s' "${GCP_LOCATION}" | tr '[:upper:]' '[:lower:]')"
if [[ ! "${GCP_LOCATION}" =~ ^(global|[a-z]{2,20}-[a-z]{2,20}[0-9]{1,2})$ ]]; then
  err "Invalid Vertex AI location '${GCP_LOCATION}'. Keep default 'global' or pass a valid region like 'us-central1'."
  exit 1
fi

if [[ ! "${UPSTREAM_READ_TIMEOUT}" =~ ^[0-9]+$ ]] || (( UPSTREAM_READ_TIMEOUT < 1 )); then
  err "--read-timeout must be a positive integer (got '${UPSTREAM_READ_TIMEOUT}')."
  exit 1
fi

if [[ ! "${CLOUD_RUN_TIMEOUT}" =~ ^[0-9]+$ ]] || (( CLOUD_RUN_TIMEOUT < 1 || CLOUD_RUN_TIMEOUT > 3600 )); then
  err "--timeout must be between 1 and 3600 seconds (got '${CLOUD_RUN_TIMEOUT}')."
  exit 1
fi

if [[ ! "${MAX_INSTANCES}" =~ ^[0-9]+$ ]] || (( MAX_INSTANCES < 1 || MAX_INSTANCES > 100 )); then
  err "--max-instances must be between 1 and 100 (got '${MAX_INSTANCES}')."
  exit 1
fi

if [[ ! "${CONCURRENCY}" =~ ^[0-9]+$ ]] || (( CONCURRENCY < 1 || CONCURRENCY > 1000 )); then
  err "--concurrency must be between 1 and 1000 (got '${CONCURRENCY}')."
  exit 1
fi

if [[ ! "${MAX_REQUEST_BYTES}" =~ ^[0-9]+$ ]] || (( MAX_REQUEST_BYTES < 1024 )); then
  err "MAX_REQUEST_BYTES must be an integer >= 1024 (got '${MAX_REQUEST_BYTES}')."
  exit 1
fi

if [[ ! "${MAX_COMPLETION_N}" =~ ^[0-9]+$ ]] || (( MAX_COMPLETION_N < 1 )); then
  err "MAX_COMPLETION_N must be a positive integer (got '${MAX_COMPLETION_N}')."
  exit 1
fi

echo -e "${BOLD}💸 Milk That Vertex \$10 — Free-Tier Proxy Deployer${NC}"
echo "------------------------------------------------------------"

# ------------------------------------------------------------------------------
# 1. Pre-flight check: gcloud CLI & environment detection
# ------------------------------------------------------------------------------
if ! command -v gcloud >/dev/null 2>&1; then
  err "'gcloud' CLI is not installed in this environment."
  echo ""
  echo "You have two easy options:"
  echo "  1) [Zero-Install Recommended] Run directly in Google Cloud Shell (browser):"
  echo "     https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10"
  echo ""
  echo "  2) Install Google Cloud SDK locally:"
  echo "     macOS:  brew install --cask google-cloud-sdk && gcloud auth login"
  echo "     Linux:  https://cloud.google.com/sdk/docs/install"
  exit 1
fi

if [[ "${CLOUD_SHELL:-false}" == "true" ]]; then
  ok "Detected Google Cloud Shell environment."
fi

ACTIVE_ACCOUNT="$(gcloud auth list --filter="status:ACTIVE" --format="value(account)" 2>/dev/null | head -n 1 || true)"
if [[ -z "${ACTIVE_ACCOUNT}" ]]; then
  warn "No active gcloud account found."
  if [[ -t 0 && "${AUTO_YES}" == "false" ]]; then
    info "Launching 'gcloud auth login'..."
    gcloud auth login
    ACTIVE_ACCOUNT="$(gcloud auth list --filter="status:ACTIVE" --format="value(account)" 2>/dev/null | head -n 1 || true)"
  else
    err "Please authenticate first: gcloud auth login"
    exit 1
  fi
fi
ok "Authenticated as: ${ACTIVE_ACCOUNT}"

# Prevent gcloud from ever hanging on invisible interactive prompts (e.g., "API not enabled, enable now? [y/N]")
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

# ------------------------------------------------------------------------------
# 2. Resolve & verify GCP Project ID (process-scoped; never mutates global gcloud config!)
# ------------------------------------------------------------------------------
if [[ -z "${PROJECT_ID}" ]]; then
  DETECTED_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
  [[ "${DETECTED_PROJECT}" == "(unset)" ]] && DETECTED_PROJECT=""
  CANDIDATE_PROJECT="${DETECTED_PROJECT:-${DEVSHELL_PROJECT_ID:-}}"
  if [[ -n "${CANDIDATE_PROJECT}" ]]; then
    if gcloud projects describe "${CANDIDATE_PROJECT}" >/dev/null 2>&1; then
      PROJECT_ID="${CANDIDATE_PROJECT}"
    elif [[ -t 0 && "${AUTO_YES}" == "false" ]]; then
      warn "Default gcloud project '${CANDIDATE_PROJECT}' is not accessible to '${ACTIVE_ACCOUNT}'."
    else
      PROJECT_ID="${CANDIDATE_PROJECT}"
    fi
  fi
fi

if [[ -z "${PROJECT_ID}" ]]; then
  if [[ -t 0 ]]; then
    info "Available GCP projects:"
    gcloud projects list --format="table(projectId,name)" || true
    echo ""
    read -r -p "Enter your target GCP Project ID: " PROJECT_ID
  fi
fi

if [[ -z "${PROJECT_ID}" ]]; then
  err "GCP Project ID is required. Pass '--project YOUR_PROJECT_ID' or set PROJECT_ID."
  exit 1
fi

if ! gcloud projects describe "${PROJECT_ID}" >/dev/null 2>&1; then
  err "Cannot access GCP project '${PROJECT_ID}'. Check the project ID and permissions."
  exit 1
fi

# Scope project strictly to this script process (leaves user's global gcloud config untouched)
export CLOUDSDK_CORE_PROJECT="${PROJECT_ID}"

SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
BUILD_SA_EMAIL="${BUILD_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
RUNTIME_ROLE_FULL="projects/${PROJECT_ID}/roles/${RUNTIME_ROLE_ID}"

should_print_secret() {
  [[ -t 1 && "${AUTO_YES}" == "false" && "${NO_PRINT_KEY}" == "false" ]]
}

# ------------------------------------------------------------------------------
# Helper functions: secret generation, rotation, active version lookup, verification
# ------------------------------------------------------------------------------
generate_random_key() {
  if command -v openssl >/dev/null 2>&1; then
    echo "sk-vertex-$(openssl rand -hex 24)"
  else
    python3 -c 'import secrets; print("sk-vertex-" + secrets.token_hex(24))'
  fi
}

resolve_initial_api_key() {
  local candidate="${PROXY_API_KEY:-}"
  if [[ -z "${candidate}" ]]; then
    generate_random_key
    return 0
  fi
  local lower_cand
  lower_cand="$(printf '%s' "${candidate}" | tr '[:upper:]' '[:lower:]')"
  if (( ${#candidate} < 24 )) || [[ "${lower_cand}" == *"replace-with"* || "${lower_cand}" == *"your-secret"* || "${lower_cand}" == *"changeme"* || "${lower_cand}" == *"example"* ]]; then
    warn "Ignoring placeholder or weak PROXY_API_KEY; generating a strong 192-bit random key instead." >&2
    generate_random_key
    return 0
  fi
  printf '%s' "${candidate}"
}

get_mounted_secret_version() {
  local json_file="${1:-}"
  local svc_json=""
  if [[ -n "${json_file}" && -s "${json_file}" ]]; then
    svc_json="$(cat "${json_file}")"
  else
    svc_json="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format=json 2>/dev/null || true)"
  fi
  if [[ -z "${svc_json}" ]]; then
    printf 'latest'
    return 0
  fi
  printf '%s' "${svc_json}" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    envs = data["spec"]["template"]["spec"]["containers"][0].get("env", [])
    for item in envs:
        if item.get("name") == "PROXY_API_KEY":
            ver = item.get("valueFrom", {}).get("secretKeyRef", {}).get("key", "")
            if ver:
                print(ver, end="")
                sys.exit(0)
except Exception:
    pass
print("latest", end="")
'
}

add_secret_version() {
  local new_key="$1"
  local ver_name
  info "Adding new API key version to Secret Manager ('${SECRET_NAME}')..." >&2
  ver_name="$(printf "%s" "${new_key}" | gcloud secrets versions add "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --data-file=- \
    --format="value(name)")" || return 1
  ver_name="${ver_name##*/}"
  [[ -n "${ver_name}" ]] || return 1
  printf '%s' "${ver_name}"
}

get_latest_secret_version() {
  local ver_name
  ver_name="$(gcloud secrets versions list "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --filter="state=ENABLED" \
    --sort-by="~createTime" \
    --limit=1 \
    --format="value(name)" 2>/dev/null || true)"
  ver_name="${ver_name##*/}"
  printf '%s' "${ver_name:-latest}"
}

prune_old_secret_versions() {
  # Destroy older active versions beyond the latest 2 AFTER Cloud Run switches to the new version
  local old_versions
  old_versions="$(gcloud secrets versions list "${SECRET_NAME}" --project "${PROJECT_ID}" --filter="state!=DESTROYED" --sort-by="~createTime" --format="value(name)" | tail -n +3 || true)"
  for ver in ${old_versions}; do
    info "Destroying old secret version ${ver##*/} to stay strictly inside 6-version Free Tier..."
    gcloud secrets versions destroy "${ver}" --secret="${SECRET_NAME}" --project "${PROJECT_ID}" --quiet >/dev/null || true
  done
}

verify_endpoints() {
  local url="$1"
  local api_key="${2:-}"
  if ! command -v curl >/dev/null 2>&1; then
    return 0
  fi
  # Use '/health' because Cloud Run's Google Front End intercepts '*z' paths like '/healthz' externally
  if curl -fsS "${url}/health" >/dev/null 2>&1; then
    ok "Health check passed (${url}/health -> 200 OK)."
  else
    warn "Health check '${url}/health' did not return 200 yet."
  fi
  if [[ -z "${api_key}" ]]; then
    local active_ver
    active_ver="$(get_mounted_secret_version)"
    api_key="$(gcloud secrets versions access "${active_ver}" --secret="${SECRET_NAME}" --project="${PROJECT_ID}" 2>/dev/null || true)"
  fi
  if [[ -n "${api_key}" ]]; then
    # Pass Authorization header via stdin (-K -) so the API key never appears in 'ps' process list
    if printf 'header = "Authorization: Bearer %s"\n' "${api_key}" | curl -fsS -K - "${url}/v1/models" >/dev/null 2>&1; then
      ok "Authenticated check passed (${url}/v1/models -> 200 OK)."
    else
      warn "'${url}/v1/models' check failed — verify Secret Manager key or service logs."
    fi
  fi
}

# ------------------------------------------------------------------------------
# Optional Shortcut A: --show-key (reads exact version mounted on Cloud Run!)
# ------------------------------------------------------------------------------
if [[ "${SHOW_EXISTING_KEY}" == "true" && "${UPDATE_ENV_ONLY}" == "false" && "${ROTATE_KEY}" == "false" && "${TEARDOWN}" == "false" ]]; then
  ACTIVE_SECRET_VER="$(get_mounted_secret_version)"
  EXISTING_KEY="$(gcloud secrets versions access "${ACTIVE_SECRET_VER}" --secret="${SECRET_NAME}" --project="${PROJECT_ID}" 2>/dev/null || true)"
  if [[ -n "${EXISTING_KEY}" ]]; then
    echo -e "${BOLD}Current Proxy API Key (${SECRET_NAME}:${ACTIVE_SECRET_VER}):${NC} ${EXISTING_KEY}"
    exit 0
  else
    err "Secret '${SECRET_NAME}' (version '${ACTIVE_SECRET_VER}') not found or inaccessible in project '${PROJECT_ID}'."
    exit 1
  fi
fi

# ------------------------------------------------------------------------------
# Optional Shortcut B: --teardown (cleanly removes all deployed resources)
# ------------------------------------------------------------------------------
if [[ "${TEARDOWN}" == "true" ]]; then
  echo ""
  warn "Teardown will permanently delete the following resources in '${PROJECT_ID}':"
  echo "  - Cloud Run Service  : ${SERVICE_NAME} (${REGION})"
  echo "  - Secret Manager Key : ${SECRET_NAME} (all versions)"
  echo "  - Container Images   : ${REGION}-docker.pkg.dev/${PROJECT_ID}/cloud-run-source-deploy/${SERVICE_NAME}"
  echo "  - Service Accounts   : ${SA_EMAIL}, ${BUILD_SA_EMAIL} (+ IAM bindings)"
  echo "  - Custom IAM Role    : ${RUNTIME_ROLE_FULL}"
  echo ""
  if [[ "${AUTO_YES}" == "false" ]]; then
    if [[ ! -t 0 ]]; then
      err "Non-interactive '--teardown' requires '--yes'."
      exit 1
    fi
    read -r -p "Are you sure you want to delete these resources? [y/N] " CONFIRM_TD
    if [[ ! "${CONFIRM_TD:-N}" =~ ^[Yy]$ ]]; then
      info "Teardown cancelled."
      exit 0
    fi
  fi

  info "Deleting Cloud Run service '${SERVICE_NAME}'..."
  gcloud run services delete "${SERVICE_NAME}" --region "${REGION}" --project "${PROJECT_ID}" --quiet 2>/dev/null || warn "Service '${SERVICE_NAME}' already absent."

  info "Deleting Secret '${SECRET_NAME}'..."
  gcloud secrets delete "${SECRET_NAME}" --project "${PROJECT_ID}" --quiet 2>/dev/null || warn "Secret '${SECRET_NAME}' already absent."

  info "Deleting container image package from Artifact Registry..."
  gcloud artifacts docker images delete "${REGION}-docker.pkg.dev/${PROJECT_ID}/cloud-run-source-deploy/${SERVICE_NAME}" --delete-tags --quiet 2>/dev/null || warn "Image package already absent."

  info "Cleaning up '${SERVICE_NAME}' Artifact Registry cleanup rules..."
  gcloud artifacts repositories delete-cleanup-policies cloud-run-source-deploy \
    --project "${PROJECT_ID}" \
    --location "${REGION}" \
    --policy-names="${SERVICE_NAME}-delete-old,${SERVICE_NAME}-keep-latest-2" \
    --quiet >/dev/null 2>&1 || true

  info "Removing project IAM bindings, Custom Role & Service Accounts..."
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${SA_EMAIL}" --role="${RUNTIME_ROLE_FULL}" --condition=None --quiet >/dev/null 2>&1 || true
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${SA_EMAIL}" --role="roles/aiplatform.user" --condition=None --quiet >/dev/null 2>&1 || true
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${BUILD_SA_EMAIL}" --role="roles/run.builder" --condition=None --quiet >/dev/null 2>&1 || true
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${BUILD_SA_EMAIL}" --role="roles/serviceusage.serviceUsageConsumer" --condition=None --quiet >/dev/null 2>&1 || true
  gcloud iam roles delete "${RUNTIME_ROLE_ID}" --project "${PROJECT_ID}" --quiet >/dev/null 2>&1 || true
  gcloud iam service-accounts delete "${SA_EMAIL}" --project "${PROJECT_ID}" --quiet 2>/dev/null || true
  gcloud iam service-accounts delete "${BUILD_SA_EMAIL}" --project "${PROJECT_ID}" --quiet 2>/dev/null || true

  ok "Teardown complete! Zero proxy resources remain."
  info "Optional: If you have no other Cloud Run services in '${REGION}', you can also remove the source staging bucket:"
  echo "  gcloud storage rm -r gs://run-sources-${PROJECT_ID}-${REGION}"
  exit 0
fi

# Optional Shortcut A2: --list-models (inspects active model aliases on Cloud Run)
if [[ "${LIST_MODELS}" == "true" ]]; then
  SVC_JSON="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format=json 2>/dev/null || true)"
  if [[ -z "${SVC_JSON}" ]]; then
    err "Service '${SERVICE_NAME}' is not deployed yet in '${PROJECT_ID}' (${REGION})."
    exit 1
  fi
  printf '%s' "${SVC_JSON}" | python3 -c '
import json, re, sys

defaults = {
    "deepseek-v4.1-flash": "deepseek-ai/deepseek-v4.1-flash-1017-maas",
    "gemini-4-hydrogen": "google/gemini-4-hydrogen",
    "gemini-4-neon": "google/gemini-4-neon",
    "gemini-3.8-flash": "google/gemini-3.8-flash",
}
data = json.load(sys.stdin)
url = data.get("status", {}).get("url", "")
envs = {
    i["name"]: str(i["value"])
    for i in data.get("spec", {}).get("template", {}).get("spec", {}).get("containers", [{}])[0].get("env", [])
    if "name" in i and "value" in i
}
disable_def = envs.get("DISABLE_DEFAULT_ALIASES", "").strip().lower() in {"1", "true", "yes"}
strict = envs.get("STRICT_MODELS", "true").strip().lower() in {"1", "true", "yes"}

def parse_raw(raw: str):
    raw = raw.strip()
    if not raw: return {}
    if raw.startswith("{"): return {str(k).strip(): str(v).strip() for k, v in json.loads(raw).items()}
    out = {}
    for part in re.split(r"[;,\n]+", raw):
        if "=" in part:
            k, v = part.split("=", 1)
            if k.strip() and v.strip(): out[k.strip()] = v.strip()
    return out

merged = {} if disable_def else dict(defaults)
custom = parse_raw(envs.get("MODEL_ALIASES", ""))
merged.update(custom)

mode_str = "ON (only listed models allowed)" if strict else "OFF (any publisher/model ID allowed)"
print(f"Service URL    : {url}/v1")
print(f"Strict Mode    : {mode_str}")
print(f"Active Aliases : ({len(merged)} total)")
for k, v in merged.items():
    tag = "[custom]" if k in custom else "[default]"
    print(f"  {k:<24} -> {v}  {tag}")
'
  exit 0
fi

# Check if Cloud Run service already exists & build merged runtime configuration
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vertex-proxy.XXXXXX")"
TMP_ENV_FILE="${TMP_DIR}/env.yaml"
TMP_EXISTING_JSON="${TMP_DIR}/existing-service.json"

SERVICE_EXISTS=false
if gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format=json > "${TMP_EXISTING_JSON}" 2>/dev/null && [[ -s "${TMP_EXISTING_JSON}" ]]; then
  SERVICE_EXISTS=true
  # Preserve existing Cloud Run timeoutSeconds unless explicitly overridden
  if [[ "${CLOUD_RUN_TIMEOUT_EXPLICIT}" == "false" ]]; then
    EXISTING_CR_TIMEOUT="$(python3 - "${TMP_EXISTING_JSON}" <<'PYEOF'
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
    t = data.get("spec", {}).get("template", {}).get("spec", {}).get("timeoutSeconds")
    if isinstance(t, int) and 1 <= t <= 3600:
        print(t)
except Exception:
    pass
PYEOF
)"
    [[ -n "${EXISTING_CR_TIMEOUT}" ]] && CLOUD_RUN_TIMEOUT="${EXISTING_CR_TIMEOUT}"
  fi
fi

# Build merged env.yaml: start with ALL existing plain-text env vars on Cloud Run (including user-added
# vars like LOG_LEVEL, existing GCP_LOCATION, MODEL_ALIASES, etc.), then apply explicit CLI/.env overrides!
SUMMARY_INFO="$(
  GCP_PROJECT_ID="${PROJECT_ID}" \
  GCP_LOCATION="${GCP_LOCATION}" \
  UPSTREAM_READ_TIMEOUT="${UPSTREAM_READ_TIMEOUT}" \
  DISABLE_DEFAULT_ALIASES="${DISABLE_DEFAULT_ALIASES}" \
  STRICT_MODELS="${STRICT_MODELS}" \
  MAX_REQUEST_BYTES="${MAX_REQUEST_BYTES}" \
  MAX_COMPLETION_N="${MAX_COMPLETION_N}" \
  MODEL_ALIASES="${MODEL_ALIASES}" \
  SET_MODELS_RAW="${SET_MODELS_RAW}" \
  REMOVE_MODELS_RAW="${REMOVE_MODELS_RAW}" \
  LOCATION_EXPLICIT="${LOCATION_EXPLICIT}" \
  ALIASES_EXPLICIT="${ALIASES_EXPLICIT}" \
  READ_TIMEOUT_EXPLICIT="${READ_TIMEOUT_EXPLICIT}" \
  DISABLE_DEFAULTS_EXPLICIT="${DISABLE_DEFAULTS_EXPLICIT}" \
  STRICT_MODELS_EXPLICIT="${STRICT_MODELS_EXPLICIT}" \
  MAX_REQUEST_BYTES_EXPLICIT="${MAX_REQUEST_BYTES_EXPLICIT}" \
  MAX_COMPLETION_N_EXPLICIT="${MAX_COMPLETION_N_EXPLICIT}" \
  CLEAR_ALIASES="${CLEAR_ALIASES}" \
  SERVICE_EXISTS="${SERVICE_EXISTS}" \
  python3 - "${TMP_EXISTING_JSON}" "${TMP_ENV_FILE}" <<'PYEOF'
import json, os, re, sys

existing_path, out_path = sys.argv[1], sys.argv[2]
env_map: dict[str, str] = {}

def parse_aliases(raw: str) -> dict[str, str]:
    raw = raw.strip()
    if not raw:
        return {}
    if raw.startswith("{"):
        parsed = json.loads(raw)
        return {str(k).strip(): str(v).strip() for k, v in parsed.items() if str(k).strip() and str(v).strip()}
    out: dict[str, str] = {}
    for item in re.split(r"[;,\n]+", raw):
        item = item.strip()
        if "=" in item:
            k, v = item.split("=", 1)
            if k.strip() and v.strip():
                out[k.strip()] = v.strip()
    return out

if os.environ.get("SERVICE_EXISTS") == "true":
    try:
        data = json.load(open(existing_path, encoding="utf-8"))
        containers = data.get("spec", {}).get("template", {}).get("spec", {}).get("containers", [])
        if containers:
            for item in containers[0].get("env", []):
                # Keep all plain-text env vars; skip secret-backed valueFrom entries
                if "name" in item and "value" in item:
                    env_map[item["name"]] = str(item["value"])
    except Exception:
        pass

# Ensure mandatory & default keys exist, only overwriting existing values when explicitly requested
env_map["GCP_PROJECT_ID"] = os.environ["GCP_PROJECT_ID"]

if os.environ["LOCATION_EXPLICIT"] == "true" or "GCP_LOCATION" not in env_map:
    env_map["GCP_LOCATION"] = os.environ["GCP_LOCATION"]

if os.environ["READ_TIMEOUT_EXPLICIT"] == "true" or "UPSTREAM_READ_TIMEOUT" not in env_map:
    env_map["UPSTREAM_READ_TIMEOUT"] = str(os.environ["UPSTREAM_READ_TIMEOUT"])

if os.environ["DISABLE_DEFAULTS_EXPLICIT"] == "true" or "DISABLE_DEFAULT_ALIASES" not in env_map:
    env_map["DISABLE_DEFAULT_ALIASES"] = str(os.environ["DISABLE_DEFAULT_ALIASES"])

if os.environ["STRICT_MODELS_EXPLICIT"] == "true" or "STRICT_MODELS" not in env_map:
    env_map["STRICT_MODELS"] = str(os.environ["STRICT_MODELS"])

if os.environ["MAX_REQUEST_BYTES_EXPLICIT"] == "true":
    env_map["MAX_REQUEST_BYTES"] = str(os.environ["MAX_REQUEST_BYTES"])

if os.environ["MAX_COMPLETION_N_EXPLICIT"] == "true":
    env_map["MAX_COMPLETION_N"] = str(os.environ["MAX_COMPLETION_N"])

if os.environ["CLEAR_ALIASES"] == "true":
    env_map.pop("MODEL_ALIASES", None)
    env_map.pop("EXTRA_MODEL_ALIASES", None)
    if os.environ["DISABLE_DEFAULTS_EXPLICIT"] != "true":
        env_map["DISABLE_DEFAULT_ALIASES"] = "false"
elif os.environ["ALIASES_EXPLICIT"] == "true":
    if os.environ.get("MODEL_ALIASES", "").strip():
        env_map["MODEL_ALIASES"] = os.environ["MODEL_ALIASES"].strip()
    else:
        env_map.pop("MODEL_ALIASES", None)

# Apply incremental --set-model / --remove-model updates on top of current custom aliases!
set_raw = os.environ.get("SET_MODELS_RAW", "").strip()
rem_raw = os.environ.get("REMOVE_MODELS_RAW", "").strip()
if set_raw or rem_raw:
    alias_dict = parse_aliases(env_map.get("MODEL_ALIASES", ""))
    for line in set_raw.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            if k.strip() and v.strip():
                alias_dict[k.strip()] = v.strip()
    for line in rem_raw.splitlines():
        alias_dict.pop(line.strip(), None)
    if alias_dict:
        env_map["MODEL_ALIASES"] = ";".join(f"{k}={v}" for k, v in alias_dict.items())
    else:
        env_map.pop("MODEL_ALIASES", None)

with open(out_path, "w", encoding="utf-8") as f:
    for k, v in env_map.items():
        f.write(f"{k}: {json.dumps(str(v))}\n")

print(f"{env_map['GCP_LOCATION']}|{env_map['UPSTREAM_READ_TIMEOUT']}|{env_map['STRICT_MODELS']}|{env_map.get('MODEL_ALIASES', '')}")
PYEOF
)"

EFFECTIVE_LOCATION="${SUMMARY_INFO%%|*}"
REST_INFO="${SUMMARY_INFO#*|}"
EFFECTIVE_READ_TIMEOUT="${REST_INFO%%|*}"
REST_INFO="${REST_INFO#*|}"
EFFECTIVE_STRICT="${REST_INFO%%|*}"
EFFECTIVE_ALIASES="${REST_INFO#*|}"

# Check if billing is enabled (required for Cloud Run & Vertex AI)
BILLING_ENABLED="$(gcloud billing projects describe "${PROJECT_ID}" --format="value(billingEnabled)" 2>/dev/null || echo "UNKNOWN")"
if [[ "${BILLING_ENABLED}" == "False" ]]; then
  err "Billing is NOT enabled on project '${PROJECT_ID}'."
  err "Link your Billing Account (with the \$10 credit) in GCP Console -> Billing first."
  exit 1
fi

# Free Tier region guardrail check
case "${REGION}" in
  us-central1|us-west1|us-east1)
    ok "Region '${REGION}' qualifies for ALL Free Tiers (Cloud Run Tier 1 + US Regional Cloud Storage 5GB + 1GB NA Egress)."
    ;;
  *)
    warn "Region '${REGION}' is outside US Free-Tier Storage/Egress zones (us-central1, us-west1, us-east1)."
    warn "Cloud Run compute is still free if Tier 1, but 'run-sources-*' bucket & egress may deduct a few cents from your \$10 credit."
    ;;
esac

# Auto-enable fast env update when --set-model / --remove-model is used on an already-deployed service!
if [[ ( -n "${SET_MODELS_RAW}" || -n "${REMOVE_MODELS_RAW}" ) && "${SERVICE_EXISTS}" == "true" && "${FORCE_REBUILD}" == "false" ]]; then
  UPDATE_ENV_ONLY=true
fi

# Determine execution mode
FAST_KEY_ROTATE_ONLY=false
if [[ "${ROTATE_KEY}" == "true" && "${SERVICE_EXISTS}" == "true" && "${FORCE_REBUILD}" == "false" && "${UPDATE_ENV_ONLY}" == "false" ]]; then
  FAST_KEY_ROTATE_ONLY=true
fi

MODE_DESC="Full Build & Deploy"
if [[ "${UPDATE_ENV_ONLY}" == "true" ]]; then
  MODE_DESC="Fast Env Update (Zero Cloud Build; preserves unspecified env vars)"
elif [[ "${FAST_KEY_ROTATE_ONLY}" == "true" ]]; then
  MODE_DESC="Fast API Key Rotation (Zero Cloud Build; leaves env vars untouched)"
fi

echo ""
echo "Deployment Summary:"
echo "  Project ID       : ${PROJECT_ID}"
echo "  Cloud Run Region : ${REGION}"
echo "  Vertex Location  : ${EFFECTIVE_LOCATION}"
echo "  Service Name     : ${SERVICE_NAME}"
echo "  Scaling          : min=0 | max=${MAX_INSTANCES} | concurrency=${CONCURRENCY}"
echo "  Strict Models    : ${EFFECTIVE_STRICT}"
echo "  Timeouts         : read=${EFFECTIVE_READ_TIMEOUT}s (chunk/thinking) | request=${CLOUD_RUN_TIMEOUT}s (total)"
echo "  Runtime SA       : ${SA_EMAIL} (${RUNTIME_ROLE_ID})"
echo "  Build SA         : ${BUILD_SA_EMAIL}"
echo "  Secret Name      : ${SECRET_NAME}"
if [[ "${CLEAR_ALIASES}" == "true" ]]; then
  echo "  Custom Aliases   : <clearing to built-in defaults>"
else
  echo "  Custom Aliases   : ${EFFECTIVE_ALIASES:-<built-in defaults>}"
fi
echo "  Mode             : ${MODE_DESC}"
echo ""

if [[ "${SERVICE_EXISTS}" == "true" && "${EFFECTIVE_STRICT}" != "true" && "${STRICT_MODELS_EXPLICIT}" == "false" ]]; then
  warn "Existing Cloud Run service has STRICT_MODELS=${EFFECTIVE_STRICT} (model allowlist is OFF)."
  warn "Pass '--strict-models' to upgrade to the secure allowlist default."
  echo ""
fi

if [[ "${AUTO_YES}" == "false" && -t 0 ]]; then
  read -r -p "Proceed? [Y/n] " CONFIRM
  CONFIRM="${CONFIRM:-Y}"
  if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
    info "Aborted by user."
    exit 0
  fi
fi

# ------------------------------------------------------------------------------
# Fast Path 1: --update-env-only (and optional --rotate-key together, zero rebuild!)
# ------------------------------------------------------------------------------
if [[ "${UPDATE_ENV_ONLY}" == "true" ]]; then
  if [[ "${SERVICE_EXISTS}" == "false" ]]; then
    err "Service '${SERVICE_NAME}' does not exist yet in '${REGION}'. Run full './deploy.sh' first."
    exit 1
  fi
  GENERATED_KEY=""
  UPDATE_EXTRA_ARGS=()
  if [[ "${CLOUD_RUN_TIMEOUT_EXPLICIT}" == "true" ]]; then
    UPDATE_EXTRA_ARGS+=(--timeout "${CLOUD_RUN_TIMEOUT}")
  fi
  if [[ "${ROTATE_KEY}" == "true" ]]; then
    GENERATED_KEY="$(generate_random_key)"
    if ! NEW_SECRET_VER="$(add_secret_version "${GENERATED_KEY}")" || [[ -z "${NEW_SECRET_VER}" ]]; then
      err "Failed to add new secret version to Secret Manager."
      exit 1
    fi
    UPDATE_EXTRA_ARGS+=(--update-secrets "PROXY_API_KEY=${SECRET_NAME}:${NEW_SECRET_VER}")
  fi
  info "Updating environment configuration on '${SERVICE_NAME}' (zero Cloud Build)..."
  gcloud run services update "${SERVICE_NAME}" \
    --project "${PROJECT_ID}" \
    --region "${REGION}" \
    --env-vars-file "${TMP_ENV_FILE}" \
    ${UPDATE_EXTRA_ARGS[@]+"${UPDATE_EXTRA_ARGS[@]}"} \
    --quiet
  [[ "${ROTATE_KEY}" == "true" ]] && prune_old_secret_versions
  SERVICE_URL="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format="value(status.url)")"
  verify_endpoints "${SERVICE_URL}" "${GENERATED_KEY}"
  ok "Updated '${SERVICE_NAME}' in seconds! URL: ${SERVICE_URL}"
  if [[ -n "${GENERATED_KEY}" ]]; then
    if should_print_secret; then
      echo -e "  ${BOLD}New API Key :${NC} ${GENERATED_KEY}"
    else
      echo -e "  ${BOLD}New API Key :${NC} (hidden in non-interactive/--no-print-key mode — run './deploy.sh --project ${PROJECT_ID} --show-key' to view)"
    fi
  fi
  exit 0
fi

# ------------------------------------------------------------------------------
# Fast Path 2: --rotate-key on an already-deployed service (zero rebuild, pins exact version!)
# ------------------------------------------------------------------------------
if [[ "${FAST_KEY_ROTATE_ONLY}" == "true" ]]; then
  GENERATED_KEY="$(generate_random_key)"
  if ! gcloud secrets describe "${SECRET_NAME}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
    printf "%s" "${GENERATED_KEY}" | gcloud secrets create "${SECRET_NAME}" \
      --project "${PROJECT_ID}" \
      --data-file=- \
      --replication-policy="automatic" \
      --quiet
    NEW_SECRET_VER="$(get_latest_secret_version)"
  else
    if ! NEW_SECRET_VER="$(add_secret_version "${GENERATED_KEY}")" || [[ -z "${NEW_SECRET_VER}" ]]; then
      err "Failed to add new secret version to Secret Manager."
      exit 1
    fi
  fi
  gcloud secrets add-iam-policy-binding "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/secretmanager.secretAccessor" \
    --condition=None \
    --quiet >/dev/null
  info "Rolling out new Cloud Run revision pinned to secret version '${NEW_SECRET_VER}' (zero Cloud Build)..."
  gcloud run services update "${SERVICE_NAME}" \
    --project "${PROJECT_ID}" \
    --region "${REGION}" \
    --update-secrets "PROXY_API_KEY=${SECRET_NAME}:${NEW_SECRET_VER}" \
    --quiet
  prune_old_secret_versions
  SERVICE_URL="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format="value(status.url)")"
  verify_endpoints "${SERVICE_URL}" "${GENERATED_KEY}"
  echo ""
  ok "API key rotated to version ${NEW_SECRET_VER} in seconds (all existing env vars left untouched)!"
  echo -e "  ${BOLD}Base URL    :${NC} ${SERVICE_URL}/v1"
  if should_print_secret; then
    echo -e "  ${BOLD}New API Key :${NC} ${GENERATED_KEY}"
  else
    echo -e "  ${BOLD}New API Key :${NC} (hidden in non-interactive/--no-print-key mode — run './deploy.sh --project ${PROJECT_ID} --show-key' to view)"
  fi
  exit 0
fi

# ------------------------------------------------------------------------------
# 3. Enable required GCP APIs (idempotent)
# ------------------------------------------------------------------------------
info "Enabling required GCP APIs (Cloud Run, Cloud Build, Artifact Registry, Secret Manager, Vertex AI, IAM, Resource Manager)..."
gcloud services enable \
  cloudresourcemanager.googleapis.com \
  iam.googleapis.com \
  run.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  secretmanager.googleapis.com \
  aiplatform.googleapis.com \
  --project "${PROJECT_ID}" \
  --quiet
ok "All required APIs are enabled."

# ------------------------------------------------------------------------------
# 4. Create least-privilege Runtime SA & Build SA (solves May 2024+ new project build failures!)
# ------------------------------------------------------------------------------
CREATED_NEW_SA=false

if gcloud iam service-accounts describe "${SA_EMAIL}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
  ok "Runtime Service Account exists: ${SA_EMAIL}"
else
  info "Creating minimal-privilege Runtime Service Account: ${SA_EMAIL}..."
  gcloud iam service-accounts create "${SA_NAME}" \
    --project "${PROJECT_ID}" \
    --display-name="Vertex OpenAI Proxy Runtime SA" \
    --quiet
  CREATED_NEW_SA=true
fi

if gcloud iam service-accounts describe "${BUILD_SA_EMAIL}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
  ok "Build Service Account exists: ${BUILD_SA_EMAIL}"
else
  info "Creating dedicated Cloud Build Service Account: ${BUILD_SA_EMAIL}..."
  gcloud iam service-accounts create "${BUILD_SA_NAME}" \
    --project "${PROJECT_ID}" \
    --display-name="Vertex OpenAI Proxy Build SA" \
    --quiet
  CREATED_NEW_SA=true
fi

if [[ "${CREATED_NEW_SA}" == "true" ]]; then
  info "Waiting 10s for new Service Account creation to propagate..."
  sleep 10
fi

# Check whether BUILD_SA already had serviceUsageConsumer before binding, so we know if IAM propagation wait is needed
HAD_BUILD_SU_ROLE="$(gcloud projects get-iam-policy "${PROJECT_ID}" --flatten="bindings[].members" --filter="bindings.role=roles/serviceusage.serviceUsageConsumer AND bindings.members=serviceAccount:${BUILD_SA_EMAIL}" --format="value(bindings.role)" 2>/dev/null || true)"

info "Ensuring least-privilege custom IAM role '${RUNTIME_ROLE_FULL}' (aiplatform.endpoints.predict only)..."
ROLE_DELETED="$(gcloud iam roles describe "${RUNTIME_ROLE_ID}" --project "${PROJECT_ID}" --format="value(deleted)" 2>/dev/null || echo "NOT_FOUND")"
if [[ "${ROLE_DELETED}" == "NOT_FOUND" ]]; then
  if ! gcloud iam roles create "${RUNTIME_ROLE_ID}" \
    --project "${PROJECT_ID}" \
    --title="Vertex OpenAI Proxy Predictor" \
    --description="Minimal prediction-only role (aiplatform.endpoints.predict) for milk-that-vertex-10 runtime SA" \
    --permissions="aiplatform.endpoints.predict" \
    --stage="GA" \
    --quiet >/dev/null; then
    err "Failed to create custom IAM role '${RUNTIME_ROLE_FULL}' (requires 'iam.roles.create' permission)."
    exit 1
  fi
  ok "Created custom IAM role: ${RUNTIME_ROLE_FULL}"
else
  if [[ "${ROLE_DELETED}" == "True" || "${ROLE_DELETED}" == "true" ]]; then
    info "Restoring previously deleted custom IAM role '${RUNTIME_ROLE_ID}'..."
    gcloud iam roles undelete "${RUNTIME_ROLE_ID}" --project "${PROJECT_ID}" --quiet >/dev/null
  fi
  EXISTING_ROLE_PERMS="$(gcloud iam roles describe "${RUNTIME_ROLE_ID}" --project "${PROJECT_ID}" --format="value(includedPermissions)" 2>/dev/null || true)"
  if [[ -n "${EXISTING_ROLE_PERMS}" && "${EXISTING_ROLE_PERMS}" != "aiplatform.endpoints.predict" ]]; then
    err "Existing custom IAM role '${RUNTIME_ROLE_FULL}' has other permissions (${EXISTING_ROLE_PERMS})."
    err "Refusing to overwrite it — choose an unused RUNTIME_ROLE_ID or inspect the role first."
    exit 1
  fi
  gcloud iam roles update "${RUNTIME_ROLE_ID}" \
    --project "${PROJECT_ID}" \
    --permissions="aiplatform.endpoints.predict" \
    --stage="GA" \
    --quiet >/dev/null
  ok "Verified custom IAM role: ${RUNTIME_ROLE_FULL}"
fi

info "Binding '${RUNTIME_ROLE_FULL}' to runtime SA (${SA_EMAIL})..."
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="${RUNTIME_ROLE_FULL}" \
  --condition=None \
  --quiet >/dev/null

# Drop legacy broad 'roles/aiplatform.user' binding when upgrading from older deployments
HAD_LEGACY_AI_USER="$(gcloud projects get-iam-policy "${PROJECT_ID}" --flatten="bindings[].members" --filter="bindings.role=roles/aiplatform.user AND bindings.members=serviceAccount:${SA_EMAIL}" --format="value(bindings.role)" 2>/dev/null || true)"
if [[ -n "${HAD_LEGACY_AI_USER}" ]]; then
  info "Removing legacy broad 'roles/aiplatform.user' binding from ${SA_EMAIL}..."
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/aiplatform.user" \
    --condition=None \
    --quiet >/dev/null || warn "Could not remove legacy roles/aiplatform.user binding."
fi

info "Binding 'roles/run.builder' & 'roles/serviceusage.serviceUsageConsumer' to build SA (${BUILD_SA_EMAIL})..."
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BUILD_SA_EMAIL}" \
  --role="roles/run.builder" \
  --condition=None \
  --quiet >/dev/null
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BUILD_SA_EMAIL}" \
  --role="roles/serviceusage.serviceUsageConsumer" \
  --condition=None \
  --quiet >/dev/null
ok "Runtime & Build Service Account IAM roles configured."

if [[ -z "${HAD_BUILD_SU_ROLE}" ]]; then
  info "Waiting 20s for new Build SA IAM permissions to propagate to Cloud Build..."
  sleep 20
fi

# ------------------------------------------------------------------------------
# 5. Create or reuse Secret Manager API key (protects 6-version Free Tier cap!)
# ------------------------------------------------------------------------------
GENERATED_KEY=""
SECRET_VERSION=""
if ! gcloud secrets describe "${SECRET_NAME}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
  GENERATED_KEY="$(resolve_initial_api_key)"
  info "Creating new Secret '${SECRET_NAME}' in Secret Manager..."
  printf "%s" "${GENERATED_KEY}" | gcloud secrets create "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --data-file=- \
    --replication-policy="automatic" \
    --quiet
  SECRET_VERSION="$(get_latest_secret_version)"
  ok "Secret '${SECRET_NAME}' created (version ${SECRET_VERSION}; 1 of 6 Free-Tier active versions used)."
elif [[ "${ROTATE_KEY}" == "true" ]]; then
  GENERATED_KEY="$(generate_random_key)"
  if ! SECRET_VERSION="$(add_secret_version "${GENERATED_KEY}")" || [[ -z "${SECRET_VERSION}" ]]; then
    err "Failed to add new secret version to Secret Manager."
    exit 1
  fi
  ok "New API key version ${SECRET_VERSION} staged in Secret Manager."
else
  MOUNTED_VER=""
  if [[ "${SERVICE_EXISTS}" == "true" ]]; then
    MOUNTED_VER="$(get_mounted_secret_version "${TMP_EXISTING_JSON}")"
  fi
  if [[ -n "${MOUNTED_VER}" && "${MOUNTED_VER}" != "latest" ]] && \
     [[ "$(gcloud secrets versions describe "${MOUNTED_VER}" --secret="${SECRET_NAME}" --project="${PROJECT_ID}" --format="value(state)" 2>/dev/null || true)" == "ENABLED" ]]; then
    SECRET_VERSION="${MOUNTED_VER}"
  else
    SECRET_VERSION="$(get_latest_secret_version)"
  fi
  ok "Secret '${SECRET_NAME}' already exists — keeping active version ${SECRET_VERSION} (pass --rotate-key to regenerate)."
fi

info "Granting Secret Manager read access to ${SA_EMAIL}..."
gcloud secrets add-iam-policy-binding "${SECRET_NAME}" \
  --project "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/secretmanager.secretAccessor" \
  --condition=None \
  --quiet >/dev/null

# ------------------------------------------------------------------------------
# 6. Pre-create Artifact Registry repo & merge package-scoped cleanup rules BEFORE build!
# ------------------------------------------------------------------------------
TMP_AR_DESC="${TMP_DIR}/ar-repo.json"
TMP_AR_POLICY="${TMP_DIR}/ar-merged-policy.json"

if ! gcloud artifacts repositories describe cloud-run-source-deploy --location "${REGION}" --project "${PROJECT_ID}" --format=json > "${TMP_AR_DESC}" 2>/dev/null; then
  info "Pre-creating Artifact Registry repository 'cloud-run-source-deploy' (${REGION})..."
  gcloud artifacts repositories create cloud-run-source-deploy \
    --project "${PROJECT_ID}" \
    --repository-format=docker \
    --location "${REGION}" \
    --description="Cloud Run source deployments Docker repository" \
    --quiet
  echo "{}" > "${TMP_AR_DESC}"
fi

# Merge package-scoped rules ('packageNamePrefixes': [SERVICE_NAME]) with any existing policies on
# 'cloud-run-source-deploy' so other Cloud Run services in the same region are never affected!
AR_MERGE_STATUS="$(
  SERVICE_NAME="${SERVICE_NAME}" \
  python3 - "${TMP_AR_DESC}" "${TMP_AR_POLICY}" <<'PYEOF'
import json, os, sys

desc_path, policy_out = sys.argv[1], sys.argv[2]
svc = os.environ["SERVICE_NAME"]
# Only match our own service-prefixed rule names (never overwrite user-created generic rule names!)
our_names = {f"{svc}-delete-old", f"{svc}-keep-latest-2"}

try:
    repo = json.load(open(desc_path, encoding="utf-8"))
except Exception:
    repo = {}

merged = []
existing_map = repo.get("cleanupPolicies") or {}
keep_dry_run = bool(repo.get("cleanupPolicyDryRun")) and any(k not in our_names for k in existing_map)
for name, body in existing_map.items():
    if name in our_names or not isinstance(body, dict):
        continue
    entry = {"name": name}
    raw_action = body.get("action")
    if isinstance(raw_action, str):
        entry["action"] = {"type": "Keep" if raw_action.upper() == "KEEP" else "Delete"}
    elif isinstance(raw_action, dict):
        entry["action"] = raw_action
    if "condition" in body:
        entry["condition"] = body["condition"]
    if "mostRecentVersions" in body:
        entry["mostRecentVersions"] = body["mostRecentVersions"]
    merged.append(entry)

merged.extend([
    {
        "name": f"{svc}-delete-old",
        "action": {"type": "Delete"},
        "condition": {
            "packageNamePrefixes": [svc],
            "tagState": "ANY",
            "olderThan": "86400s",
        },
    },
    {
        "name": f"{svc}-keep-latest-2",
        "action": {"type": "Keep"},
        "mostRecentVersions": {
            "packageNamePrefixes": [svc],
            "keepCount": 2,
        },
    },
])

# Artifact Registry allows max 10 cleanup policies per repository
if len(merged) > 10:
    print("SKIP_LIMIT")
else:
    with open(policy_out, "w", encoding="utf-8") as f:
        json.dump(merged, f, indent=2)
    mode_flag = "DRY_RUN" if keep_dry_run else "ACTIVE"
    print(f"OK:{mode_flag}:{len(merged) - 2}")
PYEOF
)"

if [[ "${AR_MERGE_STATUS}" == "SKIP_LIMIT" ]]; then
  warn "Repository 'cloud-run-source-deploy' already has >=9 custom cleanup policies; skipping policy update to avoid overwriting them."
else
  AR_REST="${AR_MERGE_STATUS#OK:}"
  AR_MODE="${AR_REST%%:*}"
  PRESERVED_COUNT="${AR_REST#*:}"
  info "Applying package-scoped Artifact Registry cleanup policy for '${SERVICE_NAME}' (preserved ${PRESERVED_COUNT} existing rule(s))..."
  if [[ "${AR_MODE}" == "DRY_RUN" ]]; then
    warn "Existing 'cloud-run-source-deploy' has dry-run enabled for other services; preserving '--dry-run' mode."
    gcloud artifacts repositories set-cleanup-policies cloud-run-source-deploy \
      --project "${PROJECT_ID}" \
      --location "${REGION}" \
      --policy "${TMP_AR_POLICY}" \
      --dry-run \
      --quiet >/dev/null 2>&1 || warn "Could not update Artifact Registry cleanup policy."
  else
    if gcloud artifacts repositories set-cleanup-policies cloud-run-source-deploy \
      --project "${PROJECT_ID}" \
      --location "${REGION}" \
      --policy "${TMP_AR_POLICY}" \
      --no-dry-run \
      --quiet >/dev/null 2>&1 || \
       gcloud artifacts repositories set-cleanup-policies cloud-run-source-deploy \
      --project "${PROJECT_ID}" \
      --location "${REGION}" \
      --policy "${TMP_AR_POLICY}" \
      --quiet >/dev/null 2>&1; then
      ok "Artifact Registry cleanup policy active (scoped to '${SERVICE_NAME}', keeps latest 2 images)."
    else
      warn "Could not auto-apply Artifact Registry cleanup policy (check existing rules in 'cloud-run-source-deploy')."
    fi
  fi
fi

# ------------------------------------------------------------------------------
# 7. Deploy lightweight proxy container to Cloud Run (strictly Free Tier flags)
# ------------------------------------------------------------------------------
info "Building & deploying '${SERVICE_NAME}' to Cloud Run (${REGION})..."
DEPLOY_ARGS=(
  "${SERVICE_NAME}"
  --source .
  --project "${PROJECT_ID}"
  --region "${REGION}"
  --service-account "${SA_EMAIL}"
  --build-service-account "projects/${PROJECT_ID}/serviceAccounts/${BUILD_SA_EMAIL}"
  --cpu-throttling
  --memory 256Mi
  --cpu 1
  --concurrency "${CONCURRENCY}"
  --min-instances 0
  --max-instances "${MAX_INSTANCES}"
  --timeout "${CLOUD_RUN_TIMEOUT}"
  --env-vars-file "${TMP_ENV_FILE}"
  --set-secrets "PROXY_API_KEY=${SECRET_NAME}:${SECRET_VERSION}"
  --quiet
)

if ! gcloud run deploy "${DEPLOY_ARGS[@]}" --allow-unauthenticated; then
  if gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" >/dev/null 2>&1; then
    warn "Service deployed, but '--allow-unauthenticated' IAM binding was blocked (likely Organization Policy)."
    APPLY_BYPASS=false
    if [[ "${ALLOW_ORG_BYPASS}" == "true" ]]; then
      APPLY_BYPASS=true
    elif [[ -t 0 && "${AUTO_YES}" == "false" ]]; then
      read -r -p "Disable Cloud Run IAM invoker check ('--no-invoker-iam-check') to allow public HTTPS access? [y/N] " CONFIRM_BYPASS
      [[ "${CONFIRM_BYPASS:-N}" =~ ^[Yy]$ ]] && APPLY_BYPASS=true
    fi
    if [[ "${APPLY_BYPASS}" == "true" ]]; then
      info "Enabling public HTTPS access via '--no-invoker-iam-check' (zero rebuild)..."
      gcloud run services update "${SERVICE_NAME}" \
        --project "${PROJECT_ID}" \
        --region "${REGION}" \
        --no-invoker-iam-check \
        --quiet
    else
      err "Public access was NOT enabled to respect your Organization Policy."
      err "If permitted by your organization, re-run with '--allow-org-bypass'."
      exit 1
    fi
  else
    err "Cloud Run deployment failed. Check the Cloud Build logs link above."
    exit 1
  fi
fi

[[ "${ROTATE_KEY}" == "true" ]] && prune_old_secret_versions

SERVICE_URL="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format="value(status.url)")"
ok "Cloud Run service deployed: ${SERVICE_URL}"

# ------------------------------------------------------------------------------
# 8. End-to-end health + authenticated /v1/models check & summary
# ------------------------------------------------------------------------------
verify_endpoints "${SERVICE_URL}" "${GENERATED_KEY}"

echo ""
echo -e "${GREEN}============================================================${NC}"
echo -e "${BOLD}🎉 Deployment Complete! Ready to Milk That \$10 Credit!${NC}"
echo -e "${GREEN}============================================================${NC}"
echo ""
echo "Configure Cline / Roo Code / Aider / Cursor / OpenCode (OpenAI Compatible):"
echo ""
echo -e "  ${BOLD}Base URL :${NC} ${SERVICE_URL}/v1"
if [[ -n "${GENERATED_KEY}" ]]; then
  if should_print_secret; then
    echo -e "  ${BOLD}API Key  :${NC} ${GENERATED_KEY}"
    echo -e "             ${YELLOW}(Save this key now! Stored safely in Secret Manager '${SECRET_NAME}')${NC}"
  else
    echo -e "  ${BOLD}API Key  :${NC} (hidden in non-interactive/--no-print-key mode — run './deploy.sh --project ${PROJECT_ID} --show-key' to view)"
  fi
else
  echo -e "  ${BOLD}API Key  :${NC} (existing secret reused — run './deploy.sh --project ${PROJECT_ID} --show-key' to view)"
fi
echo -e "  ${BOLD}Model ID :${NC} deepseek-v4.1-flash   (or gemini-4-hydrogen / gemini-4-neon / gemini-3.8-flash)"
echo ""
echo "Quick test command:"
echo "  curl -N \"${SERVICE_URL}/v1/chat/completions\" \\"
echo "    -H \"Authorization: Bearer \${MY_PROXY_KEY:-YOUR_API_KEY}\" \\"
echo "    -H \"Content-Type: application/json\" \\"
echo "    -d '{\"model\":\"gemini-4-hydrogen\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"Say hi in one sentence\"}]}'"
echo ""
echo "Useful day-2 commands (zero Docker rebuild):"
echo "  Add/switch model : ./deploy.sh --project ${PROJECT_ID} --set-model r1=deepseek-ai/deepseek-r1-0528-maas"
echo "  List models      : ./deploy.sh --project ${PROJECT_ID} --list-models"
echo "  Rotate API key   : ./deploy.sh --project ${PROJECT_ID} --rotate-key"
echo "  Full teardown    : ./deploy.sh --project ${PROJECT_ID} --teardown"
echo ""
warn "Billing Reminder: Google may change credit/SKU rules anytime — manually set Budgets & Alerts in GCP Billing (e.g. \$1 / \$5 / \$10)!"
echo ""
