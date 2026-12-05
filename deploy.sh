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

# Track whether MODEL_ALIASES was explicitly provided via env/.env/CLI
ALIASES_EXPLICIT=false
if [[ -n "${MODEL_ALIASES+x}" ]]; then
  ALIASES_EXPLICIT=true
fi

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
    # Validate shell identifier before indirect expansion '${!k:-}'
    [[ "${k}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ -z "${!k+x}" ]]; then
      if [[ "${v}" =~ ^\"(.*)\"$ ]]; then
        v="${BASH_REMATCH[1]}"
      elif [[ "${v}" =~ ^\'(.*)\'$ ]]; then
        v="${BASH_REMATCH[1]}"
      else
        # Strip unquoted inline comments (e.g. FOO=bar # comment)
        v="$(trim_ws "${v%%[[:space:]]#*}")"
      fi
      export "${k}=${v}"
      [[ "${k}" == "MODEL_ALIASES" ]] && ALIASES_EXPLICIT=true
    fi
  done < ".env"
fi

# Configurable defaults (override via env vars or CLI flags)
PROJECT_ID="${PROJECT_ID:-${GCP_PROJECT_ID:-}}"
REGION="${REGION:-us-central1}"
GCP_LOCATION="${GCP_LOCATION:-global}"
SERVICE_NAME="${SERVICE_NAME:-vertex-openai-proxy}"
SA_NAME="${SA_NAME:-vertex-proxy-sa}"
BUILD_SA_NAME="${BUILD_SA_NAME:-vertex-proxy-build-sa}"
SECRET_NAME="${SECRET_NAME:-vertex-proxy-key}"
MAX_INSTANCES="${MAX_INSTANCES:-3}"
UPSTREAM_READ_TIMEOUT="${UPSTREAM_READ_TIMEOUT:-600}"
MODEL_ALIASES="${MODEL_ALIASES:-}"
DISABLE_DEFAULT_ALIASES="${DISABLE_DEFAULT_ALIASES:-false}"

ROTATE_KEY=false
FORCE_REBUILD=false
UPDATE_ENV_ONLY=false
CLEAR_ALIASES=false
TEARDOWN=false
AUTO_YES=false
SHOW_EXISTING_KEY=false

usage() {
  cat <<EOF
Usage: ./deploy.sh [OPTIONS]

Options:
  -p, --project ID          GCP Project ID (auto-detected from gcloud if omitted)
  -r, --region REGION       Cloud Run region (default: us-central1 for 100% Free Tier)
  -l, --location LOC        Default Vertex AI endpoint location (default: global)
  -s, --service NAME        Cloud Run service name (default: vertex-openai-proxy)
  -a, --aliases STR         Custom model aliases, e.g. "ds=deepseek-ai/...;claude=anthropic/...@us-east5"
      --clear-aliases       Clear custom MODEL_ALIASES and revert to built-in defaults
      --update-env-only     Fast-update env vars / MODEL_ALIASES without rebuilding image
      --rotate-key          Generate a new API key (fast 3s update if deployed; destroys old versions)
      --rebuild             Force full Docker rebuild when combined with --rotate-key
      --show-key            Read and print existing API key from Secret Manager
      --teardown            Delete all proxy resources (Cloud Run, Secret, Image, SAs) cleanly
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
    -l|--location)        require_arg "$@"; GCP_LOCATION="$2"; shift 2 ;;
    -s|--service)         require_arg "$@"; SERVICE_NAME="$2"; shift 2 ;;
    -a|--aliases)         require_arg "$@"; MODEL_ALIASES="$2"; ALIASES_EXPLICIT=true; shift 2 ;;
    --clear-aliases)      MODEL_ALIASES=""; ALIASES_EXPLICIT=true; CLEAR_ALIASES=true; shift ;;
    --update-env-only)    UPDATE_ENV_ONLY=true; shift ;;
    --rotate-key)         ROTATE_KEY=true; shift ;;
    --rebuild)            FORCE_REBUILD=true; shift ;;
    --show-key)           SHOW_EXISTING_KEY=true; shift ;;
    --teardown)           TEARDOWN=true; shift ;;
    -y|--yes)             AUTO_YES=true; shift ;;
    -h|--help)            usage; exit 0 ;;
    *) err "Unknown option: $1"; usage; exit 1 ;;
  esac
done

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

