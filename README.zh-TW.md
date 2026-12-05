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
- **極致輕量零負擔**：單檔 FastAPI + `httpx`（Docker 映像檔約 150 MB、256 MiB RAM、約 1～2 秒極速冷啟動、無資料庫依賴）。
- **100% 透明轉發**：不攔截或過濾未知欄位，完整保留推理模型的 `reasoning_content` 與 Vertex 原生參數。
- **補齊原生端點痛點**：自動補上 Coding Agent 連線檢查必備的 `GET /v1/models`（防 404），並內建短別名自動展開 `publisher/` 前綴（防 400）。

---

## GCP Always Free 免費額度實測核對表（確保基礎設施 $0.00）

> [!IMPORTANT]
> **關鍵前提：GCP Always Free 免費額度是以「整個 Cloud Billing 帳單帳戶」合併計算**（底下綁定的所有 Project 共用額度），而非單一專案各自獨立計算。想做到**基礎設施真正 $0.00、完全不偷扣 $10 抵用金**，請確認以下實際條件：

| GCP 服務 | 每月 Always Free 實際免費條件 | 本專案如何鎖死 $0.00 零費用 |
| :--- | :--- | :--- |
| **Cloud Run 運算** | **18 萬 vCPU-秒**、**36 萬 GiB-秒**、**200 萬次請求**（限 *Request-based* 計費模式） | `deploy.sh` 強制帶入 `--cpu-throttling` ＋ `--min-instances=0` ＋ `256Mi` RAM，且 `Dockerfile` 使用 `exec uvicorn` 確保縮容收到 `SIGTERM` 瞬間退出（不浪費 10 秒關機計費）。 |
| **網路傳出流量 (Egress)** | 每月 **1 GiB** 免費網際網路傳出（**僅限北美區域發出**，不含中國與澳洲） | 預設部署在 `us-central1`，同時享有 Tier 1 運算費率與北美 1 GiB 免費傳出額度。 |
| **Cloud Storage 儲存** | 每月 **5 GB** Standard Storage（**僅限美國 `us-central1`、`us-west1`、`us-east1` 三區**） | **隱藏細節**：`gcloud run deploy --source .` 會在同區域自動建一個 `run-sources-*` 原始碼暫存 Bucket！選 `us-central1` 才能連這個 Bucket 都 100% 免費（選亞洲/歐洲會扣不到 1 美分的儲存/傳出費）。 |
| **Artifact Registry** | 每月 **0.5 GB** 總儲存空間（切勿開啟付費的 Container Scanning 弱點掃描） | 單張映像檔約 150 MB，且 `deploy.sh` 自動套用專屬套件前綴清理規則，**只保留最新 2 版**並自動清除舊版。 |
| **Secret Manager** | 每月 **6 個有效版本**（`Enabled` + `Disabled` 合計）、**10,000 次讀取** | 只用 1 個密碼（`vertex-proxy-key`），冷啟動才讀一次；`--rotate-key` 綁定新版本號並自動銷毀超過最新 2 版的舊金鑰（`Destroyed` 免費；註：超過 2 次輪換前的極舊 Revision 因舊金鑰已銷毀將無法退回啟動）。 |
| **Cloud Build** | 每月 **2,500 分鐘**免費建置時間（預設 `e2-standard-2` 集區） | 建置一次不到 1 分鐘；日後改模型別名用 `--update-env-only` **完全不跑 Cloud Build**。 |
| **Cloud Logging** | 每月 **50 GiB** 免費日誌額度（保留 30 天） | 僅輸出極精簡啟動與狀態紀錄，個人使用遠低於上限。 |

---

## 快速開始：一鍵部署（`deploy.sh`）

