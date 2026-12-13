# 🐄💸 milk-that-vertex-10

**[English](./README.md) | [繁體中文](./README.zh-TW.md)**

> **把每月 $10 美金 GCP / Vertex AI 額度 100% 拿去燒 DeepSeek 與 Gemini，基礎設施 $0.00。**

---

## 你真的需要這個 Proxy 嗎？（先看這裡）

| 你的工具 | 建議做法 |
| :--- | :--- |
| 支援**自訂 HTTP Header（`x-goog-api-key`）**（OpenAI SDK、Cline、Roo Code、OpenCode、Aider、Continue、Codex CLI、`curl`）且為個人 GCP 帳號。 | **不用架 Cloud Run。** 直接看下方 [免 Proxy 直連教學](#免-proxy-直連教學deepseek-v41-flash-1017-maas)。 |
| 只能送 **`Authorization: Bearer`**（Cursor、只給 Base URL + API Key 兩格的 App／外掛）、需要 **`GET /v1/models`**、需要**模型白名單**，或**組織政策**禁用 SA-bound API Key。 | **部署這套 $0 代理。** 跳到 [一鍵部署 Proxy（`deploy.sh`）](#一鍵部署-proxydeploysh)。 |

---

## 免 Proxy 直連教學（`deepseek-v4.1-flash-1017-maas`）

[![Open in Cloud Shell](https://gstatic.com/cloudssh/images/open-btn.svg)](https://shell.cloud.google.com/)

> [!NOTE]
> 沒綁 `--service-account` 的一般 GCP API Key（`AIzaSy...`）打 Vertex AI 會**全部回 `401`**。綁定 Service Account 產出的 `AQ...` 金鑰，就能同時打 **Gemini** 與 **DeepSeek 等第三方 MaaS 模型**。

### 1. 到 Model Garden 啟用模型
打開 [**Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden)，搜尋 `deepseek-v4.1-flash-1017-maas` 並點擊 **Enable**。

### 2. 建立最小權限 Service Account 並產出 `AQ...` API Key
```bash
export PROJECT_ID="你的_GCP_PROJECT_ID"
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
從輸出複製 `keyString`（`AQ...`）；忘記時可用 `gcloud services api-keys get-key-string <KEY_NAME> --project="${PROJECT_ID}"` 查回。

### 3. 呼叫 `deepseek-ai/deepseek-v4.1-flash-1017-maas`

**用 `curl`：**
```bash
export VERTEX_API_KEY="AQ.你的SA綁定金鑰"

curl -N -X POST \
  "https://aiplatform.googleapis.com/v1/projects/${PROJECT_ID}/locations/global/endpoints/openapi/chat/completions" \
  -H "x-goog-api-key: ${VERTEX_API_KEY}" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "deepseek-ai/deepseek-v4.1-flash-1017-maas",
    "stream": true,
    "messages": [{"role": "user", "content": "用一句繁體中文解釋 Hello World。"}]
  }'
```
*（務必使用 `aiplatform.googleapis.com` 並保留 `projects/.../locations/global/`——省略路徑或加 `us-central1-` 前綴會回 `404`，而 `generativelanguage.googleapis.com` 是 AI Studio、不會扣 Vertex $10 額度。改打 Gemini 只需在同一網址把 `model` 換成 `google/gemini-4-hydrogen` 等 global 模型。）*

**用 OpenAI Python SDK（或支援自訂 Header 的 Coding Agent）：**
```python
from openai import OpenAI

client = OpenAI(
    base_url="https://aiplatform.googleapis.com/v1/projects/你的_GCP_PROJECT_ID/locations/global/endpoints/openapi",
    api_key="dummy",  # 千萬不要填你的 AQ... Key！
    default_headers={"x-goog-api-key": "AQ.你的SA綁定金鑰"},
)

resp = client.chat.completions.create(
    model="deepseek-ai/deepseek-v4.1-flash-1017-maas",  # 或換成 "google/gemini-4-hydrogen"
    messages=[{"role": "user", "content": "用一句繁體中文解釋 Hello World。"}],
)
print(resp.choices[0].message.content)
```

> [!WARNING]
> **注意**：`API Key` 欄位請填 `"dummy"`，把 `AQ...` **只放進 `x-goog-api-key`**。送出 `Authorization: Bearer AQ...` 會回 `401`，但 `Authorization: Bearer dummy`＋`x-goog-api-key: AQ...` 會正常 `200 OK`。作廢金鑰請執行 `gcloud services api-keys delete <KEY_NAME> --project="${PROJECT_ID}"`。

<details>
<summary>原生 <code>:generateContent</code> 範例與完整實測矩陣（DeepSeek V4.1 &amp; Gemini 4）</summary>

**原生 `:generateContent` 端點（適合只走 Gemini 原生 REST 格式的服務／SDK）：**
```bash
# 用 Gemini 原生格式呼叫 DeepSeek V4.1
curl -X POST \
  "https://aiplatform.googleapis.com/v1/projects/${PROJECT_ID}/locations/global/publishers/deepseek-ai/models/deepseek-v4.1-flash-1017-maas:generateContent" \
  -H "x-goog-api-key: ${VERTEX_API_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"contents":[{"role":"user","parts":[{"text":"Reply with OK only."}]}]}'
```
*（打 Gemini 模型只需把尾段換成 `publishers/google/models/gemini-4-hydrogen:generateContent`；需要串流則改用 `:streamGenerateContent?alt=sse`。）*

**實測驗證矩陣：**

| 認證 / 金鑰類型 | 端點與 Header 組合 | 實測結果 |
| :--- | :--- | :--- |
| 一般 API Key（`AIzaSy...`，未綁 `--service-account`） | 任何 Vertex 端點（`:generateContent` 或 `/endpoints/openapi`） | `401 UNAUTHENTICATED` |
| 綁定 SA 的 `AQ...` + `x-goog-api-key`（或 `?key=`） | `projects/.../locations/global/endpoints/openapi/chat/completions`（DeepSeek V4.1 & Gemini 4） | `200 OK` |
| 綁定 SA 的 `AQ...` + `x-goog-api-key`（或 `?key=`） | `projects/.../locations/global/publishers/<deepseek-ai 或 google>/models/...:generateContent` | `200 OK` |
| 綁定 SA 的 `AQ...` + `x-goog-api-key` + `Authorization: Bearer dummy`（或空字串） | `projects/.../locations/global/endpoints/openapi/chat/completions` | `200 OK` |
| 綁定 SA 的 `AQ...` + `Authorization: Bearer AQ...`（單獨或與 `x-goog-api-key` 同時送） | `projects/.../locations/global/endpoints/openapi/chat/completions` | `401 UNAUTHENTICATED` |
| 綁定 SA 的 `AQ...` 但省略 `projects/.../locations/global/`（Express 短網址） | `publishers/<deepseek-ai 或 google>/models/...:generateContent` | `404`（預設導向 `europe-west1`） |
| 綁定 SA 的 `AQ...` + `x-goog-api-key` | `GET .../endpoints/openapi/models` | HTML `404` |

</details>

---

## 這個 Proxy 補上了什麼？（直連做不到的 4 件事）

單檔 **Rust（`axum` + `reqwest`）** 靜態串流代理（壓縮映像檔僅 **2.4 MB**／展開 5 MB `distroless/static`、冷啟動約 **0.2 秒**、256 MiB RAM、Cloud Run Always Free 零費用，完整透傳 `reasoning_content` 與 `tools`）：

1. **標準 `Authorization: Bearer sk-...`**：支援 Cursor 及任何沒有自訂 Header 的 App／外掛。
2. **補齊 `GET /v1/models`**：Vertex 原生 `/endpoints/openapi/models` 會回 HTML `404`，此代理提供完整模型清單。
3. **模型白名單＋`n=1` 防呆＋短別名**：預設 `STRICT_MODELS=true`、擋掉 `n > 1`，並自動把 `deepseek-v4.1-flash` 展開為 `deepseek-ai/deepseek-v4.1-flash-1017-maas`。
4. **相容組織政策**：使用 Cloud Run Metadata Server OAuth Token，不受 SA-bound API Key 停用政策限制。

```mermaid
flowchart LR
    C["純 Bearer 客戶端（Cursor / App）"]
    P["Cloud Run 輕量代理（Always Free）"]
    V["Vertex AI Global（DeepSeek / Gemini）"]

    C -- "Bearer sk-..." --> P
    P -- "IAM Metadata OAuth" --> V
    V -. "SSE 串流" .-> P
    P -. "SSE 串流" .-> C
```

<details>
<summary>實測延遲與吞吐參考：Proxy vs 直連 OpenAI vs 原生（DeepSeek V4.1 Flash，2026-12-07）</summary>

以 `deepseek-ai/deepseek-v4.1-flash-1017-maas`（`global`、`temperature=0.0`，Cloud Run 位於 `us-central1`）進行單點實測。實際速度會受所在地區與後端負載影響，僅供趨勢參考。

| 呼叫路徑 | 短輸出（~380 tok，暖機） | 長輸出（3,072 tok，暖機 `n=2`） | Thinking 思考模式（`reasoning_content`） |
| :--- | :--- | :--- | :--- |
| **1. 自架 Cloud Run Proxy（Rust，`us-central1`）** | TTFT **0.52 s** *（容器冷啟動 **0.21 s**）* · **186–218 tok/s** · 2.34 s | TTFT **0.48 s** · **168 tok/s** · 18.7 s | **105–140 tok/s**（6.8K tok）· 完整透傳思考串流 |
| **2. 直連 OpenAI 相容**（`/endpoints/openapi`） | TTFT **0.61 s** · **130 tok/s** · 3.58 s | TTFT **0.57 s** · **208 tok/s** · 15.5 s | **149–153 tok/s** · 完整透傳思考串流 |
| **3. 直連原生**（`:streamGenerateContent`） | TTFT **0.70 s** · **191 tok/s** · **2.72 s** | TTFT **0.89 s** · **237 tok/s** · **13.9 s** | **134–161 E2E tok/s** · 可思考並回最終答案，但**思考文字被剝除（期間空白乾等）** |

*數值為暖機穩態 TTFT（首字延遲）、Gen TPS（純生成吞吐）與 Total E2E（端到端總耗時）。解碼速度會隨 Vertex AI 後端負載波動；Proxy 數據已更新為現行 Rust 靜態二進位版（取代先前 Python 版約 5.5–6.0 秒的冷啟動）。*

- **Rust 版幾乎消滅了冷啟動痛點**：改寫為 2.4 MB 的 `distroless/static` Rust 靜態執行檔後，Cloud Run 純容器冷啟動從 **~5.5–6.0 秒驟降至 0.21 秒（快 ~26 倍）**；暖機後代理層開銷僅 ~1.5 ms，TTFT（**0.48–0.52 s**）甚至略優於直連 OpenAI（~0.57–0.61 s）。
- **非思考純文字以原生端點最快**：雖首字略慢，但解碼吞吐穩定領先約 15–45%（~191–237 tok/s），適合自寫腳本且不依賴 OpenAI SDK 的情境。
- **要開 DeepSeek Thinking 建議走 OpenAI 相容端點（直連或 Proxy）**：實測原生 `:streamGenerateContent?alt=sse` 傳 Gemini 的 `thinkingConfig` **確實能觸發思考並回傳最終答案**，但即使設了 `includeThoughts: true`，思考文字仍會被剝成空的 `{"content": {}}` SSE chunk——使用者在思考期間只能乾等空白畫面，token 照常計費且原生速度優勢消失。在 OpenAI 相容端點請用 `"thinking": {"type": "enabled"}`、`"reasoning_effort": "low"|"medium"|"high"` 或 `"chat_template_kwargs": {"thinking": true}`（`enable_thinking` 無效），預設強度建議 `max_tokens >= 8192` 以免思考吃滿上限。

</details>

---

## 一鍵部署 Proxy（`deploy.sh`）

[![Run on Google Cloud](https://deploy.cloud.run/button.svg)](https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10)

`deploy.sh` 採冪等設計、不汙染全域 `gcloud config`，會自動建立僅限推論的自訂 IAM 角色、Secret Manager 金鑰與 Always-Free Cloud Run 服務。

### 方式 A：GCP Cloud Shell（最推薦）
```bash
git clone https://github.com/ToooAir/milk-that-vertex-10.git
cd milk-that-vertex-10
./deploy.sh
```

### 方式 B：本機終端機（macOS / Linux）
```bash
gcloud auth login
./deploy.sh --project 你的_GCP_PROJECT_ID
```

### 常用維運指令
```bash
./deploy.sh --show-key                                             # 查看目前的 sk-vertex-... 金鑰
./deploy.sh --list-models                                          # 列出雲端生效中的白名單模型與別名
./deploy.sh --set-model r1=deepseek-ai/deepseek-r1-0528-maas       # 3 秒新增或修改單一別名（免重編 Docker）
./deploy.sh --remove-model r1                                      # 3 秒移除自訂別名
./deploy.sh --rotate-key                                           # 3 秒換發新 Key（自動銷毀舊版本）
./deploy.sh --no-strict-models --update-env-only                   # 關閉白名單，允許透傳任意 publisher/model
./deploy.sh --teardown                                             # 一鍵清除 Cloud Run、Secret、映像檔、SA 與角色
```

### 接入客戶端與驗證
在客戶端選擇 **OpenAI Compatible** 填入：
- **Base URL**：`https://vertex-openai-proxy-xxxxxx.a.run.app/v1`
- **API Key**：`sk-vertex-...`（忘記可跑 `./deploy.sh --show-key`）
- **Model ID**：`deepseek-v4.1-flash`、`gemini-4-hydrogen` 或 `gemini-4-neon`

```bash
export PROXY_URL="https://你的服務網址.a.run.app"
export MY_PROXY_KEY="sk-vertex-你的金鑰"

curl -s "${PROXY_URL}/v1/models" -H "Authorization: Bearer ${MY_PROXY_KEY}" | python3 -m json.tool

curl -N "${PROXY_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${MY_PROXY_KEY}" \
  -H "Content-Type: application/json" \
  -d '{"model":"deepseek-v4.1-flash","stream":true,"messages":[{"role":"user","content":"用一句話介紹 Cloud Run"}]}'
```

---

## 預設模型與 $10 每月額度購買力

*（直連 `AQ...` 與 Proxy 皆適用。價格與帳單於 2026/12/13 核對；基準預估以輸入 : 輸出 ≈ 5 : 1 不含快取試算，搭配高快取命中率的 Coding Agent 可大幅放大額度——例如 DeepSeek Harness（`dsh`）在 `deepseek-v4.1-flash` 實測 ~96% 快取命中下，6,266 萬 tokens 僅花 $1.53，折合 $10 約 4.1 億 tokens。）*

| Proxy 短名稱 | Vertex AI 模型 ID | Global 定價（In / Out 每 1M） | $10 大約可刷總量 | 建議定位 |
| :--- | :--- | :--- | :--- | :--- |
| `deepseek-v4.1-flash` | `deepseek-ai/deepseek-v4.1-flash-1017-maas` | **$0.30 / $1.20** *(快取 $0.006)* | **約 2,200 萬** *(搭 `dsh` ~96% 快取約 4.1 億)* | 日常高頻省錢王 |
| `gemini-4-hydrogen` | `google/gemini-4-hydrogen` | **$1.50 / $7.50** *(快取 $0.075)* | **約 375 萬** *(含快取破千萬)* | 1M Context 高速 Agent 主力 |
| `gemini-4-neon` | `google/gemini-4-neon` | **$3.00 / $15.00** *(快取 $0.15)* | **約 185 萬** *(含快取約 500 萬)* | 複雜重構與除錯 |
| `gemini-3.8-flash` | `google/gemini-3.8-flash` | **$0.75 / $3.75** *(優惠至 2026/12/31；之後 $1.50/$7.50)* | **約 750 萬** *(漲回後 375 萬)* | 年底半價優惠款 |
| *（選配 `--set-model`）* | `zai-org/glm-5.2-maas` | **$1.40 / $4.40** *(快取 $0.14)* | **約 520 萬** *(含快取 1,500 萬+)* | 1M Context 開源 Agent／寫程式 |

其餘模型定價見官方 [Partner Models Pricing](https://cloud.google.com/model-garden/partner-models/pricing)。要加入其他 [**Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden) MaaS 模型：在模型卡片按一次 **Enable** 並確認支援區域（`global` 或特定區域），即可直接呼叫，或執行 `./deploy.sh --project 你的_GCP_PROJECT_ID --set-model glm-5.2=zai-org/glm-5.2-maas` 加入 Proxy 白名單。

### 客戶端 Context Window 與 Max Output 建議值
OpenAI 標準 `GET /v1/models` 不含長度 metadata，多數客戶端（DeepSeek Harness `dsh`、Cline、Roo Code、OpenCode 等）會要求手動填寫 **Context Window** 與 **Max Output**。四顆預設模型原生皆支援 **1M（`1048576`）上下文**與 **≥ 64K（`65536`）單次輸出**，但直接填滿 1M 會大幅延後自動壓縮、讓每輪工具呼叫重複送出超長歷史：

- **日常平衡檔** *（推薦給 `deepseek-v4.1-flash`／`gemini-3.8-flash`）*：Context **`131072`** · Max Output **`16384`**
- **省錢緊縮檔** *（推薦給 `gemini-4-hydrogen`／`gemini-4-neon`，或想把 $10 撐到月底）*：Context **`65536`** · Max Output **`8192`**
- **避坑提醒**：開啟 DeepSeek Thinking 時輸出上限建議 **≥ `8192`**（思考與回覆／Tool Call 共用 `max_tokens`，設 `4096` 容易截斷重試）；且 Context 建議至少為 Max Output 的 **6～8 倍以上**，避免過早頻繁觸發自動 `/compact`。

---

## GCP Always Free 免費額度核對表（Proxy 基礎設施 = $0.00）

> [!IMPORTANT]
> **GCP Always Free 免費額度以「整個 Cloud Billing 帳單帳戶」合併計算**（底下所有 Project 共用）。

| GCP 服務 | 每月 Always Free 免費額度 | `deploy.sh` 如何鎖死 $0.00 |
| :--- | :--- | :--- |
| **Cloud Run** | **18 萬 vCPU-秒**、**36 萬 GiB-秒**、**200 萬次請求**（Request-based） | `--cpu-throttling` ＋ `--min-instances=0` ＋ `256Mi` RAM ＋ Rust 靜態 PID 1 執行檔（~0.21 s 冷啟動、SIGTERM 瞬間退出）。 |
| **網路傳出 (Egress)** | **1 GiB** 免費傳出（**限北美區域**，不含中國／澳洲） | 預設 `us-central1`（享 Tier 1 費率與北美免費傳出）。 |
| **Cloud Storage** | **5 GB** Standard（**僅限 `us-central1` / `us-west1` / `us-east1`**） | 讓部署產生的 `run-sources-*` 暫存 Bucket 留在 `us-central1`。 |
| **Artifact Registry** | **0.5 GB** 總空間（勿開付費 Container Scanning） | 僅 **2.4 MB** 壓縮靜態映像檔＋自動清理**僅保留最新 2 版**。 |
| **Secret Manager** | **6 個有效版本**、**10,000 次讀取** | 1 個 Secret（`vertex-proxy-key`），冷啟動讀取；`--rotate-key` 自動銷毀舊版。 |
| **Cloud Build / Logging** | **2,500 分鐘建置**／**50 GiB 日誌** | 初次 Rust 建置約 3～4 分鐘（`--set-model` / `--update-env-only` / `--rotate-key` 皆為 **0 分鐘**），精簡日誌。 |

---

## 抵用金折抵準則與花費止損

*（直連 `AQ...` 與 Proxy 皆適用。）*

- **適用 $10 抵用金 ✅**：Google 第一方模型（**Gemini**）與由 Google 透過 Vertex AI API 計費的 **Pay-as-you-go MaaS** 模型（如 **DeepSeek**）。*（各抵免方案對第三方 MaaS 的認定可能不同，首次使用請先在 Model Garden 按 **Enable** 並小額實測確認。）*
- **不適用／需先確認 ❌**：需透過 **Google Cloud Marketplace** 訂閱外部廠商授權的項目，以及部分促銷抵免方案明文排除的合作夥伴 SKU（例如部分方案不涵蓋 Anthropic Claude）。
- **建議在 GCP Console 手動設定**（`deploy.sh` 不會更動帳單帳戶與配額）：
  1. **原生支出上限（Billing → 預算和提醒）**：GCP 現已支援針對 **Vertex AI** 與 **Cloud Run** 設定原生 **Spend Cap（支出上限）**（限單一專案＋單一服務、以不含抵免額的原價計算）。設為 **$9～$9.50** 達標會自動暫停新請求，並於次月 1 號自動恢復*（計費遙測有數分鐘延遲，建議比 $10 略低留緩衝）*。
  2. **實付告警＋速率上限（選配）**：可再加一條 **$1 實付告警**（含抵免額）在刷卡前通知，並於 **IAM 與管理 → 配額** 調降 Vertex AI 的 RPM／TPM，防止程式迴圈在延遲視窗內爆衝。

> [!WARNING]
> **免責提醒**：Google 隨時可能調整促銷抵用條款、Free Tier 額度或 Model Garden SKU 分類。建議先跑極小額測試，到 **Billing → Reports** 確認 Credits 有正常扣抵。

---

## 安全與維運備忘（Proxy）

- **預設安全強化**：僅限推論的自訂 IAM 角色（`aiplatform.endpoints.predict`）、`STRICT_MODELS=true`、`--max-instances=1` / `--concurrency=20`、`MAX_COMPLETION_N=1`、`8 MiB` 請求上限、釘死 `distroless/static:nonroot` 基底映像 Digest ＋ 鎖定 `Cargo.lock`（純 `rustls`、零 OpenSSL、無 shell），以及白名單 `.gcloudignore`。
- **公開網址**：請勿公開 `*.run.app` 網址（未驗證的 `401` 仍計入每月 200 萬次免費額度），或關閉公開存取改用 `gcloud run services proxy`。
- **別在 Console 改壞免費額度**：日後若從網頁檢視設定，請維持 `min-instances=0`、Request-based 計費（`--cpu-throttling`）與關閉 Container Scanning。

---

## 授權條款

[MIT License](./LICENSE)
