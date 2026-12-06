# 🐄💸 milk-that-vertex-10

**[English](./README.md) | [繁體中文](./README.zh-TW.md)**

> **把每月 $10 美金 GCP / Vertex AI 額度全拿去燒 DeepSeek 與 Gemini、基礎設施 $0.00 —— 支援自訂 Header 的工具可直接用 SA-bound API Key 零部署直連；需要標準 `Authorization: Bearer`、`/v1/models` 或模型白名單時，再部署這套 Always-Free Cloud Run 代理。**

---

## 你真的需要這個 Proxy 嗎？（先看這裡）

| 你的使用情境 | 建議做法 |
| :--- | :--- |
| 工具**支援自訂 HTTP Header（`x-goog-api-key`）**（如 OpenAI Python/JS SDK、Cline、Roo Code、OpenCode、`curl`），且為可建 SA-bound API Key 的個人 GCP 帳號。 | **不用架 Cloud Run。** 直接看下方 [免 Proxy 直連 `deepseek-v4.1-flash-1017-maas` 教學](#免-proxy-直連教學deepseek-v41-flash-1017-maas)。 |
| 工具**只能送 `Authorization: Bearer`**（Cursor、只給 Base URL + API Key 兩格的 App／CLI）、需要 **`GET /v1/models`**、需要**模型白名單（`STRICT_MODELS=true`）＋ `n=1` 防呆＋短別名**，或**組織政策**禁用 SA-bound API Key。 | **部署這套 $0 代理。** 直接跳到 [一鍵部署 Proxy（`deploy.sh`）](#一鍵部署-proxydeploysh)。 |

---

## 免 Proxy 直連教學（`deepseek-v4.1-flash-1017-maas`）

> [!NOTE]
> 一般的 GCP API Key（未綁 `--service-account` 的 `AIzaSy...`）打 Vertex AI 會**全部回 `401`**（`API keys are not supported by this API`）。必須綁定 Service Account，產出的 `AQ...` 授權金鑰才能同時呼叫 **Gemini** 與 **DeepSeek 等第三方 MaaS 模型**。

### 1. 到 Model Garden 啟用模型（只需一次）
打開 [**Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden)，搜尋 `deepseek-v4.1-flash-1017-maas` 並點擊 **Enable**。

### 2. 建立最小權限 Service Account 並產出 `AQ...` API Key
```bash
export PROJECT_ID="你的_GCP_PROJECT_ID"
export SA_NAME="vertex-predict-sa"
export SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

# 啟用必要 API
gcloud services enable aiplatform.googleapis.com iam.googleapis.com apikeys.googleapis.com \
  --project="${PROJECT_ID}"

# 建立僅限推論的自訂 IAM 角色（無法開 GPU 訓練或部署節點）
gcloud iam roles create vertexPredictOnly --project="${PROJECT_ID}" \
  --title="Vertex AI Predict Only" \
  --permissions="aiplatform.endpoints.predict" \
  --stage=GA

# 建立 Service Account 並只綁定推論角色
gcloud iam service-accounts create "${SA_NAME}" --project="${PROJECT_ID}"
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="projects/${PROJECT_ID}/roles/vertexPredictOnly"

# 產出綁定該 SA 的 Vertex AI API Key（會得到一把 AQ... 開頭的金鑰）
gcloud services api-keys create \
  --project="${PROJECT_ID}" \
  --display-name="vertex-direct-key" \
  --service-account="${SA_EMAIL}" \
  --api-target="service=aiplatform.googleapis.com"
```
從輸出複製 `keyString`（`AQ...`）；日後忘記可用 `gcloud services api-keys get-key-string <KEY_NAME> --project="${PROJECT_ID}"` 查回。

### 3. 呼叫 `deepseek-ai/deepseek-v4.1-flash-1017-maas`

**用 `curl`（OpenAI 相容端點）：**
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
*（同一把 `AQ...` Key 也支援 `?key=${VERTEX_API_KEY}` 與原生 `:generateContent` 路徑 `projects/${PROJECT_ID}/locations/global/publishers/deepseek-ai/models/deepseek-v4.1-flash-1017-maas:generateContent`。務必保留 `projects/.../locations/global/`——省略專案的短網址預設導向 `europe-west1` 會回 `404`。）*

**用 OpenAI Python SDK 或支援自訂 Header 的 Coding Agent（Cline / Roo Code / OpenCode）：**
```python
from openai import OpenAI

client = OpenAI(
    base_url=f"https://aiplatform.googleapis.com/v1/projects/{PROJECT_ID}/locations/global/endpoints/openapi",
    api_key="dummy",  # 重要：千萬不要填你的 AQ... Key！
    default_headers={"x-goog-api-key": "AQ.你的SA綁定金鑰"},
)

resp = client.chat.completions.create(
    model="deepseek-ai/deepseek-v4.1-flash-1017-maas",
    messages=[{"role": "user", "content": "用一句繁體中文解釋 Hello World。"}],
)
print(resp.choices[0].message.content)
```

> [!WARNING]
> **實測必踩大坑**：`API Key` 欄位請填 `"dummy"`，把 `AQ...` **只放進自訂 Header `x-goog-api-key`**。若把 `AQ...` 塞進 `Authorization: Bearer`，Vertex AI 會直接回 `401 UNAUTHENTICATED`；反倒是 `Authorization: Bearer dummy` 搭配 `x-goog-api-key: AQ...` 可以正常 `200 OK`。想作廢金鑰請執行 `gcloud services api-keys delete <KEY_NAME> --project="${PROJECT_ID}"`。

---

## 真的需要 Proxy 時，它補上了哪 4 個直連做不到的痛點？

單檔 **FastAPI + `httpx`** 代理（壓縮映像檔約 80 MB、256 MiB RAM、Cloud Run Always Free 零費用、本機零 SA JSON 金鑰、完整透傳 `reasoning_content` 與 `tools`），專門解決直連 `AQ...` Key 解決不了的 4 件事：

1. **標準 `Authorization: Bearer sk-...` 認證**：支援 Cursor 及任何無法自訂 `x-goog-api-key` 的 OpenAI 相容 App／CLI。
2. **補齊 `GET /v1/models` 端點**：Vertex 原生 `/endpoints/openapi/models` 會回 HTML `404`，導致依賴自動拉模型清單的工具報錯。
3. **模型白名單＋花費防呆＋短別名**：預設開啟 `STRICT_MODELS=true`（防外洩 Key 盜刷全專案高價模型）、攔截 `n > 1`（`MAX_COMPLETION_N=1`），並把 `deepseek-v4.1-flash` 自動展開成 `deepseek-ai/deepseek-v4.1-flash-1017-maas`。
4. **相容企業／組織政策**：改用 Cloud Run Metadata Server OAuth Token，即使組織鎖住 `iam.managed.disableServiceAccountApiKeyCreation` 也能運作。

```text
[純 Bearer 客戶端]                 [Cloud Run (Always Free)]              [Vertex AI Global]
Cursor / CLI / App ──(Bearer sk)──> FastAPI 輕量代理 ──(IAM Metadata)──> DeepSeek V4.1 Flash
                   <──(SSE 串流)─── (白名單 + /models) <──(OpenAI JSON)── Gemini 4 Hydrogen / Neon
```

---

## 一鍵部署 Proxy（`deploy.sh`）

[![Run on Google Cloud](https://deploy.cloud.run/button.svg)](https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10)

`deploy.sh` 採冪等設計、不汙染全域 `gcloud config`，會自動建立僅限推論的自訂 IAM 角色、Secret Manager 金鑰與 Always-Free Cloud Run 服務。

### 方式 A：GCP Cloud Shell（免裝工具，最推薦）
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

### 日常維運指令
```bash
./deploy.sh --show-key                                             # 查看目前的 sk-vertex-... 金鑰
./deploy.sh --list-models                                          # 列出雲端生效中的白名單模型與別名
./deploy.sh --set-model r1=deepseek-ai/deepseek-r1-0528-maas       # 3 秒新增或修改單一別名（免重編 Docker）
./deploy.sh --remove-model r1                                      # 3 秒移除自訂別名
./deploy.sh --rotate-key                                           # 3 秒換發新 Key 並自動銷毀舊版本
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

*（直連 `AQ...` 與 Proxy 皆適用。預估總量以輸入 : 輸出 ≈ 5 : 1 不含快取保守試算；命中 Context Cache 可再翻 2～3 倍以上。）*

| Proxy 短名稱 | Vertex AI 模型 ID | Global 定價（In / Out 每 1M） | $10 大約可刷總量 | 建議定位 |
| :--- | :--- | :--- | :--- | :--- |
| `deepseek-v4.1-flash` | `deepseek-ai/deepseek-v4.1-flash-1017-maas` | 約 **$0.15～$0.30 / $0.60～$1.20** | **約 2,500 萬～4,500 萬** | 日常高頻狂刷省錢王 |
| `gemini-4-hydrogen` | `google/gemini-4-hydrogen` | **$1.50 / $7.50** *(快取 $0.075)* | **約 375 萬** *(含快取破千萬)* | 1M Context 高速 Agent 主力 |
| `gemini-4-neon` | `google/gemini-4-neon` | **$3.00 / $15.00** *(快取 $0.15)* | **約 185 萬** *(含快取約 500 萬)* | 跨檔案重構與複雜除錯 |
| `gemini-3.8-flash` | `google/gemini-3.8-flash` | **$0.75 / $3.75** *(優惠至 2026/12/31；之後 $1.50/$7.50)* | **約 750 萬** *(漲回後 375 萬)* | 年底半價優惠款 |

想替 Proxy 加入其他 [**Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden) 模型（免重編 Docker）：先在 Model Garden 按一次 **Enable**，再執行 `./deploy.sh --project 你的_GCP_PROJECT_ID --set-model 別名=publisher/model-id`（也支援 `-a` / `MODEL_ALIASES` 批次設定、`DISABLE_DEFAULT_ALIASES=true` 或 `--clear-aliases`）。

---

## GCP Always Free 免費額度核對表（Proxy 基礎設施 = $0.00）

> [!IMPORTANT]
> **GCP Always Free 免費額度是以「整個 Cloud Billing 帳單帳戶」合併計算**（底下所有 Project 共用）。

| GCP 服務 | 每月 Always Free 免費額度 | `deploy.sh` 如何鎖死 $0.00 |
| :--- | :--- | :--- |
| **Cloud Run** | **18 萬 vCPU-秒**、**36 萬 GiB-秒**、**200 萬次請求**（Request-based） | `--cpu-throttling` ＋ `--min-instances=0` ＋ `256Mi` RAM ＋ `exec uvicorn`（PID 1 瞬間退出）。 |
| **網路傳出 (Egress)** | **1 GiB** 免費傳出（**限北美區域**，不含中國／澳洲） | 預設 `us-central1`（同時享 Tier 1 費率與北美免費傳出）。 |
| **Cloud Storage** | **5 GB** Standard（**僅限 `us-central1` / `us-west1` / `us-east1`**） | 讓部署自動建立的 `run-sources-*` 暫存 Bucket 留在 `us-central1`（100% 免費）。 |
| **Artifact Registry** | **0.5 GB** 總空間（勿開付費 Container Scanning） | 約 80 MB 壓縮映像檔＋自動清理規則**僅保留最新 2 版**。 |
| **Secret Manager** | **6 個有效版本**、**10,000 次讀取** | 1 個 Secret（`vertex-proxy-key`），冷啟動讀取；`--rotate-key` 自動銷毀超過最新 2 版的舊金鑰。 |
| **Cloud Build / Logging** | **2,500 分鐘建置**／**50 GiB 日誌** | 建置不到 1 分鐘（`--set-model` / `--update-env-only` 0 分鐘），精簡日誌。 |

---

## 抵用金折抵準則與花費止損

*（直連 `AQ...` 與 Proxy 皆適用。）*

- **適用 $10 抵用金 ✅**：Vertex AI 第一方 **Pay-as-you-go MaaS** 模型（**DeepSeek**、Llama、Claude、Gemini）。*（第三方 MaaS 首次使用前請先到 Model Garden 按 **Enable**。）*
- **不適用 ❌**：需透過 **Google Cloud Marketplace** 訂閱外部廠商授權的第三方計費項目。
- **建議手動設定的兩道防線**（`deploy.sh` 刻意不修改帳單帳戶與配額）：
  1. **雙軌預算告警（Billing → Budgets & alerts）**：**$10 原價**（不計入抵用金）追蹤餘額 ＋ **$1 實付**（計入抵用金）作為信用卡防漏財警報。
  2. **硬性上限（IAM & Admin → Quotas）**：預算只會寄信不會斷電；需硬封頂請調降 Vertex AI 的 RPM / TPM 配額。

> [!WARNING]
> **帳單免責提醒**：Google 隨時可能調整促銷抵用條款、Free Tier 額度或 Model Garden SKU 分類。建議先跑極小額測試，到 **Billing → Reports** 確認 Credits 有正常扣抵，並務必設好上述預算告警。

---

## 安全設計與維運提醒（Proxy）

- **開箱即用防護**：最小權限自訂 IAM 角色（僅 `aiplatform.endpoints.predict`，無法開 GPU 訓練或部署節點）、`STRICT_MODELS=true`、`--max-instances=1` / `--concurrency=20`、`MAX_COMPLETION_N=1`、`8 MiB` 請求上限、關閉 `/docs` 與 `/openapi.json`、非互動／CI 自動隱藏明文 Key、釘死基底映像 Digest 與 0-CVE SHA-256 套件雜湊、`.gcloudignore` 限定只上傳 3 檔。
- **公開網址取捨**：未驗證的 `401` 仍計入每月 200 萬次免費額度（Cloud Armor 月費 $18+ 不划算）。請勿公開 `*.run.app` 網址，或關閉公開存取改用 `gcloud run services proxy`。
- **避免 Console 手動改壞免費額度**：切勿把 `min-instances` 改為 `1`、切勿取消 `--cpu-throttling`、切勿開啟付費 Container Scanning。
- **長推理串流**：`UPSTREAM_READ_TIMEOUT=600s` ＋ `--timeout=1800s` ＋ 開啟 SSE 前先透傳上游錯誤碼（`429`/`400`），避免中斷重試造成重複扣款。

---

## 授權條款

[MIT License](./LICENSE)