`deploy.sh` 已針對各種 `gcloud` 環境設計防呆與冪等性（可重複執行不報錯）：
- 自動偵測 **Google Cloud Shell** 或本機終端機環境、檢查 `gcloud` 登入狀態與專案是否已綁定帳單（Billing）。
- 自動建立**最小權限自訂 IAM 角色（僅含 `aiplatform.endpoints.predict`，無法開 GPU 訓練或部署節點）**、隔離的專屬 Service Account、3 檔白名單 `.gcloudignore`、鎖定雜湊的依賴與映像檔 Digest，並預設開啟 `STRICT_MODELS=true`、關閉公開 `/docs` 與限制 `max-instances=1` / `concurrency=20`（非互動／CI 執行時自動隱藏明文 Key）。
- 若重複部署，自動保留雲端既有的 `MODEL_ALIASES`，並沿用既有 Service Account 與 Secret 金鑰（**不會每次重跑都多塞一個 Secret 版本吃掉 6 版免費上限**）。
- 只對當前腳本執行環境指定專案（不汙染本機全域 `gcloud config`），並自動產生暫存 YAML 環境變數檔（`--env-vars-file`），自訂別名就算包含逗號、分號或 JSON 也不會炸指令。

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

> [!TIP]
> **有需要其他模型隨時自己找 ID 更新上去！** 模型推陳出新極快（例如開源高 CP 值的 `qwen/qwen3-coder-480b-a35b-instruct-maas`、`moonshotai/kimi-k2-thinking-maas`，或未來新版 Gemini / DeepSeek），只要去 Vertex AI Model Garden 點 Enable 並複製出 `publisher/model-id`，隨時都能直接貼進 Agent 使用，或用 `./deploy.sh --set-model 別名=publisher/model-id` 3 秒掛上去！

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

## 最容易踩的 8 個坑（護住你的 10 美金避坑清單）

1. **手癢把 `min-instances` 設成 `1` 直接吃穿免費額度**
   只要開 1 台常駐執行個體，一個月會燒掉約 259 萬秒，瞬間衝破每月 18 萬 vCPU-秒免費上限開始扣你的 10 美金甚至刷卡。維持 `min-instances=0`，輕量 FastAPI 冷啟動約 1～2 秒幾乎無感。
2. **在 Console 網頁手動改設定時誤切到 Instance-based Billing**
   GCP 網頁介面有時預設勾選「Instance-based billing（執行個體生命週期計費）」，導致請求結束後等待縮容的閒置時間也在算錢。`deploy.sh` 已強制加上 `--cpu-throttling` 確保只在處理請求時算秒數。
3. **選了非美國區域部署，結果被 Cloud Storage 與傳出流量偷扣零頭**
   雖然 `asia-east1`（台灣）與 `europe-west1` 屬於 Cloud Run Tier 1 區域，但 `--source .` 自動建立的 Cloud Storage 原始碼 Bucket **只有美國三區（`us-central1`、`us-west1`、`us-east1`）享 5 GB 免費**，且 **1 GiB 免費網路傳出僅限北美**。想追求極致 $0.00 基礎設施請維持預設 `us-central1`。
4. **忘記清理 Artifact Registry 舊映像檔**
   每次重新執行 `gcloud run deploy --source .` 都會留下一份約 150 MB 舊映像檔，部署四次就超過 0.5 GB 免費額度。`deploy.sh` 已自動以 `packageNamePrefixes` 限定只清理本服務舊版（保留最新 2 版），且會無損合併保留同倉庫其他服務既有的清理規則；同時切記**不要手動開啟付費的 Container Scanning**。
5. **推理模型思考或長串流撞到 Timeout 導致「雙倍扣款」**
   注意兩個 Timeout 的語意不同：`UPSTREAM_READ_TIMEOUT`（預設 `600` 秒）管的是「首字思考等待／兩個 chunk 之間最長無回應時間」；Cloud Run 的 `--timeout`（新部署預設拉高為 `1800` 秒，最高可設 `3600` 秒；若為既有服務升級會保留原值，可手動加 `--timeout 1800` 更新）管的則是「整筆請求從頭到尾的總時長上限」。分開設定可避免大型重構串流超過 10 分鐘被硬斷線、觸發 Agent 自動重試而**重複扣兩次超大上下文輸入費**。
6. **上游報 `429` 卻被代理包成 HTTP `200` 導致 Agent 假死**
   `main.py` 在進入 `StreamingResponse` 前會先檢查 `upstream.status_code != 200`，一旦遇到速率限制（429）或參數錯誤（400）會原封不動還原狀態碼與錯誤內容，讓 Agent 正常觸發自動退避重試。
