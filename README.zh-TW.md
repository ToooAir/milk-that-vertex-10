# 🐄💸 milk-that-vertex-10

**[English](./README.md) | [繁體中文](./README.zh-TW.md)**

> **把每個月的 GCP / Vertex AI 10 美金免費額度榨到一滴不剩 —— 基礎設施 $0.00 零成本、本機零 Service Account JSON 金鑰外洩風險、一組固定 API Key 打通所有 Coding Agent。**

[![Run on Google Cloud](https://deploy.cloud.run/button.svg)](https://ssh.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/ToooAir/milk-that-vertex-10)

---

## 這個專案在幹嘛？

領了 **Google Developer Program 每月 $10 美金抵用金**（或是新帳號 $300 試用金），想接進 **Cline、Roo Code、Aider、Cursor、OpenCode** 爽刷寫扣？

這套架構的核心思路非常單純：**利用 Vertex AI 本身內建 OpenAI 相容端點的特性，在 Cloud Run 放一層單一檔案的「驗證轉換＋透明串流代理」**。整個代理基礎設施嚴格壓在 GCP Always Free 免費額度內，讓你的 10 美金 100% 拿去燒 Token，一毛錢都不浪費在伺服器上：

```text
[任意 Coding Agent]                [Cloud Run (Always Free)]               [Vertex AI Global]
Cline / Roo / Aider  ──(固定 API Key)──>  FastAPI 輕量代理  ──(IAM Metadata 自動換 Token)──>  DeepSeek V4.1 Flash
Cursor / OpenCode    <──(SSE 串流透傳)───  (無本機靜態金鑰)   <────────(OpenAI 相容回應)───────  Gemini 4 Hydrogen / Neon
```

**核心特色**：
- **極致輕量零負擔**：單檔 FastAPI + `httpx`（壓縮映像檔約 80 MB、256 MiB RAM、約 1～2 秒極速冷啟動、無資料庫依賴）。
- **透明串流轉發**：完整保留推理模型的 `reasoning_content`、`tools` 與 Vertex 原生參數。
- **補齊原生端點痛點**：將標準 `Authorization: Bearer` 轉為 GCP IAM 驗證、補上 Coding Agent 連線檢查必備的 `GET /v1/models`（原生回 404）、提供 `STRICT_MODELS` 模型白名單與 `n=1` 防呆，並內建短別名自動展開 `publisher/` 前綴。

---

## 你真的需要這個 Proxy 嗎？（免部署直連 `deepseek-v4.1-flash-1017-maas` 教學）

**先講大實話**：如果你用的工具**支援自訂 HTTP Header**（例如 OpenAI Python/JS SDK、Cline、Roo Code、OpenCode 或 `curl`），而且你的 GCP 個人帳號沒有被組織政策禁止建立 SA-bound API Key，其實**完全不用架 Cloud Run，就能直接用靜態 Key 呼叫 Vertex AI（包含 Gemini 4 與 `deepseek-v4.1-flash-1017-maas`）**。

**只有在你需要以下 4 件事之一時，才需要部署本專案：**
1. **不支援自訂 Header、只能送 `Authorization: Bearer` 的工具**（例如 Cursor 的 Override OpenAI Base URL，或只給 `Base URL` + `API Key` 兩格的第三方 App／CLI —— 實測將 `AQ...` Key 放進 `Authorization: Bearer` 會直接回 `401`）。
2. **依賴 `GET /v1/models` 自動拉清單的工具**（Vertex AI 原生 `/endpoints/openapi/models` 會直接回 HTML `404`）。
3. **需要模型白名單（`STRICT_MODELS=true`）、`n=1` 防呆與短別名**（SA-bound `AQ...` Key 外洩後可呼叫專案內*所有*已啟用的高價模型，也擋不住 `n > 1` 倍數請求）。
4. **企業／組織 GCP 帳號**：組織層預設鎖住 `iam.managed.disableServiceAccountApiKeyCreation`，無法建立綁定 SA 的 API Key。

### 免 Proxy 直連做法：用 SA-bound API Key 呼叫 `deepseek-v4.1-flash-1017-maas`

> [!NOTE]
> 一般的 GCP API Key（未綁 `--service-account` 的 `AIzaSy...`）打 Vertex AI 會**全部回 `401`**（`API keys are not supported by this API`）。必須綁定 Service Account，產生的才會是 Vertex AI 接受的 `AQ...` 授權金鑰。

#### 1. 到 Model Garden 啟用模型（只需做一次）
打開 [**Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden)，搜尋 `deepseek-v4.1-flash-1017-maas` 並點擊 **Enable**。

#### 2. 建立最小權限 Service Account 並產出 `AQ...` API Key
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
從輸出複製 `keyString`（`AQ...`）；忘記時可用 `gcloud services api-keys get-key-string <KEY_NAME> --project="${PROJECT_ID}"` 查回。

#### 3. 呼叫 `deepseek-ai/deepseek-v4.1-flash-1017-maas`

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
*（小提醒：同一把 `AQ...` Key 也支援 `?key=${VERTEX_API_KEY}` 與原生 `:generateContent` 路徑 `projects/${PROJECT_ID}/locations/global/publishers/deepseek-ai/models/deepseek-v4.1-flash-1017-maas:generateContent`；**切勿**省略 `projects/.../locations/global/`，否則會被導向預設區域 `europe-west1` 並回 `404`。）*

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
> **實測必踩大坑**：在 OpenAI SDK 或 Coding Agent 裡，`API Key` 欄位請填 `"dummy"`，把 `AQ...` 金鑰**只放進自訂 Header `x-goog-api-key`**。若同時把 `AQ...` 塞進 `Authorization: Bearer`，Vertex AI 會直接拒收並回 `401 UNAUTHENTICATED`；反倒是 `Authorization: Bearer dummy` 搭配 `x-goog-api-key: AQ...` 可以正常 `200 OK`。日後想作廢金鑰請執行 `gcloud services api-keys delete <KEY_NAME> --project="${PROJECT_ID}"`。

---

## GCP Always Free 免費額度實測核對表（確保基礎設施 $0.00）

> [!IMPORTANT]
> **關鍵前提：GCP Always Free 免費額度是以「整個 Cloud Billing 帳單帳戶」合併計算**（底下綁定的所有 Project 共用額度），而非單一專案各自獨立計算。想做到**基礎設施真正 $0.00、完全不偷扣 $10 抵用金**，請確認以下實際條件：

| GCP 服務 | 每月 Always Free 實際免費條件 | 本專案如何鎖死 $0.00 零費用 |
| :--- | :--- | :--- |
| **Cloud Run 運算** | **18 萬 vCPU-秒**、**36 萬 GiB-秒**、**200 萬次請求**（限 *Request-based* 計費模式） | `deploy.sh` 強制帶入 `--cpu-throttling` ＋ `--min-instances=0` ＋ `256Mi` RAM，且 `Dockerfile` 使用 `exec uvicorn` 確保縮容收到 `SIGTERM` 瞬間退出（不浪費 10 秒關機計費）。 |
| **網路傳出流量 (Egress)** | 每月 **1 GiB** 免費網際網路傳出（**僅限北美區域發出**，不含中國與澳洲） | 預設部署在 `us-central1`，同時享有 Tier 1 運算費率與北美 1 GiB 免費傳出額度。 |
| **Cloud Storage 儲存** | 每月 **5 GB** Standard Storage（**僅限美國 `us-central1`、`us-west1`、`us-east1` 三區**） | **隱藏細節**：`gcloud run deploy --source .` 會在同區域自動建一個 `run-sources-*` 原始碼暫存 Bucket！選 `us-central1` 才能連這個 Bucket 都 100% 免費（選亞洲/歐洲會扣不到 1 美分的儲存/傳出費）。 |
| **Artifact Registry** | 每月 **0.5 GB** 總儲存空間（切勿開啟付費的 Container Scanning 弱點掃描） | 單張壓縮映像檔約 80 MB，且 `deploy.sh` 自動套用專屬套件前綴清理規則，**只保留最新 2 版**並自動清除舊版。 |
| **Secret Manager** | 每月 **6 個有效版本**（`Enabled` + `Disabled` 合計）、**10,000 次讀取** | 只用 1 個密碼（`vertex-proxy-key`），冷啟動才讀一次；`--rotate-key` 綁定新版本號並自動銷毀超過最新 2 版的舊金鑰（`Destroyed` 免費；註：超過 2 次輪換前的極舊 Revision 因舊金鑰已銷毀將無法退回啟動）。 |
| **Cloud Build** | 每月 **2,500 分鐘**免費建置時間（預設 `e2-standard-2` 集區） | 建置一次不到 1 分鐘；日後改模型別名用 `--update-env-only` **完全不跑 Cloud Build**。 |
| **Cloud Logging** | 每月 **50 GiB** 免費日誌額度（保留 30 天） | 僅輸出極精簡啟動與狀態紀錄，個人使用遠低於上限。 |

---

## 快速開始：一鍵部署（`deploy.sh`）

`deploy.sh` 採完全冪等設計（可重複執行不報錯）：自動偵測 Cloud Shell 或本機環境、檢查認證與帳單、不汙染本機全域 `gcloud config`，重複部署時自動沿用既有 `MODEL_ALIASES`、Service Account 與 Secret 版本（不浪費 6 版免費上限），並開箱套用完整的免費額度與安全預設（詳見[安全設計與維運提醒](#安全設計與維運提醒)）。

### 方式 A：免裝任何工具，直接用 GCP Cloud Shell（最推薦）

打開 GCP Console 右上角的 [**Cloud Shell**](https://shell.cloud.google.com/)（已內建 `gcloud` 與認證環境），貼上：

```bash
git clone https://github.com/ToooAir/milk-that-vertex-10.git
cd milk-that-vertex-10
./deploy.sh
```

### 方式 B：在本機終端機執行（macOS / Linux）

若本機尚未安裝 `gcloud`，macOS 可先執行 `brew install --cask google-cloud-sdk`：

```bash
gcloud auth login
./deploy.sh --project 你的_GCP_PROJECT_ID
```

常用參數一覽：
```bash
./deploy.sh --help
# -p, --project ID        指定 GCP Project ID（未填則自動抓取 gcloud 當前專案或互動詢問）
#     --set-model K=V     3 秒新增或修改單一模型別名（免重編 Docker，自動保留其他別名）
#     --remove-model K    3 秒移除單一自訂模型別名
#     --list-models       列出目前雲端正在生效的所有模型別名對應表
# -a, --aliases STR       一次設定整組自訂別名字串
#     --clear-aliases     清空所有自訂別名，恢復為內建預設清單
#     --strict-models     開啟模型白名單模式（預設開啟，僅放行別名表內模型，防盜刷高價模型）
#     --no-strict-models  關閉白名單，允許透傳任意 Vertex publisher/model ID
#     --rotate-key        3 秒換發新 API Key 並自動銷毀舊版本（保護 6 版免費上限）
#     --show-key          從 Secret Manager 讀取並印出目前的固定 API Key
#     --no-print-key      不在 stdout 印出明文 Key（--yes 或非互動終端自動啟用）
#     --teardown          一鍵完整退場（清除 Cloud Run、Secret、映像檔、SA、自訂角色與清理規則）
```

---

## 如何手動更換／新增其他模型（免改 Code、免重建映像檔）

模型汰換速度極快，當未來有新模型上架（或舊預覽版下架）時，**完全不需要改 `main.py` 重包 Docker**，照下面兩步就能隨時換模型：

### 第一步：到 Model Garden 查出完整的 `publisher/模型ID`
1. 打開 [**GCP Console → Vertex AI → Model Garden**](https://console.cloud.google.com/vertex-ai/model-garden)。
2. 點進你想用的模型卡片（若是首次使用 DeepSeek、Qwen、Llama 等第三方 MaaS 模型，記得先按一次 **Enable** 同意條款）。
3. 複製頁面上的完整 `publisher/model-id`（例如 `deepseek-ai/deepseek-r1-0528-maas` 或 `qwen/qwen3-coder-480b-a35b-instruct-maas`）。

### 第二步：任選以下兩種方式切換（立即生效）

- **方法一：一行指令掛載好記短別名（3 秒熱更新、保留白名單防護，最推薦）**
  預設已開啟模型白名單（`STRICT_MODELS=true`），只放行內建 4 款預設模型與你手動加入的自訂別名，避免誤刷高價或不可折抵模型。新增模型只要 3 秒鐘、完全不跑 Cloud Build，還會自動出現在 Agent 的下拉選單裡：
  ```bash
  # 新增單一別名（或直接覆寫內建別名指向未來新版號！）
  ./deploy.sh --project 你的_GCP_PROJECT_ID --set-model coder=qwen/qwen3-coder-480b-a35b-instruct-maas

  # 查看目前雲端生效中的所有模型與別名
  ./deploy.sh --project 你的_GCP_PROJECT_ID --list-models

  # 日後不想用了，隨時移除單一自訂別名
  ./deploy.sh --project 你的_GCP_PROJECT_ID --remove-model coder
  ```

- **方法二：改為完全透傳模式（`--no-strict-models`）**
  如果你想直接在 Coding Agent 欄位隨意貼上任何 `publisher/model-id` 而不想先跑 `--set-model`，執行一次解除白名單即可：
  ```bash
  ./deploy.sh --project 你的_GCP_PROJECT_ID --no-strict-models --update-env-only
  ```

### 內建 4 款預設模型與「$10 美金購買力」參考表

*(註：預估可刷總量以 Coding Agent 常見「輸入 : 輸出 ≈ 5 : 1」不含快取保守試算；若命中 Context Cache 實際可刷量可翻 2～3 倍以上)*

| 短名稱（Agent 填這個） | 實際轉發的 Vertex AI 模型 ID | Global 定價（Input / Output 每 1M） | $10 大約可刷總量 | 建議定位 |
| :--- | :--- | :--- | :--- | :--- |
| `deepseek-v4.1-flash` | `deepseek-ai/deepseek-v4.1-flash-1017-maas` | 約 **$0.15～$0.30 / $0.60～$1.20** | **約 2,500 萬～4,500 萬** | 日常無腦狂刷省錢王 |
| `gemini-4-hydrogen` | `google/gemini-4-hydrogen` | **$1.50 / $7.50** *(快取讀取僅 $0.075)* | **約 375 萬** *(含快取破千萬)* | 新一代高速 Agent 主力（1M Context） |
| `gemini-4-neon` | `google/gemini-4-neon` | **$3.00 / $15.00** *(快取讀取 $0.15)* | **約 185 萬** *(含快取約 500 萬)* | 跨檔案複雜重構與除錯攻堅主力 |
| `gemini-3.8-flash` | `google/gemini-3.8-flash` | **$0.75 / $3.75** *(優惠至 2026/12/31；2027 起恢復 $1.50/$7.50)* | **約 750 萬** *(漲回後 375 萬)* | 年底半價優惠款（恢復原價後與 Hydrogen 同價，可直接改用 Hydrogen） |

### 進階批次設定（`MODEL_ALIASES` 環境變數）

若想一次整批寫入多組別名，也可使用 `-a` 或 `.env` 裡的 `MODEL_ALIASES`，自動識別分號/逗號格式（`"ds=deepseek-ai/...;fast=google/..."`）與 JSON 格式（`'{"ds":"deepseek-ai/..."}'`）。若希望停用內建預設別名只顯示自訂清單，可設 `DISABLE_DEFAULT_ALIASES=true`；想一鍵還原預設則執行 `./deploy.sh --clear-aliases --update-env-only`。

---

## 接入 Coding Agent 與測試連線

部署完成後終端機會印出你的專屬連線資訊，在 **Cline、Roo Code、Aider、Cursor、OpenCode** 選擇 **OpenAI Compatible** 填入：

- **Base URL**：`https://vertex-openai-proxy-xxxxxx.a.run.app/v1`
- **API Key**：`sk-vertex-...`（忘記時可隨時執行 `./deploy.sh --show-key` 查詢）
- **Model ID**：`deepseek-v4.1-flash` 或 `gemini-4-hydrogen`（進階推理可填 `gemini-4-neon`）

### 用 `curl` 驗證模型清單與串流回應

```bash
export PROXY_URL="https://你的服務網址.a.run.app"
export MY_PROXY_KEY="sk-vertex-你的金鑰"

# 1. 驗證 /v1/models 清單（確認 Coding Agent 連線檢查不會噴 404）
curl -s "${PROXY_URL}/v1/models" \
  -H "Authorization: Bearer ${MY_PROXY_KEY}" | python3 -m json.tool

# 2. 驗證 SSE 串流對話
curl -N "${PROXY_URL}/v1/chat/completions" \
  -H "Authorization: Bearer ${MY_PROXY_KEY}" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "gemini-4-hydrogen",
    "stream": true,
    "messages": [{"role": "user", "content": "用一句話介紹 Cloud Run"}]
  }'
```

---

## 抵用金折抵準則與花費止損

### Model Garden 抵用金判斷標準（隨收隨付 MaaS ✅ vs. Marketplace ❌）

Google Developer Program 每月 $10 抵用金適用於 `CLOUD` 與 `GEO` 第一方 Google Cloud 平台服務（包含 Vertex AI）：

- **符合折抵資格（第一方 MaaS 或自行代管）✅**：凡依 Token 計費的**隨收隨付（Pay-as-you-go）MaaS** 模型（例如透過 Vertex AI API 呼叫的 **DeepSeek**、Llama、Claude 與 Google 自家 Gemini 系列），用量直接計為 Google Cloud 基礎架構用量，**適用 $10 促銷抵用額**。*（第三方 MaaS 模型首次使用前，記得先到 Model Garden 按一次 **Enable**。）*
- **不符合資格（第三方 Marketplace）❌**：若模型需透過 **Google Cloud Marketplace** 訂閱外部廠商授權或第三方 SaaS 合約，屬第三方費用，無法以促銷抵用額折抵。

### 建議手動設定的兩道止損防線

`deploy.sh` 刻意不越權修改你的帳單帳戶與配額，建議部署完成後手動到 GCP Console 設定：

1. **雙軌預算告警（Billing → 預算與快訊 Budgets & alerts）**：
   - **額度追蹤（不計入抵用金／原價）**：設 **$10**（50% / 80% / 100% 通知），掌握本月免費額度已用比例。
   - **信用卡防漏財（計入抵用金／扣除後實付）**：設 **$1**（50% / 100% 通知）——正常折抵時實付 `$0` 不會吵你，只要超額或某模型突然不能折抵開始真的刷卡立刻警報。
2. **硬性花費封頂（IAM & Admin → Quotas）**：
   - 預算告警只會寄信、**不會自動斷電**；如需真正的硬上限，請到 **IAM & Admin → Quotas** 調降 Vertex AI 的每分鐘請求／Token 配額上限。

> [!WARNING]
> **帳單與抵用規則免責提醒（請自行承擔風險）**：Google 隨時可能無預警修改促銷抵用金條款、Free Tier 免費額度或調整某個 MaaS 模型的帳單 SKU 分類——**若某模型停止適用折抵，超出費用將直接刷你綁定的信用卡**。建議部署後先跑一筆極小額測試，隔天到 **GCP Console → Billing → Reports** 確認 Credits 有正常扣抵，並務必完成上述雙軌預算告警。

---

## 安全設計與維運提醒

- **開箱即用的多層防護**：`deploy.sh` 自動建立**最小權限自訂 IAM 角色（僅含 `aiplatform.endpoints.predict`，無法開 GPU 訓練或部署節點）**、預設開啟 **`STRICT_MODELS=true`** 模型白名單、鎖定 `--max-instances=1` / `--concurrency=20`、攔截 `n > 1` 倍數請求（`MAX_COMPLETION_N=1`）、單次 body 上限 `8 MiB`、關閉公開 `/docs` 與 `/openapi.json`、非互動／CI 自動隱藏明文 Key、釘死基底映像 Digest 與 0-CVE 套件 SHA-256 雜湊，並以 `.gcloudignore` 限定只上傳 3 個建置檔案。
- **公開網址的取捨**：Cloud Run 公開端點即使回 `401` 仍計入每月 200 萬次免費請求（加裝 Cloud Armor 月費 $18+ 美金不划算）。請勿公開散播你的隨機 `*.run.app` 網址；若追求零對外暴露，可關閉公開存取並改在本機用 `gcloud run services proxy` 轉發。
- **避免在 GCP Console 手動改壞免費額度**：日後若到網頁 Console 檢視設定，切勿把 `min-instances` 調成 `1`、切勿改成 Instance-based billing（拿掉 `--cpu-throttling`）、也切勿開啟付費的 Artifact Registry Container Scanning。
- **長推理串流與錯誤透傳**：預設 `UPSTREAM_READ_TIMEOUT=600s`（單段思考等待）搭配 Cloud Run `--timeout=1800s`（請求總時長），且在開啟 SSE 串流前先檢查上游狀態碼（`429`/`400` 原樣回傳），避免長串流中斷或假死觸發 Agent 重試而重複扣款。

---

## 授權條款

[MIT License](./LICENSE)