# ------------------------------------------------------------------------------
# 2. Resolve & verify GCP Project ID (process-scoped; never mutates global gcloud config!)
# ------------------------------------------------------------------------------
if [[ -z "${PROJECT_ID}" ]]; then
  DETECTED_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
  [[ "${DETECTED_PROJECT}" == "(unset)" ]] && DETECTED_PROJECT=""
  PROJECT_ID="${DETECTED_PROJECT:-${DEVSHELL_PROJECT_ID:-}}"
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

# ------------------------------------------------------------------------------
# Optional Shortcut A: --show-key
# ------------------------------------------------------------------------------
if [[ "${SHOW_EXISTING_KEY}" == "true" && "${UPDATE_ENV_ONLY}" == "false" && "${ROTATE_KEY}" == "false" && "${TEARDOWN}" == "false" ]]; then
  EXISTING_KEY="$(gcloud secrets versions access latest --secret="${SECRET_NAME}" --project="${PROJECT_ID}" 2>/dev/null || true)"
  if [[ -n "${EXISTING_KEY}" ]]; then
    echo -e "${BOLD}Current Proxy API Key (${SECRET_NAME}):${NC} ${EXISTING_KEY}"
    exit 0
  else
    err "Secret '${SECRET_NAME}' not found or inaccessible in project '${PROJECT_ID}'."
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

  info "Removing project IAM bindings & Service Accounts..."
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${SA_EMAIL}" --role="roles/aiplatform.user" --condition=None --quiet >/dev/null 2>&1 || true
  gcloud projects remove-iam-policy-binding "${PROJECT_ID}" --member="serviceAccount:${BUILD_SA_EMAIL}" --role="roles/run.builder" --condition=None --quiet >/dev/null 2>&1 || true
  gcloud iam service-accounts delete "${SA_EMAIL}" --project "${PROJECT_ID}" --quiet 2>/dev/null || true
  gcloud iam service-accounts delete "${BUILD_SA_EMAIL}" --project "${PROJECT_ID}" --quiet 2>/dev/null || true

  ok "Teardown complete! Zero proxy resources remain."
  info "Optional: If you have no other Cloud Run services in '${REGION}', you can also remove the source staging bucket:"
  echo "  gcloud storage rm -r gs://run-sources-${PROJECT_ID}-${REGION}"
  exit 0
fi

# ------------------------------------------------------------------------------
# Helper functions: secret generation, rotation, env file creation, verification
# ------------------------------------------------------------------------------
generate_random_key() {
  if command -v openssl >/dev/null 2>&1; then
    echo "sk-vertex-$(openssl rand -hex 24)"
  else
    python3 -c 'import secrets; print("sk-vertex-" + secrets.token_hex(24))'
  fi
}

rotate_secret_versions() {
  local new_key="$1"
  info "Adding new API key version to Secret Manager ('${SECRET_NAME}')..."
  printf "%s" "${new_key}" | gcloud secrets versions add "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --data-file=- \
    --quiet
  # Destroy older active versions beyond the latest 2 so user never hits >6 versions ($0.06/mo)
  local old_versions
  old_versions="$(gcloud secrets versions list "${SECRET_NAME}" --project "${PROJECT_ID}" --filter="state!=DESTROYED" --sort-by="~createTime" --format="value(name)" | tail -n +3 || true)"
  for ver in ${old_versions}; do
    info "Destroying old secret version ${ver} to stay strictly inside 6-version Free Tier..."
    gcloud secrets versions destroy "${ver}" --secret="${SECRET_NAME}" --project "${PROJECT_ID}" --quiet >/dev/null || true
  done
}

verify_endpoints() {
  local url="$1"
  local api_key="${2:-}"
  if ! command -v curl >/dev/null 2>&1; then
    return 0
  fi
  if curl -fsS "${url}/healthz" >/dev/null 2>&1; then
    ok "Health check passed (${url}/healthz -> 200 OK)."
  else
    warn "Health check '${url}/healthz' did not return 200 yet."
  fi
  if [[ -z "${api_key}" ]]; then
    api_key="$(gcloud secrets versions access latest --secret="${SECRET_NAME}" --project="${PROJECT_ID}" 2>/dev/null || true)"
  fi
  if [[ -n "${api_key}" ]]; then
    if curl -fsS -H "Authorization: Bearer ${api_key}" "${url}/v1/models" >/dev/null 2>&1; then
      ok "Authenticated check passed (${url}/v1/models -> 200 OK)."
    else
      warn "'${url}/v1/models' check failed — verify Secret Manager key or service logs."
    fi
  fi
}

