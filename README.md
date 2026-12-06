# 🐄💸 milk-that-vertex-10

**[English](./README.md) | [繁體中文](./README.zh-TW.md)**

> **Burn your monthly $10 Google Cloud / Vertex AI credit on DeepSeek & Gemini with $0.00 infrastructure overhead — go zero-deploy with a Vertex SA-bound API key, or deploy this Always-Free Cloud Run proxy when your client requires standard `Authorization: Bearer`, `/v1/models`, or model allowlisting.**

---

## Do You Even Need This Proxy? (Read First)

| Your Situation | Recommended Path |
| :--- | :--- |
| Your client supports **custom HTTP headers (`x-goog-api-key`)** — e.g., OpenAI Python/JS SDK, Cline, Roo Code, OpenCode, or `curl` — and your personal GCP account allows SA-bound API keys. | **Skip Cloud Run.** Use the [3-step Zero-Proxy Direct Guide](#zero-proxy-direct-guide-deepseek-v41-flash-1017-maas) below. |
| You use **`Authorization: Bearer`-only clients** (Cursor, apps/CLIs with only Base URL + API Key), need **`GET /v1/models`** auto-discovery, want a **model allowlist (`STRICT_MODELS=true`) + `n=1` guardrail + short aliases**, or your **GCP Org Policy** blocks SA-bound API keys. | **Deploy this $0 proxy.** Jump to [One-Click Proxy Deployment](#one-click-proxy-deployment-deploysh). |

---

## Zero-Proxy Direct Guide (`deepseek-v4.1-flash-1017-maas`)

> [!NOTE]
> Plain GCP API keys (`AIzaSy...` without `--service-account`) always fail on Vertex AI with `401 API keys are not supported by this API`. Binding the key to a Service Account produces an `AQ...` authorization key that works on **both** Gemini and third-party MaaS models like DeepSeek.

### 1. Enable the model once in Model Garden
Open [**Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden), search for `deepseek-v4.1-flash-1017-maas`, and click **Enable**.

### 2. Create a prediction-only Service Account & bind an `AQ...` API key
```bash
export PROJECT_ID="YOUR_GCP_PROJECT_ID"
export SA_NAME="vertex-predict-sa"
export SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

# Enable required APIs
gcloud services enable aiplatform.googleapis.com iam.googleapis.com apikeys.googleapis.com \
  --project="${PROJECT_ID}"

# Create a least-privilege custom role (prediction only — no GPU jobs / endpoint deploys)
gcloud iam roles create vertexPredictOnly --project="${PROJECT_ID}" \
  --title="Vertex AI Predict Only" \
  --permissions="aiplatform.endpoints.predict" \
  --stage=GA

# Create Service Account and bind ONLY the prediction role
gcloud iam service-accounts create "${SA_NAME}" --project="${PROJECT_ID}"
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="projects/${PROJECT_ID}/roles/vertexPredictOnly"

# Create the SA-bound Vertex AI API key (produces an AQ... key)
gcloud services api-keys create \
  --project="${PROJECT_ID}" \
  --display-name="vertex-direct-key" \
  --service-account="${SA_EMAIL}" \
  --api-target="service=aiplatform.googleapis.com"
```
Copy `keyString` (`AQ...`) from the output (or retrieve it later via `gcloud services api-keys get-key-string <KEY_NAME> --project="${PROJECT_ID}"`).

### 3. Call `deepseek-ai/deepseek-v4.1-flash-1017-maas`

**With `curl` (OpenAI-compatible endpoint):**
```bash
export VERTEX_API_KEY="AQ.your-sa-bound-key"

curl -N -X POST \
  "https://aiplatform.googleapis.com/v1/projects/${PROJECT_ID}/locations/global/endpoints/openapi/chat/completions" \
  -H "x-goog-api-key: ${VERTEX_API_KEY}" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "deepseek-ai/deepseek-v4.1-flash-1017-maas",
    "stream": true,
    "messages": [{"role": "user", "content": "Explain Hello World in one sentence."}]
  }'
```
*(The same `AQ...` key also works with `?key=${VERTEX_API_KEY}` and `:generateContent` under `projects/${PROJECT_ID}/locations/global/publishers/deepseek-ai/models/deepseek-v4.1-flash-1017-maas:generateContent`. Always include `projects/.../locations/global/` — the project-less URL defaults to `europe-west1` and returns `404`.)*

**With the OpenAI Python SDK or Custom-Header Coding Agents (Cline / Roo Code / OpenCode):**
```python
from openai import OpenAI

client = OpenAI(
    base_url=f"https://aiplatform.googleapis.com/v1/projects/{PROJECT_ID}/locations/global/endpoints/openapi",
    api_key="dummy",  # IMPORTANT: must NOT be your AQ... key!
    default_headers={"x-goog-api-key": "AQ.your-sa-bound-key"},
)

resp = client.chat.completions.create(
    model="deepseek-ai/deepseek-v4.1-flash-1017-maas",
    messages=[{"role": "user", "content": "Explain Hello World in one sentence."}],
)
print(resp.choices[0].message.content)
```

> [!WARNING]
> **Critical quirk**: Set `API Key` to `"dummy"` and pass `AQ...` **only** in `x-goog-api-key`. Vertex AI rejects `Authorization: Bearer AQ...` with `401 UNAUTHENTICATED`, whereas `Authorization: Bearer dummy` + `x-goog-api-key: AQ...` returns `200 OK`. Delete the key anytime via `gcloud services api-keys delete <KEY_NAME> --project="${PROJECT_ID}"`.

---

## When You Do Need This Proxy: What Direct Keys Can't Do

A direct `AQ...` key leaves four concrete gaps that this single-file **FastAPI + `httpx`** proxy (~80 MB compressed image, 256 MiB RAM, Cloud Run Always Free Tier) closes with zero local SA JSON keys and full passthrough of `reasoning_content` & `tools`:

1. **Standard `Authorization: Bearer sk-...` auth**: Works with Cursor and any OpenAI-compatible client/CLI that cannot configure `x-goog-api-key`.
2. **`GET /v1/models` endpoint**: Vertex AI's native `/endpoints/openapi/models` returns an HTML `404`; this proxy serves your active model list cleanly.
3. **Spend & model guardrails + short aliases**: Enforces a strict model allowlist (`STRICT_MODELS=true`), blocks `n > 1` cost multipliers (`MAX_COMPLETION_N=1`), and maps short names like `deepseek-v4.1-flash` to `deepseek-ai/deepseek-v4.1-flash-1017-maas`.
4. **Org-policy compatible**: Uses Cloud Run's Metadata Server OAuth tokens instead of SA-bound API keys, so it works even when `iam.managed.disableServiceAccountApiKeyCreation` is enforced.

```text
[Bearer-only Client]                [Cloud Run (Always Free)]              [Vertex AI Global]
Cursor / CLI / App  ──(Bearer sk)──> FastAPI Micro-Proxy ──(IAM Metadata)──> DeepSeek V4.1 Flash
                    <──(SSE Stream)─ (Allowlist + /models) <──(OpenAI JSON)─ Gemini 4 Hydrogen / Neon
```

---

## One-Click Proxy Deployment (`deploy.sh`)

[![Run on Google Cloud](https://deploy.cloud.run/button.svg)](https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10)

`deploy.sh` is idempotent, never mutates your global `gcloud config`, and provisions a prediction-only custom IAM role, Secret Manager key, and Always-Free Cloud Run service automatically.

### Option A: Google Cloud Shell (Recommended)
```bash
git clone https://github.com/ToooAir/milk-that-vertex-10.git
cd milk-that-vertex-10
./deploy.sh
```

### Option B: Local Terminal (`macOS` / `Linux`)
```bash
gcloud auth login
./deploy.sh --project YOUR_GCP_PROJECT_ID
```

### Day-2 Management
```bash
./deploy.sh --show-key                                             # Print current sk-vertex-... key
./deploy.sh --list-models                                          # List active allowlisted models & aliases
./deploy.sh --set-model r1=deepseek-ai/deepseek-r1-0528-maas       # Add/update an alias in 3s (zero rebuild)
./deploy.sh --remove-model r1                                      # Remove a custom alias in 3s
./deploy.sh --rotate-key                                           # 3s key rotation (auto-destroys old versions)
./deploy.sh --no-strict-models --update-env-only                   # Opt out of allowlist to pass any publisher/model
./deploy.sh --teardown                                             # Cleanly delete Cloud Run, Secret, Image, SAs & Role
```

### Connect & Verify
Configure your client under **OpenAI Compatible**:
- **Base URL**: `https://vertex-openai-proxy-xxxxxx.a.run.app/v1`
- **API Key**: `sk-vertex-...` *(retrieve anytime via `./deploy.sh --show-key`)*
- **Model ID**: `deepseek-v4.1-flash`, `gemini-4-hydrogen`, or `gemini-4-neon`

```bash
export PROXY_URL="https://your-service-url.a.run.app"
export MY_PROXY_KEY="sk-vertex-your-key"

curl -s "${PROXY_URL}/v1/models" -H "Authorization: Bearer ${MY_PROXY_KEY}" | python3 -m json.tool

curl -N "${PROXY_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${MY_PROXY_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"model":"deepseek-v4.1-flash","stream":true,"messages":[{"role":"user","content":"Say hello in one sentence."}]}'
```

---

## Models & $10 Monthly Credit Purchasing Power

*(Applies to both direct `AQ...` access and this proxy. Estimated volume assumes ~5:1 input-to-output without caching; cache hits stretch $10 by 2–3x+.)*

| Proxy Short Alias | Vertex AI Model ID | Global Price (In / Out per 1M) | ~$10 Token Budget | Best Use Case |
| :--- | :--- | :--- | :--- | :--- |
| `deepseek-v4.1-flash` | `deepseek-ai/deepseek-v4.1-flash-1017-maas` | ~$0.15–$0.30 / $0.60–$1.20 | **~25M – 45M tokens** | Daily high-volume coding & edits |
| `gemini-4-hydrogen` | `google/gemini-4-hydrogen` | **$1.50 / $7.50** *(Cache: $0.075)* | **~3.75M** *(10M+ w/ cache)* | Fast 1M-context agent workhorse |
| `gemini-4-neon` | `google/gemini-4-neon` | **$3.00 / $15.00** *(Cache: $0.15)* | **~1.85M** *(5M+ w/ cache)* | Multi-file architecture & hard debugging |
| `gemini-3.8-flash` | `google/gemini-3.8-flash` | **$0.75 / $3.75** *(promo until 2026-12-31; $1.50/$7.50 after)* | **~7.5M** *(~3.75M in 2027)* | Half-price promo window |

To add any other [**Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden) model to the proxy without rebuilding Docker, enable it once in Model Garden and run `./deploy.sh --project YOUR_GCP_PROJECT_ID --set-model alias=publisher/model-id` (or pass bulk aliases via `-a` / `MODEL_ALIASES`, `DISABLE_DEFAULT_ALIASES=true`, or `--clear-aliases`).

---

## Verified GCP Always Free Tier Breakdown (Proxy Infra = $0.00)

> [!IMPORTANT]
> **GCP Always Free limits apply per Cloud Billing Account** (shared across all projects linked to it).

| GCP Service | Always Free Monthly Allowance | How `deploy.sh` Stays at $0.00 |
| :--- | :--- | :--- |
| **Cloud Run** | **180,000 vCPU-sec**, **360,000 GiB-sec**, **2M requests** *(Request-based)* | `--cpu-throttling` + `--min-instances=0` + `256Mi` RAM + `exec uvicorn` (PID 1 instant exit). |
| **Network Egress** | **1 GiB/month** from **North America** *(excl. China/Australia)* | Defaults to `us-central1` (Tier 1 compute + NA free egress). |
| **Cloud Storage** | **5 GB-months** Standard in **`us-central1`, `us-west1`, `us-east1` ONLY** | Keeps the auto-created `run-sources-*` deploy bucket inside `us-central1` (100% free). |
| **Artifact Registry** | **0.5 GB** total *(Container Scanning disabled)* | ~80 MB compressed image + auto cleanup policy keeping only the **latest 2 versions**. |
| **Secret Manager** | **6 active versions**, **10,000 read ops** | 1 secret (`vertex-proxy-key`), read on cold start; `--rotate-key` auto-destroys versions older than the latest 2. |
| **Cloud Build / Logging** | **2,500 build-min** / **50 GiB logs** | <1 min build (0 min for `--set-model` / `--update-env-only`), minimal structured logs. |

---

## Billing & Spend Guardrails

*(Applies to both direct `AQ...` access and this proxy.)*

- **Covered by $10 Credit ✅**: First-party **Pay-as-you-go MaaS** models billed per token via Vertex AI API (**DeepSeek**, Llama, Claude, Gemini). *(Click **Enable** once in Model Garden for partner MaaS models.)*
- **Excluded ❌**: **Google Cloud Marketplace** models/SaaS billed under third-party vendor contracts.
- **Set Two Manual Guardrails in GCP Console** (`deploy.sh` intentionally never mutates your Billing Account or Quotas):
  1. **Dual Budgets (Billing → Budgets & alerts)**: **$10 gross** (exclude credits) to track remaining allowance + **$1 net** (include credits) as a credit-card tripwire.
  2. **True Hard Cap (IAM & Admin → Quotas)**: Budgets only email alerts; lower Vertex AI RPM/TPM quotas for a real hard stop.

> [!WARNING]
> **Billing Disclaimer**: Google Cloud may change promotional credit rules, Free Tier limits, or Model Garden SKU eligibility at any time. Run a tiny test first, confirm the *Credits* deduction in **Billing → Reports**, and set up the budgets above.

---

## Security & Operational Notes (Proxy)

- **Hardened by Default**: Prediction-only custom IAM role (`aiplatform.endpoints.predict` only — cannot launch GPU training or deploy endpoints), `STRICT_MODELS=true`, `--max-instances=1` / `--concurrency=20`, `MAX_COMPLETION_N=1`, `8 MiB` max request body, disabled `/docs` & `/openapi.json`, hidden plaintext keys in CI/non-TTY runs, digest-pinned base image + 0-CVE SHA-256 hashed dependencies, and 3-file `.gcloudignore` allowlist.
- **Public URL Trade-off**: Unauthenticated `401` hits still count toward Cloud Run's 2M/month Free Tier (Cloud Armor costs $18+/mo). Keep your `*.run.app` URL private, or disable public access and use `gcloud run services proxy`.
- **Avoid Console Drift**: Never set `min-instances >= 1`, never switch off `--cpu-throttling`, and never enable paid Artifact Registry Container Scanning.
- **Long Reasoning Streams**: `UPSTREAM_READ_TIMEOUT=600s` per chunk + `--timeout=1800s` total + pre-stream status forwarding (`429`/`400` returned raw before opening SSE) prevent disconnects and double-billed retries.

---

## License

[MIT](./LICENSE)