7. **MaaS 第三方模型沒先去 Model Garden 點「Enable」**
   像 DeepSeek 這類合作夥伴 MaaS 模型，首次使用前必須先到 GCP Console 的 **Vertex AI Model Garden** 頁面手動點一次 **Enable** 同意條款，否則就算 IAM 權限全對也會回 `403` 或 `404`。
8. **Model Garden 抵用金折抵準則（隨收隨付 MaaS 適用 ✅ vs. Marketplace 排除 ❌）＋止損防護**
   Google Developer Program 進階權益抵用金廣泛適用於 `CLOUD` 與 `GEO` 第一方 Google Cloud 平台服務（包含 Vertex AI），判斷模型能否折抵的方式如下：
   - **符合折抵資格（第一方 MaaS 或自行代管）✅**：凡提供依 Token 計費的**隨收隨付（Pay-as-you-go）MaaS 定價**（例如透過 Vertex AI API 直接呼叫的 **DeepSeek**、Llama、Claude 以及 Google 自家 Gemini 系列），用量皆直接計為 Google Cloud 基礎架構用量，**完全適用 $10 促銷抵用額**！
   - **不符合資格（第三方 Marketplace）❌**：若模型需要透過 **Google Cloud Marketplace** 訂閱外部軟體廠商授權或第三方 SaaS 合約，該筆屬於第三方費用，無法以促銷抵用額折抵。
   - **安全與花費封頂保護建議**：
     - `deploy.sh` 開箱即套用多層防護：**預設開啟 `STRICT_MODELS=true` 白名單**、**自訂最小權限 IAM 角色（僅含 `aiplatform.endpoints.predict`，無法開 GPU 訓練或部署節點）**、預設鎖定 `--max-instances=1` 與 `--concurrency=20`、擋掉 `n > 1` 倍數放大請求（`MAX_COMPLETION_N=1`）、關閉公開 `/docs` 與 `/openapi.json`、單次請求 body 上限 8 MiB、鎖定 base image digest 與無已知 CVE 的套件 SHA-256 hash，並以 `.gcloudignore` 嚴格限定只上傳 3 個建置檔案。*（若從舊版升級，請執行一次完整 `./deploy.sh --strict-models` 以遷移最小權限角色並開啟白名單。）*
     - 強烈建議**手動到 GCP Billing 建立兩組預算告警**（`deploy.sh` 刻意不越權修改你的帳單帳戶，請自行設定並確認收件信箱）：
       - **額度追蹤（不計入抵用金／原價）**：設 **$10**（50% / 80% / 100% 通知），掌握本月免費額度已用比例。
       - **信用卡防漏財（計入抵用金／扣除後實付）**：設 **$1**（50% / 100% 通知），正常折抵時實付 `$0` 不會吵你，但只要超額或某模型突然不能折抵開始真的刷卡立刻警報！
     - **硬性封頂與公開網址取捨**：預算告警僅寄信通知、不會自動斷電；若想硬性封頂，可到 **IAM & Admin → Quotas** 調降 Vertex AI 每分鐘請求／Token 配額上限。另因 Cloud Run 公開端點即使回 `401` 仍計入每月 200 萬次免費請求（架 Cloud Armor 月費 $18+ 美金不划算），請勿公開散播你的隨機 `*.run.app` 網址；若追求零對外暴露，可關閉公開存取並改在本機使用 `gcloud run services proxy` 轉發。

> [!WARNING]
> **帳單與抵用規則免責提醒（請自行承擔風險）**：Google 隨時可能無預警修改促銷抵用金條款、Free Tier 免費額度或調整某個 MaaS 模型的帳單 SKU 分類——**哪天某個模型突然改成不支援折抵，超出的費用就得自己看著辦（會直接刷你綁定的信用卡）！** 強烈建議部署後先跑一筆極小額測試、隔天進 **GCP Console → Billing → Reports** 確認有成功扣抵 Credits，並**務必手動完成上述「帳單（Billing）→ 預算與快訊（Budgets & alerts）」雙軌告警設定**，第一時間掌握扣款異常！

---

## 授權條款

[MIT License](./LICENSE)