# Check if Cloud Run service already exists & preserve existing MODEL_ALIASES if not overridden
SERVICE_EXISTS=false
EXISTING_SERVICE_JSON="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format=json 2>/dev/null || true)"
if [[ -n "${EXISTING_SERVICE_JSON}" ]]; then
  SERVICE_EXISTS=true
  if [[ "${ALIASES_EXPLICIT}" == "false" ]]; then
    PRESERVED_ALIASES="$(printf '%s' "${EXISTING_SERVICE_JSON}" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    envs = data["spec"]["template"]["spec"]["containers"][0].get("env", [])
    for item in envs:
        if item.get("name") == "MODEL_ALIASES" and "value" in item:
            print(item["value"], end="")
            break
except Exception:
    pass
')"
    if [[ -n "${PRESERVED_ALIASES}" ]]; then
      MODEL_ALIASES="${PRESERVED_ALIASES}"
      info "Preserving existing Cloud Run MODEL_ALIASES (pass -a to change or --clear-aliases to reset)."
    fi
  fi
fi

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

# Determine execution mode
FAST_KEY_ROTATE_ONLY=false
if [[ "${ROTATE_KEY}" == "true" && "${SERVICE_EXISTS}" == "true" && "${FORCE_REBUILD}" == "false" && "${UPDATE_ENV_ONLY}" == "false" ]]; then
  FAST_KEY_ROTATE_ONLY=true
fi

MODE_DESC="Full Build & Deploy"
if [[ "${UPDATE_ENV_ONLY}" == "true" ]]; then
  MODE_DESC="Fast Env Update (Zero Cloud Build)"
elif [[ "${FAST_KEY_ROTATE_ONLY}" == "true" ]]; then
  MODE_DESC="Fast API Key Rotation (Zero Cloud Build)"
fi

echo ""
echo "Deployment Summary:"
echo "  Project ID       : ${PROJECT_ID}"
echo "  Cloud Run Region : ${REGION}"
echo "  Vertex Location  : ${GCP_LOCATION}"
echo "  Service Name     : ${SERVICE_NAME}"
echo "  Runtime SA       : ${SA_EMAIL}"
echo "  Build SA         : ${BUILD_SA_EMAIL}"
echo "  Secret Name      : ${SECRET_NAME}"
if [[ "${CLEAR_ALIASES}" == "true" ]]; then
  echo "  Custom Aliases   : <clearing to built-in defaults>"
else
  echo "  Custom Aliases   : ${MODEL_ALIASES:-<built-in defaults>}"
fi
echo "  Mode             : ${MODE_DESC}"
echo ""

if [[ "${AUTO_YES}" == "false" && -t 0 ]]; then
  read -r -p "Proceed? [Y/n] " CONFIRM
  CONFIRM="${CONFIRM:-Y}"
  if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
    info "Aborted by user."
    exit 0
  fi
fi

# Generate temporary YAML file inside portable mktemp -d directory
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vertex-proxy.XXXXXX")"
TMP_ENV_FILE="${TMP_DIR}/env.yaml"
GCP_PROJECT_ID="${PROJECT_ID}" \
GCP_LOCATION="${GCP_LOCATION}" \
UPSTREAM_READ_TIMEOUT="${UPSTREAM_READ_TIMEOUT}" \
DISABLE_DEFAULT_ALIASES="${DISABLE_DEFAULT_ALIASES}" \
MODEL_ALIASES="${MODEL_ALIASES}" \
python3 - "${TMP_ENV_FILE}" <<'PYEOF'
import json, os, sys

env_map = {
    "GCP_PROJECT_ID": os.environ["GCP_PROJECT_ID"],
    "GCP_LOCATION": os.environ["GCP_LOCATION"],
    "UPSTREAM_READ_TIMEOUT": str(os.environ["UPSTREAM_READ_TIMEOUT"]),
    "DISABLE_DEFAULT_ALIASES": str(os.environ["DISABLE_DEFAULT_ALIASES"]),
}
if os.environ.get("MODEL_ALIASES", "").strip():
    env_map["MODEL_ALIASES"] = os.environ["MODEL_ALIASES"].strip()

with open(sys.argv[1], "w", encoding="utf-8") as f:
    for k, v in env_map.items():
        f.write(f"{k}: {json.dumps(str(v))}\n")
