# 🐄💸 milk-that-vertex-10

**[English](./README.md) | [繁體中文](./README.zh-TW.md)**

> **Spend 100% of your monthly $10 Google Cloud / Vertex AI credit on DeepSeek & Gemini — with $0.00 infrastructure cost.**

---

## Do You Even Need This Proxy? (Read First)

| Your Client | Recommended Path |
| :--- | :--- |
| Supports **custom HTTP headers (`x-goog-api-key`)** — OpenAI SDK, Cline, Roo Code, OpenCode, Aider, Continue, Codex CLI, `curl` — on a personal GCP account. | **Skip Cloud Run.** Follow the [Zero-Proxy Direct Guide](#zero-proxy-direct-guide-deepseek-v41-flash-1017-maas) below. |
| Only supports **`Authorization: Bearer`** (Cursor, apps/plugins with only Base URL + API Key), needs **`GET /v1/models`**, wants a **model allowlist**, or your **GCP Org Policy** blocks SA-bound API keys. | **Deploy this $0 proxy.** Jump to [One-Click Proxy Deployment](#one-click-proxy-deployment-deploysh). |

---

## Zero-Proxy Direct Guide (`deepseek-v4.1-flash-1017-maas`)

[![Open in Cloud Shell](https://gstatic.com/cloudssh/images/open-btn.svg)](https://shell.cloud.google.com/)

> [!NOTE]
> Plain GCP API keys (`AIzaSy...` without `--service-account`) fail on Vertex AI with `401`. Binding the key to a Service Account creates an `AQ...` key that works on both **Gemini** and third-party MaaS models like **DeepSeek**.

### 1. Enable the model in Model Garden
Open [**Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden), search for `deepseek-v4.1-flash-1017-maas`, and click **Enable**.

### 2. Create a prediction-only Service Account & `AQ...` API key
```bash
export PROJECT_ID="YOUR_GCP_PROJECT_ID"
export SA_NAME="vertex-predict-sa"
export SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud services enable aiplatform.googleapis.com iam.googleapis.com apikeys.googleapis.com \
  --project="${PROJECT_ID}"

gcloud iam roles create vertexPredictOnly --project="${PROJECT_ID}" \
  --title="Vertex AI Predict Only" \
  --permissions="aiplatform.endpoints.predict" \
  --stage=GA

gcloud iam service-accounts create "${SA_NAME}" --project="${PROJECT_ID}"
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="projects/${PROJECT_ID}/roles/vertexPredictOnly"

gcloud services api-keys create \
  --project="${PROJECT_ID}" \
  --display-name="vertex-direct-key" \
  --service-account="${SA_EMAIL}" \
  --api-target="service=aiplatform.googleapis.com"
```
Copy `keyString` (`AQ...`) from the output (retrieve later via `gcloud services api-keys get-key-string <KEY_NAME> --project="${PROJECT_ID}"`).

### 3. Call `deepseek-ai/deepseek-v4.1-flash-1017-maas`

**With `curl`:**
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
*(Use `aiplatform.googleapis.com` with `projects/.../locations/global/` — regional prefixes like `us-central1-` return `404`, and `generativelanguage.googleapis.com` is AI Studio, which does not spend Vertex credits. To call Gemini, just swap `"model"` to `google/gemini-4-hydrogen` on the same URL and key.)*

**With the OpenAI Python SDK (or custom-header Coding Agents):**
```python
from openai import OpenAI

client = OpenAI(
    base_url="https://aiplatform.googleapis.com/v1/projects/YOUR_GCP_PROJECT_ID/locations/global/endpoints/openapi",
    api_key="dummy",  # Do NOT put your AQ... key here!
    default_headers={"x-goog-api-key": "AQ.your-sa-bound-key"},
)

resp = client.chat.completions.create(
    model="deepseek-ai/deepseek-v4.1-flash-1017-maas",  # or "google/gemini-4-hydrogen"
    messages=[{"role": "user", "content": "Explain Hello World in one sentence."}],
)
print(resp.choices[0].message.content)
```

> [!WARNING]
> **Watch out**: Put `"dummy"` in `API Key` and put `AQ...` **only** in `x-goog-api-key`. Sending `Authorization: Bearer AQ...` returns `401`, while `Authorization: Bearer dummy` + `x-goog-api-key: AQ...` returns `200 OK`. Revoke anytime with `gcloud services api-keys delete <KEY_NAME> --project="${PROJECT_ID}"`.

<details>
<summary>Native <code>:generateContent</code> example &amp; empirical auth matrix (tested on DeepSeek V4.1 &amp; Gemini 4)</summary>

**Native `:generateContent` (useful for tools/SDKs that only speak Gemini's REST format):**
```bash
# DeepSeek V4.1 via Gemini native format
curl -X POST \
  "https://aiplatform.googleapis.com/v1/projects/${PROJECT_ID}/locations/global/publishers/deepseek-ai/models/deepseek-v4.1-flash-1017-maas:generateContent" \
  -H "x-goog-api-key: ${VERTEX_API_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"contents":[{"role":"user","parts":[{"text":"Reply with OK only."}]}]}'
```
*(For Gemini models on the same native format, replace the tail with `publishers/google/models/gemini-4-hydrogen:generateContent`; use `:streamGenerateContent?alt=sse` for streaming.)*

**Verified auth & endpoint matrix:**

| Auth / Key Type | Endpoint / Headers | Result |
| :--- | :--- | :--- |
| Standard API key (`AIzaSy...`, no `--service-account`) | Any Vertex endpoint (`:generateContent` or `/endpoints/openapi`) | `401 UNAUTHENTICATED` |
| SA-bound `AQ...` + `x-goog-api-key` (or `?key=`) | `projects/.../locations/global/endpoints/openapi/chat/completions` (DeepSeek V4.1 & Gemini 4) | `200 OK` |
| SA-bound `AQ...` + `x-goog-api-key` (or `?key=`) | `projects/.../locations/global/publishers/<deepseek-ai or google>/models/...:generateContent` | `200 OK` |
| SA-bound `AQ...` + `x-goog-api-key` + `Authorization: Bearer dummy` (or empty) | `projects/.../locations/global/endpoints/openapi/chat/completions` | `200 OK` |
| SA-bound `AQ...` + `Authorization: Bearer AQ...` (alone or alongside `x-goog-api-key`) | `projects/.../locations/global/endpoints/openapi/chat/completions` | `401 UNAUTHENTICATED` |
| SA-bound `AQ...` without `projects/.../locations/global/` (Express short URL) | `publishers/<deepseek-ai or google>/models/...:generateContent` | `404` (routes to `europe-west1`) |
| SA-bound `AQ...` + `x-goog-api-key` | `GET .../endpoints/openapi/models` | HTML `404` |

</details>

---

## What This Proxy Adds (When Direct Keys Fall Short)

A single-file **Rust (`axum` + `reqwest`)** static streaming proxy (**2.4 MB** compressed / 5 MB unpacked `distroless/static` image, **~0.2 s** cold start, 256 MiB RAM, Cloud Run Always Free Tier) with full passthrough of `reasoning_content` & `tools`:

1. **Standard `Authorization: Bearer sk-...`**: Works with Cursor and any client/plugin without custom headers.
2. **`GET /v1/models`**: Vertex AI's native `/endpoints/openapi/models` returns HTML `404`; this proxy serves your active list.
3. **Model allowlist + `n=1` guardrail + short aliases**: Locks calls to allowlisted models (`STRICT_MODELS=true`), blocks `n > 1`, and maps `deepseek-v4.1-flash` to `deepseek-ai/deepseek-v4.1-flash-1017-maas`.
4. **Org-policy safe**: Uses Cloud Run Metadata Server OAuth tokens instead of SA-bound API keys.

```mermaid
flowchart LR
    C["Bearer-only Client (Cursor / App)"]
    P["Cloud Run Proxy (Always Free)"]
    V["Vertex AI Global (DeepSeek / Gemini)"]

    C -- "Bearer sk-..." --> P
    P -- "IAM Metadata OAuth" --> V
    V -. "SSE Stream" .-> P
    P -. "SSE Stream" .-> C
```

<details>
<summary>Empirical latency &amp; throughput snapshot: Proxy vs Direct OpenAI vs Native (DeepSeek V4.1 Flash, 2026-12-07)</summary>

Tested on `deepseek-ai/deepseek-v4.1-flash-1017-maas` (`global`, `temperature=0.0`, Cloud Run proxy in `us-central1`). Single-client snapshot for directional comparison; actual numbers vary by region and backend load.

| Access Path | Short Output (~380 tok, warm) | Long Output (3,072 tok, warm `n=2`) | Thinking Mode (`reasoning_content`) |
| :--- | :--- | :--- | :--- |
| **1. Cloud Run Proxy (Rust, `us-central1`)** | TTFT **0.52 s** *(container cold start: **0.21 s**)* · **186–218 tok/s** · 2.34 s | TTFT **0.48 s** · **168 tok/s** · 18.7 s | **105–140 tok/s** (6.8K tok) · Full `reasoning_content` streamed |
| **2. Direct OpenAI** (`/endpoints/openapi`) | TTFT **0.61 s** · **130 tok/s** · 3.58 s | TTFT **0.57 s** · **208 tok/s** · 15.5 s | **149–153 tok/s** · Full `reasoning_content` streamed |
| **3. Direct Native** (`:streamGenerateContent`) | TTFT **0.70 s** · **191 tok/s** · **2.72 s** | TTFT **0.89 s** · **237 tok/s** · **13.9 s** | **134–161 E2E tok/s** · Runs & returns final answer, but **thoughts stripped (blank wait)** |

*Metrics show warm steady-state TTFT, generation throughput (Gen TPS), and total E2E latency. Decode throughput varies with Vertex AI backend load across runs; Rust proxy metrics reflect the current static binary (replacing the earlier Python proxy's ~5.5–6.0 s cold start).*

- **Rust Proxy eliminates the cold-start penalty**: Rewriting to a 2.4 MB `distroless/static` Rust binary cut Cloud Run container cold start from **~5.5–6.0 s → 0.21 s (~26x faster)**, while warm TTFT (**0.48–0.52 s**) matches or beats Direct OpenAI (~0.57–0.61 s) with ~1.5 ms proxy overhead.
- **Direct Native is fastest for non-thinking text**: ~15–45% higher decode throughput (~191–237 tok/s) despite slightly higher TTFT — useful if your app already speaks Gemini's REST format.
- **Prefer `/endpoints/openapi` (Direct or Proxy) for DeepSeek Thinking**: On `:streamGenerateContent?alt=sse`, Gemini's `thinkingConfig` *does* enable DeepSeek thinking and returns the final answer, but even with `includeThoughts: true` Vertex strips reasoning tokens into empty `{"content": {}}` SSE chunks — leaving users staring at a blank wait while still billing all thinking tokens (and losing Native's speed lead). On OpenAI-compatible endpoints, enable thinking with `"thinking": {"type": "enabled"}`, `"reasoning_effort": "low"|"medium"|"high"`, or `"chat_template_kwargs": {"thinking": true}` (`enable_thinking` is ignored), and set `max_tokens >= 8192` if using default effort.

</details>

---

## One-Click Proxy Deployment (`deploy.sh`)

[![Run on Google Cloud](https://deploy.cloud.run/button.svg)](https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10)

`deploy.sh` is idempotent, never modifies your global `gcloud config`, and sets up the prediction-only custom IAM role, Secret Manager key, and Always-Free Cloud Run service automatically.

### Option A: Google Cloud Shell (Recommended)
```bash
git clone https://github.com/ToooAir/milk-that-vertex-10.git
cd milk-that-vertex-10
./deploy.sh
```

### Option B: Local Terminal (macOS / Linux)
```bash
gcloud auth login
./deploy.sh --project YOUR_GCP_PROJECT_ID
```

### Day-2 Commands
```bash
./deploy.sh --show-key                                             # Print current sk-vertex-... key
./deploy.sh --list-models                                          # List active allowlisted models & aliases
./deploy.sh --set-model r1=deepseek-ai/deepseek-r1-0528-maas       # Add/update an alias in 3s (zero rebuild)
./deploy.sh --remove-model r1                                      # Remove a custom alias in 3s
./deploy.sh --rotate-key                                           # Rotate API key in 3s (auto-destroys old versions)
./deploy.sh --no-strict-models --update-env-only                   # Opt out of allowlist to pass any publisher/model
./deploy.sh --teardown                                             # Delete Cloud Run, Secret, Image, SAs & Custom Role
```

### Connect & Verify
Configure your client under **OpenAI Compatible**:
- **Base URL**: `https://vertex-openai-proxy-xxxxxx.a.run.app/v1`
- **API Key**: `sk-vertex-...` *(check anytime via `./deploy.sh --show-key`)*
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

*(Applies to both direct `AQ...` and proxy. Verified 2026-12-13; base estimates assume ~5:1 input-to-output without caching. Real-world coding agents with high cache hits stretch $10 much further — e.g., billing on DeepSeek Harness (`dsh`) at ~96% cache hit ran 62.7M tokens for $1.53, or ~410M tokens per $10 on `deepseek-v4.1-flash`.)*

| Proxy Alias | Vertex AI Model ID | Global Price (In / Out per 1M) | ~$10 Token Budget | Best Use Case |
| :--- | :--- | :--- | :--- | :--- |
| `deepseek-v4.1-flash` | `deepseek-ai/deepseek-v4.1-flash-1017-maas` | **$0.30 / $1.20** *(Cache: $0.006)* | **~22M** *(~410M w/ `dsh` ~96% cache)* | Daily high-volume coding |
| `gemini-4-hydrogen` | `google/gemini-4-hydrogen` | **$1.50 / $7.50** *(Cache: $0.075)* | **~3.75M** *(10M+ w/ cache)* | Fast 1M-context agent workhorse |
| `gemini-4-neon` | `google/gemini-4-neon` | **$3.00 / $15.00** *(Cache: $0.15)* | **~1.85M** *(5M+ w/ cache)* | Complex refactors & debugging |
| `gemini-3.8-flash` | `google/gemini-3.8-flash` | **$0.75 / $3.75** *(promo until 2026-12-31; $1.50/$7.50 after)* | **~7.5M** *(~3.75M in 2027)* | Half-price promo window |
| *(opt: `--set-model`)* | `zai-org/glm-5.2-maas` | **$1.40 / $4.40** *(Cache: $0.14)* | **~5.2M** *(15M+ w/ cache)* | 1M-context open agent & coding |

For more models, see the [official Partner Models Pricing](https://cloud.google.com/model-garden/partner-models/pricing). To use any other [**Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden) MaaS model: click **Enable** once on its model card, verify its supported region (`global` vs regional), then call it directly or add it to the proxy via `./deploy.sh --project YOUR_GCP_PROJECT_ID --set-model glm-5.2=zai-org/glm-5.2-maas`.

### Recommended Client Context Window & Max Output Tokens
The OpenAI `GET /v1/models` response does not include token-limit metadata, so many clients (DeepSeek Harness `dsh`, Cline, Roo Code, OpenCode, etc.) ask you to enter **Context Window** and **Max Output** manually. All four default models natively support **1M (`1048576`) context** and **≥ 64K (`65536`) synchronous output**, but entering the full 1M window delays auto-compaction and inflates per-turn input costs:

- **Balanced daily coding** *(recommended for `deepseek-v4.1-flash` / `gemini-3.8-flash`)*: Context **`131072`** · Max Output **`16384`**
- **Budget-conscious** *(recommended for `gemini-4-hydrogen` / `gemini-4-neon`, or stretching $10 all month)*: Context **`65536`** · Max Output **`8192`**
- **Tips**: Keep Max Output **≥ `8192`** when DeepSeek Thinking is enabled (reasoning tokens share `max_tokens`, and `4096` can truncate tool calls); keep Context at least **6–8× Max Output** so auto-compaction doesn't trigger prematurely.

---

## GCP Always Free Tier Breakdown (Proxy Infra = $0.00)

> [!IMPORTANT]
> **GCP Always Free limits apply per Cloud Billing Account** (shared across all linked projects).

| GCP Service | Always Free Monthly Allowance | How `deploy.sh` Stays at $0.00 |
| :--- | :--- | :--- |
| **Cloud Run** | **180,000 vCPU-sec**, **360,000 GiB-sec**, **2M requests** *(Request-based)* | `--cpu-throttling` + `--min-instances=0` + `256Mi` RAM + static Rust PID 1 binary (~0.21 s cold start, instant SIGTERM exit). |
| **Network Egress** | **1 GiB/month** from **North America** *(excl. China/Australia)* | Defaults to `us-central1` (Tier 1 compute + NA free egress). |
| **Cloud Storage** | **5 GB-months** Standard in **`us-central1`, `us-west1`, `us-east1` ONLY** | Keeps the auto-created `run-sources-*` deploy bucket inside `us-central1`. |
| **Artifact Registry** | **0.5 GB** total *(Container Scanning disabled)* | **2.4 MB** compressed static image + auto cleanup keeping only the **latest 2 versions**. |
| **Secret Manager** | **6 active versions**, **10,000 read ops** | 1 secret (`vertex-proxy-key`), read on cold start; `--rotate-key` auto-destroys older versions. |
| **Cloud Build / Logging** | **2,500 build-min** / **50 GiB logs** | ~3–4 min initial Rust build (**0 min** for `--set-model` / `--update-env-only` / `--rotate-key`), minimal logs. |

---

## Billing & Spend Guardrails

*(Applies to both direct `AQ...` and proxy.)*

- **Covered by $10 Credit ✅**: Google first-party models (**Gemini**) and Google-billed **Pay-as-you-go MaaS** models (e.g. **DeepSeek**). *(Partner MaaS eligibility can vary by credit program — click **Enable** in Model Garden and verify with a tiny test first.)*
- **Excluded / Check First ❌**: **Google Cloud Marketplace** subscriptions billed under third-party vendor contracts, as well as partner SKUs excluded by specific promo credit terms (e.g. Anthropic Claude under some programs).
- **Set Manually in GCP Console** (`deploy.sh` never touches your Billing Account or Quotas):
  1. **Spend Cap Budget (Billing → Budgets & alerts)**: GCP supports native **Spend Caps** on **Vertex AI** and **Cloud Run** (single project + single service, gross spend excluding credits). Setting a **$9–$9.50** spend cap auto-pauses new requests once reached and auto-resets on the 1st of next month *(leave a small buffer for the few-minute telemetry delay)*.
  2. **Net Alert + Rate Cap (Optional)**: Add a **$1 net** alert (include credits) to notify before any card charge, and lower **Vertex AI RPM/TPM Quotas** (IAM & Admin → Quotas) to guard against tight-loop bursts during the telemetry window.

> [!WARNING]
> **Disclaimer**: Google Cloud may change promotional credit terms, Free Tier limits, or Model Garden SKU eligibility at any time. Run a small test first and verify the *Credits* deduction under **Billing → Reports**.

---

## Security & Operational Notes (Proxy)

- **Hardened Defaults**: Prediction-only custom IAM role (`aiplatform.endpoints.predict`), `STRICT_MODELS=true`, `--max-instances=1` / `--concurrency=20`, `MAX_COMPLETION_N=1`, `8 MiB` max body, digest-pinned `distroless/static:nonroot` image + locked `Cargo.lock` (`rustls`, zero OpenSSL / zero shell), and strict allowlist `.gcloudignore`.
- **Public URL**: Keep your `*.run.app` URL private (unauthenticated `401` hits still count toward the 2M/month Free Tier), or disable public access and tunnel via `gcloud run services proxy`.
- **Keep Free Tier Intact**: If editing in GCP Console later, keep `min-instances=0`, Request-based billing (`--cpu-throttling`), and Artifact Registry Container Scanning disabled.

---

## License

[MIT](./LICENSE)
