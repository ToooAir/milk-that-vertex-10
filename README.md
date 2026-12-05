# 🐄💸 milk-that-vertex-10

**[English](./README.md) | [繁體中文](./README.zh-TW.md)**

> **Squeeze every last drop of your monthly $10 Google Cloud / Vertex AI credit — with $0.00 infrastructure overhead, zero local Service Account JSON keys, and one static API key for every Coding Agent.**

[![Run on Google Cloud](https://deploy.cloud.run/button.svg)](https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10)

---

## Why Does This Exist?

Got that sweet **$10/month Google Developer Program credit** (or $300 trial credit) sitting in your GCP Billing Account, and want to burn it inside **Cline, Roo Code, Aider, Cursor, or OpenCode**?

Vertex AI already provides a native **OpenAI-compatible Chat Completions endpoint**, *except*:
1. It demands short-lived **GCP IAM OAuth 2.0 tokens** that expire every hour (no static `sk-...` API key).
2. Downloading a Service Account JSON key to your laptop is a security nightmare.
3. Its native OpenAI endpoint returns `404` on `GET /v1/models` (breaking Coding Agent connection checks) and throws `400 Malformed publisher model` if you forget the `publisher/` prefix.

**`milk-that-vertex-10`** puts a single-file (~150 MB image, 256 MiB RAM, ~1–2s cold start) **FastAPI + `httpx` transparent streaming proxy** on **Cloud Run's Always Free Tier** — preserving 100% of native payload fields (`reasoning_content`, etc.) with zero database dependencies:

```text
[Any Coding Agent]                 [Cloud Run (Always Free)]              [Vertex AI Global]
Cline / Roo / Aider  ──(Static Key)──> FastAPI Micro-Proxy ──(IAM Metadata)──> DeepSeek V4.1 Flash
Cursor / OpenCode    <──(SSE Stream)── (Zero Local Keys!)  <──(OpenAI JSON)─── Gemini 4 Hydrogen / Neon
```

---

## Verified GCP Always Free Tier Breakdown (Zero Infra Cost)

> [!IMPORTANT]
> **GCP Always Free limits apply per Cloud Billing Account (shared across all projects linked to it)**, not per individual project. Keep the rules below in mind so **100% of your $10 credit goes purely to LLM tokens**:

| GCP Service | Always Free Monthly Allowance | How `milk-that-vertex-10` Stays at $0.00 |
| :--- | :--- | :--- |
| **Cloud Run** | **180,000 vCPU-sec**, **360,000 GiB-sec**, **2M requests** *(Request-based billing)* | Explicitly passes `--cpu-throttling` + `--min-instances=0` + `256Mi` RAM, and uses `exec uvicorn` (PID 1) so scale-down exits immediately without burning 10s shutdown billing. |
| **Network Egress** | **1 GiB/month** outbound from **North America** *(excl. China/Australia)* | Defaults to `us-central1` (Tier 1 compute + NA free egress). |
| **Cloud Storage** | **5 GB-months** Standard Storage in **`us-central1`, `us-west1`, `us-east1` ONLY** | `gcloud run deploy --source .` creates a `run-sources-*` bucket in your chosen region — sticking to `us-central1` keeps this bucket 100% free! |
| **Artifact Registry** | **0.5 GB** total storage *(Container Scanning must stay disabled)* | ~150 MB image + `deploy.sh` automatically enforces a package-scoped cleanup rule retaining only the **latest 2 versions**. |
| **Secret Manager** | **6 active versions** (`Enabled` + `Disabled`), **10,000 read ops** | Uses 1 secret (`vertex-proxy-key`). Cloud Run reads it only on cold start; `--rotate-key` pins the new version and auto-destroys versions older than the latest 2 *(note: revisions >2 rotations old cannot be rolled back to once their key version is destroyed)*. |
| **Cloud Build** | **2,500 build-minutes/month** (`e2-standard-2` default pool) | Each build takes < 1 minute. Updating aliases via `--update-env-only` uses **0 build minutes**. |
| **Cloud Logging** | **50 GiB/month** (`_Default` bucket, 30-day retention) | Minimal structured startup/request logs. |

---

## Quick Start: One-Click Deployment (`deploy.sh`)

`deploy.sh` automatically checks your `gcloud` environment (Cloud Shell vs. local terminal), verifies authentication & billing status, creates a **least-privilege Custom IAM Role (`aiplatform.endpoints.predict` only)** and dedicated Service Accounts isolated from the default Compute Engine Editor SA, manages Secret Manager keys idempotently (auto-hiding plaintext keys in non-interactive/CI runs), uploads only the 3 container build files via `.gcloudignore`, deploys Cloud Run with strict Free Tier & security defaults (`STRICT_MODELS=true`, `max-instances=1`, `concurrency=20`, public Swagger disabled, `--require-hashes` dependencies), and merges package-scoped Artifact Registry cleanup rules.

### Option A: Zero-Install via Google Cloud Shell (Recommended)

Open [**Google Cloud Shell**](https://shell.cloud.google.com/) in the top-right corner of GCP Console (`gcloud` and `openssl` are pre-installed) and run:

```bash
git clone https://github.com/ToooAir/milk-that-vertex-10.git
cd milk-that-vertex-10
./deploy.sh
```

### Option B: Local Terminal (`macOS` / `Linux`)

Make sure [Google Cloud CLI](https://cloud.google.com/sdk/docs/install) is installed (`brew install --cask google-cloud-sdk` on macOS):

```bash
gcloud auth login
./deploy.sh --project YOUR_GCP_PROJECT_ID
```

Common day-2 operations:
```bash
./deploy.sh --show-key                                             # Print current API key from Secret Manager
./deploy.sh --list-models                                          # List all active model aliases on Cloud Run
./deploy.sh --set-model r1=deepseek-ai/deepseek-r1-0528-maas       # Add/update one model alias in 3s (zero rebuild)
./deploy.sh --remove-model r1                                      # Remove a custom model alias in 3s
./deploy.sh --rotate-key                                           # Fast 3s key rotation (auto-destroys old versions)
./deploy.sh --no-strict-models --update-env-only                   # Allow arbitrary Vertex publisher/model IDs (opt-out of allowlist)
./deploy.sh --teardown                                             # Cleanly delete Cloud Run, Secret, Image, SAs, Custom Role & AR rules
```

---

## How to Switch or Add Any Vertex AI Model

When Google or partner publishers release new models (or retire old snapshots), you **never** need to edit `main.py` or rebuild the Docker image.

### Step 1: Find the Exact `publisher/model-id` in Model Garden
1. Open [**GCP Console → Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden).
2. Click the model card you want to use (for partner MaaS models like DeepSeek / Qwen / Llama, click **Enable** once to accept terms).
3. Copy its `publisher/model-id` from the Model ID header or OpenAI SDK snippet (e.g., `deepseek-ai/deepseek-r1-0528-maas` or `qwen/qwen3-coder-480b-a35b-instruct-maas`).

### Step 2: Use It Immediately (2 Ways)

- **Method A — Register or Update a Short Alias in 3 Seconds (`--set-model`, Recommended)**:
  By default (`STRICT_MODELS=true`), only allowlisted models (the 4 built-in defaults + your custom aliases) are permitted — preventing accidental calls to expensive or non-credit-eligible models. Adding a new model takes 3 seconds with zero Docker rebuild and makes it appear in GUI dropdowns via `GET /v1/models`:
  ```bash
  # Add a new short alias (or override a built-in default when a newer version ships!)
  ./deploy.sh --project YOUR_GCP_PROJECT_ID --set-model coder=qwen/qwen3-coder-480b-a35b-instruct-maas

  # Inspect all active aliases on Cloud Run
  ./deploy.sh --project YOUR_GCP_PROJECT_ID --list-models

  # Remove a custom alias anytime
  ./deploy.sh --project YOUR_GCP_PROJECT_ID --remove-model coder
  ```

- **Method B — Open Passthrough Mode (`--no-strict-models`)**:
  If you prefer pasting any arbitrary `publisher/model-id` straight into your Coding Agent without registering aliases first, opt out of the allowlist once:
  ```bash
  ./deploy.sh --project YOUR_GCP_PROJECT_ID --no-strict-models --update-env-only
  ```

### Built-in Default Aliases & $10 Monthly Credit Purchasing Power

*(Estimated total volume assumes a typical Coding Agent ~5:1 input-to-output ratio without caching; context cache hits stretch your $10 by 2–3x+)*

| Short Alias | Vertex AI Model ID | Global Price (Input / Output per 1M) | ~$10 Token Budget | Best Use Case |
| :--- | :--- | :--- | :--- | :--- |
| `deepseek-v4.1-flash` | `deepseek-ai/deepseek-v4.1-flash-1017-maas` | ~$0.15–$0.30 / $0.60–$1.20 | **~25M – 45M tokens** | Daily high-volume coding & edits |
| `gemini-4-hydrogen` | `google/gemini-4-hydrogen` | **$1.50 / $7.50** *(Cache: $0.075)* | **~3.75M** *(10M+ w/ cache)* | Fast 1M-context flagship agent workhorse |
| `gemini-4-neon` | `google/gemini-4-neon` | **$3.00 / $15.00** *(Cache: $0.15)* | **~1.85M** *(5M+ w/ cache)* | Multi-file architecture & hard debugging |
| `gemini-3.8-flash` | `google/gemini-3.8-flash` | **$0.75 / $3.75** *(promo until 2026-12-31; $1.50/$7.50 after)* | **~7.5M** *(~3.75M in 2027)* | Half-price promo window (switch to `gemini-4-hydrogen` once promo ends) |

> [!TIP]
> **Need another model later?** Model lineups evolve constantly (e.g., `qwen/qwen3-coder-480b-a35b-instruct-maas`, `moonshotai/kimi-k2-thinking-maas`, or future Gemini / DeepSeek releases). Whenever you need a different model, simply look up its `publisher/model-id` in Vertex AI Model Garden and either paste it directly into your Agent or bind it in 3 seconds with `./deploy.sh --set-model <alias>=<publisher/model-id>`!

### Bulk Configuration via `MODEL_ALIASES` (Advanced)

You can also pass multiple aliases at once via `-a` / `MODEL_ALIASES` in semicolon/comma `alias=publisher/model` format (`"ds=deepseek-ai/...;fast=google/..."`) or JSON (`'{"ds":"deepseek-ai/..."}'`). Set `DISABLE_DEFAULT_ALIASES=true` if you want `/v1/models` to expose **only** your custom aliases, or `--clear-aliases --update-env-only` to reset back to built-in defaults.

---

## Connecting Your Coding Agent

Once deployed, configure **Cline / Roo Code / Aider / Cursor / OpenCode** under **OpenAI Compatible**:

- **Base URL**: `https://vertex-openai-proxy-xxxxxx.a.run.app/v1`
- **API Key**: `sk-vertex-...` *(printed at the end of `./deploy.sh`, or retrieve anytime via `./deploy.sh --show-key`)*
- **Model ID**: `deepseek-v4.1-flash` or `gemini-4-hydrogen` (or `gemini-4-neon`)

### Verify with `curl`

```bash
export PROXY_URL="https://your-service-url.a.run.app"
export MY_PROXY_KEY="sk-vertex-your-key"

# 1. Check /v1/models endpoint
curl -s "${PROXY_URL}/v1/models" \
  -H "Authorization: Bearer ${MY_PROXY_KEY}" | python3 -m json.tool

# 2. Test SSE streaming chat completion
curl -N "${PROXY_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${MY_PROXY_KEY}" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "gemini-4-hydrogen",
    "stream": true,
    "messages": [{"role": "user", "content": "Introduce Cloud Run in one sentence."}]
  }'
```

---

## Billing & Spend Guardrails

### Model Garden Credit Eligibility (Pay-as-you-go MaaS ✅ vs. 3P Marketplace ❌)

Google Developer Program $10 credits apply to `CLOUD` and `GEO` first-party Google Cloud services (including Vertex AI):

- **Covered (1P Pay-as-you-go MaaS & Self-Hosted) ✅**: Token-billed **Pay-as-you-go MaaS** models invoked via Vertex AI API (including **DeepSeek**, Llama, Claude, and Google's own Gemini models) are billed directly as Google Cloud infrastructure usage and **are covered by your $10 credit**. *(Remember to click **Enable** once in Model Garden for partner MaaS models.)*
- **Excluded (3P Cloud Marketplace) ❌**: Models or SaaS offerings that require subscribing to an external vendor license/contract through **Google Cloud Marketplace** are billed as third-party charges and cannot use promotional credits.

### Recommended Manual Protections

`deploy.sh` intentionally never mutates your Billing Account or Quotas. Configure these two guardrails manually in GCP Console:

1. **Dual Billing Budgets (Billing -> Budgets & alerts)**:
   - **Credit Tracker (gross spend / exclude credits)**: set to **$10** (50% / 80% / 100% alerts) to track remaining monthly credit.
   - **Credit-Card Tripwire (net spend / include credits)**: set to **$1** (50% / 100% alerts) — stays silent at `$0` net while credits cover usage, and alerts immediately if you exceed $10 or a model stops qualifying for credits.
2. **True Hard Spend Cap (IAM & Admin -> Quotas)**:
   - Billing Budgets send email alerts only and do **not** stop billing. For a true hard cap, lower your per-minute Vertex AI RPM/TPM quotas under **IAM & Admin -> Quotas**.

> [!WARNING]
> **Billing Policy Disclaimer (Use at Your Own Risk)**: Google Cloud may modify promotional credit terms, Free Tier limits, or Model Garden MaaS SKU classifications at any time without prior notice. If a model stops qualifying for credit coverage, **your linked payment method will be charged directly**. Always run a tiny test first, check **GCP Console -> Billing -> Reports** (confirm the *Credits* deduction column applies), and configure the dual Budgets & Alerts above.

---

## Security & Operational Notes

- **Hardened by Default**: `deploy.sh` provisions a **custom prediction-only IAM role (`aiplatform.endpoints.predict` only — cannot launch GPU training jobs or deploy endpoints)**, enables **`STRICT_MODELS=true`** allowlisting, caps scaling to `--max-instances=1` / `--concurrency=20`, blocks `n > 1` cost-multiplier requests (`MAX_COMPLETION_N=1`), caps JSON request bodies at `8 MiB`, disables public `/docs` & `/openapi.json`, pins the container base image digest + 0-CVE SHA-256 hashed dependencies, and restricts source uploads to 3 files via `.gcloudignore`. *(If upgrading from an older install, run one full `./deploy.sh --strict-models` to migrate IAM and enable the allowlist.)*
- **Public URL Trade-off**: Any internet-facing Cloud Run URL counts unauthenticated `401` requests toward the 2M/month Free Tier (adding Cloud Armor costs $18+/mo). Keep your random `*.run.app` URL private — or disable public access and tunnel locally via `gcloud run services proxy` for zero public exposure.
- **Avoid Manual Console Drift**: If you edit the service in GCP Console later, never set `min-instances >= 1`, never switch from Request-based (`--cpu-throttling`) to Instance-based billing, and never enable paid Artifact Registry Container Scanning.
- **Long Reasoning Streams**: Default timeouts (`UPSTREAM_READ_TIMEOUT=600s` per chunk / `--timeout=1800s` total) and pre-stream HTTP status inspection (`429`/`400` forwarded raw before opening SSE) prevent mid-stream disconnects and Agent retries that would double-bill large prompts.

---

## Manual Step-by-Step Reference

Prefer running raw `gcloud` commands yourself instead of `./deploy.sh`? Expand the commands inside [`deploy.sh`](./deploy.sh) — every step is plain, auditable `gcloud` CLI with zero magic wrappers.

## License

[MIT](./LICENSE)