PYEOF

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
  if [[ "${ROTATE_KEY}" == "true" ]]; then
    GENERATED_KEY="$(generate_random_key)"
    rotate_secret_versions "${GENERATED_KEY}"
    UPDATE_EXTRA_ARGS+=(--update-secrets "PROXY_API_KEY=${SECRET_NAME}:latest")
  fi
  info "Updating environment configuration on '${SERVICE_NAME}' (zero Cloud Build)..."
  gcloud run services update "${SERVICE_NAME}" \
    --project "${PROJECT_ID}" \
    --region "${REGION}" \
    --env-vars-file "${TMP_ENV_FILE}" \
    "${UPDATE_EXTRA_ARGS[@]}" \
    --quiet
  SERVICE_URL="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format="value(status.url)")"
  verify_endpoints "${SERVICE_URL}" "${GENERATED_KEY}"
  ok "Updated '${SERVICE_NAME}' in seconds! URL: ${SERVICE_URL}"
  [[ -n "${GENERATED_KEY}" ]] && echo -e "  ${BOLD}New API Key :${NC} ${GENERATED_KEY}"
  exit 0
fi

# ------------------------------------------------------------------------------
# Fast Path 2: --rotate-key on an already-deployed service (zero rebuild!)
# ------------------------------------------------------------------------------
if [[ "${FAST_KEY_ROTATE_ONLY}" == "true" ]]; then
  GENERATED_KEY="$(generate_random_key)"
  if ! gcloud secrets describe "${SECRET_NAME}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
    printf "%s" "${GENERATED_KEY}" | gcloud secrets create "${SECRET_NAME}" \
      --project "${PROJECT_ID}" \
      --data-file=- \
      --replication-policy="automatic" \
      --quiet
  else
    rotate_secret_versions "${GENERATED_KEY}"
  fi
  gcloud secrets add-iam-policy-binding "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/secretmanager.secretAccessor" \
    --condition=None \
    --quiet >/dev/null
  info "Refreshing Cloud Run revision to load new secret version immediately (zero Cloud Build)..."
  gcloud run services update "${SERVICE_NAME}" \
    --project "${PROJECT_ID}" \
    --region "${REGION}" \
    --env-vars-file "${TMP_ENV_FILE}" \
    --update-secrets "PROXY_API_KEY=${SECRET_NAME}:latest" \
    --quiet
  SERVICE_URL="$(gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" --format="value(status.url)")"
  verify_endpoints "${SERVICE_URL}" "${GENERATED_KEY}"
  echo ""
  ok "API key rotated in seconds (pass '--rebuild' if you also changed source code)!"
  echo -e "  ${BOLD}Base URL    :${NC} ${SERVICE_URL}/v1"
  echo -e "  ${BOLD}New API Key :${NC} ${GENERATED_KEY}"
  exit 0
fi

# ------------------------------------------------------------------------------
# 3. Enable required GCP APIs (idempotent)
# ------------------------------------------------------------------------------
info "Enabling required GCP APIs (Cloud Run, Cloud Build, Artifact Registry, Secret Manager, Vertex AI, Resource Manager)..."
gcloud services enable \
  cloudresourcemanager.googleapis.com \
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
  info "Waiting 10s for IAM Service Account propagation..."
  sleep 10
fi

info "Binding 'roles/aiplatform.user' to runtime SA (${SA_EMAIL})..."
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/aiplatform.user" \
  --condition=None \
  --quiet >/dev/null

info "Binding 'roles/run.builder' to build SA (${BUILD_SA_EMAIL})..."
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${BUILD_SA_EMAIL}" \
  --role="roles/run.builder" \
  --condition=None \
  --quiet >/dev/null
ok "Runtime & Build Service Account IAM roles configured."

# ------------------------------------------------------------------------------
# 5. Create or reuse Secret Manager API key (protects 6-version Free Tier cap!)
# ------------------------------------------------------------------------------
GENERATED_KEY=""
if ! gcloud secrets describe "${SECRET_NAME}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
  GENERATED_KEY="${PROXY_API_KEY:-$(generate_random_key)}"
  info "Creating new Secret '${SECRET_NAME}' in Secret Manager..."
  printf "%s" "${GENERATED_KEY}" | gcloud secrets create "${SECRET_NAME}" \
    --project "${PROJECT_ID}" \
    --data-file=- \
    --replication-policy="automatic" \
    --quiet
  ok "Secret '${SECRET_NAME}' created (1 of 6 Free-Tier active versions used)."
elif [[ "${ROTATE_KEY}" == "true" ]]; then
  GENERATED_KEY="$(generate_random_key)"
  rotate_secret_versions "${GENERATED_KEY}"
  ok "API key rotated and old versions cleaned up."
else
  ok "Secret '${SECRET_NAME}' already exists — reusing latest version (pass --rotate-key to regenerate)."
fi

info "Granting Secret Manager read access to ${SA_EMAIL}..."
gcloud secrets add-iam-policy-binding "${SECRET_NAME}" \
  --project "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/secretmanager.secretAccessor" \
  --condition=None \
  --quiet >/dev/null

# ------------------------------------------------------------------------------
# 6. Pre-create Artifact Registry repo & apply 2-image cleanup policy BEFORE build!
# ------------------------------------------------------------------------------
if ! gcloud artifacts repositories describe cloud-run-source-deploy --location "${REGION}" --project "${PROJECT_ID}" >/dev/null 2>&1; then
  info "Pre-creating Artifact Registry repository 'cloud-run-source-deploy' (${REGION})..."
  gcloud artifacts repositories create cloud-run-source-deploy \
    --project "${PROJECT_ID}" \
    --repository-format=docker \
    --location "${REGION}" \
    --description="Cloud Run source deployments Docker repository" \
    --quiet
fi

info "Applying Artifact Registry cleanup policy (keep latest 2 images, auto-delete older)..."
gcloud artifacts repositories set-cleanup-policies cloud-run-source-deploy \
  --project "${PROJECT_ID}" \
  --location "${REGION}" \
  --policy "${SCRIPT_DIR}/ar-cleanup-policy.json" \
  --quiet >/dev/null
ok "Artifact Registry cleanup policy active (protects 0.5 GB Free Tier before build starts)."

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
  --concurrency 40
  --min-instances 0
  --max-instances "${MAX_INSTANCES}"
  --timeout "${UPSTREAM_READ_TIMEOUT}"
  --env-vars-file "${TMP_ENV_FILE}"
  --set-secrets "PROXY_API_KEY=${SECRET_NAME}:latest"
  --quiet
)

if ! gcloud run deploy "${DEPLOY_ARGS[@]}" --allow-unauthenticated; then
  if gcloud run services describe "${SERVICE_NAME}" --project "${PROJECT_ID}" --region "${REGION}" >/dev/null 2>&1; then
    warn "Service deployed, but '--allow-unauthenticated' IAM binding was blocked (likely Org Policy)."
    info "Enabling public HTTPS access via '--no-invoker-iam-check' (zero rebuild)..."
    gcloud run services update "${SERVICE_NAME}" \
      --project "${PROJECT_ID}" \
      --region "${REGION}" \
      --no-invoker-iam-check \
      --quiet
  else
    err "Cloud Run deployment failed. Check the Cloud Build logs link above."
    exit 1
  fi
fi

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
  echo -e "  ${BOLD}API Key  :${NC} ${GENERATED_KEY}"
  echo -e "             ${YELLOW}(Save this key now! Stored safely in Secret Manager '${SECRET_NAME}')${NC}"
else
  echo -e "  ${BOLD}API Key  :${NC} (existing secret reused — run './deploy.sh --project ${PROJECT_ID} --show-key' to view)"
fi
echo -e "  ${BOLD}Model ID :${NC} gemini-3.8-flash   (or deepseek-v4.1-flash / gemini-2.5-flash / gemini-3.1-pro)"
echo ""
echo "Quick test command:"
echo "  curl -N \"${SERVICE_URL}/v1/chat/completions\" \\"
echo "    -H \"Authorization: Bearer \${MY_PROXY_KEY:-YOUR_API_KEY}\" \\"
echo "    -H \"Content-Type: application/json\" \\"
echo "    -d '{\"model\":\"gemini-3.8-flash\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"Say hi in one sentence\"}]}'"
echo ""
echo "Useful day-2 commands (zero Docker rebuild):"
echo "  Update aliases : ./deploy.sh --project ${PROJECT_ID} --region ${REGION} --update-env-only --aliases \"fast=google/gemini-2.5-flash\""
echo "  Rotate API key : ./deploy.sh --project ${PROJECT_ID} --region ${REGION} --rotate-key"
echo "  Full teardown  : ./deploy.sh --project ${PROJECT_ID} --region ${REGION} --teardown"
echo ""
