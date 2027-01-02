# Niffler Manual

[English](MANUAL.md) · [简体中文](MANUAL.zh.md) · 繁體中文

執行、設定和復原 Niffler harness 所需的一切，另加隨附元件的參考章節。設計理由見
[research/REBOOT.md](research/REBOOT.md)；線協議見
[WIRE.md](WIRE.md)；core/元件邊界見
[ARCHITECTURE.md](ARCHITECTURE.md)；進行中的工作彙總在
[PLAN.md](PLAN.md)。

> 🤖 AI 自動翻譯，可能與英文版存在偏差；以 [English](MANUAL.md) 為準。
> 章節標題保留英文，以便跨文檔錨點保持有效。
> 本檔案於 2026-09-23 由英文版（docs/MANUAL.md）完整重新生成。

## Human completion activity

互動用戶端可訂閱 `ev.activity`，並透過隱藏的唯讀工具
`activity_list {after?,limit?}` 補齊錯過的完成通知。這是用戶端介面，不向模型顯示。
每次重新連線都應完整分頁讀取每個對話的最新完成快照；游標是對話 ID，不是完成時間戳。
先訂閱再讀取，依每個對話的 `seq` 合併去重。離線期間的多個回合合併為一個未讀對話。
人類已讀標記由用戶端儲存，與代理通知確認分離；讀取清單不確認任何通知。
被終止的回合或持久化失敗可能沒有回執，這代表未知而非成功。結果狀態、當機視窗和
對話 ID 不可重用限制見 [WIRE.md](WIRE.md#human-completion-activity)。

## Contents

- [Layout of a running system](#layout-of-a-running-system)
- [Store engines](#store-engines)
- [State and configuration](#state-and-configuration) · [Environment variables](#environment-variables) · [The `.env` file](#the-env-file)
- [The bus in one screen](#the-bus-in-one-screen) · [Approvals](#approvals)
- [Shell guard and read masks](#shell-guard-and-read-masks)
- [Images (dropped and tool-produced)](#images-dropped-and-tool-produced) · [Context window](#context-window) · [Self-extension and component lifecycle](#self-extension-and-component-lifecycle)
- [Component ecosystem (`plugins`)](#component-ecosystem-plugins) · [Skills](#skills)
- [Provider registry (`provider`)](#provider-registry-provider) · [Fetch](#fetch) · [`grep` in detail](#grep-in-detail)
- [External MCP servers (`mcp`)](#external-mcp-servers-mcp)
- [Language servers (`lsp`)](#language-servers-lsp) · [Repository inspection (`git`)](#repository-inspection-git) · [Worktrees](#worktrees) · [Background processes (`processes`)](#background-processes-processes)
- [Progressive tool discovery (`discover`/`invoke`)](#progressive-tool-discovery)
- [Model catalog (`models`)](#model-catalog-models)
- [System prompt (`systemprompt`)](#system-prompt-systemprompt)
- [Observation and logs (`observe`, `logfile`)](#observation-and-logs)
- [Hooks](#hooks)
- [Fabric and subagents](#fabric-and-subagents)
- [Expert advisory peer (`expert`)](#expert-advisory-peer-expert)
- [Advisory discovery (`jev`) and the Von launcher](#advisory-discovery-jev-and-the-von-launcher)
- [Recovery](#recovery) · [The store](#the-store) · [Testing](#testing)
- [Starting and stopping](#starting-and-stopping) · [Common tasks](#common-tasks) · [Troubleshooting](#troubleshooting)

## Layout of a running system

| 路徑 | 內容 |
|---|---|
| `core/` | 控制平面：系統載具（`niffler.nim`：匯流排啟動、監督器、目錄、派送）＋會話執行器（`session.nim`）及其驅動的回合迴圈（`conversation.nim` — 最大的模組 — 加上 `compaction.nim`、`approval.nim`、`retry.nim`、`uireg.nim`、`tty.nim`） |
| `components/` | 隨附的元件原始碼 — 每個元件一個目錄（Nim、Go 和 TypeScript）；清單即下方的[隨附元件](#shipped-components)表，這是必須保持最新的部分。有兩個目錄不是匯流排公民：`components/nats` 建置 `var/bin/nats-server`，當匯流排必須啟動時由 core 生成；`components/ctxtest` 是巢狀呼叫測試（`t_fabric`、`t_agent`）為自己編譯的測試夾具 |
| `sdk/` | Nim SDK（`sdk/niffler`）＋`sdk/go`（Go）＋`sdk/ts`（TypeScript/Node.js，npm 套件 `niffler-sdk`）；`sdk/envelope.nim` 中的信封是產物 |
| `docs/` | 本手冊、線路規格（`WIRE.md`）、設定設計（`research/SETTINGS.md`）、core 邊界理由（`ARCHITECTURE.md`）、fabric 使用者指南（`FABRIC_GUIDE.md`）、待辦工作（`PLAN.md`）及 `research/`（設計歷史） |
| `manifest.yaml` | 啟動 manifest：core 生成哪些元件、重啟原則，以及選用的無狀態 `replicas` 數量；`--minimal` 將其篩選為 `store`、`bash` 和 `llm` |
| `var/` | **執行時狀態與建置產物，gitignored** — 包含持久儲存和基準資料，不可整體刪除 |
| `var/bin/` | 建置的二進位檔（系統 core ＋會話執行器＋元件），加上 `builder.build` 編譯的一切 — 代理建置的元件也落在此處，與系統元件並列。由 `make build` 重建 |
| `var/store.db` | 儲存的資料檔（SQLite 是唯一檔案型引擎）— **單一寫入者**：恰好一個 `store` 行程可以開啟它，並鎖定 `var/store.db.lock`（flock，行程崩潰時由核心釋放）。Core 還會在該 store 訂閱之前拒絕第二個 `store` PID 的匯流排准入（協作式，因此請一起升級並重新啟動 core 與 store；從不請求准入的舊二進位無法被隔離）。0.4.0 之前的 `var/barrel-db` 會在啟動時被拒絕，絕不會被覆寫 |
| `var/nats-url` | 最後生成的匯流排的匯流排位址；UI 橋接讀取它以找到 core |
| `var/nats-monitor-url` | 當 core 生成匯流排時的 HTTP 監控端點；對於重用/遠端匯流排則不存在 |
| `var/logs/`、`var/captures/` | 輪替的結構化日誌和明確的 observe 探針匯出（見[觀察與日誌](#observation-and-logs)） |
| `var/toolout/` | `bash` 溢出檔案（`<session>/<pid>-<epoch>-<counter>.out`），當命令的輸出超過內嵌上限時寫入 — `read` 可以分頁瀏覽的絕對路徑；1 小時後清掃，因此舊回合的路徑可能已不存在 |
| `var/approval-sources/`、`var/mcp-results/`、`var/review-receipts/`、`var/fabric-cache/`、`var/plugins/` | 核准提示負載、MCP 橋接結果、`review_receipt` 指紋、已編譯的 fabric 程式和已安裝的外掛複製 — 全部可丟棄 |
| `var/models/`、`var/processes/`、`var/repomap-tags/`、`var/fetch/` | 元件狀態：models.dev 目錄快取、背景程序記錄、repomap 標籤快取、溢出的 fetch 主體 |
| `var/nats-pid` | 生成的匯流排 core 的 pid（僅用於崩潰清理 — 執行中的 core 在退出時停止自己的匯流排） |
| `var/build/` | 代理建置元件的原始碼檔案（builder 的暫存目錄）：Nim 為一個 `<name>.nim`，Go 和 TypeScript 為整個專案目錄（`go.mod`、`package.json`/`tsconfig.json`、`node_modules/`、`dist/`）。它是代理建置元件原始碼的**唯一**副本 — 持久化的 `component` 記錄不攜帶任何原始碼，因此 `make clean` 保留此目錄（僅刪除編譯後的二進位檔） |
| `var/nimcache/`、`nimcache/` | 編譯快取；`make clean` 僅刪除這些快取和 Make 管理的二進位檔，保留儲存、基準結果、日誌、外掛和代理建置的原始碼 |

### Shipped components

| Component | Language | Manifest | What it does |
|---|---|---|---|
| `store` | Go | required | 匯流排上的文件儲存（`put/get/list/search/del`，基於 rev 的並行控制），另有 `put_many`——對單一 kind 的批次、全有或全無 `put`（單一交易；隱藏：core 和元件用它做批次複製，例如 fork 的逐字稿）。五個面向模型的工具都是 on-demand，`del` 還額外隱藏——core 刪除記錄，模型不能。引擎以同名註冊、工具集完全相同（`put`/`put_many`/`get`/`list`/`search`/`del`），每個引擎還有一個隱藏的 `selftest`（供 `/doctor` 使用）：`store-sqlite`（Go，SQLite + goose 遷移，`var/store.db`）是**預設**；`store-tidb` 仍可用 `NIF_STORE_BACKEND=tidb` 選擇——Nim/bitbarrel 引擎已在 0.4.0 移除，見[儲存引擎](#store-engines) |
| `bash` | Nim | required | 經典工具：帶逾時＋輸出上限的 shell 命令。命令作為其自身程序群組的領導者執行，因此逾時或取消的回合會殺死整棵樹（退出碼 124 / 130）— 沒有孤兒子程序。結果攜帶 `text`（一個 `(exit N)` 狀態行 — 非零 = 失敗；124 = 逾時，130 = 已取消，126 = cwd 無法進入（該工具也使用 126 表示找到但不可執行），127 = `bash` 不在 `PATH` 上，128 ＋信號表示命令殺死了自己（139 = SIGSEGV，143 = SIGTERM）— 後接合併的 stdout/stderr；這是 LLM 對話記錄顯示的內容）加上機器欄位 `exit_code`、`cancelled`，以及當過大輸出溢出到 `var/toolout/` 下的檔案時的 `spill {path, bytes, lines}`（絕對路徑在 `spill.path` 中；可用 `read` 分頁，1 小時後清掃）。`run_in_background: true` 將長時間執行的命令（伺服器、監看器）交給 `processes` 元件而非阻塞 — 見[背景程序](#background-processes-processes) |
| `repomap` | Nim | optional | 排序的工作區地圖（docs/research/REPOMAP.md）：約 1KB 的關鍵檔案及其關鍵定義，由 tree-sitter ＋原生 Nim 標籤圖與個人化 PageRank 建構（aider repomap 移植）。`repo_map {workspace?, focus?, mentionedIdents?, budget?}` 是 onDemand 且為讀取效應。工作區開啟自動附加（在 `ev.workspace.opened` 上的一個僅附加歷史條目）**預設開啟但受閘控**（`docs/research/REPOMAP-GATES.md`）：工作區必須至少有 50 個涵蓋檔案，且其渲染的地圖必須至少有 800 位元組、25 個符號和 5 個帶符號的檔案。小型/殘缺的地圖會被扣留並記錄為 `repo map withheld`；設定 `NIF_REPOMAP_AUTOAPPEND=0` 以停用附加。明確的 `repo_map` 工具無論這些閘門如何都可用。快取：`var/repomap-tags/`（以 mtime 為鍵）。選用元件 — 不存在意味著沒有地圖，其他一切不變。參數、標籤層級和附加負載：[`repomap` 詳解](#repomap-in-detail) |
| `processes` | Nim | optional | 帶有擁有者的長時間執行命令：`process_start`（分離，自有程序群組，立即返回一個 id）、`process_poll`（排空增量輸出）、`process_kill`（停止群組）、`process_list` — 見[背景程序](#background-processes-processes) |
| `builder` | Nim | required | 使用 `build {lang, name, source, files?, defines?}` 編譯代理撰寫的 Nim/Go/TypeScript 原始碼，並使用 `build_package {name, lang, sourceRoot, project, steps, artifact}` 建置 manifest-v2 外掛專案（受核准閘控，隨需）。套件專案保留自己的依賴 manifest 和鎖定檔；builder 暫存它們，僅展開受控的 SDK/輸出佔位符，執行有界的 argv 配方，驗證宣告的 `executable`/`node` 產物，並返回已發佈的二進位檔/執行時套件。配方可以組合工具鏈（例如 `npm ci` 後接 `wails build`）；配方使用有界的 argv 工具集，不能呼叫 shell 包裝器。`info` 返回 SDK 路徑、全域工具命名規則，以及兩種建置流程 |
| `llm` | Go | required | 串流聊天轉接器 — 三個隱藏工具，都不在會話的直接集合中：`chat`（一次推論，`ev.llm.token` 增量，取消；`runner` 豁免，逾時 `NIF_LLM_TIMEOUT_MS`）、`llm_resolve`（客戶端呼叫的無憑證解析探針）和 `llm_models_source`（`models` 目錄呼叫的 `x-models-source` v1 即時 id 來源）— 協定：OpenAI 相容的 Chat Completions、OpenAI Codex（ChatGPT OAuth）Responses 和 Anthropic Messages；`components/llm-openai` 中的 `llm-openai` 是最小非串流範例（它只讀取 `NIF_OPENAI_API_KEY`、`NIF_OPENAI_BASE_URL`、`NIF_OPENAI_MODEL` 和 `NIF_OPENAI_CONTEXT` — 不讀 `NIF_OPENAI_PROVIDER` — 且總是發送 `max_tokens: 32768`，一個沒有旋鈕的硬編碼值）；透過 `manifest.yaml` 換入它 — 在同一次編輯中將 `llm` 註解掉，因為 `chat` 是全域唯一的工具名稱，重複註冊會被拒絕；`make build` 無論如何都會建置 `var/bin/llm-openai`。除了聊天契約之外不要期望任何東西：沒有 `ev.llm.token` 串流，沒有取消，沒有 `finish_reason`，沒有 `llm_resolve`（core 對最後一個優雅降級） |
| `models` | Go | optional | models.dev 提供者/模型目錄、原子快取、嚴格解析，以及外掛修正/探索層（見[模型目錄](#model-catalog-models)） |
| `provider` | Go | optional | 儲存後端的 LLM 提供者註冊表：`provider_add`/`list`/`switch`/`active`/`remove`/`export`/`import`，訂閱 OAuth 登入（`provider_oauth_start`/`complete`/`cancel`），`ev.provider.switch` 通知 |
| `plugins` | Nim | optional | 生態系統前門：主題搜尋 ＋套件的安裝/更新/移除 |
| `skills` | Nim | optional | Agent Skills（SKILL.md）：探索、載入、資源存取、基於 git 的安裝/移除 |
| `fleet` | Nim | **不在 manifest 中** | 明確啟用的 SSH/Lima/Incus 部署與生命週期管理；核准門、私有身分回執，無 Python 執行環境依賴 |
| `fetch` | Nim | optional | 網頁內容擷取：http/https、HTML→文字擷取、帶檔案溢出的尺寸上限 |
| `locks` | Nim | optional | 會話工具的協作式寫入協調。檔案工具宣告路徑，萬用字元宣告其基底目錄，不透明寫入工具宣告子樹。唯讀工具與會話編排不持有外層宣告：巢狀工具分別取得。衝突回傳 `E_WRITE_BUSY` 並指出持有者。核准後才取得；會話租約至少涵蓋傳輸逾時加 60 秒（最少 10 分鐘）。終止回覆釋放租約，未知的逾時或取消結果保留到期。啟動復原失敗時拒絕寫入並可重試；持久釋放失敗保留宣告。記憶體索引寫穿至每個租約一份儲存文件。僅執行一個實例（不可複製）。元件缺席時不協調寫入。這不是 OS 沙箱：直接匯流排呼叫、分離程序、guest 原生 I/O 與其他框架實例不在保證範圍內。見 [WRITE-ARBITRATION.md](research/WRITE-ARBITRATION.md)。 |
| `edit` | Nim | optional | 檔案工具：`read`（規範的 `reads` 陣列 — 一次呼叫最多 12 個檔案/範圍（每項 2000 行、256 KB、每行 2 KB — 更長的行變成 `bash: sed -n …` 通知；每次呼叫總計 512000 位元組，剩餘部分報告為不會使批次失敗的每項錯誤），可分頁，單檔 `path` 語法糖；對超過 1000 行的檔案進行整檔讀取且其類型有語言伺服器時，改為返回 lsp 符號大綱 — 用 offset/limit 開窗，或用 `offset: 1` 無論如何整檔讀取，`NIF_READ_OUTLINE_LINES` 調整/停用 — 對本會話已完整讀取過且位元組完全相同的 ≥512 位元組檔案進行整檔重讀時，返回 `[unchanged] <path>: N bytes, M lines, digest <sha1>` 而非文字；`force: true`（或任何 offset/limit 視窗）強制重新傾印，且視窗讀取和小檔案總是重新傾印），`edit`（只改變*現有*文字檔 — 缺失路徑為 `E_NOT_FOUND`，空檔案為 `E_EMPTY`，兩者都指向 `write` 作為建立內容的方式；接受 `{old_string, new_string, replace_all?}` 對的 `edits[]` 陣列 — 沒有單獨的多重編輯工具 — 全部對照*原始*檔案匹配，檢查重疊和無變化，然後以一次原子重命名寫入；受保護的後備級聯是尾隨空白 → 縮排漂移 → unicode 標點 → 按 Levenshtein 相似度 ≥ 0.65 的區塊錨點 → 雙重轉義文字，且每一層仍必須恰好匹配一次；陳舊閘門位於匹配*之前* — 當會話最後觀察到的檔案摘要與磁碟不同（外部編輯，或讀取/寫入以來的 `bash` 變更），`edit` 以 `E_STALE` 拒絕而非匹配模型從未見過的文字：重新讀取並重做。無會話呼叫者（`cli`、其他元件）不被追蹤並跳過閘門），`write`（原子整檔：建立父目錄、跟隨符號連結、保留目標的權限、將負載上限設為 `NIF_WRITE_MAX_BYTES` = 900000），`undo_last_edit`（每檔單層 — 僅前一次編輯，不是堆疊 — 跨重啟持久化並以絕對路徑為鍵，精確還原內容、BOM 和行尾；當檔案在編輯後被修改或刪除時以 `E_UNDO_STALE` 拒絕，此時陳舊記錄被*丟棄*（重新讀取並向前編輯）；undo 記錄在檔案之前寫入，因此儲存失敗會以 `E_UNDO_UNAVAILABLE` 拒絕編輯而非失去還原能力；受核准閘控的變更）；錨定區塊移動位於 [niffler-hashline](https://github.com/gokr/niffler-hashline) 外掛中 |
| `lsp` | Nim | optional | 語言伺服器接縫：一個 `lsp` 工具 — `diagnostics`（無需測試執行的編譯器/lint 錯誤）、`documentSymbol`（檔案大綱：每個符號及其種類、名稱和一基位置）、`workspaceSymbol`（在伺服器索引上進行全儲存庫符號搜尋 — 模糊 `query`，跨檔案結果）、`goToDefinition`、`findReferences`、`goToImplementation`、`hover`、`warmup` — 加上 `lsp_servers`（列出合併的註冊表）和 `lsp_registry`（`add`/`remove` 一個條目，受核准閘控）— 在任何已配置的 stdio 語言伺服器上（預設為 gopls、nimtortoise、typescript-language-server、pyright、rust-analyzer、clangd、bash-language-server、jdtls、intelephense、solargraph、csharp-ls）。註冊表是資料（`$XDG_CONFIG_HOME/niffler-lsp/servers.json`）：新增語言是一個配置條目或代理可以自行進行的 `lsp_registry add` — 絕不是程式碼（AGENTS.md：語言無關的 core）。隨需工具 |
| `git` | Nim | optional | 唯讀儲存庫檢查：在固定 argv 上的 `git_status`/`git_diff`/`git_log`/`git_show`/`git_blame`（免核准；變更留在 bash 中）加上 `review_receipt` — 在 `var/review-receipts/` 下的本地 diff 指紋寫入/檢查對，用於推送前審查交接（絕不呼叫模型；當 diff 自收據以來已變更時檢查失敗）。隨需工具 — 工作者透過 `discover` ＋ `invoke` 到達它們，保持直接工具集精簡 |
| `agent` | Nim | optional | 子代理會話，九個工具：`agent_run`/`agent_spawn`（全新或延續的子項、背景工作、持久結算通知）加上 `agent_status`/`agent_wait`/`agent_stop`/`agent_steer`/`agent_ask`/`agent_notices`/`agent_list` — 見[Fabric 與子代理](#fabric-and-subagents) |
| `expert` | Nim | optional | 諮詢同儕：並行跟隨一個或多個會話，由 LLM 判斷，回合綁定的引導（見[專家諮詢同儕](#expert-advisory-peer-expert)） |
| `jev` | Nim | optional | 基於本機決策模型的建議式探索（docs/research/JEV-SPIKE.md）：`jev_recommend {task, query, kind: "tools"|"skills"}` 透過 `core.discover`/`skill_list` 取得全新候選清單，再詢問所設定的 System One 後端哪一項合適；`jev_suggest` 接受呼叫方提供的 1–24 項候選清單，`jev_decide` 提問原始類型化（`noul`/`choice`/`score`）問題。三者皆為隨需、讀取效應且**僅供建議** — 不授予任何權限、不載入 schema/技能、不呼叫任何東西；後端故障是失敗開放（fail-open）的結果，且機率值未經校準。僅限本機：`NIF_JEV_URL` 必須是回環 `/v1/systemone` 端點（不允許重導向）。後端（Von）由 `von` 啟動器啟動，或手動啟動 — 見[建議式探索（`jev`）與 Von 啟動器](#advisory-discovery-jev-and-the-von-launcher)。每回合的**影子**觀測預設開啟（`NIF_JEV_SHADOW=0` 關閉；`NIF_JEV_SHADOW_KIND`/`_SKILL_QUERY`/`_TOOL_QUERY` 可調整）並存入儲存 kind `jevshadow`，絕不進入會話；後端缺席時不寫任何記錄 — 一則警告，接著靜默冷卻 |
| `von` | Nim | **不在 manifest 中** | `jev` 背後 Von 決策執行時的受監督啟動器：由 `make build` 建置（`var/bin/von`），透過持久化的 `core.spawn` 記錄啟用（`make von-up`；`make von-down`/`core.remove` 停用），絕不自動啟動。以內核清理的子項（`setpriv --pdeathsig`）啟動 `var/jev-venv/bin/von`，會收養已在端點提供服務的 Von，並透過 `von_status` 回報 `starting`/`serving`/`absent`/`failed`。venv 缺失 = 一則警告加上誠實的 `absent` 狀態，於閒置接縫重新檢查（因此稍後的 `make install-jev` 會被發現）— 絕不崩潰循環。環境變數：`NIF_VON_BIN`、`NIF_VON_ARGS`、`NIF_VON_MODEL`、`NIF_VON_DEVICE`、`NIF_VON_HOST`、`NIF_VON_PORT`、`NIF_VON_POLL_MS`、`NIF_VON_BACKOFF_MAX_S` |
| `fabric` | Nim | optional | 可程式化工具呼叫：模型撰寫一個 Nim 程式來編排工具；只有其 `finish()` 值進入會話（見[Fabric 與子代理](#fabric-and-subagents)） |
| `grep` | Nim | optional (4 replicas) | ripgrep 後端的搜尋：`grep`（內容，path:line:match，直接，輸出有上限）和 `files`（排序列表，隨需）；感知 .gitignore，無需 shell 引號；無狀態佇列群組副本重疊同元件搜尋 — 參數、上限、退出碼和效應分類在 [`grep` 詳解](#grep-in-detail) |
| `systemprompt` | Nim | optional | 會話憲章：會話執行器每個會話從 `svc.systemprompt.call` 取得一次系統提示（見[系統提示（`systemprompt`）](#system-prompt-systemprompt)） |
| `compaction` | Nim | optional | 預設可替換的 `compaction_propose` 實作：驗證執行器擁有的分頁快照，選擇允許的切割，並返回結構化檢查點候選；只有執行器驗證並提交投影 — 該工具本身是 `hidden` ＋ `x-harness.runner: true`（讀取效應，120 秒），因此沒有模型見過它，只有執行器或其他元件呼叫它；當元件不存在或被殺死時，摘要關閉，確定性層級（修剪、兩個 stub 層級、按比例裁剪）仍然執行 — 階梯會降級，但不會停止 |
| `recall` | Nim | optional | 隨需的 `context_recall` 解析器，用於規範訊息、完整溢出文件和當前持久檢查點 — 加上 `mode: search`，對會話的整個規範歷史（包括被修剪/壓縮掉的消息）進行 grep |
| `cli` | Nim | — | 用於腳本/CI 的隨需匯流排驅動程式（`catalog`/`wait`/`call`/`install`/`doctor-runtime`）以及無頭回合驅動程式（`run`—— 附加至某個 home 或 `--own` 一個，串流或 `--quiet`，可選 `--export` 轉錄）— 一個從不發佈 `reg.publish` 的純客戶端，因此它從不出現在 `catalog` 中，且 `cli wait cli` 永遠不可能成功 |
| `console` | Nim | — | 隨需匯流排檢視器（在 stdout 上渲染每個信封） |
| `observe` | Nim | optional | 有界的即時匯流排環、監聽/追蹤探針、安全擷取匯出和 NATS 監控（見[觀察與日誌](#observation-and-logs)）— 全部十二個工具都是隨需的，且沒有一個宣告 `x-harness.effect`，因此 fabric 批次主機將甚至 `observe_events`/`observe_logs` 排程為寫入 |
| `logfile` | Nim | optional | 輪替的 JSONL 接收器和有界的持久日誌搜尋（見[觀察與日誌](#observation-and-logs)）— 兩個工具都是隨需的，且兩者都不宣告 `x-harness.effect`，因此 fabric 批次主機將甚至 `logfile_search` 排程為寫入 |
| `hooks` | Nim | off by default | 當選定的匯流排事件觸發時執行操作者 shell 命令（僅觀察；stdin 上的 JSON，環境配置；見[掛鉤](#hooks)） |
| `mcp` | Go | optional | 外部 MCP 伺服器（Model Context Protocol）：儲存後端的註冊表（`mcp_servers`/`mcp_search`/`mcp_add`/`mcp_edit`/`mcp_remove`/`mcp_refresh`），每個伺服器一個受監督的橋接（子項是單獨的 `mcp-bridge` 二進位檔 — `var/bin/mcp-bridge`，由 `make build` 建置，路徑可用 `NIF_MCP_BRIDGE_BIN` 覆寫；它沒有 manifest 條目，且絕不手動啟動）；工具成為可透過 `discover` ＋ `invoke` 到達的普通目錄工具（見[外部 MCP 伺服器](#external-mcp-servers-mcp)） |
| `nats-server` | Go | **not in the manifest** | 匯流排本身作為一等元件：官方 `nats-server` main 的忠實重建（固定在 `components/nats/go.mod`），由 `make build` 建置到 `var/bin/nats-server`，它是 Niffler **唯一**使用的匯流排 —— core 與測試套件都從 `var/bin` 解析它，刻意沒有 PATH 中的 `nats-server` 後備（開發複本若依賴外部二進位檔，測試的就不是任何使用者會執行的匯流排），因此不需要 NATS 先決條件。刻意*不是*匯流排元件 — core 在匯流排存在之前啟動它，它不註冊任何工具，且 `core.spawn` 無法啟動它。Niffler 新增一個旗標 `--max_payload <bytes>`（core 傳遞 8388608），並在 Linux 上設定 `PR_SET_PDEATHSIG` 使沒有孤兒匯流排比其載具活得更久。沒有什麼需要為它安裝 —— `make doctor` 報告 `nats-server: OK` 或解釋它由 `make build` 從原始碼建置 |

`components/` 不再包含 bash 示範：無 SDK 的 `dialog` 元件已移至 `examples/dialog/dialog.sh`，附有自己的 README，脫離隨附建置與 `make setup` — nats CLI 與 `zenity` 安裝器隨之退役（`jq` 作為一般 CLI 工具保留）。對照執行中的 harness 手動執行它（`bash examples/dialog/dialog.sh`）；它不在 `manifest.yaml` 中，沒有任何東西將它建置到 `var/bin`，`make doctor` 只是指向它。

`components/ctxtest/` 是每個元件一個目錄 = 一個隨附元件的例外：它是契約測試自己的夾具 — 一個 stub `chat` LLM 加上巢狀呼叫探針 — 測試自己編譯成註冊為 `ctxtest` 和 `ctxsink` 的二進位檔。它不在此表中，不在 `manifest.yaml` 中，且絕不由 `make build` 建置。

檔案工具選擇器中的相對 `glob` 模式以會話工作區為基準解析，包括 `read` 選擇項和 `replace_across`；絕對模式保持不變。沒有會話的獨立匯流排呼叫以 `NIF_ROOT` 為基準解析相對模式。`replace_across` 選取 `paths` 與 `glob` 的去重聯集，而非交集；512 個已選取檔案的上限不變。僅 glob 未匹配檔案時回傳 `E_NO_MATCH`，明確說明沒有修改。成功結果報告總次數、已修改/已選取數量和預覽；文字最多列出 24 個已修改檔案，並限制未匹配/缺失清單長度，結構化 `files`、`unmatched`、`missing` 保持完整。檔案工具結果文字中的工作區檔名使用相對路徑，外部檔名保持絕對路徑，機器欄位路徑不變。`edit` 伺服器端仍接受舊別名（標準欄位優先），但只公布 `old_string`/`new_string`；匹配、歧義與復原語義不變。

建議使用 `read {path}` 或 `read {reads: [{path, offset?, limit?}, ...]}`（最多 12 項），而非同時使用。兩者同時提供仍被接受，聯集/去重行為不變。選擇項限制不變，不能與內容項混用。每個會話在 edit 元件生命週期中的首次成功 `edit` 或 `replace_across` 修改會附加 `undo_last_edit` 探索提示，不會每次修改都重複。

### Bulk literal replacement (`replace_across`)
在一組已知檔案上做完全相同的字面量取代時使用 `replace_across`，無需預先讀取每個檔案。需要唯一上下文才能定位的修改請用 `edit`；需要計算、正規表示式或語法感知的改寫請用 `bash` 中的腳本。

```json
{
  "glob": "src/**/*.nim",
  "replace": [
    {"old": "relayBaseUrl", "new": "apiBaseUrl", "word": true},
    {"old": "old.example.org", "new": "api.example.org"}
  ],
  "min_matches": 1
}
```

**選擇與比對。** `paths` 提供明確檔案；`glob` 把檔案加入該集合（去重後的聯集，而不是交集）。相對選擇器按對話工作區解析。glob 支援 `*`、`?` 與遞迴 `**/`，不是完整的 shell 樣式語言。最多可選擇 512 個檔案。每條規則取代其字面量 `old` 的所有不重疊出現；`new: ""` 表示刪除。多行字串可用。`word: true` 要求兩側都有邊界，把字母數字與底線視為單字字元；這是文字比對，不是語意符號重新命名。規則按順序執行：先 `A` → `B`、再 `B` → `C`，會把原本的 `A` 也變成 `C`。未開啟 `resolve_vars: true` 時，`$` 保持字面量，正規表示式中繼字元、斜線與 `&` 同樣如此。

**先計劃再寫入。** 工具在修改任何內容之前先載入文字檔、計算取代次數與預期內容。沒有相符的檔案直接通過；明確指定但不存在的檔案會被回報。總數低於 `min_matches`（預設 1）時以 `E_NO_MATCH` 拒絕，且不改變任何內容；只有在確實希望空操作時才設為 0。閾值是彙總的，不是按規則或按檔案。被修改檔案的復原前置副本必須能放進每次呼叫 32 MiB 的預算，否則計劃被拒絕。二進位檔會被拒絕而不是被改寫。所有復原記錄必須在第一次寫入前持久化。

**寫入與復原。** 每個被修改的檔案都以原子方式寫入，並保留其 BOM 與換行風格。這一批**不是多檔案交易**：寫入過程中的 I/O 錯誤可能讓先前的檔案已被修改。每個成功寫入的檔案都有各自單層的、已持久化的復原項目；`undo_last_edit {path}` 會還原之前的位元組，但若檔案此後已被改動，則拒絕過期的復原。沒有自動的整批回滾。結果會回報總出現次數、按檔案/按規則的計數、完整的結構化 `files`、`unmatched` 與 `missing` 清單，以及有界的第一份檔案 diff 預覽。目前實作只為第一個被修改的檔案排入 LSP 診斷，而不是全部；請用適當的測試驗證完整的改動。

**為什麼優先於 shell 取代？** 它避免了 shell/sed 跳脫問題與 GNU/BSD `sed -i` 的差異，拼錯待查字串時會直接拒絕而不是靜默地零相符成功，保留格式，提供復原與結構化計數，並限制意外的廣泛改動。shell 腳本則需要自己明確實作這些保護。兩個工具都受核准閘門控管，並參與協作式寫入仲裁：`replace_across` 宣告其選中的路徑（glob 認領覆蓋萬用字元之前的基礎目錄），而不透明的 `bash` 會對整個對話工作區取得租約。兩者都不是針對外部寫入者的作業系統級圍籬。字面量取代不能替代正規表示式引擎、解析器或建置驗證；被選中的檔案是讀入記憶體，而不是串流處理。

### File pipelines

檔案工具透過 `save_as: "name"`（預設 `text`）或 `save_as: {name, from: "items.0.content"}` 明確擷取。只有 `resolve_vars: true` 才替換變數；否則 `$` 保持字面值，即使擷取時也是如此。值保存在會話標頭，runner 重啟後仍可用。工具歷史只收到報告實際 JSON 編碼大小的小收據，不重複複製內容。裸字串結果顯示原文而非 JSON 引號/跳脫；物件有 `text` 時投影該欄位。

僅在 `read` 擷取時，core 提供私有 `__capture: true` 並覆寫用戶端意圖；這繞過 unchanged/outline 捷徑，但不繞過大小限制。`__captureText` 與顯示 `text` 分離，保存原始來源視窗，不含分頁或延遲指令提示。省略位元組、超出 EOF，或非連續的 batch/select 頂層視圖使它為 null；擷取這些視圖報 `E_CAPTURE_UNAVAILABLE`。請縮小視窗，或明確擷取 batch 的 `items.N.content`、select 的 `items.N.contents.M` 單個原始區域。普通讀取的顯示與 unchanged 行為不變。不可用的項目/區域欄位也會拒絕擷取，而非保存 null；原始 select 區域每個最多 64KB，總計最多 512KB。這是選用檔案管線，不是巢狀呼叫 DSL；簡單迴圈和 codemod 留在 bash。

### `bash` in detail

上方的 bash 列是摘要；這是模型據以工作的契約。`bash {command, timeoutMs?, cwd?, run_in_background?}` 以全新程序群組的領導者身分執行 `bash -c <command>`（`$PATH` 解析，無覆寫），stderr 按到達順序合併到 stdout，子項繼承元件的環境（`NIF_ROOT`、`.env`、core 匯出的一切）和 stdin，且高於 stderr 的描述符在生成前關閉。每次呼叫全新 shell 意味著 `cd` 不持久；`cwd`（會話工作區）實現為 `cd -- <cwd> || exit $?`，因此缺失的工作區目錄會使呼叫失敗而非在別處執行。

兩種逾時不同：`timeoutMs` 限制命令（預設 120 秒，最多 570 秒），而 `x-harness.timeoutMs` 讓 core 等待回覆最多 600 秒。內部時鐘始終小於外部時鐘，因此命令逾時會殺死程序群組並返回退出碼 124 與已擷取的輸出。

輸出由兩個編譯期常數界定且**沒有環境旋鈕** — 元件中唯一的 `getEnv` 是 `NIF_ROOT`，因此更大的對話記錄預算意味著重建它：最多擷取 2,000,000 位元組，且最多 12,000 位元組的對話記錄到達模型，保留頭部和尾部並將中間替換為
`[... truncated <omitted> of <total> bytes (capped at <max>) — <hint> ...]`，
其中提示告訴*模型*縮小命令或分頁溢出檔案，而非告訴人類提高設定。更大的擷取溢出到 `var/toolout/`（絕對路徑在 `spill.path` 中，1 小時後清掃）。當完全無法擷取任何東西時 — 未終止的 heredoc、不平衡的引號 — 對話記錄攜帶
`[no output captured — the command failed to parse or start; check quoting and
heredoc termination]` 而非裸退出碼。Heredoc 本身受支援：包含 `<<` 的命令被包裝使重定向從自己的行開始。

取消具有該列描述的相同形狀，額外一點：`cancel.bash` 僅在其時間戳的 **30 秒**內被遵守，且對*不同*會話的取消被暫存 — 該會話的下一個排隊請求變成合成的 `(exit 130 — cancelled by request)` **而不執行命令**。退出碼是工具的契約：124 逾時，130 已取消，126 cwd 無法進入，127 `PATH` 上沒有 `bash`，128 ＋信號表示殺死自己的命令。`bash` 不宣告 `x-harness.effect`，因此 fabric 批次主機將其分類為**寫入**並獨佔執行它，絕不在讀取並行上限內。

### `repomap` in detail

上方的 `repomap` 列是摘要。`repo_map` 工具是僅可探索的 — 不在會話的凍結直接集合中，可透過 `discover` ＋ `invoke` 到達 — 攜帶 `x-harness.effect: read` 且無需核准。合格的工作區在開啟時透過僅附加歷史接收一個地圖；更小或殘缺的工作區什麼都得不到，除非模型要求。`budget` 以 token 為單位，預設 1024，最多 4096。

`focus` 圍繞會話正在處理的檔案對圖進行排序 — 並省略它們自己的定義，因為它已經有它們 — 而 `mentionedIdents` 提升路徑或定義與任務命名的符號匹配的檔案。

標籤涵蓋範圍是兩層：Go、Python、TypeScript、JavaScript、C、C++、Rust 和 Ruby 用 tree-sitter（文法內嵌在 `components/repomap/csrc/` 下，每語言查詢在 `components/repomap/queries/` 下），以及 `.nim`/`.nims` 用原生 Nim 標籤器，因為 Nim 文法的生成解析器是 40 MB。這些層之外的副檔名不貢獻符號，因此無法標籤的語言的地圖是空的而非錯誤的。

餵給圖的人口普查走訪工作區一次，跳過隱藏目錄、`docs/`、`var/`、`logs/`、`vendor/`、`node_modules/`、建置輸出（`dist/`、`build/`、`target/`、`nimcache/`、…）和其他垃圾目錄，並在 5000 個檔案或 5 秒後停止。單次建置在工具的 120 秒信封內上限為 90 秒。因此僅文件或否則很小的工作區映射為空 — 附加路徑記錄 `repo map withheld`，且工具回答 `No map: …`。

**附加注入什麼。** 每個會話一則使用者角色訊息：一個方括號前言命名工作區並警告它是會話開始時拍攝的快照，然後是地圖。它進入普通的僅附加歷史 — 執行器在會話的下一個 LLM 請求之前將其折入，絕不進入凍結前綴 — 因此稍後的壓縮可能修剪掉它，且 `repo_map` 隨需重新建立它。元件將完成的地圖發佈到 `svc.session.<id>.map`（執行器的排空主體）；它然後進行的附加對觀察者可見為 `ev.session.<id>.map
{sessionId, workspace, bytes}`。

### `grep` in detail

上方的 `grep` 列是摘要。兩個工具都以固定 argv 執行 ripgrep — 模式作為 `--` 之後的參數傳遞，絕不通過 shell — 因此引號、反斜線和空格無需轉義，這是相對 `bash grep` 的可靠性優勢。`rg` 透過 `PATH` 解析；當它缺失時兩個工具都以退出碼 127 回答並附帶指向 `bash grep -rn` 的安裝提示。`.gitignore` 和隱藏/二進位檔案預設跳過，`hidden: true` 新增隱藏檔案而 `.gitignore` 仍適用，且 `glob` 縮小而不取消隱藏。`path` 在派送時相對於工作區。會話結果文字中的檔名相對於工作區，匹配來源文字不改寫；外部檔名與獨立呼叫輸出仍使用絕對路徑。

`grep {pattern, path?, glob?, context? (≤50), case_insensitive?, hidden?,
max_results? (default 200), timeoutMs? (default 30000)}` 返回 `path:line:match`
行；`files {path?, glob?, hidden?, max_results? (default 500), timeoutMs?}`
返回排序的路徑。`max_results` 上限為 10000 行，文字上限為
32 KB（保留頭部和尾部，並附標記說明切掉了多少），且長於 300 欄的行被省略為 `[Omitted long matching line]`（rg 的 `--max-columns 300`）。`exit_code` 是契約：0 匹配，1 無（`[no
matches]`/`[no files]`），2 錯誤正則，124 逾時，127 rg 缺失。`grep`
宣告 `parallel: true` 而 `files` 不宣告，且兩者都不宣告
`x-harness.effect` — fabric 批次主機將兩者排程為寫入。四個
無狀態 manifest 副本透過一個佇列群組服務它們。

### Minimal boot profile (`--minimal`)

正常 manifest 是完整的、自我擴展的載具。對於最小有用的持久執行時，啟動：

```bash
./var/bin/niffler --minimal
```

這將 manifest 啟動集篩選為恰好三個服務元件：

- `store` — 會話/訊息持久化和元件記錄
- `bash` — 一個通用機器工具
- `llm` — OpenAI 相容的模型存取和串流

Core 和 NATS 仍然執行，且第一個會話啟動其正常的臨時
`var/bin/session <id>` 執行器。`builder`、`plugins`、`skills`、`fetch`、
`models`、`provider`、專用檔案工具和觀察/日誌不啟動。透過 `core.spawn` 建立的持久化元件刻意不還原，但它們的儲存記錄不被刪除；稍後的正常啟動還原它們。最小模式只是啟動設定檔，不是原則邊界 — 呼叫者仍可在執行期間使用 `core.spawn`。

因為 `provider` 和 `models` 都不存在，正常會話回合直接從 `NIF_OPENAI_API_KEY`、
`NIF_OPENAI_BASE_URL` 和 `NIF_OPENAI_MODEL` 解析後端。當確切的上下文視窗重要時設定 `NIF_OPENAI_CONTEXT`；否則 `llm` 使用其小型內建模型表然後是 128K 後備 — 但該表仍列出已停用的 `deepseek-chat`/`deepseek-reasoner` id，因此 `NIF_OPENAI_CONTEXT` 是當今 DeepSeek 上唯一正確的答案。

```bash
NIF_OPENAI_API_KEY=sk-... \
NIF_OPENAI_BASE_URL=https://api.deepseek.com/v1 \
NIF_OPENAI_MODEL=deepseek-chat \
NIF_OPENAI_CONTEXT=1000000 \
./var/bin/niffler --minimal
```

自動啟動的 harness 使用正常設定檔。要讓用戶端使用最小設定檔，先啟動上述命令然後啟動 `niffler-tui`；它會連接到現有的 core。`--minimal --recover` 也有效：復原先重建並清除生成的元件記錄，然後啟動三元件設定檔。這只是執行時選擇；`make build` 仍建置完整的隨附集。

### Session runners

一個會話 = 一個程序（`var/bin/session <sessionId>`），由系統載具隨需生成。客戶端持續呼叫 `svc.core.call`（工具 `session`）；系統確保每個會話 id 一個執行器並將回合轉發到 `svc.session.<sessionId>.call`。該轉發是非同步的 — core 的泵擁有收件匣 — 因此一個長回合不能阻塞另一個會話的執行器；就緒是執行器出現在目錄中，在生成後輪詢最多 10 秒。執行器是受監督的子項（重啟原則 `never`），且這是字面意義的：死掉的執行器不被重啟 — 下一個會話呼叫從儲存重新確保它，且屍體在等待中途被收割使替換立即生成。它宣告自己為元件 `session-<id>` 且零工具，啟動時從 `catalog {op: snapshot}` 播種其目錄，寫入會話標頭使會話在其第一則訊息之前可見，並發出與經典 core 內迴圈相同的 `ev.session.<id>.*` 事件。會話是臨時的：歷史存在儲存中，因此全新的執行器在下一次呼叫時恢復會話。`NIF_RUNNER_IDLE_S`（預設 600 秒）內沒有會話呼叫的執行器優雅退役並在下一次呼叫時重新建立；閒置時鐘在回合完成時蓋章，因此長回合算作活動而非閒置。退役的執行器先排空再離開：閒置上限過後，它會繼續服務一個短暫寬限期（最多 0.5 秒），刷新並處理已排隊的呼叫（真實的呼叫會重置閒置時鐘），然後才取消訂閱並刷新 UNSUB，最後發佈 `reg.depart`。core 在轉發前會泵取目錄並重新檢查執行器是否存活；若轉發仍遇到剛退役的執行器（NATS 無回應者），它會移除過時的註冊並將呼叫重新路由一次到新的執行器，而不是讓呼叫失敗。格式錯誤的呼叫信封會收到 `bad-envelope` 回覆（盡可能搶救其頂層 id），而執行器繼續服務。殺死執行器只殺死該會話 — 程序是隔離單位。回合也絕不雙向巢狀。除了 `.call` 之外，執行器服務五個每會話主體，每個攜帶相同的會話 id：`.steer`（回合中引導）、`.advise`（專家建議，從閒置槽回答）、`.map`（repomap 自動附加）、`.diag`（由 `edit` 推送的非同步診斷）和 `.tool`（fabric 和子代理使用的巢狀會話呼叫代理）。

刪除會話是一個受閘控的 core 工具，對 LLM 隱藏：`conversation_delete` 先停止該會話的執行器（否則執行中的回合會復活記錄），然後移除標頭、訊息、凍結工具集、子代理血統和工作記錄。

stdin/stdout tty（`make run`）是**管理 shell**，不是會話 UI：它只檢查載具本身 — `help`、`status`、`catalog`、`tools`、`sessions`、`exit` — 帶有方向鍵歷史和 tab 補全（見 `core/tty.nim`）。LLM 聊天位於 `niffler-tui` 終端客戶端和網頁 UI 中；腳本透過 `cli` 元件進行。

### Clients and the UI registry

每個互動式前端在匯流排上註冊為零工具元件並保持租約存活：core 的隱藏 `ui` 工具 — `register`、`renew`、`release`、`owner`，加上用於每會話擁有權的 `claim`/`release_session` — 追蹤哪個視窗擁有哪個會話（名為 `ui` 的元件是桌面橋接，不是此工具）。租約持續 20 秒，且過期租約在每個請求上惰性清掃 — 不存在計時器執行緒。顯示編號（「Niffler 1」、「Niffler 2」）在載具的生命週期內單調遞增。這是協調，不是認證：它決定哪個視窗渲染會話，僅此而已。在 `/restart` 之後，繼任者從交接記錄（TTL 120 秒，以匯流排 ＋工作區為鍵）採用其前任的 ui id，因此會話及其「Niffler N」標籤存活。

### Store engines

儲存的**匯流排契約就是產物本身**：`put/put_many/get/list/search/del`、`expectRev` 樂觀並行控制、依 id 排序的清單（docs/WIRE.md）。兩個引擎實作該契約，並以元件 `store` 註冊，提供完全相同的工具——消費者永遠不會知道目前執行的是哪個引擎。選擇是啟動時的一次決定：`NIF_STORE_BACKEND=sqlite|tidb`（預設 `sqlite`）；core 據此解析清單條目中的二進位，遇到未知值則拒絕啟動。從未建置的二進位只會發出警告（store 是 `required`，core 就此停下），絕不會被靜默替換為另一個引擎的資料庫。

**`search`** 是伺服器端過濾器（`{kind, query, limit?, after?}` —— 不下載整個 kind，即可依 id/標題尋找工作階段、依內容尋找訊息；niffler-tui 的 `/session` 使用它）。語意在每個引擎中都是契約：依 kind 劃分的索引欄位（conversation = id + title，message = id + content 與 reasoning 文字（單文件上限 16KB），其他 kind 僅 id）、每個查詢詞的大小寫不敏感**前綴**匹配（AND），非字母數字字元一律無作用，因此使用者輸入無需轉義；排序/游標/上限沿用 `list` 的規則。引擎只在應答方式上不同：**sqlite** 維護一個 FTS5 索引（`docs_fts`，rowid 與 `docs` 共享，與文件在同一交易中維護；啟動時兩者不一致就從 `docs` 重建 —— 衍生狀態，可安全丟棄），而 **tidb** 沒有索引，依 id 順序掃描該 kind 並套用相同的匹配器（結果等價，每次呼叫 O(kind 中的文件數)）。

- **sqlite**（預設，`var/bin/store-sqlite`，Go）：在 SQLite 上實作同一份文件契約。文件以 JSON TEXT 原樣存放；`put` 是單一原子陳述式（doc 與 rev 一起移動——KV 引擎的雙鍵崩潰窗口不復存在）；schema 透過內嵌的 goose migration 管理；cgo 驅動程式（`mattn/go-sqlite3`，編譯進 `sqlite-vec`——唯一前置條件是 C 編譯器，而 Nim 本就需要它；建置目標使用 `CGO_ENABLED=1 -tags sqlite_fts5`，該 tag 是必需的，因為 mattn 預設關閉 FTS5 而 `docs_fts` 依賴它）。啟動時會印出 `vec_version()`，因此遺失擴充功能的建置會明確失敗，而不是悄悄失去向量搜尋。資料檔 `var/store.db`（WAL），可用任何 SQLite 工具檢視（`sqlite3 var/store.db 'select kind, count(*) from docs group by kind'`），也可從 DuckDB 以唯讀方式掛載以進行離線分析。自 context compaction 落地後即為預設：context projection 需要原子寫入與可範圍讀取的清單（docs/research/COMPACTION.md §2）。SQLite pragma 是程式碼內建、不可配置（`_txlock=immediate`、WAL、`synchronous(NORMAL)`、10 秒 `busy_timeout`、單一連線池），且 goose migration 會在啟動時自動套用。
- **tidb**（`var/bin/store-tidb`，Go）：透過 MySQL 協定（go-sql-driver）實作同一份 schema——一個網路共享的儲存，任何數量的 harness 都能從中提供服務。`NIF_STORE_TIDB_DSN` 指向叢集（`root@tcp(host:4000)/niffler`；單節點 docker：`docker run -p 4000:4000 pingcap/tidb`）。`value` 維持 MEDIUMTEXT，而非原生 JSON 型別——二進位 JSON 會正規化鍵順序與數字精度，破壞原樣文件契約；索引查詢日後會以 TEXT 上的生成欄位形式到來（一個 goose migration）。`kind`/`id` 為 utf8mb4_bin：位元組精確相等、位元組序清單排序，以及大小寫敏感的 LIKE 前綴（與其他引擎的契約對等）。無 flock——叢集依設計即為共享狀態；資料列鎖（`SELECT … FOR UPDATE`、悲觀式交易）仲裁寫入者，而 rev 計數器仍是樂觀並行控制的檢查。也可對純 MySQL 8 運作。DSN 使用者需要 goose 建立其版本表並套用 migration 所需的權限；連線/讀取/寫入逾時為硬編碼（5 秒 / 60 秒 / 30 秒），且引擎持有單一連線池連線（單一會話，因此 `FOR UPDATE` 交易的陳述式會保持在一起）——同一叢集上的 N 個 harness 持有 N 條連線，不共享連線池。

除了 root 與引擎選擇之外，引擎不接受任何配置：檔案路徑、鎖路徑、pragma、逾時與連線池大小皆為程式碼內建（`NIF_ROOT` 決定 root，`NIF_STORE_BACKEND` 決定引擎，`NIF_STORE_TIDB_DSN` 決定叢集）。

檔案型引擎（`sqlite`）以相同方式強制單一寫入者：一個行程擁有該檔案（flock；行程崩潰時由核心釋放），其他所有行程只講 envelope。`tidb` 沒有可鎖的檔案——叢集按設計就是共享狀態，列鎖加上 rev 計數器在多個 harness 之間仲裁。

無論使用哪個引擎，core 每條匯流排只接納一個 `store` 行程：兩個引擎都會在訂閱前請求准入，第二個 store PID 會被拒絕並中斷連線——即使它來自另一個 root 並擁有自己的資料檔（見 [WIRE.md](WIRE.md)「Subjects」）。

`list` 是**一頁**，不是完整檢視：`limit` 預設為 100，並被限制在 1000 以內，回覆帶有 `hasMore` 以及 `nextAfter` id 游標。將 `nextAfter` 作為 `after` 傳回以走完其餘部分——`after` 為排他性，而當 `hasMore` 為 false 時 `nextAfter` 不存在。儲存保留完整歷史，因此一段長對話無法容納於單次呼叫；core 自身的全 kind 讀取（resume、`session_info`、`conversation_delete`）會自動分頁。

儲存契約是對每個引擎執行同一套測試：`make test-store`（預設引擎）、`make test-store-tidb`（需要 `NIF_STORE_TIDB_DSN`，否則印出 SKIP）；`t_store_paging` 釘住 resume 與 migration 所依賴的 `after`/`hasMore`/`nextAfter` 游標語意。

### Barrel storage was removed (0.4.0)

**barrel 儲存已在 0.4.0 移除。** Nim/BitBarrel 引擎（`var/bin/store`、`var/barrel-db`）與 `niffler-store-migrate` 工具都已刪除。儲存引擎現在只有 **SQLite**（預設，`var/store.db`）與 **TiDB**；切換引擎依然不會搬移資料，因此歷史位於 `var/barrel-db` 的 harness 會拒絕啟動，而不是開啟一個空的 `var/store.db` 並看起來像遺失了所有對話：

```
core: this harness has conversation history in var/barrel-db, but barrel
      storage was removed in 0.4.0 — the engines are SQLite (default) and
      TiDB now.
core: nothing was modified; var/barrel-db is untouched.
core: move that history with an older Niffler (0.3.x shipped
      niffler-store-migrate), or start this checkout on a fresh SQLite store.
```

要搬移這些資料，請使用 **0.3.x 檢出**：`niffler-store-migrate --root <root>` 離線執行（自帶私有 NATS 伺服器與 store 行程，絕不改動來源資料），把探測到的每一類文件重放進全新目標並逐類驗證。遷移完成的根目錄會在 `var/store.db` 旁邊原樣保留 `var/barrel-db`；確認結果無誤後，你可以自行刪除舊檔。

## State and configuration

Niffler 沒有單一設定檔。環境用於啟動決策，儲存文件與對話標頭保存持久選擇，使用者/專案檔案保存可編輯設定，客戶端保存顯示狀態。`var/` 同時包含持久資料與可重新產生的輸出：**絕不要整體刪除**。`make clean` 只刪除二進位檔與編譯器快取，保留資料庫、執行個體識別、基準結果、外掛與 `var/build/` 中的代理原始碼。清理後需用 `builder.build` + `core.spawn` 重建代理元件；不再需要的記錄可用 `core.remove` 刪除。

| Where | What | Lifetime |
|---|---|---|
| **Environment / `.env`** | 所有 `NIF_*` 變數（下表）：開機與匯流排、LLM 連線、各元件調校。`.env`（root，gitignored）存放機密與本機覆寫；shell 環境優先；含預設值的參考副本在 `.env.example` | 行程生命週期——元件在開機時讀取環境一次，因此變更需要 `core.kill` + `core.spawn`。*在啟動 core 的 shell 中匯出*的變數會被每個子行程繼承，改為需要重啟 harness |
| **The store**（kind 表見 [The store](#the-store)） | 對話標頭、訊息、`provider` 註冊表（含憑證）、凍結的每對話工具集、slash 表、plugin/component 安裝記錄、subagent 工作/血統記錄、fabric 程式、MCP 伺服器配置 | 持久——harness 的資料庫 |
| **Conversation header**（`conversation` kind） | 每對話選擇：provider、providerOverride、model、modelOverride、thinking、profile、title、預算/token 計量——透過 `session` 呼叫設定（UI 中的 `/model`、`/effort`），並在回合結果中回顯 | 每對話 |
| **Home / project files** | skills: workspace `.agents/skills` > `~/.agents/skills` > bundled `skills/` (compiled fallback); LSP registry `~/.config/niffler-lsp/servers.json` (`NIF_LSP_REGISTRY`) | durable, user-editable |
| **Edit undo + seen state** | 不再是家目錄檔案：每個（對話，檔案）一個 **store 文件** —— 類型 `edit-undo`（上次編輯前的位元組，供 `undo_last_edit` 使用）與 `edit-seen`（已觀察的摘要/大小/行數，用於未變更讀取 stub 與 `E_STALE` 閘門），id 為 `<session>:<絕對路徑>`。作用域限於擁有它們的對話，並隨對話一併刪除（`conversation_delete` 會清理這兩種類型）。它們曾共用一個 `$XDG_CONFIG_HOME/niffler-edit/undo.json`，每次修改都整體重寫——機器全域、無上限，也是 27 檔案批次替換曾佔用 edit 元件泵 53 秒的原因。刪除這些文件只會失去 undo 歷史與讀取 stub，絕不會失去檔案內容 | 持久，store 支撐 |
| **`var/`**（gitignored） | `bin/` 建置的二進位檔、`logs/` 匯流排 JSONL 與各元件 JSONL（`.1`…`.N` 輪替）加上子行程日誌、`models/` 目錄快取、`nats-url`/`nats-pid` 匯流排認領、`processes/` spool（每次啟動的 `pN.out`/`pN.err`，開機時清空；id 從持久化計數器繼續，而非從 `p1` 重新開始）、`repomap-tags/` 每檔案標籤快取（以絕對路徑的 sha1 為鍵的 `{mtime, tags}` JSON；空結果永不快取）、`fetch/`、`captures/`、`store.db`（SQLite 引擎的檔案）加上其 `.lock`，同一時間只能由一個 `store` 行程持有 | 持久資料與可重新產生輸出混合；絕不要整體刪除 |
| **Browser localStorage** | 僅顯示：reasoning/工具卡詳細程度、locale（`niffler-think`、`niffler-tools`） | 每瀏覽器 |
| **Repo files** | `manifest.yaml`（隨附的元件註冊表）、`skills/`（內附 skills）、建置檔（`config.nims`、`*.nimble`、`Makefile`） | 版本化 |

值得知道的優先順序規則：shell 環境勝過 `.env`；作用中的 `provider` 勝過 `NIF_OPENAI_*`；對話凍結的工具集快照勝過即時目錄（這正是讓 resume 位元組穩定的原因）；skill 樹的遮蔽順序為專案 > 內附 > home > config。`lsp` 元件另外將建置檔（`go.mod`/`go.work`、`tsconfig.json`/`package.json`、`*.nimble`/`config.nims`、`Cargo.toml`）視為 repo *標記*——是從哪裡開始走訪，而非它解析的配置，而 `repomap` 則將這類標記檔列為其地圖中的裸項目；`skills` 只使用固定目錄。

此表的環境變數部分，是候選要移入儲存、成為全域設定並搭配 `/settings` 指令的部分——其設計（優先順序 `conversation header > store settings > env > code default`、哪些鍵在第一階段移入、哪些永遠留在環境）見 `research/SETTINGS.md`。

## Environment variables

所有元件都會載入 harness root 的 `.env`（絕不載入工作目錄的——見[`.env` 檔案](#the-env-file)）並繼承 core 的環境。`NIF_BIN_DIR`、`NIF_BUILD_LOCK`、`NIF_STORE_BIN`、`NIF_REPO_ROOT` 與 `NIF_LSP_BIN` 是僅供建置與腳本使用的旋鈕（`NIF_NATS_CLI` 是例外——樹內 bash 示範 `examples/dialog/dialog.sh` 將它讀作最後手段的 nats CLI）：它們引導 `make` 與 `scripts/`，且絕不會被隨附的元件查詢——僅供測試的 `ctxtest` fixture 會讀取 `NIF_REPO_ROOT` 以載入 fabric 範例——因此它們不屬於下表的執行時部分。`NIF_LSP_BIN` 在那裡仍有一列：它是 `make install-lsp` 的目標目錄，其預設值（`~/.local/bin`）也是 `lsp` 元件會搜尋的。完整集合：

| Variable | Meaning | Default |
|---|---|---|
| `NIF_ROOT` | harness root（repo）。core 在未設定時從其二進位檔位置推導，並為所有子行程設定它。元件用它來尋找 SDK、`var/`、`.env`。每個元件都以 **cwd = NIF_ROOT** 執行，因此 agent 的 `bash pwd` 永遠是 home——無論你從何處啟動 harness | `<binary location>/../..` |
| `NIF_BASH_SANDBOX_MAP` | `<absolute-dir>=<image>` 列（依命令 `cwd` 的最長相符前綴生效；項目與 `cwd` 以解析後的真實路徑比較，因此符號連結拼寫也能相符），讓 `bash` 工具把每道命令——前景與 `run_in_background` 皆同——以 `docker run --rm --network none` 執行，只把該工作區根綁定掛載到同一路徑（映像的工具鏈與快取、工作區，別無他物）。由託管基準測試通道寫入（DeepSWE 移植）；`cwd` 對不上任何項目時呼叫會大聲失敗（exit 125），而不是在無沙箱的情況下執行。優先於 `NIF_BASH_NET` | 未設定 |
| `NIF_BASH_CONTAINER_MAP` | `<absolute-dir>=<container>` 列，與 `NIF_BASH_SANDBOX_MAP` 一起讓相符的命令在一個**持久**的離線容器中執行，而不是每道命令都 `docker run --rm`：以 `docker exec --user <主機uid>:<主機gid>`、`HOME=/root`、相符的工作區為工作目錄執行，因此 `/tmp`、快取、背景服務與主機端的編輯/git 擁有權在呼叫之間保留。相符的沙箱根沒有容器項目時拒絕（exit 125），而不是退回主機。由託管基準測試通道寫入；未設定 `NIF_BASH_SANDBOX_MAP` 時忽略 | 未設定 |
| `NIF_BASH_SANDBOX` | `on` 讓每道**前景** `bash` 命令都經過 `niffler-sandbox` 啟動器（見[Shell guard and read masks](#shell-guard-and-read-masks)）：工作區在自己的路徑上可寫，主機其餘部分以唯讀方式綁定掛載，`/tmp` 私有、`/proc` 全新，無網路、無匯流排。`off`（預設）表示不啟用守護。其他任何值都會拒絕。工作區來自 runner 的會話內容，否則用 `NIF_BASH_SANDBOX_ROOT`；受守護的 `run_in_background` 呼叫會被拒絕，而不是在無守護下執行；此守護也不能與 `NIF_BASH_SANDBOX_MAP` 併用 | `off` |
| `NIF_BASH_SANDBOX_ROOT` | 給**沒有**會話內容的受守護命令（裸 `cli` 呼叫）用的工作區路徑。對話回合本身會提供工作區，所以這只用於直接的匯流排呼叫 | 未設定 |
| `NIF_BASH_SANDBOX_MASKS` | 由維運者管理的精確路徑，每列一個（絕對路徑，或相對於工作區），對讀**與**寫都隱藏：`read`、`grep`/`files`、`repomap` 與技能資源都會拒絕它們，符號連結與硬連結別名同樣被拒絕，shell 守護會在每個路徑上綁定 `/dev/null`，使受守護的命令也無法讀取。無論是否啟用 shell 守護都生效。遮罩就是遮罩，不是機密性邊界：它移除本來會被傳回的內容，但無法隱藏躲在未宣告路徑後面的同一批位元組，也無法隱藏設定之前已經取走的副本。已設定但不存在的路徑會被拒絕，而不是悄悄放棄保護 | 未設定 |
| `NIF_SANDBOX_BACKEND` | `landlock` 強制使用 Landlock 後端，而不是優先 bubblewrap。Landlock **只限制寫**——讀不受限制——因此它是降級選項，探測輸出會在詳情列說明這一點 | 自動（優先 `bwrap`） |
| `NIF_SANDBOX_ALLOW_DEGRADED` | `1` 表示在 bubblewrap 不可用時接受只限制寫的 Landlock 後端（Ubuntu 23.10+ 常見，因為 AppArmor 拒絕非特權使用者命名空間）。未設定時，無法兌現完整承諾的主機什麼也不執行並說明原因——沒有靜默降級 | 未設定 |
| `NIF_BWRAP` | `bubblewrap` 二進位檔的路徑，覆寫 `PATH` 查找（測試與非標準安裝） | `PATH` |
| `NIF_BASH_NET` | `off` 讓 `bash` 命令執行在主機 `unshare` 網路命名空間中（loopback 可用，無路由）——輕量變體，僅在 `NIF_BASH_SANDBOX_MAP` 未設定時使用；需要非特權使用者命名空間（Ubuntu 的 AppArmor 在無 root 時拒絕）。非 Linux 或沒有 `unshare` 時，呼叫會失敗（exit 125） | 未設定 |
| `NIF_INSTANCE_ID` | 本實例穩定的文件擁有者身分（32 位小寫十六進位）。未設定 → `$NIF_ROOT/var/instance-id`；兩者都沒有時 store 使用舊版擁有者 `''`（僅限單實例/測試，絕不能用於同一資料集上的多個 harness）。共享 TiDB 叢集上的每個實例都必須設定，根目錄不持久時也建議設定；絕不要在實例之間複製。store 在啟動時解析一次——它從來不是工具參數 | 未設定（身分檔案） |
| `NIF_LOCK_TTL_MS` | `locks` 元件的寫租約壽命（docs/research/WRITE-ARBITRATION.md）。呼叫結束時租約即釋放；TTL 是 runner 在呼叫中途死亡時的後備，到期後該路徑可以再次被認領 | `600000` |
| `NIF_NATS_URL` | 匯流排位址。在**環境**中（測試、bench、腳本）：僅附加——core 使用恰好那個匯流排。宣告於 **`.env`**（或眾所周知的 `nats://127.0.0.1:4222`）：複本的 **home 匯流排**——空閒時認領，僅在回應的 core 服務此 root 時附加（身分透過目錄的 `root` 欄位），大聲讓給外來 core 或裸 nats-server（改用隔離的隨機匯流排；會先回收記錄下來的殘留 `var/nats-pid`），並寫入 `var/nats-url` | auto |
| `NIF_NATS_SPAWN` | `1` 強制在隨機埠上使用隔離的 core 自有匯流排——絕不是 4222，絕不附加（開發複本與測試）。搭配明確的 `NIF_NATS_URL` 時 URL 優先 | unset |
| `NIF_AUTOSTART` | 當 UI 必須啟動 core 時由 SDK 的 `ensureHarness` 設定：該 core 在最後一個互動式客戶端離開時結束（見 Starting and stopping） | unset |
| `NIF_AUTOSTART_IDLE_S` | 最後一個互動式客戶端離開後，自動啟動的 core 結束前的秒數 | `10` |
| `NIF_AUTOSTART_BOOT_S` | 自動啟動的 core 在放棄前等待其第一個互動式客戶端的秒數 | `60` |
| `NIF_ENSURE_ATTACH` | `0` 讓 `ensureHarness` 略過附加並總是啟動一個 core（測試） | `1` |
| `NIF_STORE_BACKEND` | 啟動時選擇的儲存引擎：`sqlite`（預設 → `var/bin/store-sqlite`，`var/store.db`）或 `tidb`（→ `var/bin/store-tidb`，需要 `NIF_STORE_TIDB_DSN`）。Nim/bitbarrel 引擎已在 0.4.0 移除；未知值會讓 core 拒絕啟動，遺留的 `var/barrel-db` 同理 |
| `NIF_STORE_TIDB_DSN` | `tidb` 儲存引擎的 TiDB/MySQL DSN，例如 `root@tcp(127.0.0.1:4000)/niffler`（docker 單節點：`docker run -p 4000:4000 pingcap/tidb`）。該引擎必需——無本機預設；元件在沒有它時拒絕開機。除非 DSN 設定 `time_zone`，否則會話被強制為 UTC。帳號需要 goose 的 DDL migration 權限，於每次開機套用（全新資料庫，然後是每個新出貨的 migration）；連線/讀取/寫入逾時（5 秒/60 秒/30 秒）與單一連線池連線為程式碼內建，不可透過環境調校 | unset |
| `NIF_GIT_MIRROR` | 當 `plugins` 元件複製套件時取代 `https://github.com` 的主機前綴（例如 `https://cnb.cool` 或 Gitee 鏡像）——API/搜尋端點仍留在 GitHub | unset |
| `NIF_NPM_REGISTRY` | `builder` ts-component 安裝所用的 npm registry（例如 `https://registry.npmmirror.com`） | npm default |
| `NIF_OPENAI_API_KEY` | LLM 配接器（`llm`）的 API 金鑰。任何對話回合都需要；完全沒有金鑰時配接器會在任何 HTTP 請求之前拒絕（`provider "default": no API key (set NIF_OPENAI_API_KEY or NIF_LLM_PROVIDERS apiKey)`），這與金鑰存在但被拒絕（HTTP 401/403）是不同的症狀 | — |
| `NIF_OPENAI_BASE_URL` | OpenAI 相容端點 | `https://api.openai.com/v1` |
| `NIF_OPENAI_MODEL` | 模型名稱 | `deepseek-chat` |
| `NIF_OPENAI_PROVIDER` | 預設 LLM 連線的 models 目錄 provider id；未設定時會推斷常見端點 | inferred |
| `NIF_OPENAI_CONTEXT` | llm 向 core 的 context guard 報告的明確 context window（token）。解析順序：已儲存的 provider `context` → 此值 → `models` 目錄 → `llm` 的內建表（`deepseek-chat`/`deepseek-reasoner` 1M、`syn:large:text` 524288、`zai-org/glm-5.3-flash` 524288——程式碼內建，因此新模型需要改原始碼）→ 128000（`llm-openai` 替換範例只解析 `NIF_OPENAI_CONTEXT` → 兩項的 `deepseek-chat`/`deepseek-reasoner` 表 → `128000`，並在每次呼叫時重新讀取該變數） | `models` catalog, then the built-in table, then `128000` |
| `NIF_AGENT_MODEL_WEAK` / `NIF_AGENT_MODEL_MEDIUM` / `NIF_AGENT_MODEL_STRONG` | 當請求 `modelTier` 時，全新 subagent 使用的確切模型 id；子行程的 tier 會被限制在父行程配置的 tier | unset |
| `NIF_AGENT_DEFAULT_TIER` | 當父行程的確切模型不存在於配置的階梯中時使用的 tier 上限（`weak`、`medium` 或 `strong`） | `strong` |
| `NIF_AGENT_WAKES` | 當背景 subagent 在其閒置時落定後，一段對話可連續執行的自主喚醒回合數（docs/WIRE.md「Autonomous wake」）；人類的下一則訊息會重置預算，`0` 停用喚醒（通知則等待下一回合的 pull drain） | `3` |
| `NIF_AGENT_NOTICE_HOLD` | `0` 讓回合即使在其最後一步期間收到落定通知也能關閉（通知等待下一回合的 drain）；預設會讓回合多開一步，使其無法在剛完成的子行程之上關閉（docs/WIRE.md「Busy-parent inbox」） | `1` |
| `NIF_LLM_PROVIDERS` | 具名 provider 的 JSON 物件 `{nickname: {baseUrl, apiKey, model, context, catalog, protocol?, authType?, accountId?, stripPrefix?}}`，供 `chat` 工具的 `provider` 引數解析。`protocol` 為 `openai-chat`（預設）、`anthropic` 或 `openai-codex`；`authType` 預設為 `api_key`；`stripPrefix` 為依標準 id 路由的閘道改寫具命名空間的 id（`alibaba/glm-5.2` → `glm-5.2`）；`accountId` 是 Codex 通道標頭所帶的 ChatGPT 帳號 id，當記錄未持有時從 OAuth token 推導（兩者皆無時，呼叫失敗並顯示 `OpenAI Codex OAuth token has no ChatGPT account id; sign in again`）。格式錯誤的 JSON 與缺少 `apiKey` 各自會明確使呼叫失敗。provider 註冊表（`provider` 元件）作用中時會取代預設 | `{}` |
| `NIF_MODELS_URL` | models.dev 相容的目錄基底或 JSON 端點 | `https://models.dev/api.json` |
| `NIF_MODELS_PATH` | 釘選的本機基準目錄：設定時，此檔案*就是*基準——元件絕不下載 `NIF_MODELS_URL`（即使 `models_refresh {force: true}` 也不），並在下次重新整理時拾取該檔案的變更。Plugin 來源與 `NIF_MODELS_OVERRIDE` 仍會套用 | unset |
| `NIF_MODELS_OVERRIDE` | 在每個 plugin 來源之後套用的本機 JSON Merge Patch | unset |
| `NIF_MODELS_OFFLINE` | `1` 停止元件下載 models.dev；快取/種子基準與每個 plugin 來源仍會使用，來源工具仍會被呼叫。搭配 `NIF_MODELS_REFRESH_INTERVAL=0` 可得到完全靜態的目錄 | unset |
| `NIF_MODELS_CACHE_DIR` | 目錄與來源修補快取 | `$NIF_ROOT/var/models` |
| `NIF_MODELS_CACHE_TTL` | 重新抓取基準前的最短時間；`0` 停用快取窗口，因此每次重新整理都會重新抓取 | `5m` |
| `NIF_MODELS_REFRESH_INTERVAL` | 背景重新整理間隔；`0` 停用 | `1h` |
| `NIF_FETCH_DIR` | 大型 fetch 結果與暫存解壓縮檔 | `$NIF_ROOT/var/fetch` |
| `NIF_FETCH_ALLOW_PRIVATE` | `1`（也接受 `true`/`yes`）允許 `fetch` 工具連線 loopback/私有/link-local 目的地；僅用於受信任的本機開發服務 | unset (blocked) |
| `NIF_MCP_DIRECT_THRESHOLD` | 配置為 `expose: direct` 的 MCP 伺服器可直接發布的快取工具數；更大的伺服器延後至漸進式探索 | `10` |
| `NIF_MCP_BRIDGE_BIN` | mcp-bridge 二進位檔的明確路徑 | `<root>/var/bin/mcp-bridge` |
| `NIF_PROCESSES_SPOOL_CAP` | `processes` spool 大小，超過時背景行程的輸出檔會在下次輪詢被截斷至其尾端——保留的尾端為 `min(2 MiB, cap div 2)`，且該值不經驗證，因此上限為零或以下會清空 spool | `33554432` |
| `NIF_PROCESSES_POLL_CHUNK` | 一次 `process_poll` 每串流回傳的最大新位元組數（保持在 spool 上限之下，因此突發總會被切分；限制在 1 KiB-1 MiB） | `65536` |
| `NIF_LSP_REGISTRY` | 語言伺服器使用者註冊表（`servers.json`）的絕對路徑 | `$XDG_CONFIG_HOME/niffler-lsp/servers.json` |
| `NIF_LSP_WARM_MAX` | 在 `ev.workspace.opened` 時每工作區預先啟動的重型（持有索引）語言伺服器數 | `2` |
| `NIF_LSP_WARM_CHEAP` | 從自身預算預先啟動的輕量（非索引）伺服器數——它們絕不會取代重型選擇 | `1` |
| `NIF_LSP_WARM_TOTAL` | 每工作區預先啟動行程的上限 | `4` |
| `NIF_LSP_BIN` | `make install-lsp` 使用的安裝目錄（伺服器包裝與使用者本機 JDK）；也作為預設後備 bin 目錄解析 | `~/.local/bin` |
| `NIF_LSP_BIN_DIRS` | 在 PATH 之外搜尋伺服器二進位檔的額外目錄（以冒號分隔；開頭的 `~` 表示你的 home 目錄） | — |
| `NIF_TRAFILATURA` | Trafilatura 執行檔路徑/名稱；`off` 停用外部擷取 | auto-detect `trafilatura` on `PATH` |
| `NIF_LOG_LEVEL` | SDK 結構化日誌發布閾值（`debug`、`info`、`warn`、`error`） | `info` |
| `NIF_RECONNECT_GRACE_S` | SDK 元件在匯流排不可達時容忍的秒數，超過後**重新接入**：重新解析 URL（`NIF_NATS_URL` → `$NIF_ROOT/var/nats-url`——絕不猜測眾所周知的連接埠）、在訂閱前驗證回應的 core 服務此 root、重新撥號（Nim 採指數退避）、重建每個訂閱並重新發佈 `reg.publish`；被拒絕的候選會在下一輪探索中重試，而不會被加入。刻意高於 NATS 用戶端自身的重連預算（約 2 分鐘），因此更短的中斷絕不觸發它；不是正數的值會保留預設值。三個 SDK 均已實作；TypeScript 以週期性 `flush()` 偵測連線健康並同樣重新解析 | `180` |
| `NIF_NATS_DIAL_TIMEOUT` | Go SDK 元件首次 NATS 握手（以及重新接入）允許的秒數。透過 `ssh … incus exec … cli relay` 到達的中繼匯流排，在 INFO 到達前需付出行程啟動加上全新 TCP 連線的成本，nats.go 預設的 2 秒無法滿足；1–600 的值會被採用，其他值保留預設值 | `15` |
| `NIF_LLM_MAX_RETRIES` | 對暫時性 LLM 失敗（429/5xx/超載/連線中斷）的額外嘗試次數，採指數退避；每次重試會宣告 `ev.session.<id>.retry`。驗證/配額/錯誤請求錯誤一律快速失敗 | `2` |
| `NIF_LLM_MAX_STREAM_RETRIES` | 串流回應中途中斷時的額外嘗試次數——與一般情況分開編列預算，因為中斷的串流可能已經計費輸出 | `2` |
| `NIF_LLM_MAX_CONNECT_RETRIES` | 連線/撥號失敗的額外嘗試次數 | `2` |
| `NIF_LLM_RETRY_AFTER_CAP_MS` | 伺服器 `retry-after` 提示所遵守的上限：`llm` 包裝 HTTP 客戶端、解析 `Retry-After`（秒數或 HTTP 日期），並在 provider 的錯誤後附加 `; retry-after-ms: <n>`，讓 core 能遵守等待，而無需每個配接器都依賴同一個客戶端程式庫；提示的等待長於此上限時會被限制，而無效或缺漏的標頭則讓錯誤保持原樣 | `3600000` |
| `NIF_LLM_TIMEOUT_MS` | 一次 `llm` `chat` 完成的時間上限；緩慢的推理模型（例如透過 llmgateway 的 GLM thinking=max）可能在單一回應上超過預設值 | `300000` |
| `NIF_CTX_RESERVE` | context 准入所保留的輸出 token；預設為模型解析出的目錄輸出上限，未知時為 `16384`；`0` 停用保留 | catalog output cap |
| `NIF_COMPACTION_TOOL` | runner 選定的 contract-v1 候選工具；空值停用摘要，但不影響 prune/trim/錯誤准入 | `compaction_propose` |
| `NIF_COMPACTION_TIMEOUT_MS` | 整個候選呼叫的期限，限制在 5000–600000 ms；runner 將它作為 dispatch 界限（`budget.timeoutMs`）傳遞，而候選工具自身的 `x-harness.timeoutMs` 是同樣的 600000 上限，因此最高到此限制的配置才是 runner 實際等待的（高於限制的值仍只會延長元件的輔助呼叫期限——runner 先放棄，而快照等待 600 秒的掃掠） | `90000` |
| `NIF_COMPACTION_MAX_LLM_CALLS` | 授予單次嘗試的輔助摘要呼叫預算，限制在 1–16；候選回報的呼叫數多於授予數時會被視為無效而拒絕，且授予數會縮放請求的 `maxTotalInputTokens`/`maxTotalOutputTokens`。隨附的 `compaction` 元件對超過單次請求的涵蓋跨度按塊進行輔助呼叫（每塊適合模型視窗 `budget.maxInputTokensPerCall`，並合併進前一次呼叫產生的部分檢查點），並在摘要被輸出上限截斷時以加倍的輸出上限和 `reasoning_effort: "low"` 再重試一次，回報實際的 `llmCalls` 數量——此預算是給會迭代的摘要器用的 | `4` |
| `NIF_COMPACTION_MAX_SUMMARY_TOKENS` | 每次呼叫的 checkpoint 輸出上限，限制在 128–32768，且隨附元件以 128 為下限 | `4096` |
| `NIF_OBSERVE_RING` | observe 全域環中保留的訊息數；接受範圍 1–10000，超出時元件以非零值結束 | `2000` |
| `NIF_OBSERVE_RING_BYTES` | 全域環中保留的近似 wire 位元組數；接受範圍 65536–104857600 | `16777216` |
| `NIF_OBSERVE_ENTRY_BYTES` | 每則被觀察訊息保留的最大位元組數；接受範圍 1024–1048576，更大的訊息會以該上限四分之三的 base64 預覽保留 | `65536` |
| `NIF_OBSERVE_MAX_PROBES` | 同時保留的作用中 + 已停止 probe 數；接受範圍 1–256，到達上限時下一次 `observe_listen`/`observe_trace` 會失敗並顯示 `probe limit reached` | `32` |
| `NIF_OBSERVE_PROBE_BYTES` | 每個 probe 保留的位元組數；接受範圍 65536–16777216，項目依最舊優先淘汰，單一項目超過上限時計入 `dropped` | `2097152` |
| `NIF_OBSERVE_CAPTURE_DIR` | `observe_dump` 的受限目錄 | `$NIF_ROOT/var/captures` |
| `NIF_OBSERVE_CAPTURE_BYTES` | 產生的擷取檔總配額；最舊的檔案會被修剪。接受範圍 65536–1073741824，而當即使修剪也無法容納一次 dump 時，工具會失敗並顯示 `capture directory quota is exhausted` | `67108864` |
| `NIF_OBSERVE_MONITOR_URL` | 外部/重用匯流排的明確 nats-server HTTP 端點 | core discovery file |
| `NIF_LOGFILE_DIR` | JSONL 輸出目錄——絕對路徑按原樣使用，相對路徑對 harness root 解析 | `$NIF_ROOT/var/logs` |
| `NIF_LOGFILE_SUBJECTS` | 要持久化的逗號分隔 NATS 模式，於開機時驗證：格式錯誤或超過 512 位元組的模式、超過 64 個唯一模式，或空清單，都會讓元件以非零值結束 | `ev.log.>` |
| `NIF_LOGFILE_MAX_BYTES` | 每個 JSONL 檔輪替前的使用中位元組數；接受範圍 256–104857600，超出時元件以非零值結束 | `10485760` |
| `NIF_LOGFILE_KEEP` | 保留的輪替世代數（`0` 停用）；接受範圍 0–100，高於該值的世代會在每次開機時刪除 | `5` |
| `NIF_LOGFILE_MAX_FILES` | 回退至 `bus.jsonl` 前的元件專屬檔案數；接受範圍 1–1024，開機時已存在的 JSONL 檔也計入 | `64` |
| `NIF_LOGFILE_SCAN_BYTES` | 一次 `logfile_search` 檢查的最大位元組數，接受範圍 1024–104857600，並在該次搜尋的所有檔案間共享 | `16777216` |
| `NIF_LOGFILE_DIRECTORY_ENTRIES` | 每次查詢列舉的最大候選 JSONL 路徑數；接受範圍 100–100000，也適用於 `logfile_paths`，截斷會回報為 `directoryTruncated` | `10000` |
| `NIF_AUTO_APPROVE` | `1` → 略過核准閘門（見下文），且每個 `/limit` 是否繼續的問題都以是回答（它隱含 `NIF_AUTO_CONTINUE`）。僅供無介面自動化；絕不要在你重視的會話中設定它 | unset |
| `NIF_AUTO_CONTINUE` | `1` → 到達對話軟性限制（`/limit`）之一的回合會不詢問地繼續（`NIF_AUTO_APPROVE=1` 隱含它）。僅供無介面自動化 | unset |
| `NIF_APPROVALS_DEFAULT` | `auto` → 尚無人類決定的對話**以自動核准啟動**（相當於設定了 `/approvals auto`）：受閘門管制的工具會按對話大聲核准。這是常駐/遠端執行個體的 `NIF_AUTO_APPROVE` 替代方案 —— 它是 FALLBACK，因此明確的 `/approvals ask` 仍會管制那一個對話，清除（`/approvals` 空引數）則回到預設。任何其他值（或未設定）表示一般的逐呼叫閘門。它同樣涵蓋**直接、無上下文**的 core 呼叫 —— 完全沒有對話的呼叫，例如元件發出的 `core.spawn`（`plugin_install` 安裝套件）：core 自己的閘門沒有工作階段或呼叫者可查詢，因此執行個體預設值是唯一權威；沒有它，分離的執行個體永遠無法安裝外掛。值得注意的細節：對話標頭是人類決定的記錄，因此無法讀取的標頭（儲存故障）算作未決定並套用預設值 —— 在 `auto` 執行個體上，儲存故障因此會開啟閘門而不是使其停滯 | unset（`server.sh` 的使用者服務中為 `auto`） |
| `NIF_MAX_TURN_ROUNDS` | 每回合的 LLM 回合硬上限；明確的每會話 `maxRounds` 可縮小它 | `1000` |
| `NIF_MAX_DIRECT_TOKENS` | 對話直接工具集用於 `invoke {sticky: true}` 提升的估計 token 上限；會超過它的提升會被延後並在工具結果中回報 | `4000` |
| `NIF_REVIEW_HINT_MIN_CHARS` | 全新對話第一則使用者訊息的字元長度，達到或超過該值時 `systemprompt` 元件會在提示中段插入其獨立審查指示；`0` 或負值停用該指引 | `1200` |
| `NIF_PROFILE` | 新對話的預設具名工具 profile，在 `session` 呼叫未帶 `profile` 引數時使用 | unset |
| `NIF_AGENT_MAX_DEPTH` | 限制 `agent_spawn` 委派可嵌套的深度（core 在 dispatch 時強制；agent 元件鏡像它）。`0` 禁止委派；到達上限時 spawn 工具仍可見 | `1` |
| `NIF_HOOKS_EVENTS` | hooks 元件監看的逗號分隔匯流排主體，支援 NATS 萬用字元（`*` 一個 token，結尾的 `>` 代表其餘）。於開機時讀取——配置變更是 `core.kill` + `core.spawn` | `ev.session.*.turn` |
| `NIF_HOOKS_<SUBJECT>` | 為一個受監看主體執行的 shell 命令（點與萬用字元變成 `_`，`*.` 與 `>.` 會收合：`ev.session.*.turn` → `NIF_HOOKS_EV_SESSION_TURN`、`ev.log.>` → `NIF_HOOKS_EV_LOG__`）；事件 payload 以 JSON 經 stdin 送入 | unset |
| `NIF_HOOKS_TIMEOUT_MS` | 每個 hook 的逾時，限制在 100–60000 ms；逾時會殺掉 hook 並記錄 exit 124 | `10000` |
| `NIF_MCP_REGISTRY_URL` | 外部 MCP 伺服器目錄的基底 URL（氣隙/代理設定） | `registry.modelcontextprotocol.io` |
| `NIF_MCP_PROBE_TIMEOUT_MS` | `mcp_add`/`mcp_edit` 中一次真實連線 probe 的逾時（bridge 自身的 `--probe` 模式也會讀取它，因此手動執行的 probe 會遵守它）：設定（正值）時它勝過 30 秒預設值與伺服器自身的 `timeoutMs` | `30000` |
| `NIF_READ_OUTLINE_LINES` | 整檔讀取的行數閾值，超過時 read 回傳語言伺服器符號大綱而非原始窗口；`0` 停用大綱 | `1000` |
| `NIF_REPOMAP_AUTOAPPEND` | 工作區開啟時的 repo-map 自動附加預設為開啟，仍受普查/內容准入閘門約束（`docs/research/REPOMAP-GATES.md`）。`0` 選擇退出；`1` 明確選擇加入。`repo_map` onDemand 工具不受影響 | `1` |
| `NIF_REPOMAP_MIN_CENSUS` | 附加的普查檔案下限：涵蓋來源檔少於此的工作區永不被映射（docs/research/REPOMAP-GATES.md）。閘門僅限附加——`repo_map` 永不受閘門約束，小地圖是對明確問題的好答案 | `50` |
| `NIF_REPOMAP_MIN_BYTES` | 附加內容閘門：渲染後地圖低於此位元組數即為 stub 並被保留不發。閘門僅限附加——`repo_map` 永不受閘門約束 | `800` |
| `NIF_REPOMAP_MIN_SYMBOLS` | 附加內容閘門：渲染後符號列下限。閘門僅限附加——`repo_map` 永不受閘門約束 | `25` |
| `NIF_REPOMAP_MIN_FILES` | 附加內容閘門：帶符號檔案下限。閘門僅限附加——`repo_map` 永不受閘門約束 | `5` |
| `NIF_RUNNER_IDLE_S` | 會話 runner 在此時間內沒有會話呼叫即退役（退役前有短暫排空寬限期，最多 0.5 秒）；下一次呼叫會啟動全新的（subagent 子行程按需重新確保） | `600` |
| `NIF_JEV_URL` | `jev` 所詢問、實作 System One 契約的回環 HTTP 端點。必須是 `http`，主機為 `127.0.0.1`/`localhost`/`[::1]`，路徑恰為 `/v1/systemone`，無憑證/查詢/錨點且不允許重導向 — 決策輸入攜帶私有倉庫脈絡，因此遠端端點會被拒絕 | `http://127.0.0.1:8000/v1/systemone` |
| `NIF_JEV_BACKEND` / `NIF_JEV_MODEL` | 結果中回顯的後端標籤，以及傳送給該後端的模型 id | `von` / `von-1.1` |
| `NIF_JEV_SHADOW` | 每回合影子觀測：每次回合開始時 `jev` 排入最多兩個獨立判斷（已安裝技能；可透過任務衍生的詞法查詢發現的隨需工具），並記錄到儲存 kind `jevshadow` — 絕不向模型暴露任何內容。`0`/`false`/`no`/`off` 關閉。後端缺席時不寫記錄：一則 `ev.log.jev` 警告，接著靜默冷卻 | `1` |
| `NIF_JEV_SHADOW_KIND` / `NIF_JEV_SHADOW_SKILL_QUERY` / `NIF_JEV_SHADOW_TOOL_QUERY` | 要觀測的影子集合（`tools`、`skills`、`both`），以及覆寫任務衍生預設值的明確詞法查詢 | `both` / — / — |
| `NIF_VON_BIN` | `von` 啟動器要啟動的 Von 二進位檔路徑（缺失 = 一則警告 ＋ `absent` 狀態，於閒置接縫重新檢查） | `<root>/var/jev-venv/bin/von` |
| `NIF_VON_ARGS` | 子項的完整 argv，以空白拆分；覆寫內建的 `serve --model … --host … --port …` | `serve --model $NIF_VON_MODEL --host $NIF_VON_HOST --port $NIF_VON_PORT` |
| `NIF_VON_MODEL` / `NIF_VON_DEVICE` / `NIF_VON_HOST` / `NIF_VON_PORT` | 未設定 `NIF_VON_ARGS` 時啟動器建構的 serve 參數 | `von-1.1` / `cpu` / `127.0.0.1` / `8000` |
| `NIF_VON_POLL_MS` / `NIF_VON_BACKOFF_MAX_S` | 啟動器閒置間隔，以及子項退出後重啟退避的上限 | `1000` / `60` |
| `NIF_WRITE_MAX_BYTES` | `write` 工具整檔 payload 的上限 | `900000` |
| `NIF_OAUTH_CALLBACK_HOST` | 本機 OAuth 回呼監聽器的主機（埠固定為 1455/53692） | `127.0.0.1` |
| `NIF_LOG_MAX_MB` | core 在 `var/logs` 的子行程日誌保留上限（MB） | `200` |
| `NIF_LOG_ROTATE_MB` | `var/logs` 中單一檔案的上限；超過後輪轉為 `<name>.log.1`（保留一代） | `5` |
| `NIF_LOG_RETENTION_DAYS` | core 掃掠前保留子行程日誌的天數 | `7` |
| `NIF_SPAWN_WAIT_MS` | `core.spawn` 在使呼叫失敗前，等待新元件在目錄中註冊的時間（限制 250–120000）；當目錄記錄到拒絕時等待會提早結束，因此此旋鈕只約束沉默的元件 | `5000` |
| `NIF_TRUST` | 此 harness home 是否可以執行 checkout 攜帶的程式碼：`always` 信任，`never` 拒絕，`ask` 在有 tty 時詢問（否則拒絕）。未設定時先查 `var/home-trust`（人類記錄的答覆），再把已執行過的 home（存在 `var/store.db` + `var/logs`）視為已信任，以免升級停用可用的安裝；否則在有 tty 時詢問（無人可問時不信任）。不受信任的 home 仍會啟動並可檢查；只跳過非 bootstrap 的 manifest 自啟動元件與持久化 spawn 記錄，啟動日誌會逐一列出 | 未設定 |

**建置與腳本旋鈕**——由 harness 周圍的腳本讀取，絕不由元件讀取：`NIF_BIN_DIR`（`scripts/install.sh` 將 PATH 項目連結進去的 bin 目錄）、`NIF_BUILD_LOCK`（`scripts/with-build-lock.sh` 以 flock 鎖定的鎖檔——建置時排他，測試執行時共享）、`NIF_NATS_CLI`（`examples/dialog/dialog.sh` 驅動的 nats CLI——此處唯一一個元件確實會讀取的項目：僅在 `nats` 既不在 `PATH` 也不在 `$HOME/go/bin` 時才會查詢它）、`NIF_CONF_KEEP`，加上測試輔助 `NIF_STORE_BIN` 與 `NIF_REPO_ROOT`。`NIF_LSP_BIN` 與 `NIF_LSP_BIN_DIRS` 是執行時變數，留在上表。鎖只涵蓋 `make`：`builder.build` 在其外執行，因此執行時元件建置可能與 `make build` 競爭——而 `make clean` 會在其下刪除 Make 管理的二進位檔（但保留外掛和 `var/build` 原始碼）。當 agent 正在建置元件時，請停止 harness。

每個 Niffler 變數都帶有 `NIF_` 前綴，因此 harness 絕不會與使用裸慣例（`NATS_URL`、`OPENAI_API_KEY`）的工具衝突。

### The `.env` file

`.env`（repo root，gitignored）存放本機機密/配置：

```bash
NIF_OPENAI_API_KEY=sk-...
NIF_OPENAI_BASE_URL=https://api.deepseek.com/v1
NIF_OPENAI_MODEL=deepseek-chat
```

載入規則（Nim、Go 與 TypeScript SDK 皆同）：既有的 shell 環境**永遠優先**於 `.env`，且唯一讀取的檔案是 harness root 自己的——`<root>/.env`，其中 root 在操作者設定了 `NIF_ROOT` 時即為該值，否則為二進位檔所在的複製。

**工作目錄不是信任邊界。** harness 經常從它正在處理的儲存庫內部啟動，因此 cwd 中的 `.env`——或會話工作區、外掛檢出目錄中的 `.env`（這兩者也都位於 harness root **內部**）——絕不能被採納：那裡的提交檔案會讓該儲存庫取得 `NIF_AUTO_APPROVE=1`（審批繞過），或取得指向它自己控制的 bus 的 `NIF_NATS_URL`。較早的版本確實會讀取 cwd 的 `.env`；本規則移除的正是這一點。被拒絕的檔案會在 stderr 上報告（`dotenv: IGNORING .env — only <root>/.env is trusted: …`）而非默默略過，因此真實的設定錯誤仍然可診斷；若完全沒有可信根（二進位檔不在複製佈局中且未設 `NIF_ROOT`），則完全不載入 `.env`，環境變數是唯一來源。

所以 `NIF_OPENAI_API_KEY=other ./var/bin/niffler` 會覆寫檔案，而若你想要檔案的值，請在啟動前 `unset NIF_OPENAI_API_KEY`。`.env` 必須是純一般檔案：符號連結或硬連結的副本會被拒絕，檔案上限為 1 MiB，且值絕不進行 `$VAR` 展開。

repo root 的 `.env.example` 是參考副本——每個變數都被註解掉，其預設值作為註解值——但它在兩個方向上都不完整（上表有少數項目不在其中，而它帶有 harness 在正常運作中不會讀取的測試/工具變數）；表格才是權威。

## The bus in one screen

Core 只說一種協定：NATS 上的 JSON 封套（詳見
[WIRE.md](WIRE.md)）。主體——你在操作時會遇到的骨幹，而非完整清單（每個元件也會
發布自己的事件家族：來自 SDK 的 `ev.log.<component>`、`ev.lsp.warm`、`ev.agent.*`、
`ev.fabric.*`）：

```
reg.publish            component announces itself: {name, version, pid, tools:[{name, schema}]}
reg.depart             graceful shutdown announcement
svc.<component>.call   queue-grouped tool call request/reply
svc.session.<id>.steer   fire-and-forget mid-turn message injection ({content})
svc.session.<id>.advise  turn-bound advisory request/reply (the expert peer):
                         accepted only while the named turnId is live
svc.session.<id>.map     repomap → runner: the workspace map to append once
ev.workspace.opened    core → components: {workspace, conversationId} — a
                       conversation's workspace, for pre-warm and the repo-map append
ev.session.<id>.turn        {sessionId, turnId, phase: start|done, content?, error?,
                            outcome?, usage?}
                       #   per-conversation event namespace: a client watching
                       #   one conversation subscribes ev.session.<id>.>, an
                       #   observer subscribes ev.session.> for everything
                       #   (ev.session.*.token for every token stream)
                       #   the single phase:done frame is the terminal one:
                       #   it carries the same outcome + per-turn usage object
                       #   the session result returns (see "Turn accounting")
ev.session.<id>.assistant   {sessionId, turnId?, content, provider?, model?, context?, usage?}
ev.session.<id>.status      {sessionId, turnId?, provider?, model?, context?, usedTokens?}
ev.session.<id>.token       {sessionId, turnId?, content, reasoning}  (live token deltas)
ev.session.<id>.toolcall    {sessionId, turnId?, callId?, phase: start|done, tool, args, result|error, durationMs?}
ev.session.<id>.advice      {sessionId, turnId?, source, content, reason} an advisory was
                             folded in (`reason` is the judge's one-line justification)
ev.session.<id>.notice      {sessionId, turnId?, kind?, content?, jobId?, child?,
                             status?} runtime machinery was folded in (subagent
                             settlement, background process exit, autonomous wake);
                             `content` is the rendered text UIs show
ev.session.<id>.done        {sessionId, turnId, reply} | {sessionId, turnId, error}
                            # legacy end-of-turn frame: reply/error only, no
                            # accounting (the terminal `turn` frame has it)
ev.session.<id>.context     {sessionId, turnId?, promptTokens, usedTokens, context, warning?|trimmed?}
ev.catalog.updated     direct (prompt-facing) tool projection after any
                       registration change; `catalog {op: snapshot}` still
                       returns everything incl. hidden/on-demand schemas
ev.models.updated      effective provider/model/source counts after refresh
ev.provider.switch     provider component → bus: {nickname, previous, source, at}
ev.provider.changed    redacted provider registry invalidation event
ev.llm.token           llm adapter → core: {sessionId, content, reasoning} deltas
ev.sys.drain           core → components: stop taking calls, finish, exit
ev.log.<component>     structured SDK logs: {component, level, msg, ctx?, at}
ev.lsp.warm            lsp → bus when a workspace warmup settles: {workspace, warmed, skipped}
ev.agent.started|done|notice  agent: a background job started, a job became
                       terminal, a settlement was folded into the turn
ev.fabric.started|phase|log|call.started|call.done|done
                       one fabric program's lifecycle, correlated by `runId`
llm.cancel.<sessionId> abort an in-flight streaming call (see Streaming below)
svc.approval.<name>.request  directed approval to the component driving the
                           turn (derived from the call envelope's `caller`);
                           driver acks {id, ack: true}, then answers {id, ok}
ev.approval.request    core → UI: {id, tool, args, caller?, fallback?} —
                       human gate, broadcast (see Approvals below)
ev.approval.reply      UI → core: {id, ack?} | {id, ok}
ev.approval.resolved   core → UIs: {id, ok} — gate verdict; dismiss stale modals
cancel.<component>     cancellation side-channel: a runner publishes it when a
                       turn cancel lands while a dispatch is in flight; bash
                       kills the command's process group (see WIRE.md)
```

**回合計量（Turn accounting）。** 一次工作階段回合以 `turnId`、`outcome` 與一個
`usage` 物件作答，計量的是**該**回合——僅本次啟用中成功的 provider 回應，
因此續接的回合絕不會為較早的執行重複計費。同一個物件搭載在該回合的終態
`ev.session.<id>.turn {phase: "done"}` 訊框上，因此遺失了請求回覆的驅動程式
可以僅憑事件串流按 `turnId` 對帳（舊有的 `done` 訊框刻意不攜帶計量，所以
任何用戶端都不可能重複計數）。`usageReported`、`providerResponses` 與
`toolCalls` 誠實地描述部分回合；provider 從未回報的計數器是缺失的，而不是
偽造的零；後代被明確排除（`descendantsExcluded`）——子代理的 token
屬於子對話。完整欄位列表與 outcome 詞彙表：WIRE.md 的 "Turn usage"。

**串流。** `llm` 元件在生成時串流 token：`ev.llm.token` 差異（內容 + 推理）→ core
將它們轉發為作用中回合的 `ev.session.<id>.token` → UI 將它們附加到即時助理泡泡。
差異訊框只會針對帶有非空 `sessionId` **且**保留 `emitTokens` 開啟的呼叫發布——
輔助呼叫者會在內部串流以便取消，但將其部分輸出排除在會話之外（壓縮傳遞
`emitTokens: false`；專家評審的呼叫甚至不會串流，因此兩種情況下都不會發出任何
內容）——並且每個具有內容或推理的串流區塊會發出一個訊框。這些呼叫者傳送的
`purpose` 引數僅供遙測使用（provider、model、effort、ttft 和 tok/s 會與其一起
記錄），且絕不會改變 provider 行為。最終的 `ev.session.<id>.assistant` 事件一律
攜帶完整內容，因此遺漏的最後一個訊框會自我修復。透過發布至
`llm.cancel.<sessionId>` 來中止進行中的呼叫——或者，當呼叫者傳遞了 `cancelId`
時，發布至 `llm.cancel.<cancelId>`：訂閱僅針對串流呼叫（`stream: true`，core
一律設定）武裝，並使用 `cancelId`，以 session id 作為其預設值。輔助呼叫者依賴
這種分離——壓縮會取消 `llm.cancel.compaction.<sessionId>.<attemptId>`——因此
使用者的回合停止既不能終止摘要呼叫，也不會被其終止。

歷史幾乎逐字重播給 provider，這就是為什麼轉接器在輸出時會處理它：它會剝除除末尾仍在進行的助理輪次之外每條助理訊息的 `reasoning`（提供方本就會丟棄重播的 reasoning——在 DeepSeek 通道上實測；Anthropic 在伺服器端剝除過往輪次的思考——因此攜帶它只是無用的傳輸位元組），然後修復 `tool_calls`：被中斷的串流
（或有缺陷的寫入者）留下未終止的助理 `tool_calls` 承載，其字串和容器會被關閉，
而無法挽救的承載會變成 `{}`——否則嚴格的後端會拒絕整個請求。剝除與修復只讀取文字，
絕不執行任何內容。

附加到匯流排的 `nats sub '>'` 會即時顯示 harness 的思考過程。或者更好：**console
元件**（`./var/bin/console`，不在 manifest 中——請自行在第二個終端機啟動）訂閱
所有內容，並以可讀方式呈現線路流量：帶有 subject + tool + args 的呼叫、結果、
錯誤、事件、核准。有兩個限制值得了解：單純的 `reg.publish`/`reg.depart` 承載會
列印為空主體的 `event <subject>` 行（使用 `observe_subjects` 或 `catalog` 來查看
哪個元件啟動了），而每個 SDK 結果列印時工具名稱為空——請將其與上方的呼叫行
關聯起來。這就是你追蹤即時安裝或卡住工具呼叫的方式：

當匯流排死亡時，console 會在 nats 用戶端的重新連線預算內保持安靜（數十秒到約
4 分鐘），然後列印其 `console: bus connection lost` 行並每 2 秒重試，每次重新
讀取 `var/nats-url`——在新的隨機連接埠上重啟的 harness 會被自動拾取。

```bash
./var/bin/console    # in a separate terminal while the harness runs
```

它沒有選項：它呈現匯流排上的每個封套，每則訊息一行，呼叫引數和錯誤截斷為 300
個字元，結果和事件承載截斷為 500，助理文字截斷為 2000——僅在 tty 上著色。若需
有界、可篩選、持久的檢視，請使用 `observe`/`logfile`。

**cli 元件**（`./var/bin/cli`）從指令碼或管線驅動相同的匯流排——非互動式、對 CI
友善（成功時結束碼 0，失敗時 1，使用錯誤或 JSON 格式錯誤時 2）；它是指令碼介面，
tty 管理 shell 則是互動式介面：

```bash
./var/bin/cli catalog                        # components + their tools
./var/bin/cli wait <component> [secs]        # wait for registration
./var/bin/cli call <tool> '<json args>'      # dispatch, print the result
./var/bin/cli install <repo>[@<ref>]         # plugin_install + verify
./var/bin/cli doctor-runtime                 # check registered plugin/spawn binaries
```

`catalog` 會列印開頭的 `# harness: <root> @ <gitHash>` 行，指出是哪個複製的 core
回應，然後每個元件一行 `component: tool, tool`（無序）；當 core 沒有回應或
catalog 為空時，它會以結束碼 1 退出。`cli install` 會複製、透過 builder 建置、
生成每個元件，並等待每個服務名稱出現在 core 已接受的 catalog 中；互動式元件則
透過其建置來驗證。`wait <component> [secs]` 會輪詢 core 已接受的 catalog（預設
60 秒；`0` 執行單次讀取）。CLI catalog 和工具查詢也使用 core 的權威目錄，絕不
使用原始註冊廣播。外掛儲存庫的 CI 透過這一個指令執行 harness 本身來證明套件。
`file://` 儲存庫 URL 會從本機 git 儲存庫安裝（封閉測試、鏡像）。`call` 會先等待
最多 60 秒讓 core 接受工具，然後等待 `--timeout=<secs>`（預設 30 秒）以取得
回覆——這是 cli 自己的預算，絕不是工具的 `x-harness.timeoutMs`，因此慢速工具
需要明確延長（`cli --timeout=600 call build …`）。基於名稱的驗證無法區分現有的
已接受元件與同名的新啟動程序。`doctor-runtime` 檢查目前檢出執行中 harness 所登記的已安裝外掛與已保存 spawn 記錄的可執行檔：結束碼 0 表示每個登記的檔案都存在且可執行，1 會指出缺少的項目（外掛二進位檔會提示 `plugin_update`），2 表示無法讀取登記記錄或執行中的 harness 屬於其他檢出。它只讀取登記記錄——從不啟動、建置或修復任何東西。

它是單純的匯流排用戶端：`cli call` 直接分派至 `svc.<component>.call`（只有
catalog 讀取會經過 core），因此其呼叫會繞過核准閘門、工作區和會話注入、工具的
`x-harness.timeoutMs` 以及隱藏/隨選篩選——`cli call del …` 和 `cli call chat …`
可以運作。將其視為操作者工具：給予它你給予啟動 harness 之 shell 的同等信任。

### Headless turns (`cli run`)

任何想要擁有一個回合而不成為 UI 的事物的可重複使用驅動程式：編排器、CI 作業、
另一個 agent 的後端。它講普通的工作階段契約（docs/WIRE.md），擁有或連上恰好一個
harness，並把一切報告為 **stdout 上的 NDJSON**，診斷走 stderr：

```bash
cli run 'summarize the failing test'                    # attach, stream, exit
cli run --session conv-abc123 'now fix it'              # continue a conversation
cli run --root /srv/niffler-home --own 'first turn'     # own an isolated home
cli run --quiet --export=/tmp/t.jsonl 'audit'           # no events, plus transcript
```

- **它絕不會意外連上。** 不帶 `--bus`/`NIF_NATS_URL` 時，它讀取自己執行期
  主目錄（`--root`，否則是二進位檔所在的克隆）的探索檔案，並且僅當回應的
  core 服務**該**根目錄時才連上；若沒有這樣的 core，它就啟動一個
  （`var/bin/niffler`，`NIF_AUTOSTART=1`）並註冊為該 harness 的互動式
  用戶端——這也正是讓它保持存活的原因——因此驅動程式離開時整套堆疊自行
  退出。明確的 `--bus` 則連上那裡現有的任何東西（會回報所服務的根目錄）。
- **輸入**：提示（位置引數或 `--prompt`）、`--session` 續接一個已持久化的
  工作階段、`--cwd`、`--provider`、`--model`、`--thinking`、
  `--approvals ask|auto`（該工作階段的閘門模式；預設是 harness 的預設值 `ask`）。
- **輸出行**，依序：`start`（工作階段、匯流排、主目錄、是否自有、呼叫者）、
  `event`（該回合的每一個 `ev.session.<id>.*` 訊框）、`approval`（一個受閘門
  管制的工具被交給驅動程式）、`mcp`（宣告的伺服器引導）、`result`，以及在
  被要求時的 `export`——另有單獨一行 `error`，當啟動/協定故障結束執行時出現。
  `result` 行帶有權威的每回合計量——`turnId`、`outcome`、`usage`
  （docs/WIRE.md "Turn usage"）——因此驅動程式絕不需要對事件加總來計費。
- **閘門。** 無頭驅動程式無法詢問人類，因此它確認每一個核准請求並回答它：
  在 MCP 引導視窗內，它只核准自己命令列所宣告的那些
  （`mcp_add`/`mcp_edit` 及其 `mcp-<name>` 橋接的 `spawn`/`kill`——絕不核准
  `remove`），而在其他任何地方它都**拒絕**，因此受閘門管制的工具以
  `approval denied` 快速失敗（harness 自己的 fail-closed 規則），而不是讓
  回合停擺。每個裁決都是一行可見的 `approval`（`verdict: grant|deny`）。
  `NIF_AUTO_APPROVE=1` 或 `--approvals auto` 讓閘門根本不詢問。
- **取消。** SIGINT/SIGTERM 在工作階段的 steer 通道上發佈文件化的 `__cancel`
  控制，並最多等待 `--cancel-grace`（預設 30 秒）讓回合落定並持久化；
  結果仍然會產出（`outcome: cancelled`）。在回合開始之前到達的取消是
  空操作，與匯流排上的語意完全一致。
- **Transcript 匯出。** `--export[=<path>]` 寫出完整的標準 transcript
  （儲存分頁，而非被裁剪的 provider 投影；預設
  `<root>/var/exports/<sessionId>.jsonl`），每則儲存訊息一筆記錄。
- **MCP 引導。** `--mcp <json>`（可重複）或 `--mcp-file <path>`（一個宣告的
  JSON 陣列，或 `{"servers": [...]}`）在**第一個回合之前**註冊 MCP
  伺服器——每則宣告原樣傳給
  `mcp_add`/`mcp_edit`，因此 `--session` 的續接會重新套用它（刷新），橋接
  的工具會進入第一個回合所凍結的快照。`--mcp-timeout <secs>` 限制每個
  伺服器的註冊預算（預設 120 秒），就緒狀態隨 `mcp` 輸出行回報——這些行
  帶有整個註冊過程的 `durationMs`，因此首次執行的 `npx` 下載或高負載的
  主機是可見的，而不是看起來像卡住——而起不來的伺服器是啟動失敗
  （結束碼 3）——絕不是一個被悄悄降級的回合。機密使用
  `${NAME}` 環境變數引用：儲存保留佔位符，橋接在連線時解析值，驅動程式只
  印出憑證的**名稱**——值絕不會出現在 stdout、stderr 或儲存中。
- **結束碼。** `0` 成功的回合，`1` 未成功的回合（取消、預算/上限耗盡、
  錯誤——在 result 行上讀 `outcome`），`2` 用法錯誤，`3` 啟動/協定故障
  （沒有 harness、沒有回應、一個無法就緒的已宣告 MCP 伺服器、無法匯出）。
  `cli run --help` 印出完整的介面。

## Approvals

其 schema 帶有 `x-harness.approval: "always"` 的工具——目前為 `bash`、`build`
（`builder` 元件）、core 的 `spawn`、`kill` 和 `remove`、`edit`、`write`、
`undo_last_edit`、`fabric`、`agent_run`、`agent_spawn`、`agent_ask`、
`expert_follow`、`lsp_registry`、`mcp_add`、`mcp_edit`、`mcp_remove`、
`mcp_refresh`、`plugin_install`、`plugin_update`、`plugin_remove`、
`process_start`、`process_kill`、`skill_install`、`skill_remove`、`provider_add`、
`provider_update`、`provider_export`、`provider_import`、
`provider_use_environment`、`observe_send`、`observe_request`、`observe_dump`、
`observe_monitor`——在執行前需要人工把關；設定為 `approval: always` 的
MCP-bridge 伺服器的每個工具也以相同方式把關，而諸如 `provider_update`/
`provider_use_environment` 等隱藏項目在被直接呼叫時仍會把關，因此該清單並非
封閉的（包括 core 未註冊的 `conversation_delete` 介面）：

- **終端機 harness**（`make run`）：帶有工具名稱和引數的 `[approval]` 提示；
  回答 `y`/`n`（僅當 core 位於終端機上且未附加 UI 時，才回退到 tty 提示）。
- **Web UI / 互動式元件**：請求會路由到驅動該會話的特定元件——core 從呼叫
  封套自我宣告的 `caller` 推導出它，並發布至該元件的私有主體
  `svc.approval.<name>.request`。驅動程式會對其進行確認（`{id, ack: true}`）以
  確認正在詢問人工，顯示帶有工具名稱和引數的強制回應視窗，並回答 `{id, ok}`。
- **驅動程式消失 / 非互動式**：如果驅動程式在 1.5 秒內未確認
  （`ackTimeoutSecs`），請求會以 `fallback: true` 在 `ev.approval.request` 上
  重新廣播，以便任何互動式用戶端可以介入；若沒有註冊互動式用戶端，則會跳過
  重新廣播並立即拒絕該呼叫。直接（非會話）呼叫會立即廣播。
- **兩者皆非**（未附加 UI 的服務模式）：該呼叫會以明確的錯誤**被拒絕**——
  呼叫者會看到 `approval denied for tool '<name>'`（core 自己的工具：
  `approval denied for <name>`）作為正常的工具錯誤，回合繼續，且不會有任何
  內容被靜默重試——絕不會有靜默核准。
- 當裁決送達時，core 會發布 `ev.approval.resolved {id, ok}`，以便每個用戶端
  關閉任何過期的強制回應視窗。
- 沒有用戶端回應的工具核准會在 5 分鐘（`timeoutMs`，300 秒）後逾時並被拒絕
  （記錄會顯示 `timed out after Ns — denying`）；`/limit` 的繼續詢問有其自己
  較短的視窗（120 秒）。
- 被拒絕的受閘門工具會在該回合剩餘時間內被記住：重複呼叫會立即以
  `approval denied for tool '<name>' (already denied in this turn — ask the
  human, or continue without it)` 拒絕，而不再等待另一個核准逾時。此備忘會在
  每個回合開始時以及用戶端 `invoke` 之前清除（新的人類互動仍會被詢問）。
- `NIF_AUTO_APPROVE=1` 會繞過閘門（無頭自動化）。
- core 自己的破壞性工具命名為 `spawn`、`kill`、`remove` 和
  `conversation_delete`；它們在 `handleCoreTool` 內按名稱把關，而非透過
  schema，因此 `x-harness.approval` 只出現在元件工具上。
- 閘門位於 core 的分派器中，因此它只保護 core 中介的呼叫者：模型，以及任何
  透過 `svc.core.call` 進來的內容。直接觸及元件的呼叫者會在未經詢問的情況下
  執行 `approval: "always"` 工具——`plugins` 安裝路徑會自行呼叫
  `svc.builder.call`（其自身的 `plugin_install` 呼叫才是攜帶核准的），而
  `./var/bin/cli`、`dialog` 或發布至 `svc.<component>.call` 的測試永遠不會
  進入該閘門。將這類呼叫者視為啟動 harness 之 shell 的信任等級。

程式形狀的呼叫（`fabric`，或帶有 `code` 的 `agent_run`/`agent_spawn`）是依
*內容*核准，而非依工具名稱：core 將原始碼加上選定的 `tools` 和 `maxCalls`
雜湊成摘要，將完整原始碼寫入 `var/approval-sources/<digest>.nim`（模式 0600），
並在提示中顯示該路徑，因此核准者能閱讀所有內容，而非截斷的摘錄
（`tests/t_approval_manifest.nim`）。

### Conversation controls: `/approvals`, `/limit` and `/compact`

這三個控制項屬於你（人工），永遠不屬於模型，且套用於單一會話。全部透過
session 呼叫設定（Web UI 將它們公開為 `/approvals`、`/limit` 和 `/compact`；
任何匯流排用戶端都可以直接呼叫 `session`）。`approvals` 和 `limits` 設定會與
會話一起持久化，因此恢復的會話會保留它們；`/compact` 是動作，不是設定。

- **`/approvals auto`**——此會話停止詢問：每個受把關的工具都會被授予，且 core
  會在其記錄中大聲說明（`core: approval auto-granted for <tool> (this
  conversation is in approval mode: auto)`），因為靜默授予正是閘門存在所要
  防止的。該設定會持久化在會話標頭（`approvals`）中，因此工作階段執行器中
  恢復的會話會記錄相同的行。`/approvals ask`（或帶有空引數的 `/approvals`）
  會還原正常的閘門。對於你已決定端到端信任的會話使用它；逐工具的「不再詢問」
  記錄仍可用於較窄的信任。用戶端的自動核准動作會寫入持久記錄（儲存類型
  `approval`，id `<sessionId>:<key>`——由用戶端寫入，而非 core）；對於程式
  形狀的呼叫，鍵為 `<tool>:<digest>`，因此一概而論的「永遠核准 fabric」永遠
  不會涵蓋新寫入的原始碼。當這類記錄符合時，閘門永遠不會閃現對話方塊。
- **`/limit rounds=N tokens=N seconds=N`**——回合的軟預算：LLM 回合、累計
  token 和牆鐘秒數。秒數會在每次工具分派前檢查（一次 `bash` 呼叫可能比整個
  回合還久）；回合和 token 會在下一個 LLM 回合前檢查。當其中一項達到時，回合
  不會死亡：core 會透過相同的核准通道詢問你**「keep going?」**（UI 會顯示
  一個 Continue/Stop 提示並指出該限制），而*是*會將該限制再延長一步。*否*、
  無回應或無可觸及的用戶端會以獨特的 `limit-<dimension>` 記錄結束回合，該
  記錄指出限制及提高它的指令。`/limit clear` 會移除全部三項。
- **`/compact`**——*立即*執行壓縮器，而非等待自動壓力階梯：core 向已設定的
  壓縮元件要求在允許的切點上建立檢查點，以原子方式安裝它，並發出慣用的
  `ev.session.<id>.context {reason: "reset:compact"}`。不會執行 LLM 回合，也
  不會附加任何使用者訊息。提交會將測量的提示大小歸零（此投影尚未經過
  provider），因此手動路徑也會發布狀態訊框——`usedTokens` 是本機估計，
  `estimated: true`，加上視窗——否則情境量表會持續顯示壓縮前的數字，直到
  下一個回合測量它為止。下一個請求的測量用量會取代該估計。輔助摘要會繼承
  會話已解析的 provider/model；它不會靜默跟隨之後的全域 provider 切換。
  在上限處被截斷的摘要（`finish_reason: "length"`）會以倍增的上限
  （除非這會超過 runner 的 `maxTotalOutputTokens` 預算）和 `reasoning_effort: "low"`
  重試一次；只有第二次截斷才會以 `summary-output-truncated` 拒絕。
  回覆會報告 `compacted: true` 及 `beforeTokens`、`afterTokens` 和
  `generation`，或報告 `compacted: false` 及精確的拒絕/失敗原因（例如
  `no permitted cut exists yet`、`input-budget-exceeded`、
  `summary-output-truncated`、無效的候選詳細資料，或無法使用的壓縮器）。
  摘要被輸出上限截斷時，會以加倍的上限（受 runner 的總輸出預算約束）和低推理強度重試一次，之後才拒絕為 `summary-output-truncated`。拒絕永遠不會靜默回退到有損修剪。

重要的區別：這些限制是*你的*，因此它們可以協商；工作範圍的預算
（`maxRounds`/`maxCalls`/`maxTokens`，`agent` 元件會將其凍結到子代理的會話中，
以及 `NIF_MAX_TURN_ROUNDS`）則保持硬性——子代理不得能靠著說服來取得更多預算。
`NIF_AUTO_CONTINUE=1` 會對每個繼續詢問回答是（無頭自動化，與
`NIF_AUTO_APPROVE=1` 精神相同）。

在回合執行時到達的 session 呼叫會立即以 `busy` 被拒絕（「the conversation is
mid-turn — retry when the turn finishes」），而非等待：回合永遠不會嵌套，而
選擇等待的用戶端只會讓自己的逾時到期（這就是讓 `/export` 在長時間回合期間
看似故障的原因）。

## Shell guard and read masks

這個 harness 裡有三件不同的事都被稱作隔離。它們不借用彼此的權威，本手冊刻意把它們分開：

| 層次 | 狀態 | 它實際上又是什麼 |
|---|---|---|
| **會話邊界** | 始終開啟 | 每個會話一個 runner 行程，回合永不巢狀，工作區集合上有寫入柵欄（[write arbitration](research/WRITE-ARBITRATION.md)）。防止*同一使用者*的兩個會話交錯寫入。與不受信任的程式碼無關 |
| **命令圍欄** | **選用、僅 Linux、部分** | 下面的 shell 守護：為一道 `bash` 命令提供的掛載/網路/能力檢視 |
| **機器隔離** | 已交付，用於 fleet | 每個遠端實例一個 Incus 容器或 Lima VM —— 獨立的核心與使用者空間，這正是受信任工作端委派有意義的原因 |

### The shell guard (off by default)

當 `NIF_BASH_SANDBOX=on` 時，每道前景 `bash` 命令都經由啟動器（`var/bin/niffler-sandbox`，由 `make build` 建置）執行，而不是直接執行。
啟動器向核心要求兩種後端之一：

- **bubblewrap** —— 完整承諾：工作區以其絕對路徑綁定掛載為可寫，主機其餘部分唯讀，`/tmp` 是私有 tmpfs，`/proc` 全新，`/dev` 最小化，能力被丟棄，環境清成 `PATH`/`HOME`/`TMPDIR`/`LANG`，還有——對 agent harness 最關鍵的一條——`--unshare-net`，使命令既無網路、也無通往匯流排的路由。
- **Landlock** —— 限制寫、**不限制讀**。屬於降級方案，且只在明確選擇時使用：`NIF_SANDBOX_BACKEND=landlock` 強制它，或在 bubblewrap 不可用時用 `NIF_SANDBOX_ALLOW_DEGRADED=1` 接受它（在 Ubuntu 23.10+ 上很常見，因為 AppArmor 拒絕非特權使用者命名空間）。

兩者都不可用時，受守護的命令會**拒絕執行**。沒有靜默降級，因為悄悄停止守護的守護比沒有守護更糟。
探測會在命名空間*內部*真正執行一次呼叫，而不只是檢查二進位檔是否存在——在 Ubuntu 23.10+ 上 AppArmor 會拒絕使用者命名空間，所以 `PATH` 上有 `bwrap` 並不能說明它可用——啟動器會寫入每次啟動的狀態，供工具報告。可用性不是對某次啟動確實生效的證明。

它不是什麼：不是只含工作區的檔案系統檢視，也不是 chroot。除了你遮罩的路徑，主機的任意**讀**仍然可能，命令在以該檢視為你會話的權限執行。受守護的 `run_in_background` 呼叫會被拒絕而不是在無守護下執行（背景路徑還沒有行程圍欄），此守護也不能與基準測試的容器對應（`NIF_BASH_SANDBOX_MAP`）併用。Seatbelt（macOS）**尚未實作**。

`bash_sandbox_status`（on demand、read-effect）報告守護是否已設定、本主機實際能兌現哪種後端以及原因，並複述上面這些誠實的限制。在信任受守護命令之前先執行它。

### Read masks (`NIF_BASH_SANDBOX_MASKS`)

一個名字相似得容易誤導的獨立功能，無論是否啟用 shell 守護都生效。由維運者管理的精確路徑，每列一個，對讀**與**寫都隱藏：`read`、`grep`/`files`、`repomap` 與技能資源都會拒絕它們，符號連結與硬連結別名被拒絕，走訪類工具不會列出它們，shell 守護還會在每個路徑上綁定 `/dev/null`，使受守護的命令同樣無法讀取。已設定但不存在的路徑會被拒絕，而不是悄悄放棄保護。

它是**遮罩，不是機密性邊界**——它自己的文件開頭就這樣寫。它移除本來會被傳回的內容；它無法隱藏躲在未宣告路徑後面的同一批位元組，也無法隱藏遮罩設定之前已經取走的副本。

## Images (dropped and tool-produced)

一段對話可以透過兩條路徑攜帶影像，而它們最終匯入同一段程式碼：

- **人拖入一張圖。** `svc.session.<id>.call` 在 `content` 之外接受 `attachments` —— 也就是
  TUI 的拖放（驗證規則、大小上限與儲存拆分的确切細節見 [WIRE.md](WIRE.md) "Attachments"）。
- **工具回傳一張圖。** 工具結果可以在 `text` 之外攜帶一個 `images` 陣列，這是元件能夠把
  "*看得見*"、而不只是「讀得到」的東西交給模型的唯一通道（見 [WIRE.md](WIRE.md) "Tool
  results"）。已隨附的實作者是 `read`：路徑確實是影像時，它以影像加一行說明回傳，而不是
  `E_NOT_TEXT … looks binary`，因此在視覺化除錯時，截圖或渲染出的圖表只需一次 `read`。
  這沒有引入新工具、也沒有新增參數 —— `read` 本就在每段對話的直接工具集中，所以凍結的
  提示前綴不會增加任何東西。

此後的一切由 core 而非元件掌控：影像按位元組嗅探出的 MIME 白名單驗證（元件的宣告只是提示，
位元組才是結論）、按上限裁剪（每個工具結果 4 張、每張 4 MB、每則訊息 4.5 MB）、作為
`attachment`/`attachmentdata` 文件存放在承載它們的訊息之下，並由唯一一條共享的投影規則
物化進 provider 請求 —— 在 `core.attachBudget` 設定內由新到舊（`NIF_ATTACH_BUDGET` 是遷移回退），更早的影像替換為一行指明檔案
的文字標記。格式錯誤或超限的 `images` 陣列**絕不**讓回合失敗：拒絕原因會附加到工具自身的
文字之後（`[images from this result were not attached: …]`），這樣模型能知道原因；而讀取到
超限檔案時是*如實回報*而非靜默縮放 —— 靜默縮放等於對「這看起來是什麼樣」給出錯誤答案。

閱讀 transcript 時值得知道的兩點後果：

- 影像是**只追加的歷史**。凍結前綴是系統提示加直接工具 schema，因此對話中途進入的影像
  永遠不會讓該對話的快取前綴失效。
- **resume** 後的對話會重建上一回合送出的同一份投影，因為該規則是所存 refs 的純函式。
  省略某個結果（陳舊/可推導 stub 兩級）時，其 refs 隨文字一起被丟棄，因此被取代的截圖會
  離開投影，而不會從過期的 refs 重新物化出來。

在純文字模型上不會發生任何特殊處理：該模型的 `modalities.input` 正是呼叫方要檢查的東西
（`models_list {"input": "image"}`），而無法送出的影像會以那行如實的文字標記抵達請求。

**純文字模型**會被自動處理，而不是留給你踩坑：`llm_resolve` 會回報模型能力
（`vision`，取自目錄的 `modalities.input` —— 回合的狀態訊框與 `session_info` 中都看得到），
當模型確定無法接收影像部分時，每一張影像都會被替換為如實的文字標記，而不是被物化。這是刻意
的：provider 拒絕的是**整段對話**而不只是這一個回合，因此把影像送給一個無法渲染它的模型，會
讓該對話之後每一個回合都失敗。能力未知**絕不**被當成「不支援」 —— 未知模型保留它的影像。

**撰寫會回傳影像的元件。** 任何元件都可以：把說明放進 `text`，並在結果物件上加上
`images` 陣列。三個 SDK 都提供建構子 —— `resultImage`/`withImages`（Nim
`sdk/niffler/sdk.nim`、TypeScript `sdk/ts/src/wire.ts`）與 `ResultImage`/`WithImages`
（Go `sdk/go/wire.go`）—— 因此線格式在每種語言裡只有一處定義，而不是每個元件各寫一遍。
記住 core 不做的事：不做重新編碼，因此超出上限的截圖需要元件自己縮小（或者乾脆避開：回傳
路徑、讓模型用 `read` 去看 —— 這正是 `edit` 內建 `read` 的做法）。

## Context window

Core 會監看一段會話使用了模型 context window 的多少，並以*極簡*方式因應——不做摘要，除了模型回報的數字外不做任何 token 計算：

- 有效的 window 會在每一回合前由隱藏的 `llm_resolve {model?}` 解析，因此新選取模型的限制會在推論前送達 context 守衛。各 provider 的 `context` 與 `NIF_OPENAI_CONTEXT` 會覆寫 models catalog；若 `models` 被移除，則以一個小型內建表與保守的 128K 作為後備。結果包含不含機密的 provider、model、catalog、context 與 output 來源資訊，以及供互動式用戶端使用的 provider `protocol`、`authType` 與 `hasKey`；它仍需要一個可解析的 provider，因此若無已儲存的憑證也無環境憑證，它會失敗而非回報 window。當 window 來自後備而非目錄匹配時，結果也會帶上一個 `warning`，指名 provider/model 對以及實際取得的 window——通常的原因是固定的選取發生了漂移。參見 [Model catalog](#model-catalog-models)。

- **output** window 會與 context window 一併解析，並以 `output`/`outputSource` 回傳：catalog 的 `model.limit.output`，否則為刻意設定的 32768 預設值——若無明確上限，provider 會套用其自身的伺服器端上限，並在串流中途截斷冗長的回答。每次呼叫的 `maxTokens` 只會調降已解析的值（expert judge 的微小裁決），而 Codex 通道則完全忽略它。

- `session {roots: {add?: [path], remove?: [path]}}` 是**人類**擴大會話工作區集合的方式 —— 當工作屬於同層 checkout 時，正是 `[E_WRITE_OUTSIDE] … is outside this conversation's workspace` 的解法。它和其餘會話控制一樣是不帶 content 的控制呼叫，並在**工具呼叫之間**生效：已經在飛的回合保持它開始時的集合。項目必須是絕對路徑且目錄存在；檔案系統根會被拒絕，主工作區也一樣（它已在集合中），集合上限為包含主工作區在內的八個根。整個清單在生效前會先驗證並持久化，持久化失敗會拒絕這次變更，而不是留下一個重啟後不存在的生效授權。授權會擴大會話可觸及的範圍 —— 寫入柵欄，以及透過 `x-harness.workspace` 告知元件的那些樹（因此 `lsp` 會把同層 checkout 索引進來而不是拒絕）—— 並在狀態回讀中以 `grantedRoots` 返回。它不授予別的任何東西：審批模式、預算與 provider 固定是各自獨立的控制，而被授予的根不是隔離邊界。

  **不是來自人類自己用戶端的授權必須經過核准。** 人類的 TUI（`/roots add`）是已註冊的互動式用戶端（`client: true`），其呼叫攜帶該用戶端作為信封的 caller，因此授權直接生效——這正是文件描述的形式。`cli run` 也是如此（它在自己的執行期間註冊為用戶端）。來自其他任何人的呼叫——模型，透過 shell 或工具，包括裸 `cli call`——沒有互動式呼叫方，屬於**策略變更**，會走與工具閘門相同的核准傳輸：請求將工具命名為 `roots`，並在 `roots.add` / `roots.remove` 下攜帶路徑（以及將產生的結果集合），由人類在一般的核准彈窗中回答。核准 → 授權被套用並持久化；拒絕、未回答或無法聯繫 → `{"error": "root change not approved", "code": "approval-denied"}`，先前的集合保持不變。無效請求（相對路徑、缺失、`/`、主工作區）會在詢問任何人**之前**被驗證拒絕。將提示標記為「always」的人類會像其他核准一樣為那個會話記錄這一點，之後的根變更會遵守它；會話籠統的 `/approvals auto` **不會**擴大柵欄。

- `session {sessionId, content?, provider?, model?, thinking?, title?, cwd?, profile?, discovery?, tools?, maxRounds?, maxCalls?, maxTokens?, roots?}` 接受一個會話範圍的 provider 與模型覆寫。`provider` 指名一個已儲存的 provider 暱稱（空值會清除它，回到 harness 全域預設）；僅指定 model 的呼叫會在同一次標頭寫入中解析並釘住其所屬的 provider，因此 provider 與 model 總是一起出現——model 不會在事後因為另一個 UI 切換了全域預設而被送往不支援它的 provider。無法解析的明確 `provider` 是一個指名它的錯誤，而不是靜默回退（見 WIRE.md「Provider/model pins are one selection」）。僅指定 model 的呼叫會在不進行推論的情況下持續保存並解析該選取；帶有空值的存在則會清除它。`profile` 指名一個已儲存的工具 profile，僅在會話的第一次呼叫時解析進直接工具集（`NIF_PROFILE` 提供預設值）；未知的 profile 會使該呼叫失敗，而續接會忽略該引數。`thinking` 是推理強度，為 `""`、`none`、`minimal`、`low`、`medium`、`high`、`xhigh`、`max` 之一；`""` 是 provider 預設值（UI 顯示為「auto」），且是唯一能清除先前選擇的值；`none` 明確要求不進行推理，與 provider 預設值不同。它會以 `reasoning_effort` 轉送給 provider——且僅在非空時，因此不支援該欄位的 provider 永遠不會看到它；`llm` 轉接器會將該值對應到各協定自身的形式（Codex `reasoning {effort, summary}`、Anthropic `thinking` 加上 `output_config.effort`）——並攜帶於會話標頭上。當 provider 拒絕該**值**時，`llm` 會記錄 `status=effort-rejected`，並在不帶該欄位的情況下重試一次，而不是讓該回合失敗。
  `discovery {…}` 是明確的用戶端探索：它執行 `discover`，將 schemas 記錄於持久 discovery summary 中，並將它們附加為一則使用者訊息——不進行 LLM 回合，也不晉升進直接工具集。
  Core 會將該選擇儲存於會話標頭，並在一個回合中的所有工具回合間釘住已解析的模型。
- 各會話的控制項會在第一次呼叫時凍結並持續保存於標頭中：`tools`（子項可分派的工具允許清單；最多接受 32 個名稱，且可接受的引數不會宣告於 `session` 工具 schema 中）、`maxRounds`
  （每回合的 LLM 回合數，1–`NIF_MAX_TURN_ROUNDS`，收窄硬性上限）、
  `maxCalls`（每回合的工具分派總數，1-500——每次分派嘗試都計數，無論成功或錯誤），以及 `maxTokens`（每回合累計的 provider 回報 token 數，在每個新回合前檢查）。
  預算耗盡會以 budget-exhausted 錯誤結束該回合——subagent 驅動程式（`agent_run`/`agent_spawn`）會將其呈現為失敗，而非文字回覆。
- `cwd` 釘住會話的**工作區**：`NIF_ROOT` 內一個既存的目錄（相對路徑會對根目錄解析），並持續保存於標頭中，使續接的 runner 以相同方式解析 context 與路徑。一旦跑過使用者回合，工作區即不可變——唯一例外是工作區目錄已被刪除（例如剛合併的分支的 worktree 被移除）：此時 core 識別到該路徑已不是目錄，退回 harness 根，並把這次退回記為**未選擇**（`cwdPinned: false`，因此可以再次釘住），同時向記錄追加一則 `workspace-lost` 通知，讓模型讀到先前的路徑為何不再解析；worktree `isolation` 也同時重設為 `shared`。明確指定的 `cwd` 若指向不存在的目錄，仍會被拒絕；唯一接受的回音是那個已死路徑本身（在已移除的目錄中啟動的用戶端，每個新回合都會重送自己的啟動目錄，因此該請求會落到退回後的工作區，而不是重新製造死路）。當會話仍處原始狀態（尚無使用者回合）時，後續帶有明確 `cwd` 的呼叫可以重新釘住它並重新解析 constitution——尚無任何內容到達 provider，因此沒有需要失效的快取提示前綴；於是在第一則訊息之前就釘住 model 或 provider 的用戶端，仍然會落在其啟動目錄所選擇的那個工作區。Session runner 會在分派時改寫路徑形狀的工具引數：bash 以 `cwd` 設為工作區執行，edit/grep/read 在該處解析相對路徑，git 工具則以工作區 repo 為範圍。當工作區與根目錄不同時，system prompt 元件會附加一則工作區通知。預設工作區即 `NIF_ROOT` 本身。
- 每次 chat 呼叫後，core 會記錄 prompt token，並使用 `usage.total_tokens`（或 prompt + completion 後備）作為當前最佳佔用量。Provider、model、context、佔用量與覆寫也會鏡射進會話標頭，因此計量器無需載入整份逐字稿即可在重啟後存續。
- Core 會發出 `ev.session.<id>.status`，帶有已解析的 provider/model/context 與當前 `usedTokens`；用戶端直接呈現 `usedTokens / context`。
  當 provider 回報快取的輸入（`prompt_tokens_details.cached_tokens`）時，status 事件也會攜帶該會話的累計快取拆分為 `cache {prompt, read, hitRate}`（prompt 與快取 token 的加總，比率以百分比表示）；會話標頭以 `cachePrompt`、`cacheRead` 與 `cacheHitRate` 保留相同數字。由於 prompt 前綴已凍結，第一次請求後多數 prompt token 應已被快取，因此偏低的比率是值得留意的訊號（web UI 在每則訊息顯示 `⚡ <cached>/<prompt> cached`，並在 `/info` 顯示累計拆分；TUI 在其標頭顯示 `cache NN%` 標籤，並在 `/status` 顯示相同拆分）。
- 已持續保存的訊息帶有永遠不會送達 LLM 的稽核中介資料：每則訊息上的 `createdAt`、各處的 `turnId`，以及 assistant、tool 與 error 記錄上的 `startedAt` / `durationMs`（當 LLM 呼叫本身失敗時會持續保存一筆 `error` 記錄，而重播會略過 error 角色）。
- 准入會在**每一次** provider 請求前執行，包括每個工具迴圈回合。在已回報的使用量存在之前，它會以保守的 chars/4 估算為整份請求（訊息加上凍結的工具 schemas）定價。保留的餘裕是 catalog 中模型宣告的 output 上限（`limit.output`，例如 DeepSeek 的 384000）——provider 在准入時會將請求的 `max_tokens` 計入其 window，因此固定的 16K 保留量曾讓一個 736,803-token 的 prompt 溢出 1,048,576 的 provider 限制，而該 prompt 單獨是放得下的。`NIF_CTX_RESERVE` 會覆寫推導出的保留量。Core 會在到達有效線的 75% 時警告一次
  （`ev.session.<id>.context {reason: "warn:threshold"}`）；到達該線時——絕不晚於 window 的 90%——core 會執行一個有界的階梯：確定性的工具結果剪除（加上過期讀取 stub）→ 已設定的 compactor（若無裁決而失敗則重放一次）→ 可重新取得結果 stub（`core.stubDerivable`，或 `NIF_STUB_DERIVABLE=0`，可停用它）→ 按比例的最舊完整回合修剪 → 明確的 `context-recovery-required`。只有 compactor 需要元件或模型；其餘每一層都是確定性的且不會失敗，這正是階梯總能終止的保證。在傳輸線上，`llm` 元件另會將請求的 output 夾限至序列化 prompt（訊息加上工具 schemas）所留下的餘裕，因此任一層的估算漂移都無法將一個放得下的 prompt 推過 provider 的限制。它絕不會在知情下送出超出 window 的請求。
- 觸發器以**provider 的尺度，而非估算的尺度**衡量：每一次成功的回應都會重新測量一個校準偏移（回報的 `prompt_tokens` 減去同一請求的本地估算），而准入、警告與修剪會以估算 + 偏移為候選定價。原始的 chars/4 代理可能落後較密集的 tokenizer 達數萬個 token——曾觀察到一個 524K-window 的會話中，「90%」線在約 99% 時無聲觸發，而一個 core 稱為 86% 的請求在 400 時被拒絕。該偏移以模型為範圍（模型變更時清除，從下一次回應重新學習），續接時從已儲存的使用量播種，夾限於 `[0, window]`，且永不持續保存——它會在第一次回應時重新測量。
- 隨附的 `compaction_propose` 可替換：設定
  `NIF_COMPACTION_TOOL=<tool>` 以選用另一個 contract-v1 實作，或將其設為空以停用摘要，同時保留確定性守衛。該值是**工具名稱**，不是元件名稱：runner 會在 catalog 中解析它，並分派給註冊它的任一元件，因此替換品可位於任何元件中。空值或未註冊的值會略過自動階梯中的該階，並使 `/compact` 回答 `compacted:
  false` 與 `reason: "no compaction component available
  (NIF_COMPACTION_TOOL=<value>)"`。`NIF_COMPACTION_TIMEOUT_MS`、`NIF_COMPACTION_MAX_LLM_CALLS` 與
  `NIF_COMPACTION_MAX_SUMMARY_TOKENS` 會限制每次嘗試。此接縫是一個有版本的契約：候選工具會以 `{version: 1, sessionId,
  attemptId, trigger, snapshot: {ref, generation, canonicalHigh, digest},
  budget: {…}}` 被呼叫，並回答 `{version: 1, status: "declined", attemptId,
  reason}`（帶有三個穩定原因之一：`no-useful-cut`、
  `input-budget-exceeded`、`indivisible`），或 `{version: 1, status:
  "candidate", attemptId, baseGeneration, snapshotDigest, cutBefore, covered,
  checkpoint, provenance: {model, llmCalls}}`，其中 `checkpoint` 恰好攜帶 `objective`、`constraints`、`decisions`、`completedWork`、
  `currentBlocker`、`nextSteps` 與選用的 `files`。其他任何內容都會被視為無效而拒絕，並落到修剪——如同高於所授予 `NIF_COMPACTION_MAX_LLM_CALLS` 的 `provenance.llmCalls`，以及一個發現請求的 `attemptId`、`digest` 或 `generation` 與其所讀取的 snapshot 不一致的元件會以 `stale-snapshot` 拒絕該呼叫。Runner 會寫入一個暫存的分頁 `compaction_input` snapshot，驗證候選的 generation/digest/cut/schema/size，對照 snapshot 重新雜湊被涵蓋的節點，並自行測量嚴格縮減（渲染後 checkpoint 的估算 token 必須低於被涵蓋跨度的），然後以樂觀的 `expectRev` 提交一份
  `context_projection` 文件。Snapshot 分頁為
  512000 位元組，因此一則巨大的訊息無法使匯流排訊息過大；checkpoint 有界（objective 與清單項目 ≤ 4000 字元，每個清單 ≤ 32 個項目，≤ 64 個檔案，編碼後 ≤ 65536 位元組），並由 runner 擁有的 `checkpoint-v1` 範本渲染，因此由一個 compactor 儲存的 checkpoint 在另一個之下會以相同方式重新載入。該元件
  永不寫入會話或 projection 記錄。
- 一次成功的 projection 會發出 `reason: "reset:compact"`；無模型的剪除會發出 `reset:prune`；有損後備會發出 `reset:trim`。`reset:tools` 仍保留給實際的黏性工具 schema 晉升。這些是唯一刻意的 prompt 前綴重建，並使快取未命中可歸因。compaction 階會回報**每一個**非 reset 退出，絕不靜默：
  `compact:unavailable`（未設定或未註冊 compactor）、`compact:failed`（分派錯誤/逾時、上一個 projection 無法讀取、live context/node 帳本不一致，或 projection 提交失敗）、`compact:declined`（帶 `detail` = 穩定的拒絕原因，或 runner 的 `no permitted cut exists yet` / `no committable cut exists yet`）、`compact:invalid`（schema、界限、宣稱呼叫預算、嚴格縮減或邊界解析失敗）與 `compact:stale`（上一個 projection 缺失或過期、被涵蓋的跨度在嘗試期間改變，或 projection 世代在提交前變動）。它們每一個都攜帶人類可讀的 `detail`；它們都不重建 prompt 前綴。成功的 `reset:compact` 事件
  攜帶 `generation`、`covered`、`beforeTokens` 與 `afterTokens`。閾值警告（`warn:threshold`）攜帶 `trimAt`——以 token 計的有效門檻線——因此 UI 可以顯示與 core 列印的相同百分比，而不是自行編造。
- 只有當邊界能解析到標準歷史時，它才會被提供給 compactor。起始於省略通知的涵蓋跨度（有損裁剪留下的 projection）會將其 `covered.from` 解析為該 checkpoint 實際吸收的第一個標準項目；完全沒有標準涵蓋的跨度絕不會被提供。因此，在 compaction 之前就裁剪過的對話仍然可以提交 checkpoint——以前不能，而且拒絕是靜默的，所以階梯一代又一代地裁剪。
- 標準的 `message` 文件不可變且僅可附加。剪除與 compaction 只改變 provider projection；重啟的 runner 會驗證並重新載入持久 checkpoint 加上保留的標準尾端，而
  `context_recall` 會解析 canonical/spill/checkpoint refs；一個
  `checkpoint` ref 會回傳該 projection 的結構化 checkpoint 加上其
  `generation`（而非分頁文字），忽略 `mode`/`offset`/`limit`，缺失時明確報錯。`mode: search` 會 grep 該會話的整份標準 `message` 歷史——
  每一則訊息，包括被修剪或 compaction 丟棄的跨度，其中沒有通知會指名個別 refs（search 只讀取 `message` 文件；spill 主體與
  checkpoints 永不搜尋，其 refs 會解析它們）。遺失或
  損毀的 projection refs 會明確失敗，而非無聲重播一個
  過大的跨度。
- `context_recall {mode: "exchange", ref: …}` 按呼叫 ID 配對本會話的工具呼叫和結果，最多查找相鄰的 12 則訊息。平行呼叫可用 `callId` 選擇。摘要有長度限制，可用傳回的參照讀取完整結果。
- `context_recall {mode: "history"}` 由新到舊列出當前及此前最多八代檢查點，支援 `offset`（從 1 開始）和 `limit`。用 `full` 開啟參照。快照可能重疊，缺失時顯示 `available: false`。
- `context_release {callIds?, refs?, reason?}` 記錄模型自己的偏好：哪些結果已不再需要。它本身不改變任何內容：執行器重新驗證每個 id（本會話的標準工具結果、在近期保護窗口之外、由非寫入工具產生），僅在下次縮減上下文時省略合格項，並發出帶 `released` 計數的 `reset:prune`。被省略的正文會註明原因、保留 `context_recall` 參照，標準原文不變。可用已宣告的 `core.releaseHints` 設定（`NIF_RELEASE_HINTS=0`）關閉這一層。
- `context_status.reclaimable` 是上次警告時將過時和可重新取得的結果替換為簡短參照可節省的估算權杖數，並非即時值。請檢查 `sampledAt` 和 `generation`，缺失表示未知。
- `context_recall {ref?, mode?, callId?, query?, session?, role?, offset?, limit?}` 是那些通知背後的解析器：`ref` 是一個 `{source, id}` 物件或其陣列（`source` 為 `canonical`、`spill` 或 `checkpoint`），`mode: full`
  （預設）以 `offset`/`limit` 分頁一份文件，受每份文件 256 KB 上限限制，`mode: match` 會 grep 一份文件的行——僅受 `limit` 行數限制，無位元組上限，因此一個符合某個巨大單行結果的查詢會完整回傳該行——而
  `mode: search` 會 grep 該會話中提及 `query` 的訊息
  （`role` 會篩選它們；`session` 挑選要搜尋的會話——一個以會話租用的呼叫只能指名它自己的會話，因此 runner 呼叫無法讀取另一個會話的歷史，而直接匯流排呼叫者
  保持不受限的存取），並回傳有界的一行命中，其 `id`
  之後可作為 `canonical`
  ref 讀回。預設值：2000 行、50 個符合、20 個命中；該工具為隨選且
  讀取效應，且它為 `runner` 豁免，因此 subagents 永遠能觸及它。
- provider 回報的 `context-overflow` 每個邏輯請求最多獲得兩次有收據背書的復原嘗試。相同的 prune → compactor → trim 順序會重新測量；
  第三次溢出即為終止，絕不是無界的重試迴圈。第一次嘗試採用拒絕所命名的視窗與提示 token 數，並在上限之下留出餘量（`window/128 + 512`）來夾限回覆預算。不攜帶 provider 計數的再次拒絕證明本機估算偏低：在階梯重新測量之前提高校正偏移——當拒絕未命名上限時提高 `max(localCount div 7, 1)`，當它命名了上限時採用硬性餘量 `ceiling - requestedReply`（provider 拒絕了 prompt + 該回覆對照其上限，因此 prompt 本身就至少是餘量）。一個未真正調降預算的回覆預算夾限不算縮減；prompt 必須降下來，並以 provider 的尺度重新測量每一級，而非重送幾乎相同的提示。當
  容量未知且拒絕未攜帶可解析的 window 時，每次
  嘗試會盲目縮減（無損剪除，然後修剪至最新請求），
  且只有在候選確實縮小時才會送出重試——一個
  不可縮減的候選會終止，而非重送被拒絕的內容。轉接器會將 provider 溢出的措辭（包括某些主機回傳的裸 `"Context limit exceeded"` 主體）正規化為
  穩定的 `context-overflow` 前綴；runner 的分類器會將
  原始措辭作為後備。
- 有損修剪是**持久的**：它會在會話標頭中記錄它所切穿的標準 seqNo（`trimThrough`），而**每一條**續接路徑都會遵循它（一般路徑與
  projection 路徑皆然），因此重啟會重建修剪後的 projection，而非重新膨脹完整的修剪前 context，同時計量器會還原
  修剪後的使用量。這也涵蓋在 checkpoint 提交**之後**才發生的修剪：projection 的
  `retained` 清單只是提交當時的尾端，因此續接會丟棄水位線及以下的每個 retained ref（標準歷史仍為
  `context_recall` 保留它們），並在原處重新插入該省略通知。
  被丟棄的回合仍留在標準歷史中供
  `context_recall` 使用，且省略通知是持久的：續接的 runner
  會重建修剪後的 projection 並重新插入該
  通知（範圍誠實——它指名第一個保留 seq 以下的標準跨度，而非執行中確切的 `coveredFrom`/`coveredTo` 對），因此
  重啟會保留一個可見的指標指向該 projection 所丟棄的內容。`mode:
  search` 是回到修剪歷史的方式——該通知不攜帶
  recall ref，因為整回合的丟棄涵蓋許多訊息。

- 剪除步驟是位元組精確且無模型的：超過 8192 位元組的工具結果會
  被改寫為其前 4096 位元組、一個 `[tool result middle pruned: N bytes
  omitted — recall the original with context_recall {"ref": {"source": "spill",
  "id": "<convId>:<seq>"}}]` 標記，以及其最後 1024 位元組——絕不兩次，
  且絕不在結果不會縮小時。同一步驟會墓碑化過往輪次的 reasoning：除最後一條外，每條助理訊息的 `reasoning` 都會被替換為一行命名其標準 recall 引用的 `[thinking omitted — …]` 存根（`context_recall` 仍能取回原始內容），因為提供方會在重播時丟棄過往輪次的 reasoning，而計量器卻將其計入；最後一條助理輪次保留其 reasoning 以供工具循環續接。該標記的 `source` 恰好在結果為 spill 背書且晉升的文件重新驗證時為 `spill`，否則為 `canonical`，而其 `id` 是該通知所引用的標準 seqNo，因此它可以直接傳回 `context_recall`。這三個
  數字是常數，不是設定。`context_recall` 本身是隨選的，並非隱藏：`discover` 會列出它，`invoke` 接受它，且裸名稱
  仍會分派，但一個以 `tools` 允許清單凍結的會話會像任何清單外的工具一樣拒絕它——這是剪除或 spill
  通知的指示無法被遵循的唯一情況。

## Self-extension and component lifecycle

代理會在執行時、會話中途新增能力：

1. 寫入一個元件原始碼（Nim：`import niffler/sdk`，具型別的工具
   模式；Go：`import sdk "niffler.dev/sdk"`；TypeScript：`sdk/ts`
   套件——參見 system prompt）。TypeScript 建置需要 PATH 上有 `node` 與 `npm`
   （缺少其一會以 `node and npm are required on PATH for
   ts components` 拒絕），會在對 `<root>/sdk/ts` 的 `file:`
   依賴周圍產生 `package.json`/`tsconfig.json`，而其 `var/bin/<name>` 是一個 node 包裝器，
   以絕對路徑 `require` `var/build/<name>/dist/main.js`——將
   該「binary」複製到別處，或刪除 `var/build/`，會使該元件損壞，且
   沒有錯誤訊息解釋原因
2. `build {lang, name, source, files?, defines?}`（`builder` 元件）
   會將其編譯進 `var/bin/`（`files` 新增更多 Go 原始碼，`defines`
   傳遞編譯器 defines）。檢查其結果，而非假設 binary
   存在：成功時為 `{ok, lang, name, binary, log}`，失敗時為 `{ok: false, lang,
   error}`，其中 `error` 是編譯器自身的輸出尾端（2000
   位元組）。不報告結束碼，因此一個在其內部預算
   （Nim、Go 與 `npm install` 300 秒，`tsc` 120 秒）被終止的建置
   讀起來與一個帶有其已產生任何輸出的編譯錯誤完全相同
3. `spawn {name, binary, replicas?}`（core）會啟動它；它會自行註冊；
   新的會話會直接暴露其工具（當非隨選時），既有的
   則透過 `discover` + `invoke` 觸及它們（參見 [Progressive tool discovery](#progressive-tool-discovery)）。
   `spawn` 只有在該註冊落入 catalog 後才回報 ok：一個
   被拒絕的註冊（catalog 的原因）或一個超過
   `NIF_SPAWN_WAIT_MS` 的無聲元件會使該呼叫失敗，帶有原因與子項日誌的有界尾端，並
   回滾該嘗試——replicas 停止，無任何持續保存——因此該名稱可自由供立即修正後重新 spawn。一個已註冊但其 store 記錄無法寫入
   （store 停機）的元件也會失敗，帶有 `registered: true`：它現在執行，並在
   下次開機後消失，這不是單純的成功
4. `kill {name}` 會暫時停止每個 replica（下次開機時還原）；
   `remove {name}` 會停止該群組並刪除其持續保存的記錄。Runner
   以相同方式被終止（`kill {name: "session-<id>"}`），但會在
   下次會話呼叫時回來，而非下次開機時。重建不會觸及
   執行中的行程——舊 binary 會繼續執行——因此採用新程式碼
   是 `kill` 然後 `spawn`；在那之前，`spawn` 會回答 `component already
   supervised: <name>`

一個穩定下來的 fabric 程式走相同路線：`fabricprog` 是
草稿本，`builder.build` + `core.spawn` 是畢業（參見
[FABRIC_GUIDE.md](FABRIC_GUIDE.md)）。

`replicas` 是選用的（1–16，預設 1）且會持續保存。僅用於
無狀態或外部協調的元件：所有 replicas 共用相同的
`svc.<name>.call` NATS 佇列群組，因此並行請求會每個行程分配一個。絕不複製單寫入者的 `store`，或像 `edit`
這樣其變更/復原狀態為行程本地的元件。預設 Nim SDK pump 保持
序列。其初始 NATS 連線會在匯流排綁定期間重試最多 60 秒，然後
失敗進入 supervisor 的正常退避；關機會中斷
該等待。當 replicas 不適合時，元件可以明確擁有原生並行性：
對長生命期/共享狀態的 Nim worker 偏好 `std/threads` + `std/locks`，
對隔離的工作使用 `taskpools`，且絕不使用 `asyncdispatch`。在 Go 中，
一般的 `Tool` 處理程式保持互斥；一個受稽核的處理程式可以使用
`ToolConcurrent`（預設在途上限為 16，可透過
`ConcurrentLimit` 設定）。並行處理程式必須同步共享狀態，且
不得在其自身元件上同步呼叫序列化的工具。分派由每個元件的傳遞迴圈調度：NATS 回呼只負責排入佇列，因此長處理程式（串流 chat）永遠不會阻塞無關呼叫的傳遞；序列化處理程式只在沒有並行處理程式執行時才開始，而不是駐留一個寫入鎖——否則排在其後的讀取者也會被阻塞。這個
伺服器端選擇獨立於面向 runner 的 `x-harness.parallel`
提示：一個宣告 `parallel: true` 的工具可以與同一則 assistant
訊息中其他標記為 parallel 的工具並行分派（`grep` 與 `read` 會；
`files` 雖為唯讀，則不會，因此一個被 `invoke` 的 `files` 會序列化）。

**重啟政策**：每個受監督的子項都帶有一個——`never` 或
`on-failure`（預設；重啟的子項會在 1 秒後嘗試，每次連續崩潰加倍，上限為 8 秒）。manifest 會為每個元件設定它
（`manifest.yaml`），`spawn` 一律使用 `on-failure`，而 session runner
一律為 `never`。

**形狀的持久性**：spawned 元件會記錄於 store
（kind `component`）並在正常開機時還原。一個其名稱也
宣告於 `manifest.yaml` 的已儲存記錄會在還原時略過——隨附的定義
勝出，無聲地——因此替換一個隨附元件意味著編輯 manifest；一個
同名下的 `kill` + `spawn` 僅在當前開機期間成立。`--minimal` 會讓那些
記錄不受觸及，但不還原它們。`core` 本身、匯流排、
catalog 與 supervisor 不可移除——該不對稱性就是
架構（ARCHITECTURE.md）。

## Component ecosystem (`plugins`)

`plugins` 元件是生態系的門面——社群元件套件就是根目錄帶有 `niffler.json` manifest 的普通 GitHub repo（一個 repo = 一個套件 = N 個元件）。Manifest v1 維持精簡的
`{name, components: [{name, lang, main, sources?, env?, defines?, interactive?}]}`
形式。Manifest v2 使用 `{manifestVersion: 2, components: [{name, lang,
project, build: {steps: [[argv...]], artifact: {path, runner}}}]}`：套件自行擁有 `package.json`/lockfile、`go.mod`/`go.sum` 或 Nimble 檔案；Niffler 只提供 SDK 佔位符與 builder 接縫。`lang` 是給 Nim、Go 或 TypeScript SDK 的中繼資料；recipe 可以組合外部套件工具（例如 Go/Wails 用戶端使用 npm 與 wails）。builder
會拒絕不支援的指令與 shell 包裝步驟，而 project/artifact
路徑必須留在 clone 內，且
宣告零個元件的 manifest 會被拒絕。標上 GitHub
主題 `niffler-component` 的 repo 無需任何 registry 即可被探索：

| Tool | What it does |
|---|---|
| `plugin_search {query?}` | GitHub 主題搜尋；回傳 repo、description、stars，以及勝出的 `query` 與每次嘗試的診斷——GitHub 會對詞彙做 AND，因此零命中的查詢會以更少的詞重試 |
| `plugin_installed` | 此 harness 上已安裝的套件 |
| `plugin_install {repo, version?}` | clone `var/plugins/<pkg>@<ref>/`，透過 builder 建置每個元件（v1 用 `build`，v2 用 `build_package`），然後 `spawn` 每個服務元件（需核准）。安裝記錄與 clone 都存活的套件是錯誤，而非重新安裝——請用 `plugin_update`，或先 `plugin_remove`；clone 已消失的紀錄（var/plugins 被手動刪除、store 保留）屬於過期紀錄，會由全新安裝修復；clone 是淺層的（`--depth 1`），且 v1 Go 套件會帶一個未追蹤的 `go.work` 供手動建置 |
| `plugin_update {package}` | 更新至最新 release tag：移除、以新 ref 重新安裝；沒有 release（追蹤分支）的套件會就地拉取（對既有 clone 執行 `git pull --ff-only`），並在拉取移動 HEAD 或已安裝的 artifact 過期/遺失時重新建置；clone 已消失的紀錄會依紀錄的 ref 從頭重新安裝 |
| `plugin_remove {package}` | 對每個受監督元件執行 `core.remove`、刪除 clone、移除紀錄 |

- Install/update/remove 全都帶有 `x-harness.approval: "always"`——它們
  會執行第三方程式碼，且每一次個別的 spawn/remove 都會再次由 core 核准。除非你信任
  發佈者，否則絕不要以 `NIF_AUTO_APPROVE=1` 執行它們。
- 預設 ref 是最新 release tag，否則為預設分支。
  `version` 可明確指定 tag 或分支。
- 元件一律透過 `builder` 從原始碼建置——與 agent 撰寫的元件走同一條路徑。
  執行中的 Niffler 已提供工具鏈（Nim/Go 與 NATS SDK），因此不需要 NATS C 函式庫；每個
  平台都以自己的工具鏈編譯。Go 進入點可宣告
  `"sources": ["component/helper.go", ...]`；這些必須是非符號連結的 `.go`
  檔案，且**與 `main` 位於同一目錄**（plugins manifest 讀取器會拒絕
  子目錄中的路徑，且只有 basename 會傳到 builder），最多
  64 個檔案、總計 2 MB，builder 會將它們與 `main` 編譯為同一個
  套件。Nim 或 TS 進入點上的 `sources` 鍵會在讀取 manifest 時被拒絕。
- Manifest-v2 套件在自己的生態系檔案中宣告相依性：
  TypeScript 使用 `package.json`/`package-lock.json`，Go 使用 `go.mod`/`go.sum`，
  Nim 使用 `.nimble`/lockfile。recipe 從宣告的 project
  目錄執行，因此 `npm ci`/`npm run build`、`go mod download`/`go build`、
  `nimble install`/`nim c`，或先 `npm ci` 再 `wails build`，全都使用
  套件正常的相依性語意。Wails 桌面用戶端是帶有 `executable` artifact 的 Go
  元件，且可標記為 `interactive`。
  `${NIF_SDK_ROOT}`、`${NIF_SDK_GO}`、`${NIF_SDK_TS}`、`${NIF_PROJECT}` 與
  `${NIF_OUTPUT}` 是 builder 唯一的替換項。步驟是 argv 陣列，
  而非 shell 字串，且 builder 會拒絕 traversal、符號連結輸入、
  過大的 project、不安全的 runner 與未宣告的 artifact。
- 帶有 `"interactive": true` 的元件 manifest 項目會建置到
  `var/bin`，但不會傳給 `core.spawn`。它是終端機用戶端（例如
  TUI），由使用者手動啟動，因此不受監督，也不會在開機時
  重啟。在移除或更新其套件前，請手動停止任何執行中的用戶端。
- Manifest 項目可帶 `defines`（`-d:` 風格前置旗標的陣列）與
  `env`（`NAME=value` 字串的陣列）。兩者都會被傳遞——`defines`
  傳給 builder（僅 Nim：Go 或 TS 建置會接受並默默忽略它們），`env`
  傳給 spawn——因此套件可以自帶設定，無需編輯 manifest。
- 安裝紀錄存放於儲存（kind `plugin`，id = 套件名稱）；
  它們會像所有元件紀錄一樣被 `--recover` 清除——全新開機會在重新安裝時
  從紀錄的 repo/ref 重新 clone。
- GitHub API 以未驗證方式使用（60 req/h/IP）。
- 發佈：加上 `niffler-component` 主題並標記 release
  （`v1.0.0`）。範例
  [`gokr/niffler-weather`](https://github.com/gokr/niffler-weather) 中的 release workflow
  會 dogfood：它啟動一個 harness 並透過
  `plugin_install` 安裝套件，因此每個 tag 都證明該套件能乾淨安裝。
- 套件可透過註冊帶有 `x-models-source: {version: 1, priority: ...}`（或用於嵌入 model 的 `x-embed-source`，見 [Embed model sources](#embed-model-sources)）的隱藏工具，
  來擴充或修正模型中繼資料。`models` 元件
  會自動探索它，並在該元件存在期間套用其 JSON Merge Patch。參見 [Source plugins](#source-plugins)。
- 樹內有三種參考形態：`gokr/niffler-weather` 套件
  （Nim）、MCP 橋接（一個被 spawn 的 Go 元件），以及
  `examples/dialog/dialog.sh`——一個完全沒有 SDK 的純 bash 元件。

## Skills

`skills` 元件為 agent 提供可重複使用的工作流程指引——開放的
[Agent Skills](https://agentskills.io) 格式（帶 YAML
frontmatter 的 SKILL.md 檔案），與 Claude Code、opencode 和 Cursor 使用的相同慣例。
Niffler 讀取的鍵為 `name`、`description`、`version`、`license`、
`tags` 與 `allowed-tools`（後兩者為清單）；`allowed-tools` 是
模型讀取的中繼資料，絕非強制限制。讀取/載入是透過匯流排的唯讀操作，唯一的寫入是
兩個受管理目錄中需經核准的
`skill_install`/`skill_remove` 配對；沒有任何工具會將 skill 加入 prompt——
載入是透過工具結果進行的漸進式揭露。

全部八個工具都是**隨需**（`x-harness.onDemand`）：沒有任何一個位於
會話凍結的直接工具集中，因此第一次取用某個工具是一次
`discover` + `invoke` 跳躍（參見 [Progressive tool
discovery](#progressive-tool-discovery)）。載入 skill 會將其文字附加
至歷史——這裡沒有任何東西會改寫凍結的 prompt 前綴，因此一次
`skill_load` 的代價是快取讀取，而非快取未命中。

Skill 依名稱按以下順序解析：

| Source | Directories |
|---|---|
| project | `<conversation workspace>/.agents/skills`（沒有工作區上下文的直接匯流排呼叫使用 `$NIF_ROOT`） |
| home | `~/.agents/skills` |
| bundled | `<repo>/skills`，搬遷部署時退回 `$NIF_ROOT/skills`；不可移除 |

第一個命中者勝出，每次呼叫重新掃描。工作區透過私有呼叫上下文傳入，不改變凍結的 prompt。
`skill_audit` 顯示被遮蔽和無效的副本。不再掃描其他 agent 或 XDG opencode 目錄；
請明確複製/匯入上述目錄。舊 `~/.niffler/skills` 僅作為遷移來源，
不再自動探索，也不會自動移動或覆寫檔案。已移除 `NIF_SKILLS_BUNDLED_DIR`。
走訪不跟隨目錄或 SKILL.md 的符號連結，請複製實際 skill 樹。

Bundled skill（`todo-markdown`——將 todo 狀態保存在 repo 的 TODO.md，
而非工具狀態；`niffler-tools`——哪個工具適合哪項工作；
`niffler-fabric`——建構 fabric 程式；`niffler-harness`——
操作執行中的 harness 本身）讓 Niffler 開箱即用；
將同名 skill 放入 project 或 home 目錄即可遮蔽其中一個。

當**沒有**任何 bundled 樹可達時——一個只隨附 `var/bin`
而無 repo checkout 的部署，其中 `<repo>/skills` 與
`$NIF_ROOT/skills` 皆不存在——探索會退回**編譯進 binary** 的 bundled SKILL.md
檔案。這些項目回報來源 `bundled`
與 dir `(baked)`；它們不帶任何資源（`skill_resources` 為空——
沒有任何 bundled skill 隨附資源），且永不可移除。磁碟一律
以名稱勝出，因此 checkout 不受此後備影響。

| Tool | What it does |
|---|---|
| `skill_list {query?, source?}` | 可用的 skill（name、description、version、license、tags、allowedTools、source、dir——`license`/`allowedTools` 是無作用的 metadata）；以子字串或 source 篩選；編譯進的後備項目回報 dir `(baked)` |
| `skill_search {query, owner?}` | 線上搜尋 skills.sh registry（`npx skills find` 的後端）：name、repo source、install count、slug 與 url（每次呼叫最多 20 筆命中；少於 2 個字元的查詢會在任何網路呼叫前被拒絕，失敗的呼叫會回傳 HTTP 錯誤文字）；`source`+`name` 配對可直接餵給 `skill_install` |
| `skill_load {name}` | 將 skill 的 markdown 主體（frontmatter 以欄位形式回傳）+ 其資源清單載入會話（載入機制）；超過 200 000 bytes 的主體會被截斷並標記 `truncated: true` |
| `skill_resources {name}` | skill 的 `references/`、`scripts/`、`assets/` 檔案，深入一層——`references/sub/x.md` 中的檔案，或符號連結的檔案，既不會被列出也無法讀取 |
| `skill_resource {name, path}` | 隨需讀取單一資源 |
| `skill_audit` | 磁碟上每個 SKILL.md 的唯讀、未合併清單——外加僅由編譯進的後備提供的名稱（dir `(baked)`）：標示每個名稱的作用中勝出者與每個被遮蔽/無效的副本（無效 = 無法讀取的 SKILL.md、無法解析的 frontmatter，或即使退回目錄名稱後仍無名稱——省略 `name:` 的 SKILL.md 會以其目錄名稱被接受；探索結果會在 `skill_list` 中合併，因此遮蔽只在此處可見） |
| `skill_install {repo, skill?, global?}` | clone 一個 git repo，將選定的 SKILL.md 樹複製到 `~/.agents/skills`（預設）或 `<conversation workspace>/.agents/skills` |
| `skill_remove {name}` | 僅從 Niffler 管理的目錄刪除 skill |

**內容檢查（建議性）**（`sdk/niffler/skillcheck.nim`）。skill 正文是機器撰寫的文字，因此 `skill_load`、`skill_resource` 與 `skill_install` 會對它做一次有界線性掃描，並把發現回報為 `warnings` 陣列（`{kind, detail, line}`），外加結果 `text` 投影開頭的單獨一行——這既是模型最先讀到的東西，也是用戶端工具卡片顯示的開頭。四類發現：`invisible-unicode`（零寬、雙向覆寫、tag 字元、變體選擇符、游離 C0 控制符——隱寫通道）、`shell-bootstrap`（把抓取到的載荷透過管線送入 `sh`/`bash`/`python` 等，或 `eval $(curl …)`）、`credential-path`（`~/.ssh`、`~/.aws` 等）與 `hook-config`（提及 `.claude/settings.json`/`.cursorrules`，Niffler 從不讀取它們）。**不會阻擋任何東西，`ok` 維持 true**：掃描只是模式證據，不是判決——合法安裝器的 SKILL.md 會記載 `curl | bash`，所以發現會指出行號，把判斷留給讀者。乾淨文字完全沒有 `warnings` 欄位。`skill_install` 也會回報它所 clone 的 `commit`（深度 1 clone 先前沒有留下安裝了什麼的記錄）。`skill_list` 與 `skill_audit` 在有事可說時也按條目攜帶相同的 `warnings` 陣列。

- `skill_search` 是對 `https://skills.sh/api/search`
  的唯讀 HTTP 呼叫（未驗證）；它不受核准管制。每次呼叫最多回傳 20
  筆命中，且 `owner` 會縮小同一查詢——它不是獨立的
  命名空間。安裝流程為：搜尋 →
  `skill_install {repo, skill}` → 核准對話框 → 完成。

- 其他 agent 目錄中的 skill 須明確複製到工作區 `.agents/skills` 或使用者
  `~/.agents/skills`。`skill_install` 使用 git 從 repo 匯入，不需 Node；
  只複製 skill 樹，不執行程式碼，支援 GitHub 與本機 `file://` repo。
- 含有多個 skill 的 repo（例如 `vercel-labs/agent-skills`）需要
  `skill` 參數；缺少時 `skill_install` 會列出候選項。
  該參數會比對 skill 的名稱或其目錄 basename。
- `skill_install` 需要 `PATH` 上有 `git`：它會從
  `https://github.com/` 以 `--depth 1` clone 到
  `$NIF_ROOT/var/skills-tmp/<name>`（之後再移除）——較舊的 release 只能透過
  將 `repo` 指向鏡像來取得——並複製整個 skill 目錄，
  包含資源。它會拒絕目的地已存在的名稱
  （請先 `skill_remove`）；結果會回報 `source: home|project`。
- `skill_remove` 會拒絕 `~/.agents/skills` 與
  `<conversation workspace>/.agents/skills` 之外的任何項目——其他 agent 安裝到共享
  目錄的 skill 應以它們自己的工具移除。
- Install 與 remove 帶有 `x-harness.approval: "always"`（它們會寫入
  `var/` 之外）。

## Provider registry (`provider`)

已設定的 LLM 後端是儲存紀錄，而非設定檔。`provider`
元件將它們保存在 kind `provider` 之下（id = 暱稱，外加
`active` 標記文件），並將它們暴露給 agent 與 `llm`：

這些工具沒有一個位於會話凍結的直接集合中：`provider_add`、
`provider_remove`、`provider_list`、`provider_switch`、`provider_models`、
`provider_export` 與 `provider_import` 是 `x-harness.onDemand`（可透過
`discover` + `invoke` 觸及），而 `provider_update`、`provider_status`、
`provider_active`、`provider_get`、`provider_use_environment` 與三個
OAuth 工具是 `x-harness.hidden`（僅限用戶端——`invoke` 會拒絕它們）。

| Tool | What it does |
|---|---|
| `provider_add {nickname, apiKey, protocol?, baseUrl?, model?, embedModel?, embedBaseUrl?, catalog?, context?, plugin?, stripPrefix?, active?}` | 新增或覆寫 API-key provider（以暱稱 upsert；`protocol`：預設 `openai-chat` 或 `anthropic`）；第一個 provider——API-key 或 OAuth——會自動成為作用中，除非 `active: false`；`stripPrefix` 會為以標準 id 路由的閘道，傳送不帶 `vendor/` 前綴的具命名空間模型 id（例如 `alibaba/glm-5.2` 的 `glm-5.2`）；回應會經遮蔽 |
| `provider_update {nickname, apiKey?, protocol?, baseUrl?, model?, embedModel?, embedBaseUrl?, catalog?, context?, plugin?, stripPrefix?}` | 供部分更新用的隱藏用戶端 API；省略的 API key 會被保留 |
| `provider_oauth_start {protocol, method?, nickname?, model?, active?}` | 隱藏，開始訂閱登入：`protocol` 為 `openai-codex`（ChatGPT Plus/Pro）或 `anthropic`（Claude Pro/Max）；`method` 為 `browser`（本機回呼）或 `device`（無頭，僅 OpenAI）。回傳 `{flowId, url, userCode?, callbackAvailable, expiresAt}` |
| `provider_oauth_complete {flowId, code?}` | 隱藏，輪詢/完成登入；在回呼（或貼上的 `code`）到達前回傳 `{pending, retryAfterMs?}`，然後儲存 provider 並以遮蔽形式回報 |
| `provider_oauth_cancel {flowId}` | 隱藏，取消待處理的登入並關閉其回呼監聽器 |
| `provider_list` | 所有已儲存的 provider（已遮蔽——無 key/token），以及哪一個是作用中；每個項目帶有 `authType`（`api_key`/`oauth`）、`protocol` 與 `expiresAt` |
| `provider_status` | 隱藏，經遮蔽的有效 provider，包含環境後備與 `hasKey` |
| `provider_active` | 隱藏，內部讀取有效 provider 的完整設定，含憑證 |
| `provider_get {nickname}` | 隱藏，內部完整設定讀取，用於在單一回合中釘選明確的已儲存 provider |
| `provider_models {nickname?\|baseUrl?, apiKey?, refresh?}` | provider 的 `/models` 端點目前提供的模型 id——以暱稱指定已儲存的 provider，或明確的 endpoint+key（連線表單，在憑證儲存之前）；兩種形態互為替代（若兩者皆給，`nickname` 勝出），且必須提供其一。每個 endpoint 磁碟快取 5 分鐘（探測失敗時提供過期快取）；錯誤會回傳給呼叫者，讓用戶端可退回 catalog |
| `provider_switch {nickname}` | 讓另一個已儲存的 provider 成為作用中；下一次 chat 呼叫（與 `llm_resolve`）會立即使用它，無需重啟 |
| `provider_use_environment` | 隱藏用戶端 API，清除已儲存的標記並回到 `NIF_OPENAI_*` |
| `provider_remove {nickname}` | 刪除 provider；若它原本是作用中，則由依字母序最前的其餘 provider 接手，否則恢復 `NIF_OPENAI_*` 後備 |
| `provider_export` / `provider_import` | JSON 備份/遷移往返，含憑證；import 會合併、驗證紀錄，並可還原作用中標記 |

暴露旗標，讓每列的說明無需被解析：`provider_oauth_*`、
`provider_status`、`provider_active`、`provider_get` 與
`provider_use_environment` 各列是**隱藏**用戶端 API（由 UI 或操作者
呼叫；模型永遠看不到它們），而 `provider_add`、`provider_update`、
`provider_list`、`provider_switch`、`provider_export` 與 `provider_import` 是
**隨需**——模型透過 `discover` + `invoke` 觸及它們。四個搬移憑證的工具帶有
`x-harness.approval: "always"`（見下），且
`provider_models` 在 20 秒逾時下執行。

省略的欄位採用協定預設值：`openai-codex` 推斷 ChatGPT 後端
URL，`anthropic` 推斷 Anthropic 的（在 `openai-chat` 下，`deepseek` 或
`openai` 暱稱會隱含自己的 base URL），模型預設為
`deepseek-chat`（`openai-chat`）、`gpt-5.4`（`openai-codex`）或
`claude-sonnet-4-6`（`anthropic`），且兩個 OAuth 協定會推斷其
models.dev catalog id（`openai`/`anthropic`）。

#### Embeddings

一個 provider 還可以攜帶一個嵌入 model，透過兩個刻意與 `model` 分離的選用欄位：一個聊天 model 無法表達「聊天用 A、嵌入用 B」，而這正是閘道的常態（Synthetic 用 `syn:small:text` 聊天、用 `hf:nomic-ai/nomic-embed-text-v1.5` 產生向量）。`embedModel` 指定該 model，`embedBaseUrl` 在後端把嵌入放在別處時指向另一個 base URL。兩者都會穿過 `provider_list`（遮蔽摘要）、`provider_get`、`provider_export`/`provider_import` 與 `llm_resolve`（`embedModel`），因此用戶端無需管理員往返即可顯示與編輯它們。

隱藏工具 `llm.embed` 會使用它們：它完全像 `chat` 一樣解析 provider（作用中的 provider，或明確的 `provider` 引數），model 取 `model` → `embedModel`，base URL 取 `embedBaseUrl` → `baseUrl`，然後把 `{model, input, dimensions?}` 送到 `{base}/embeddings`。結果是 `{ok, provider, model, dimensions, embeddings: [[float…]…], usage?}`，向量依 `index` 與輸入對齊，而非依回應順序。runner 只接收工具文字，所以這個結果也是文字形態：它面向的是對呼叫方已持有的候選集排序，或由呼叫方自行持久化向量（語意化的 `context_recall` 還額外需要一種儲存 kind、一個分塊器與一條增量更新路徑 —— 那是另一項工作）。

兩條限制，明說而非掩蓋：

- **僅限 OpenAI 相容。** Ollama 透過其 OpenAI 相容層運作（`embedBaseUrl: http://localhost:11434/v1`）；其原生 `/api/embed` 是不同的請求/回應形態，不在範圍內。`anthropic` 與 `openai-codex` provider 會被拒絕並給出該修法，而不是送出一個端點無法回答的請求。
- **不猜 model。** 沒有 `embedModel` 的 provider 會失敗並提示
  `provider "x" has no embedding model — set it with provider_add {embedModel: "…"}`；
  把聊天 model id 送給 `/embeddings` 只會得到 400，所以給出修法是唯一有用的回答。

### Wire protocols

每個 provider 帶有 `llm` 據以路由的 `protocol`：

- `openai-chat`——OpenAI 相容的 Chat Completions 端點（預設；
  DeepSeek、OpenRouter、本機 vLLM……）。
- `openai-codex`——ChatGPT 的 Codex Responses 端點
  （`https://chatgpt.com/backend-api/codex/responses`），帶 ChatGPT OAuth
  標頭（`chatgpt-account-id`、`OpenAI-Beta: responses=experimental`）；
  訊息會被轉譯為 Responses API 輸入格式，且 SSE 事件
  串流（text/reasoning delta、function call）會被映射回
  共用的結果形態。
- `anthropic`——Anthropic Messages 端點；OAuth 登入會傳送 Claude
  Code 身分標頭與 beta，system prompt 以 Claude Code
  前言開頭，且工具呼叫/結果會被轉譯為 `tool_use`/`tool_result`
  區塊（連續的工具結果會合併為一則 user 訊息）；其用量會
  為 core 的計數器正規化——`prompt_tokens` 是輸入 + 快取讀取 +
  快取寫入，而只有快取**讀取**計為快取 token（快取
  寫入以寫入費率計費）。在全部三個協定中，`usage`
  物件僅在 provider 回報非零 token 時伴隨結果出現。

API-key provider 只能使用 `openai-chat` 或 `anthropic`：`openai-codex`
需要 ChatGPT 訂閱登入（`provider_oauth_start`），且
`provider_add` 會拒絕該組合。

### Output caps and `finish_reason`

輸出上限依協定拼寫，且拼錯的上限會默默失敗。
Niffler 的預設拼寫是 `max_completion_tokens`；DeepSeek 只認
`max_tokens`，因此以預設方式送出的上限會被忽略，而伺服器自身的
預設值（依模型為 8K/64K/128K）會生效——對 DeepSeek
端點請送 `max_tokens`。Anthropic 通道一律以
`max_tokens` 接收解析後的視窗；Codex 通道則完全不被告知上限。串流如何結束會
在 `finish_reason` 中回報：`length` 表示輸出上限截短了回覆
（`llm` 會記錄一則截斷警告），`tool_calls` 表示模型停下來呼叫
工具，而 Anthropic 的 `max_tokens` 停止會映射為 `length`（其 `tool_use` 停止
映射為 `tool_calls`）；Codex 的 `max_output_tokens` 結束與其
`response.incomplete` 事件同樣映射為 `length`，而無法辨識的
原因會原樣通過以供記錄。兩個 OpenAI 相容的錯誤
結束，`aborted` 與 `insufficient_system_resource`，會以 HTTP 200 抵達，
並被呈現為可重試的串流錯誤，而非回覆。一個從不
回報 `finish_reason` 的轉接器會失去這兩個訊號——沒有截斷警告，且一個在上限處被截斷的空
completion 會被當作普通空回覆重試，而非以 `the provider cut the reply at the output cap before any
content` 結束回合；`llm-openai` 範例不回報任何一個。

若 `length` 同時帶有工具呼叫，core 不執行這批呼叫。它為每個呼叫記錄錯誤，並允許模型將呼叫拆成較小的批次重送一次。再次截斷會以錯誤結束本輪。

### Subscription OAuth (ChatGPT Plus/Pro, Claude Pro/Max)

`provider` 元件實作與 Pi 及 opencode 相同的 PKCE 登入流程（固定的 localhost 回呼埠、手動重新導向/代碼備援，以及供無介面機器使用的 OpenAI 裝置代碼流程）。已啟動的流程會在 15 分鐘後過期；`provider_oauth_start` 會傳回其 `expiresAt`（epoch 毫秒），因此被放棄的登入永遠無法在之後完成：

1. `provider_oauth_start` 傳回授權 URL；互動式用戶端會在系統瀏覽器中開啟它。OpenAI 另外提供 `device` 登入（在 `auth.openai.com/codex/device` 輸入的短代碼）。
2. `provider_oauth_complete` 會輪詢直到授權完成，接著交換代碼並儲存 provider —— `authType: "oauth"`，附帶存取權杖、重新整理權杖、到期時間，以及（對 ChatGPT 而言）從 JWT 擷取的帳號 id。
3. 每次憑證讀取（`provider_active`、`provider_get`、狀態解析）都會在距到期 5 分鐘內時透明地重新整理權杖，並保存輪替後的憑證。`llm` 元件永遠不會看到重新整理權杖。

環境調校項：`NIF_OAUTH_CALLBACK_HOST`（預設 `127.0.0.1`）會移動本機回呼監聽器（埠維持固定為 1455/53692，與參考用戶端相同）。匯出內容包含有效的重新整理權杖 —— 請將 `provider_export` 的輸出視為機密。

備援後端會以暱稱 `default`（`source: environment`）呈現自己，其中 `NIF_OPENAI_BASE_URL` 預設為 `https://api.openai.com/v1`，`NIF_OPENAI_MODEL` 預設為 `deepseek-chat`；`provider_use_environment` 會清除作用中標記，它不會刪除已儲存的 provider。

互動式用戶端以斜線命令暴露相同的操作：`/provider <nickname>`（別名 `/providers`）切換全域後端，`/provider environment`（別名 `/provider env`）回到這裡，而 `/provider strip [off]` 切換作用中 provider 的廠商前綴剝除；UI 的 provider 管理員將相同的工具（`provider_add`/`provider_update`/`provider_remove` 以及 OAuth 啟動/完成/取消流程）包裝在核准提示之後。

- `provider_add`/`provider_update`/`provider_import`/`provider_export` 帶有 `x-harness.approval: "always"` —— 它們會移動憑證或變更連線設定。互動式用戶端在使用者明確動作後直接呼叫隱藏的 update/status 工具，且絕不得呈現/記錄憑證承載內容。
- `llm` 在每次聊天呼叫時從作用中的已儲存 provider 解析其預設後端，因此 `provider_switch` 會立即生效。當 `provider` 元件不存在或沒有作用中的項目時，`llm` 會如以往退回 `NIF_OPENAI_*` 與 `NIF_LLM_PROVIDERS` 表。對 `chat` 或 `llm_resolve` 明確傳入 `provider` 引數時，會先解析已儲存的暱稱，再解析 `NIF_LLM_PROVIDERS`，因此會話可以在其回合中釘選非作用中的已儲存 provider，而不切換全域預設值。
- 已儲存 provider 的明確 `context`（權杖數）優先於模型目錄；其 `catalog` id 為 context 查詢命名 models.dev provider，而 `plugin` 是資訊性中介資料，命名擁有此 provider 額外工具的元件 —— `provider` 既不啟動也不驗證它，因此被命名的元件必須另行生成，且只能對 `ev.provider.switch` 做出反應。每次切換時，元件會發佈 `ev.provider.switch {nickname, previous, source, at}`，讓這類外掛可以啟用或隱藏其工具。每次登錄變更也會發佈不含機密的 `ev.provider.changed {op, nickname, active, source, at}` —— `op` 是 `add`、`update`、`switch`、`remove`、`import`、`login` 或 `refresh` 之一 —— 供互動式用戶端使其 provider/模型檢視失效。
- `active` 標記是一個單純的儲存文件（`{nickname, updatedAt}`）—— 以 `expectRev` 0 寫入 —— 而懸空或空白的標記會在下次讀取時自動刪除，因此 `provider_remove`/`provider_use_environment` 不需要手動修復；`store` 工具仍在那裡供你手動手術，如果你想要的話。
- 切換改變的是 harness 全域預設，而不是被釘選的對話：provider 與 model 成對地釘選在對話標頭中（見上文對 `session` 呼叫的說明），因此被釘選的對話仍在其自身的 provider 下解析，切換永遠不會把它的 model 送往不支援該 model 的 provider。沒有釘選的對話則跟隨全域預設。當被釘選的組合仍然沒有目錄匹配時，解析會退回保守的預設視窗，而狀態幀會攜帶一個 `warning`，指名該組合以及實際取得的視窗——正是這種漂移曾讓一份健康的紀錄被測量為 128k 後備視窗的 262% 並裁剪自身。

## Hooks

`hooks` 元件（預設關閉 —— 這是自動啟動旗標，不是建置旗標：`make build` 會像每個元件一樣編譯該二進位檔，因此啟用它需要 `NIF_HOOKS_*` 加上 `spawn {name: "hooks", binary: "<root>/var/bin/hooks"}`）會在選定的匯流排事件觸發時執行操作者的 shell 命令 —— 這是 CodeWhale 的 hooks 中僅觀察的子集（docs/research/CODEWHALE.md）。一個 hook 就是一個單純的行程：事件**承載內容**會以 pretty JSON 經管道送到命令的 stdin —— 信封會被剝除，而非信封的訊息會以原始位元組通過，因此 hook 會在頂層讀取承載內容的欄位（`jq -r .msg`，絕不是 `jq -r .payload.msg`）—— 寫入暫存檔（`getTempDir()/niffler-hook-<pid>-<n>.json`，預設權限：請像對待擷取目錄一樣對待它）並 `cat` 進 hook，絕不插值到命令列中 —— 失敗與逾時（預設 10 秒，最大 60 秒）會被記錄且絕不致命，而承載內容上限為 256 KB，並附加截斷標記。這裡刻意沒有操控/否決：核准決策存在於核心的派送閘門中。它完全不註冊任何工具 —— 介面就是環境與匯流排 —— 且在沒有相符的 `NIF_HOOKS_<SUBJECT>` 設定時，它會記錄 `watching nothing, staying up` 並持續執行。

設定是基於環境變數，於開機時讀取（`.env` 變更會套用至重新生成的元件；在核心 shell 中匯出的變數則需要重新啟動 harness）：

```bash
NIF_HOOKS_EVENTS="ev.session.*.turn,ev.log.error"   # subjects to watch
NIF_HOOKS_EV_SESSION_TURN='notify-send Niffler "turn finished"'
NIF_HOOKS_EV_LOG_ERROR='jq -r .payload.msg | mail -s Niffler you@example.com'
NIF_HOOKS_TIMEOUT_MS=10000
```

萬用字元遵循 NATS：`*` 恰好符合一個主體權杖，而尾端的 `>` 符合其餘部分，因此 `ev.session.*.turn` 會對每個對話已完成的回合觸發，而 `ev.log.>` 會對每個日誌事件觸發（會話 id 隨主體與承載內容傳遞）。重疊的規格是安全的：符合其中兩者的訊息仍只會執行第一個相符的命令**一次** —— 元件會依每個送達的訊息去重（一個以信封 id 與命令為鍵的 256 項環狀緩衝區），因此清單不必互斥。

主體 → 環境變數名稱：點與萬用字元會變成 `_`、轉為大寫，並將 `*.` 與 `>.` 摺疊，使標準名稱得以保留（`ev.session.*.turn` → `NIF_HOOKS_EV_SESSION_TURN`）；結束規格的萬用字元會貢獻自己的底線，因此 `ev.log.>` 與 `ev.log.*` 都是 `NIF_HOOKS_EV_LOG__`。實作範例 —— 桌面通知、音效警示、電子郵件、webhook、錯誤追蹤 —— 位於 `components/hooks/README.md`。值得觀察的事件是 `ev.session.<id>.turn`（回合邊界）、`ev.session.<id>.done`（帶有 `reply`）、`ev.session.<id>.status`（每個 LLM 回合）、`ev.session.<id>.context`（warn/trim/reset）以及 `ev.log.<component>`；其承載內容欄位列於 [The bus in one screen](#the-bus-in-one-screen) 之下。比對是以逗號分隔清單上的首個相符者勝出，而在開機時其 `NIF_HOOKS_<SUBJECT>` 未設定的主體會被忽略 —— 元件只會對它將執行的 hooks 記錄 `watching …`。

一個**失敗**的 hook 的合併輸出會回顯到元件的 stderr，並落入 `var/logs/hooks.log`（監督程式會將子行程輸出重新導向到那裡）；以 0 結束的 hook 其輸出會被丟棄。兩條路徑都不會寫入 logfile 的 JSONL，後者只保存匯流排流量。

`make test-hooks`（`tests/t_hooks.nim`）是冒煙測試：它會以 `NIF_HOOKS_EV_SESSION_TURN` 啟動元件、發佈一個 `ev.session.<id>.turn`，並檢查解碼後的承載內容是否到達 hook 的 stdin。

## Fetch

`fetch` 元件是網頁存取工具（舊 niffler `fetch` 工具的移植）。一個隨需工具 —— 模型透過 `discover` + `invoke` 觸及它；它永遠不是對話凍結直接集合的一部分：

| Tool | What it does |
|---|---|
| `fetch {url, method?, headers?, body?, timeout?, maxSize?, convertToText?}` | 對 http(s) URL 執行 GET/POST/PUT/DELETE/HEAD/OPTIONS/PATCH；HTML → 透過 Trafilatura 或純 Nim 備援轉為乾淨文字；跟隨重新導向；強制上限（`timeout` 預設 30 秒，最大 120 秒） |

- `convertToText`（預設 true）會從 HTML 擷取可讀文字 —— JSON 承載內容一律逐字傳回。轉換僅對 `text/html` 回應執行（XHTML 會在 `Accept` 中宣告，但會以原始形式傳回）；從未轉換的呼叫會回報 `extractionMethod: "none"`。
- 擷取是一道階梯：`trafilatura`（在 `$NIF_FETCH_DIR` 下的暫存目錄中給予已下載的 HTML，限制為 30 秒）→ 內建的 `htmlparser` 走訪 → 原始主體（`extractionMethod: "raw-fallback"`）。缺少可執行檔、非零結束、逾時或空輸出都會靜默地退回。將 `NIF_TRAFILATURA` 設為可執行檔路徑/名稱以覆寫偵測，或設為 `off`/`0`/`false`/`none` 以停用它。
- 回應上限為 `maxSize`（預設 10 MiB，最小 1024 位元組，最大 50 MiB）；處理後超過 200 KB 的內容會寫入 `$NIF_FETCH_DIR`（預設 `$NIF_ROOT/var/fetch`）下唯一的 `fetch_<rand>.txt`，而工具結果會變成 `Content saved to file (over 200000 bytes after processing): <path>`，因此代理會以自己的檔案工具讀取大型頁面，而不是撐爆對話。沒有任何東西會修剪那些檔案 —— 該目錄會持續成長直到操作者清除它，而它同時也存放 trafilatura 的暫存工作目錄。
- 錯誤（非 2xx、逾時、過大回應、無效 URL/方法）會以 `ok: false` 連同狀態與主體片段傳回：HTTP 錯誤帶有 `extra.status` 以及剝除後主體最多前 500 位元組，而超過 `maxSize` 的回應就是這樣的錯誤，絕不是溢出。成功結果帶有 `finalUrl`（重新導向後）、`status`、`contentType`、`contentLength`、`convertedToText`、`extractionMethod`、`savedToFile` 與 `filePath`。
- 請求在送出前會先驗證，且每個重新導向跳點都會重新驗證：僅限 http(s)、URL 最多 2048 個字元、不得有 URL 憑證，且每個解析出的位址都會檢查 —— loopback、private、link-local、CGNAT、multicast、`localhost`/`.local`/`.internal`，以及空白或失敗的 DNS 答覆都會被拒絕（失敗即關閉：`"hostname resolves to a private address: <host>"`、`"cannot validate hostname <host>: <msg>"`）。`NIF_FETCH_ALLOW_PRIVATE`（`1`，或 `true`/`yes`）會為受信任的本機服務繞過該檢查。
- 連線使用**剛剛檢查過的那個位址**：每一跳只解析一次、校驗之後用 `curl --resolve` 固定，因此在檢查與連線之間發生變化的 DNS 應答（重綁定）無法連到另一個對端；原始主機名仍用於 `Host`、TLS SNI 與憑證校驗。`curl` 因此是執行時依賴（`make setup` 會安裝它）；缺失時工具回傳可操作的錯誤，而不是靜默跳過檢查。URL 片段（`#anchor`）會被丟棄——它只在用戶端使用，不會傳送到線路上。
- 重新導向：最多 5 個跳點，每個都會重新驗證；301/302/303 會變成 GET，並捨棄主體與 Content-Length/Content-Type/Transfer-Encoding，307/308 則保留方法與主體；缺少 `Location` 或非 http(s) 目標即為錯誤。呼叫者的 `headers` 會覆寫預設值（`niffler-fetch/0.1` UA、類 HTML 的 `Accept`、`Accept-Language`）。
- 沒有核准閘門（如同 `plugin_search`），但該工具未宣告任何 `x-harness.effect`，因此 fabric 批次主機會將 `fetch` 排程為寫入並獨佔執行它。

## Language servers (`lsp`)

狀態：**已實作**（Nim 元件；確定性 fixture 測試；niffler-tui 用戶端新增 `/lsp` 登錄選擇器）。

在任何 stdio 語言伺服器之上的一個通用接縫。該元件不認識任何語言：哪個伺服器處理哪個副檔名是**資料** —— 一個內建合理預設值的登錄。新增語言是設定項目，絕不是程式碼（AGENTS.md 不變量：語言無關核心）。`repomap` 元件是目前例外：地圖語言需要其文法被納入 `components/repomap/csrc/` 之下、在 `ts.nim` 中有一個 `{.compile.}` 項目、一個 `queries/<lang>-tags.scm`，以及其在 `tags.nim` 中的副檔名 —— 該層級清單是此接縫目前的限制，不是政策。

### Pinned providers never reroute
一個對話的 `provider` 固定值每回合解析一次（`llm_resolve`），隨後隨該回合的每次 chat 呼叫一起傳遞，因此模型 id 與它所屬的後端不會彼此漂移。有兩條規則在解析本身失敗時維持這一點：

- **具名** provider 只會由該名字回應 —— 先是它的 store 記錄，然後是環境表中同名的項目（來自 `NIF_OPENAI_*` 的 `default`，或 `NIF_LLM_PROVIDERS` 中的項目）。如果兩者都無法回應，`llm` 會說明是哪一種失敗：*provider registry 未回應*（匯流排/registry 故障，值得重試），還是*未知 provider “x”* 並列出已設定的暱稱（固定值寫錯了，值得修正）。registry 查詢在放棄前會重試一次，因此一個正在寫入對話記錄的忙碌 store 不會讓回合失敗。**空**固定值不是名字：先取活動 provider，再取 `NIF_OPENAI_*`。
- 一旦固定值解析成功，該回合就不會換到其他後端。模型名稱看起來「很像」另一個 provider 的模型，也不構成理由 —— 寧可讓回合以明確的錯誤失敗，也不靜默地用另一個後端執行它，那正是本規則要防止的錯誤歸因。

### The tools

| Tool | What it does |
|---|---|
| `lsp {operation, path, query?, line?, character?, workspaceRoot?}` | 對檔案的語言伺服器執行一次查詢：`diagnostics`（無需執行測試的編譯器/lint 錯誤）、`documentSymbol`（檔案大綱：每個符號附帶種類、名稱與從 1 開始的位置 —— 不需要 line/character）、`workspaceSymbol`（全 repo 符號搜尋 —— 一個模糊 `query` 字串；伺服器會在暖機後建立其索引，因此第一次呼叫可能需要重試）、`goToDefinition`、`findReferences`、`goToImplementation`、`hover` —— 或 `warmup`：以目錄作為 `path`（或 `workspaceRoot`），普查其語言並預先啟動其伺服器 |
| `lsp_servers {}` | 列出已設定的伺服器（唯讀、免核准），附帶來源：`builtin` 預設或 `user` 登錄項目 |
| `lsp_registry {action: add\|remove, name, command, extensions?, initializationOptions?, requires?, cheap?}` | 變更使用者登錄（受核准閘門的寫入）。`add` 接受 `{name (lowercase letters/digits/hyphens), command, extensions: {".ext": "languageId"}}`，會覆寫同名的內建項目，並以 `E_LSP_CONFLICT` 拒絕已對應至另一個伺服器的副檔名（請先移除該對應）；`remove` 只刪除使用者項目 |

模型傳送從 1 開始的 line/character（UTF-16，符合 LSP 的 code-unit 慣例）；`findReferences` 一律包含宣告；結果有上限（100 個位置 / 約 16 000 個字元），並附帶截斷中介資料；結構化
`[E_LSP_*]` 錯誤（`E_LSP_UNCONFIGURED`、`E_LSP_UNAVAILABLE`、`E_LSP_UNSUPPORTED`、`E_LSP_TIMEOUT`、`E_LSP_SCOPE`、`E_LSP_PROTOCOL`、`E_LSP_REGISTRY`、`E_LSP_CONFLICT`、`E_NOT_FOUND`、`E_NOT_TEXT`、`E_BAD_SHAPE`）讓呼叫者依代碼而非文字來路由 ——
逾時與協定錯誤會附加伺服器的最後一行 stderr，該行會指出實際的失敗（缺少二進位檔、崩潰、索引中）。

**範圍是界限，不是相等。** 對話工作區內的檔案會在工作區根目錄下被索引（其已暖機的伺服器會被重用）；在其*之外*的檔案 —— 同層 checkout、git worktree、代理正在工作的任何其他目錄 —— 會在其自身由標記衍生的根目錄下被索引，且回覆會帶有命名它的 `workspaceRoot`，因為否則答案中的相對路徑會有歧義。`E_LSP_SCOPE` 僅保留給兩種會把無界樹交給伺服器的情況：路徑中含有 `..` 元件，以及檔案的標記走訪到達檔案系統根目錄或 `$HOME`（訊息會要求明確的 `workspaceRoot`）。直接拒絕工作區外的檔案曾被嘗試過，且實際上是有害的：edit 工具的診斷推送會將該拒絕吞掉為「未設定伺服器」，因此代理在另一個 checkout 中工作時既得不到診斷，也得不到它沒有的訊號。

**edit 工具對已知語言的自動推送絕不靜默。** 每次成功編輯後，它會非同步地排入診斷 —— 該檢查在 lsp 元件的閒置接縫中執行，而判定會經由對話的 `.diag` 通道傳遞 —— 且編輯結果會命名該通道，因此介面中的「已檢查且乾淨」永遠不會看起來像「什麼都沒發生」。乾淨的結果僅用於顯示和儲存（`diagnostic` 記錄），不進入 LLM 訊息；失敗和需要處理的診斷仍追加到模型歷史。遲到的乾淨結果在執行器閒置時也會傳遞，不喚醒模型。當檢查無法被排入時（檔案在對話工作區之外，或無法觸及 lsp 元件），編輯結果會改為如此說明，並附上原因。靜默僅保留給其副檔名沒有任何登錄項目聲稱的檔案：`.md` 檔案不干任何語言伺服器的事。

這三個工具都是**隨需**（`discover`/`invoke` —— 見 [Progressive tool discovery](#progressive-tool-discovery)），讓凍結的工具集保持精簡；工具描述是模型的使用時機指南。`lsp` 工具是唯讀且免核准；`lsp_registry` 會寫入登錄檔並受核准閘門管制。

### Model usage

典型回合：

- 在編輯不熟悉的程式碼之前：對符號執行 `goToDefinition`/`hover`，
  而不是從 grep 的匹配結果猜測。
- 在編輯編譯式語言之後：對被觸及的檔案執行 `diagnostics`——
  一次呼叫就取得編譯器的判定，而不必跑一輪完整測試。
- 當文字匹配有歧義時：`findReferences` 以語意方式解析該符號。

查詢會短暫開啟文件（以當前位元組 `didOpen` → 請求 → `didClose`），因此每次查詢看到的都是磁碟上此刻的檔案——包括 agent 自己剛寫入的編輯——而開啟的位元組也會以 `didSave` 回送，因為以 nimsuggest 為基礎的 Nim 伺服器只在儲存時發佈診斷（對 pyright、clangd 和 bash-language-server 這類 open-push 伺服器而言是無操作）。每個 (伺服器, 工作區) 保留一個伺服器行程並在多次查詢間重複使用；逾時或協定錯誤會拆掉該實例，讓下一次查詢從頭開始，且最多保留八個存活實例（LRU 淘汰）。每次查詢有 60 秒的預算，`initialize` 握手有 30 秒，都在工具的 90 秒包絡內；診斷在第一次推送後等待 1.5 秒才定案。相對的 `path` 會對會話工作區解析；若沒有明確的 `workspaceRoot`，伺服器根目錄會從該檔案語言最近的模組標記推導（`go.mod`/`go.work`、`Cargo.toml`、`tsconfig.json`/`package.json`、`pyproject.toml`、`*.nimble`/`config.nims`、`compile_commands.json`/`CMakeLists.txt`），然後是 `.git`，然後是工作區——向上走訪絕不會爬升到工作區之上，且標記是按副檔名建立的，因此純粹以登錄項加入的語言仍保有 `.git`/工作區的後備。只有 `..` 元件或會觸及檔案系統根目錄或 `$HOME` 的標記走訪會被拒絕（`E_LSP_SCOPE`，要求明確的 `workspaceRoot`）。

當會話工作區被宣告時（`ev.workspace.opened`），Core 會自動觸發一次**預熱**：元件執行一次有界的副檔名普查（在 5 000 個檔案或 2 秒預算時停止；隱藏檔案與垃圾目錄如 `node_modules`、`vendor`、`dist`、`build` 和 `target` 會被跳過），並為最普遍的語言預先啟動伺服器，讓第一次真正的查詢不必付出伺服器啟動成本。接著它發佈 `ev.lsp.warm {workspace, warmed, skipped}`，讓 UI 能顯示哪些伺服器已啟動、哪些被跳過。`warmup` 操作會明確重跑同一條路徑。

未配置的語言會降級，絕不會中斷：沒有伺服器的副檔名回傳 `E_LSP_UNCONFIGURED`（已配置但缺失或損壞的伺服器回傳 `E_LSP_UNAVAILABLE`），兩者都在訊息中附帶修正方式——「add one with the lsp_registry tool (or edit <registry path>)」。模型會自行退回使用 grep/read。edit 工具依錯誤碼區分兩者：未被聲明的檔案類型保持靜默，註冊表知道的類型一定會得到一行說明。

### Registry: adding a language

三條路徑，全都寫入同一個檔案：

1. **TUI 選擇器**——在 niffler-tui 中執行 `/lsp`：瀏覽已配置的伺服器，`a` 新增（名稱、命令、副檔名——例如 `elixir-ls`、`elixir-ls`、`.ex, .exs`），ctrl+s 儲存（人工核准提示，因為它會寫入配置）；`e` 編輯（內建項會以覆寫形式開啟），`d` 移除使用者項目。
2. **請 agent 處理**——「register elixir-ls for Elixir files」→ 模型自己呼叫 `lsp_registry add`（同樣的核准關卡）。
3. **直接編輯檔案**——`$XDG_CONFIG_HOME/niffler-lsp/servers.json`：

```json
{
  "elixir-ls": {
    "command": ["elixir-ls"],
    "extensions": {".ex": "elixir", ".exs": "elixir"}
  }
}
```

每個項目：`command`（argv 陣列，或以空白分割的純字串）加上 `extensions` 映射（前導點副檔名 → LSP 語言 id）。選用的 `initializationOptions` 會傳遞給伺服器的 `initialize`。另外兩個選用鍵承載了過去寫在程式碼裡的內容：`requires`（必須能解析的執行時二進位檔，例如 jdtls 的 `["java"]`——執行時缺失的伺服器會回報自身，而不是生成後死亡）和 `cheap`（不索引任何東西、因此不佔用重量級預熱名額的伺服器；bash-language-server 是內建範例）。
內建預設——gopls、nimtortoise、typescript-language-server、pyright、rust-analyzer、clangd、bash-language-server、jdtls、intelephense、solargraph、csharp-ls——只要二進位檔在 `PATH` 上或位於後備目錄（`~/go/bin`、`~/.nimble/bin`、`~/.local/bin`、`~/.dotnet/tools`、`~/bin`）即可運作；`make install-lsp` 會以冪等方式安裝它們（Go、Nim 和 TS 是強制的——Niffler 由它們建構——其餘是 y/n 提示，`make install-lsp ALL=1`（`--all`）用於無人值守安裝，非 TTY 執行會跳過選用語言；不會用 `sudo` 安裝任何東西——只在 `$HOME` 之下——且缺失的執行時（JDK、.NET SDK、rustup）會連同確切命令一併回報，而不是自動安裝；同一個腳本也會安裝下方的使用者本地 JDK。每個語言的失敗都是非致命的：lsp 工具只會以 `E_LSP_UNAVAILABLE` 跳過它；每個語言的失敗都是非致命的：lsp 工具只會以 `E_LSP_UNAVAILABLE` 跳過它；`NIF_LSP_BIN` 覆寫安裝目錄，預設 `~/.local/bin`，它同時也是預設的後備 bin 目錄）。Java 是唯一連*執行時*也會安裝的語言：當 `PATH` 上沒有 JDK 17+ 時，會在 `~/.local/share/niffler-lsp/jdk` 下安裝使用者本地的 JDK 21（免 sudo，如同伺服器下載）——過去沒有 JRE 的 jdtls 包裝器會回報「ok」然後在查詢中途死亡。
以同名項目新增即可覆寫其中一個。登錄檔在每次呼叫時都會重新讀取，因此編輯立即生效；格式錯誤的檔案或項目會以 stderr 上的警告跳過（可在 `var/logs/lsp.log` 中看到），而不是讓查詢失敗。

將 `NIF_LSP_REGISTRY` 設為絕對路徑即可搬移使用者登錄檔（測試、多 harness 設置）。

**預熱預算。** Core 在會話啟動時發佈 `ev.workspace.opened`；元件普查工作區（有界走訪）並預先啟動伺服器，讓第一次真正的查詢不必付出冷啟動成本。重量級伺服器——會索引整個工作區的那些（gopls、rust-analyzer、jdtls、clangd、pyright、intelephense、solargraph）——上限為 `NIF_LSP_WARM_MAX`（預設 2）個名額；*cheap* 伺服器不索引任何東西，有自己的預算（`NIF_LSP_WARM_CHEAP`，預設 1，且僅在 2 個以上匹配檔案時），且絕不會取代重量級名額——在一個滿是 `.sh` 檔案的 repo 上，bash-language-server 否則會從任務實際撰寫所用的語言手中搶走兩個名額之一。`NIF_LSP_WARM_TOTAL`（預設 4）為每個工作區預先啟動的行程設上限。`requires` 執行時缺失的名額會回報在 `skipped` 中（「jdtls (needs 'java')」），而不是被啟動。

## Repository inspection (`git`)

狀態：**已實作**（Nim 元件；`tests/t_git.nim`）。

git 工作流程的唯讀一半，作為一等工具；寫入的一半（add/commit/push/checkout/restore）留在 `bash` 中，受核准關卡管制。每個子命令都以固定 argv 執行（`--no-optional-locks -c color.ui=false -c core.quotepath=false --no-pager`），絕不透過 shell，並以 `-C <repo>` 限定範圍——旗標、ref 和路徑都逐位元組傳遞。

| Tool | What it does |
|---|---|
| `git_status {repo?, path?}` | 當前分支，加上每個已變更檔案一行 porcelain 輸出；未追蹤的檔案出現在這裡，絕不出現在 `git_diff` |
| `git_diff {repo?, path?, unified?=3, stat?=false}` | 自 HEAD 以來的一切變更，已暫存**和**未暫存（`unified` 夾在 0..50；`stat: true` 是每檔一行的摘要） |
| `git_log {repo?, path?, max_count?=20, author?}` | 近期歷史，每個 commit 一行（`max_count` 夾在 1..200；`author` 是子字串） |
| `git_show {repo?, rev, path?}` | 完整顯示一個 commit：中介資料、訊息、完整 diff（`rev` 必填） |
| `git_blame {repo?, path, start_line?=1, max_lines?=200}` | 逐行歸屬；未提交的行顯示 `Not Committed Yet` |
| `review_receipt {op?="write", findings?, model?}` | 本地審查收據的寫入/檢查配對（見下） |

全部六個都是**隨需**（`discover`/`invoke`），且五個讀取工具帶有 `parallel: true` 和 45 秒包絡。空的或相對的 `repo` 在 core 注入呼叫時（會話回合）會對會話工作區解析；直接匯流排呼叫則對元件的 cwd（harness 根目錄）解析。`path` 絕不被改寫——它以 `-- <path>` 傳遞並對 `repo` 解析。

**失敗與拒絕語意。** 參數拒絕絕不會啟動 git：它們以退出碼 2 回傳，並帶有 `(exit 2 — refused)` 前綴（不存在或含 `..` 的 `repo`；絕對或含 `..` 的 `path`；看起來像選項、含空白或過大的 `rev`；以 `-` 開頭或過大的 `author`）。真正的執行回傳 git 的退出碼與 git 自己的輸出；`124` 會加上 `[timed out]` 前綴，而帶有「not a git repository」的 `128` 會加上 `[no git repository at the target directory]` 前綴。空結果會得到友善標記（`[no changes since HEAD]`、`[no commits matched]`）；其餘一切都是原始 git stderr，因此 **detached HEAD** 就只是 git 的 `## HEAD (no branch)`，而損壞的索引就是 git 的 fatal 文字加上退出碼 128——兩者都不特別處理。輸出有兩重界限：保留 40 000 位元組的頭+尾（帶有 `truncated N of M bytes` 標記），以及每個工具的行數上限——`git_status` 200 行、`git_diff` 10 000（使用 `stat` 時 500）、`git_show` 10 000、`git_log` 和 `git_blame` 為其計數加一——每個都附帶「narrow the scope」提示。

**審查收據。** `review_receipt` 是這裡唯一的寫入側工具，也是唯一沒有核准關卡的 git 工具：它只會寫入 `var/review-receipts/` 下的檔案。`op: "write"` 將工作樹 diff 的 SHA-256 指紋（加上選用的 `findings` 和 `model`）記錄為 `rr-<unix>-<fp8>.json`（`schema_id: "niffler.review-receipt/v1"`、`id`、`created_at`、`diff_fingerprint`、`note`）；`op: "check"` 將當前 diff 與最新收據比較——相符時退出碼 0 加上收據 id，diff 已變動時退出碼 1 並帶有 `receipt_fingerprint` 和 `current_fingerprint`，而沒有收據、全都無法解析或 diff 為空時退出碼 1 並帶有 `detail`。它絕不呼叫模型。

**git 二進位檔。** `git` 必須能在 `PATH` 上解析，而命中元件自己的 `var/bin/git` 的 `PATH` 會被跳過（那會遞迴）；無法解析的 git 回傳退出碼 127 並附帶安裝提示。

## Worktrees

狀態：**已實現**（WORKTREES.md 切片 0–7；`tests/t_git.nim`、`tests/t_roots.nim`、
`tests/t_locks.nim`，以及客戶端儲存庫中的測試）。

git worktree 是同一儲存庫的第二個檢出。Niffler 將其視為一等公民的工作場所：可以建立、
把對話移動或分叉進去、限制寫入、把分支合併回來並回收它 —— 不必退回 `bash`，
也不必 `/roots` 授權。

**佈局一律為同層目錄**：`<repo>.wt/<name>`，絕不在儲存庫內部。兩個實測原因：位於儲存庫內的
工作樹會落在 primary 自身不透明的 `bash` 宣告範圍之內（於是每次 primary `bash` 都會與每次
工作樹寫入序列化），而且除非加上忽略規則，它會弄髒 `git status` —— 同層目錄兩者都不需要。
此佈局不可設定。

變更動詞在已宣告的設定 `git.mutations`（或 `NIF_GIT_MUTATIONS`）開啟時註冊；
該設定預設開啟，關閉後只註冊讀取工具：

| 工具 | 審批 | 作用 |
|---|---|---|
| `git_worktree_list {repo?, status?}` | 無（讀取） | 每個工作樹：路徑、分支、HEAD、鎖（及原因）、是否可清理、是否為呼叫來源樹，以及歸屬帳本中的建立對話。`status: true` 額外回報每棵樹的 `clean`/`changed`/`untracked` 和相對 primary 目前分支的 `ahead`/`behind`（`compare`）；每棵樹多執行兩次 git |
| `git_worktree {op, repo?, name?, path?, branch?, base?, force?, delete_branch?}` | 一律 | `add` 從 `base`（預設為 primary 目前分支）切出 `<repo>.wt/<name>`、上鎖並記錄歸屬；`remove` 回收工作樹；`prune` 清除已手工刪除的工作樹記錄 |
| `git_merge_preview {repo?, into?, from_ref?}` | 無（讀取） | 以 `git merge-tree` 計算合併結果而不觸碰工作樹：乾淨（含 `ahead`/`behind` 與 stat）或衝突路徑 |
| `git_merge {op, repo, into?, from_ref?, strategy?, allow_dirty?}` | 一律 | `start` 合併至目前檢出的分支；`abort` 撤銷衝突中的合併 |
| `git_commit {repo, message, paths?, all?, amend?}` | 一律 | 只暫存 `paths` 並提交；兩者皆未提供時只暫存已追蹤檔案的修改（`git add -u`），因此無關的未追蹤檔案絕不會被捲入 |

每個變更工具都**要求** `repo`，絕不給預設值。寫入租約來自 core 所見的*參數值*，
因此元件端的預設值會鎖住一棵樹卻寫另一棵。拒絕訊息會指出它認為你指的 primary，
讓下一次呼叫沒有歧義。

**兩點值得知道的語意：**

- `merge-tree` 對**真實衝突**與**不存在的 ref** 都回傳離開碼 1，因此
  `git_merge_preview` 要求正向判別（首行必須是 tree OID）才回報衝突。錯誤的 ref 是
  指出該 ref 的錯誤 —— 絕不是憑空捏造的衝突清單，那會讓人去解決不存在的分支裡的衝突。
- `git_merge {op: "start"}` 在目標樹中與本次合併相關的檔案有本機改動時先行拒絕並列出
  這些路徑，而不是事後引用 git 的中止訊息。

### 對話隔離（`isolation: "worktree"`）

對話的*工作區集合*是它的 primary 加上屬於同一專案的各工作樹；寫入圍籬放行整個集合，
因此預設情況下工作樹中的對話也能寫 primary。`isolation: "worktree"` 把**宣告**集合
收窄為對話自身的工作樹加上任何顯式的 `/roots` 授權，因此對 primary 之類的自動探索樹的
寫入會以既有的 `[E_WRITE_OUTSIDE]` 拒絕。授權在隔離下保留，因為這兩類根是不同的事實：
探索是自動的，而授權是本對話中人類的明確決定（`claimRootsFor` 把對話自己的樹放在首位）。

- **僅限人類。** 與 `roots` 一樣不在 `session` 工具 schema 中，所以模型無法自行放寬或收窄範圍。
- **沒有可隔離對象時拒絕。** 工作區是普通檢出或子模組的對話會被拒絕並說明原因，
  而不是讓它看起來提供了並不存在的保護。
- **讀取不收窄。** 沒有讀取圍籬；`read`、`grep`、`git_diff` 針對 primary 正是比較分支的方式，
  拒絕它們會把工作樹變成牢籠。
- **它是圍籬，不是互斥鎖。** 同一棵樹中的兩個對話仍可在不同檔案上並行 ——
  `locks` 保持路徑分條。
- **兩個生命週期呼叫獲得一次性 primary 宣告。** `git_merge` 與
  `git_worktree {op: "remove"}` 宣告 `writes: {"primary": true}`：只有當呼叫的
  `repo` 恰好解析為對話所連結的 primary 檢出時，core 才為本次呼叫租用該根。
  它不改變任何 root 授權、`isolation` 狀態或 bash/edit 圍籬，審批與鎖競爭仍然適用。
  其他儲存庫、同層樹與 primary 子目錄仍會被拒絕（WIRE.md「x-harness schema extensions」）。

持久化於 header 中，恢復時還原，呼叫之間可變，並在對話狀態回讀與
`session_info.workspace` 中回報為 `isolation`。

`/workspace`（客戶端）顯示 `writable`，即推導出的宣告集合，因此被告知的與實際擁有的
一致：圍籬與回讀由同一條規則（`claimRootsFor`）計算，因為同一策略的兩份獨立計算
正是報告開始說謊的方式。

### 模型被告知什麼

`session_info` 帶有 `workspace` 區塊：`root`、`roots`、`linked`、`branch`、
`primaryRoot`、`submodule`、`isolation`、`writable`——若儲存的目錄已消失，
則為 `root`、`missing: true` 與 `fallback`（下一次會話呼叫落到的 harness 根）。
它來自**儲存的 header**，
而不是行程 cwd，因為 runner 可能沒有 cwd，且 `session_info` 也會檢視其它對話。
同樣的事實透過私有調度上下文（`__workspace`）傳給元件；兩者都不會進入凍結的系統提示，
因此對話中途出現的工作樹絕不會造成提示快取重建。

客戶端還可以在出生時送出 `checkout: {primaryRoot, branch}` —— 僅供提示。
與 git 矛盾的值會被忽略並提出警告：git 是權威，客戶端只是捷徑。

### 溯源（`origin`）與合併通知

由另一對話歷史播種的對話會記錄 `sessionmeta.origin = {session, atSeq, reason, worktree?}`。
它**只是溯源，不是監督**：不授予續行權、不路由審批、不豁免深度、不做閒置退休。
唯一的例外是工作樹退休 —— 對等分叉可以移除其記錄的 `origin` 為它建立的那棵確切工作樹，
依據儲存而非工具參數校驗；無關對話、同層樹、髒樹與未合併的工作仍會被拒絕。
*受監督*的分叉（`agent_spawn {fork}`）同時帶有兩條邊 —— 監督用 `parent`、溯源用
`origin`；**對等**分叉（`agent_fork`，隱藏的客戶端工具）只帶有 `origin`，
因為沒有任何東西在監督它。新的對等分叉使用普通的 `conv-…` 對話 id
（`agent-…` 仍是受監督子代理的前綴），既有 id 不會被重新命名。

`session_info` 向前回報 `origin`，向後回報去重後的 `descendants` 清單
（`{sessionId, supervised, origin?, fork?, branch?, closed?}`），所以「這次探索產生了什麼？」
從起點出發只需一次呼叫。

成功合併後，發起合併對話的 origin 會收到持久的 `worktreemerge` 記錄（來源、工作樹、
分支、commit、檔案、目標分支）。它在父對話的下一個回合以機制訊息投遞 —— 父對話閒置時
不會被打斷 —— 而且 runner 在確認*之前*先把通知寫入歷史，因此崩潰既不會重複也不會遺失。
通知失敗會作為已成功合併上的 `warning` 回報，絕不是重放變更的理由。

**已知缺口：** git 提交與通知寫入不是原子的 —— 兩者之間崩潰會留下成功合併但 origin
從未被告知。下一次 `git_worktree_list` 或對話記錄仍會顯示該合併。

### 客戶端介面（`niffler-tui`）

`/worktree [add NAME [--fork]|merge|rm PATH|close]`，底部列顯示 `· isolated`，
`/workspace` 顯示隔離列。

`add` 建立工作樹並選擇結果，並說明是哪一個：對話全新或其工作區從未被選定、且樹乾淨時為
**移動**；工作區已被選定時為**分叉**（探索保留為獨立記錄，新對話已*讀過*它）；
舊樹骯髒時為**拒絕**，並提供 `--fork` 把那些改動留在原處。`close` 移除工作樹並切回 origin。
客戶端的 git 操作走對話作用域的 `invoke` 控制而非直接元件呼叫，因此審批與對話歸屬
與模型呼叫完全一致。

## Background processes (`processes`)

完成復原：元件崩潰後，原先執行且有所屬會話的工作會產生
`interrupted(component restart)` 通知，而非成功退出；輸出仍可讀取。
已確認通知及輸出在七天後到期，待處理通知保留。舊版清掃記錄沒有會話
擁有權，無法產生定向通知。

啟動結果給出精確控制方式：先 `discover {tools: ["process_poll", "process_kill"]}`，再用 `process_poll {id: "<回傳 id>", waitMs: 25000}` 等待輸出或退出，用 `process_kill {id: "<回傳 id>"}` 停止。`filter` 仍排空所有新輸出但只顯示匹配行；`tail: "1"` 重讀最近原始輸出且不推進游標。輪詢用於讀取輸出，不用於發現完成 —— 完成會主動推送。仍執行行程的空非等待輪詢，每個行程只提示一次使用等待。排空語義不變。

狀態：**已實作**（Nim 元件；`tests/t_processes.nim`）。

bash 依設計是同步的——伺服器、監看器和測試迴圈需要不同的契約：啟動一次、輪詢增量輸出、明確終止。

| Tool | What it does |
|---|---|
| `process_start {command, label?, workdir?}` | 分離生成命令（自己的行程群組、stdin 來自 /dev/null、stdout/stderr 附加到 `var/processes/` 下的 spool 檔案）並立即回傳其 id。受核准關卡管制。透過 `bash` 工具的 `run_in_background` 進行的背景啟動只在 `bash` 呼叫本身核准一次——內部的 `process_start` 直接走 NATS，絕不經過 core 的核准關卡，而透過 core 發出的直接 `process_start`（模型，或任何經由 `svc.core.call` 觸及的工具）則受管制——自行定址 `svc.processes.call` 的匯流排客戶端（`cli`、腳本）完全不受管制 |
| `process_poll {id, waitMs?, filter?, tail?}` | 排出自上次輪詢以來附加的輸出——增量，絕不重新注入舊位元組；`waitMs` 阻塞直到有新輸出或退出（上限 25 秒）；`filter` 是對新行的正規表達式（排出游標仍會前進越過全部）；任何非空的 `tail` 會重新讀取原始輸出的最後約 64 KB。用於讀取輸出，不用於發現完成——完成會主動推送。讀取效應 |
| `process_kill {id}` | 終止整個行程群組——SIGTERM、300 毫秒寬限，然後 SIGKILL。受核准關卡管制 |
| `process_list {}` | 顯示登錄檔——執行中與最近完成的項目及其退出碼。讀取效應 |

細節：

- 子行程以附加模式寫入 spool 檔案（絕不是可能死鎖的管道）；元件從每個串流的游標讀取，因此作業系統會吸收輸出突發。超過上限（32 MiB，`NIF_PROCESSES_SPOOL_CAP`）的 spool 會在下次輪詢時截斷至其尾部——保留最後 2 MiB，或在上限更小時保留上限的一半，且該次截斷輪詢會附加 `[spool truncated to its tail — the cap was reached]`；一次輪詢每個串流最多回傳 `NIF_PROCESSES_POLL_CHUNK` 個新位元組（預設 64 KiB）。
- 每個工具帶有自己的派送預算 `x-harness.timeoutMs`——`process_start` 20 秒、`process_poll` 30 秒、`process_kill` 15 秒、`process_list` 10 秒——與 `process_poll` 內部的 `waitMs` 上限分開。
- 上限：32 個並行行程。完成的項目絕不被淘汰：此元件生命週期內的每個行程都留在登錄檔中——只有*執行中*的會寫入 `registry.json`——因此 `process_list` 會持續將已完成的子行程回報為 `exited(code N)` 或 `killed(signal N)`，直到元件退出。
- **完成的行程會通知它的會話。** 當你透過 `bash` 工具的 `run_in_background` 旗標啟動一個行程時，bash 會把擁有它的會話交給登錄檔；當該子行程退出時，`processes` 會先寫入一筆持久完成記錄，再推送至該會話（與 subagent 結算通知使用同一條通道），因此接下來的回合會以 `[background process p3 (dev-server) exited(code 0)] ran 412s, 8123 bytes of output — read it with \`process_poll\` …` 開頭。它是個指標：輸出留在 spool 中，命令文字絕不傳遞。

  因此背景工作不再需要輪詢：元件在週期性 tick（SDK 的 `onIdle`）上收割子行程，先記錄完成再宣告，並在會話閒置時要求一次有界喚醒。runner 只在成功附加後才確認記錄，因此完成能挺過元件重啟、沒有 runner 與發佈失敗，且同一完成不會被折入兩次。`process_poll` 仍用於讀取輸出，而不是發現完成。`bash run_in_background` 和模型直接呼叫 `process_start`（含 `discover` + `invoke`）都會攜帶所屬會話：runner 透過 `x-harness.sessionId` 注入 `__session.session`，優先於內部明確的 `session`。純匯流排呼叫（`cli`、腳本）除非傳入 `session`，否則沒有擁有者；啟動結果會明確說明無自動通知。
- 工具錯誤帶有穩定代碼：`E_BAD_SHAPE`（空的 `command`、缺失的 `workdir`、無效的 `filter` 正規表達式）、`E_NOT_FOUND`（未知 id——`process_list` 會顯示登錄檔）和 `E_LIMIT`（32 個存活行程，或無法 fork 的子行程）。
- `process_list` 項目帶有 `started_at`（epoch 秒），因此客戶端可以顯示某個東西已執行多久——`bg 1 (7m)` 徽章是 `niffler-tui` 外掛的狀態列，不是 core 的。
- `workdir` 預設為會話工作區：core 會為空值或 `.` 值替換它，並對工作區（`x-harness.workspace`）解析相對路徑，而不存在的路徑會以 `E_BAD_SHAPE` 失敗。純匯流排呼叫（`cli call process_start`）會跳過該替換，因此子行程繼承元件自己的 cwd（`$NIF_ROOT`）。
- 崩潰安全：子行程是行程群組領導者，因此被 SIGKILL 的元件會讓它們繼續執行——`registry.json`（pid + /proc starttime，可擊敗 pid 重用）驅動一次開機清掃，在開始服務前殺掉前一次生命留下的孤兒。它們會在 `processes` 元件停止時死亡；若它反而被殺掉，下一次啟動會清掃剩下的。

全部四個工具都是隨需（`discover`/`invoke`）。bash 工具的 `run_in_background` 旗標是此元件之上的薄生產者：呼叫立即回傳 id——*工作*沒有逾時，但啟動它的 `bash` 呼叫仍受界限（其派送預算，以及其後 15 秒的 `process_start` 請求）——且逐字稿行指向 `process_poll`/`process_kill`。若元件未執行，bash 會回答 `[E_BACKGROUND]` 並建議同步執行該命令。

## External MCP servers (`mcp`)

狀態：**已實作**（manager + bridge + discovery 整合；UI 介面只是同一組工具之上的薄客戶端）。

Niffler 扮演 MCP **客戶端/主機**：每個設定好的外部 MCP 伺服器（Model Context Protocol）都會變成一個受監督的 bridge 行程，而伺服器的工具則成為一般的目錄工具——可被探索、可被呼叫，並與任何元件工具一樣受核准閘門管制。bridge 建構於官方 Go SDK（`github.com/modelcontextprotocol/go-sdk`）之上。

### Shape

```
store kind "mcp" (one record per server)
        │ owned by the mcp manager (components/mcp)
        ▼
spawn {name: "mcp-<server>", binary: var/bin/mcp-bridge, args: ["--server", <server>]}
        │ one supervised process per server (survives reboots via the
        │ component record; supervisor restarts it on failure)
        ▼
bridge announces mcp_<server>_<tool> schemas  ──►  catalog ──► discover/invoke
        │
        └── lazy MCP session ──► stdio subprocess / streamable-http / sse
```

bridge 只會以這種方式啟動（或由帶 `--probe` 的探測啟動）；其路徑為 `NIF_MCP_BRIDGE_BIN`，預設 `<root>/var/bin/mcp-bridge`，而 manager 會在子行程崩潰或漂移後重新 spawn。bridge 的 argv 不帶任何設定：它在啟動時重新讀取 `--server` 所指名的 `mcp` 記錄（因此該記錄始終是唯一真相來源），若該記錄已停用便立即結束。當記錄無法讀取，或其儲存的名稱與 `--server` 不符時，它會以 1 結束（此時 supervisor 會退避並重試），而 `--probe` 同樣需要 `--server <name>`——探測的設定是從 stdin 進來的。

- **命名**：工具會加上前綴 `mcp_<server>_<tool>`（niffler 小寫慣例，在目錄中全域唯一）；描述帶有 `[mcp:<server>]` 的來源前綴。伺服器名稱必須符合 `^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$`（≤32 字元，`bridge` 保留）；工具名稱會被清洗為相同的字母表並限制在 64 字元。manager 會拒絕那些產生的工具名稱與其他伺服器或目錄工具衝突的伺服器。
  每個 bridge 也會註冊一個隱藏輔助工具 `mcp_<server>_bridge_status
  {op: status|refresh}`（對 LLM 不可見），`mcp_servers` 會呼叫它以取得即時狀態，`mcp_refresh` 則用它來重新連線；`status` 帶有 `connected`、工具與 prompt 計數、`retiring`、`activeCalls`、`lastError`、`startedAt`、`lastUsed` 與 `idleMs`。
- **曝露**：預設為隨需（`x-harness.onDemand`）——schema 透過 `discover {component: "mcp-<server>"}` 進入會話，呼叫則經由 `invoke`，因此 MCP 伺服器永遠不會膨脹凍結的直接工具集。`"expose": "direct"` 會讓某個伺服器的工具加入每個新會話的快照——除非該伺服器發佈的工具數超過 `NIF_MCP_DIRECT_THRESHOLD`（預設 10），此時 bridge 會將整個伺服器延後為隨需。此閾值由 bridge 行程在宣告其工具時讀取，因此對該子行程的生命週期而言是固定的（要變更就重新 spawn bridge）。
- **延遲會話**：新增伺服器時會以一次真實連線（initialize + tools/list）驗證，並將工具清單快取於記錄中；MCP 子行程/HTTP 會話本身會在第一次工具呼叫時啟動，並在 `idleMs` 後閒置逾時（預設 5 分鐘；上限 24 小時）。每次呼叫會取得每次呼叫逾時（`timeoutMs`，預設 120 秒，上限 24 小時）。啟動 harness 永遠不必付出 `npx`/`uvx` 的啟動成本。
- **取消**：MCP 工具會宣告 `x-harness.sessionId`——會話執行器會將即時會話 id 注入為 `__session.session`，而被取消回合的 `cancel.mcp-<server>` 事件（docs/WIRE.md）會立即中止進行中的 MCP 呼叫。直接呼叫者（CLI 腳本）通常會取得 `""`，而未歸屬的呼叫永遠不可取消——只有其 `timeoutMs` 能限制它。在直接匯流排路徑上沒有任何東西會驗證此欄位，因此自行提供 `__session` 的呼叫者會指定其呼叫所比對的 id，而任何帶有該 id 的 `cancel.mcp-<server>` 都會取消它。
- **以參照取得機密**：`env` 值、`headers` 值、`args` 與 `url` 可包含 `${NAME}` 參照，會在 bridge 連線或 spawn 伺服器時從 harness 環境解析——儲存會保留佔位符，列表只回顯鍵名，而缺少變數會讓連線以清楚的錯誤失敗，而不是送出空憑證。單獨的 `$` 保持字面。
- **沙箱化**：stdio 伺服器在守護行程（`mcp-bridge
  --stdio-guard <cmd>`）下執行，該守護行程擁有伺服器的行程群組並監看生命線管道——若 bridge 死亡（包含 SIGKILL），守護行程會先 SIGTERM 再 SIGKILL 整個群組；核心的 `PDEATHSIG` 則為守護行程本身把關，因此 MCP 伺服器永遠不可能活得比其 harness 更久。stdio 伺服器會繼承固定的環境允許清單——`PATH`、`HOME`、`USER`、`LOGNAME`、`TMPDIR`/`TMP`/`TEMP`、`LANG`/`LC_ALL`、`SYSTEMROOT`、`SSL_CERT_FILE`/`SSL_CERT_DIR`、`XDG_CACHE_HOME`/`XDG_CONFIG_HOME`、`UV_CACHE_DIR`、`NPM_CONFIG_CACHE`——再加上記錄的 `env` 所增添的任何項目。`SHELL` 與 `TERM` *不會*被傳遞，而 harness 環境中的 `NIF_*` 變數與機密也永遠不會到達它們。HTTP/SSE 伺服器只會看到已設定的 `Authorization` 標頭，且僅當它們指向伺服器自身的來源時——憑證永遠不會被重放至跨來源的重新導向目標（該重新導向會被拒絕）。
- **結果大小**：MCP 結果 ≤64 KiB 會內聯回傳；較大的結果會溢出至 `$NIF_ROOT/var/mcp-results/result-*.json`，而工具會改為取得機器可讀的指標——`{text: <the first 16 KiB of the text
  plus a line naming the file>, spill: {path, bytes}, truncated: true}`
  （可用 `read`、`grep` 或 `bash` 讀取），因此大結果永遠不會撐爆上下文視窗。非文字內容部分與結構化內容會被 JSON 序列化進 `text`，而不是被丟棄。
- **漂移**：在每個全新會話（以及伺服器推送的
  `notifications/tools/list_changed`）時，bridge 會重新列出伺服器的工具；當契約變動時，它會持久化新的清單（盡力而為，rev 重試）並以 3 結束，讓 supervisor 重新啟動它並宣告當前真相。
  結束會等待進行中的呼叫完成，因此漂移永遠不會截斷呼叫。目錄與執行永遠不會長時間不一致。若該重新整理無法被持久化，bridge 會以*退役中*狀態失敗關閉，而不是陷入崩潰迴圈：`mcp_servers` 會顯示錯誤，而該伺服器需要 `mcp_refresh`（在進行中的呼叫完成後）或 `mcp_edit` 才能復原。
- **隔離**：每個伺服器一個行程；卡住或崩潰的伺服器無法拖垮其他伺服器（supervisor 的失敗退避會重新啟動它）。伺服器的工具在移除後，於既有會話中仍保留其凍結的 schema——此時呼叫會經由一般路由失敗。

### The record

每個伺服器一份儲存文件（kind `mcp`，id = 清洗後的伺服器名稱；`mcp_servers` 會列出它們，並將 env/header 的**值遮蔽**）：

```json
{
  "name": "filesystem",
  "type": "stdio",
  "command": "npx",
  "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
  "env": {"API_KEY": "..."},
  "cwd": "",
  "enabled": true,
  "approval": "always",
  "expose": "ondemand",
  "effect": "write",
  "timeoutMs": 120000,
  "idleMs": 300000,
  "concurrency": "parallel",
  "tools": [{"name": "read_file", "description": "...", "inputSchema": {}}],
  "prompts": [{"name": "review", "description": "...", "arguments": [{"name": "code", "required": true}]}]
}
```

`type` 選擇傳輸方式：`stdio`（預設；`command`+`args`+選用的
`env`/`cwd`）、`http`（可串流 HTTP；`url`+選用的 `headers`）或 `sse`
（`url`+`headers`）。`approval: "always"` 會以人工核准提示、逐次呼叫的方式，對伺服器自身的每一個工具把關——`mcp_<server>_<tool>`、其資源工具與其 prompt 工具；`effect: "read"` 會將唯讀工具標記為可供 fabric 排程；`concurrency: "serial"` 適用於無法處理重疊呼叫的伺服器（預設為 `parallel`，經由 SDK 有界的 `ToolConcurrent`）。記錄的
`timeoutMs` 不只是執行時預算：bridge 會在註冊時將它寫入每個工具的
`x-harness.timeoutMs`，因此對該 bridge 行程的生命週期而言是固定的。
manager 擁有除了快取以外的每一個欄位：當伺服器漂移時，bridge 會改寫 `tools`
**與** `prompts`。

### Tools

全部位於 `mcp` 元件上，全部隨需。`mcp_add`、`mcp_edit` 與
`mcp_remove` 受核准閘門管制（它們所發出的 `core.spawn`/`core.remove` 亦然）；`mcp_refresh`、`mcp_servers` 與 `mcp_search` 則否——重新整理只會重新列出已核准的伺服器。

| Tool | Purpose |
|---|---|
| `mcp_servers` | 列出記錄 + 即時 bridge 狀態（已註冊工具、會話狀態、最後錯誤）。停滯的 bridge 永遠不會阻擋列表（1 秒狀態逾時，8 個並行）；若目錄無法觸及，該列會回報 `live: false` 而不是失敗 |
| `mcp_add` | 以一次真實連線驗證（經由探測模式的 bridge——設定從 stdin 進來，不經匯流排），將記錄與快取的工具清單一併儲存，並 spawn bridge。驗證逾時：30 秒，或若 `timeoutMs` 更高則採之（`NIF_MCP_PROBE_TIMEOUT_MS` 可覆寫）——`npx`/`uvx` 伺服器的首次執行會下載套件。`enabled: false` 會儲存擱置的設定，而不連線或 spawn（之後以 `mcp_edit {enabled: true}` 啟用）。若 bridge 未在 15 秒內註冊，記錄仍會被儲存，且呼叫會回傳 `ok` 外加一個指名 `var/logs/mcp-<server>.log` 的 `warning` |
| `mcp_edit` | 合併提供的欄位、重新驗證、重新 spawn（或在停用時停止） |
| `mcp_remove` | 對 bridge 執行 `core.remove`（不會在開機時復活）+ 刪除記錄 |
| `mcp_refresh` | 強制 bridge 捨棄其會話、立即重新連線並重新列出 |
| `mcp_search` | 以關鍵字查詢官方 MCP Registry 的伺服器（唯讀）；為可安裝的 npm/PyPI 項目回傳可直接使用的 `mcp_add` 引數 |

伺服器自身的工具只有在它的 bridge 已 spawn 之後才會出現在目錄中——就在 `mcp_add` 之後，或在開機時從還原的元件記錄而來。


**核准前的建議性發現（`x-harness.advisory`）。** 上述建議性內容檢查在人類做決定的那一刻最有價值，而那一刻就是核准提示。因此受閘門管制的工具會在自己的元件上指定一個隱藏的建議工具（`x-harness.advisory: "skill_advisories"` / `"mcp_advisories"`）；當 core 即將把該呼叫交給人類時，它會詢問該工具一次（受 `NIF_ADVISORY_TIMEOUT_MS` 約束，預設 3000），並把發現作為 `advisories: [{kind, detail, line}]` 攜帶在核准請求上。niffler-tui 的對話框會在引數**之前**渲染一個截斷的 `! advisory: <kind> — <detail>` 區塊（5 列，溢出會被指明），tty 提示列印同樣的行。該讀取是盡力而為的（工具缺失、元件不可達、逾時或回覆格式錯誤都是沉默，絕不是拒絕）；當呼叫不會到達人類時（自動核准、任務策略、`NIF_AUTO_APPROVE`）會被跳過；它只是上下文——絕不能授權或拒絕。hook `ask`（將呼叫路由至同一核准傳輸的 hook 裁決）本身也是該呼叫的人類提示，因此它同樣在 `hookReason` 之外攜帶建議性發現。

**`mcp_add`/`mcp_edit` 上的建議性檢查**從不拒絕，也從不改變已儲存的設定：發現會攜帶在結果的 `warnings` 陣列以及其 `text` 的開頭一行中。兩個來源：被探測契約的工具與提示描述（`invisible-unicode`、`shell-bootstrap`、`credential-path`、`hook-config`——與 skills 元件相同的詞彙與相同的 `sdk/niffler/skillcheck.nim` 規則），以及針對 `npx`/`uvx` 套件規格的建議性 registry 查詢（404 時為 `package-not-found`，低於 `packageMinAgeDays` 時為 `package-new`，載荷不足 1 KiB 時為 `package-stub`，npm 版本宣告了 `preinstall`/`install`/`postinstall` 時為 `package-install-scripts`——即 postinstall 竊取器的形態）。查詢在探測之前對每個規格執行一次（探測才會下載套件），逾時很短，任何失敗都靜默。當探測本身失敗（套件不存在）時，建議行會前置到 `error` 文字，因為那是呼叫方唯一能看到的文字。橋也會在公布每個工具與提示描述之前剝除不可見字元（並記錄一行 `warn` 指明移除了什麼），這樣人類讀的目錄與模型讀的 token 不會不一致；儲存記錄保留原文。這兩條規則在 `mcp.packages` 域中有設定（`packageCheck`、`packageMinAgeDays`、`packageCheckTimeoutMs`），非 `npx`/`uvx` 命令跳過查詢（本機腳本不是 registry 套件），可用 `NIF_MCP_NPM_REGISTRY` / `NIF_MCP_PYPI_REGISTRY` 指向測試 registry。

因此，新增 MCP 伺服器在設計上會要求兩次核准：一次是 `mcp_add`
本身，一次是它所觸發的 `core.spawn`——這是對改變 harness 形狀的人工閘門（docs/ARCHITECTURE.md）。`mcp_edit` 同樣要求兩次（編輯，然後重新 spawn），而 `mcp_remove` 也要求兩次（移除，然後 `core.remove`）。

### Prompts, resources, registry

- **Prompt 會變成斜線命令。** 每個伺服器 prompt 都會註冊為一個
  隱藏目錄工具 `mcp_<server>_prompt_<promptname>`（對 LLM 不可見，`x-harness.hidden`），外加一個斜線命令 `mcp-<server>-<promptname>`，
  其具名參數會對應 prompt 的引數（每個伺服器 ≤32 個 prompt，每個 ≤16 個引數）；第二個隱藏泛用工具
  `mcp_<server>_prompt` 則為客戶端依名稱渲染任何 prompt。渲染 prompt 是一般的匯流排呼叫；
  結果會以 `userMessage` 攜帶渲染後文字，而 UI 會將它作為一則 **user** 訊息附加到會話（斜線結果慣例）——prompt 輸出永遠不會以 system/assistant 內容注入逐字稿。bridge 會在漂移時像工具一樣重新註冊它們（包含伺服器推送的 `notifications/prompt_list_changed`）。
- **資源**會以一個並行工具 `mcp_<server>_resources`
  浮現（`x-harness.effect: "read"`）：`{op: "list"}`、`{op: "templates"}`（URI
  範本）或 `{op: "read", uri: ...}`。
  文字結果遵循與工具結果相同的 64 KiB 內聯上限（較大者溢出至 `var/mcp-results`）；二進位 blob 會以 base64 連同 MCP
  mimeType 回傳。
- **Registry**：`mcp_search <query>` 會查詢官方 MCP Registry
  （`registry.modelcontextprotocol.io`；以 `NIF_MCP_REGISTRY_URL` 覆寫）
  並回傳 name/title/description/version，外加為 npm/PyPI 封裝項目建議的 `mcp_add`
  設定——版本從 registry 鎖定
  （`npx -y <id>@<v>` / `uvx <id>==<v>`）。項目只有在需要零設定時才會標記為 `installable`；套件
  id 中的範本變數或宣告的必要 env/headers 會以 `requirements`
  浮現（「configuration required: ...」），而不是半填的設定。失敗會逐字回報
  （`registry unreachable: …`、`registry returned status N`、`bad registry
  payload`）；瀏覽永遠不會變更任何東西——在回傳的引數被傳給 `mcp_add` 之前，什麼都不會安裝。
- **漂移也涵蓋 prompt**：`checkDriftLocked`（全新會話）與兩個
  list-changed 通知都會重新列出工具*與* prompt；記錄的快取
  會被重新整理，而 bridge 會以 3 結束，讓 supervisor 重新啟動。

### Verification

`tests/t_mcp.nim`（在 `make test` 中）：將一個無相依性的 fixture MCP
伺服器（`tests/fixtures/mcp_server.nim`，以換行分隔的 JSON-RPC over
stdio）與一個 mock registry（`tests/fixtures/mock_registry.nim`，僅用標準函式庫的
HTTP）編譯進一個私有沙箱，並演練整個契約——add（含
機密遮蔽）、bridge 註冊、discover 提示 + 完整 schema、延遲
invoke、工具錯誤傳播、進行中取消（`cancel.mcp-<server>`
中止進行中的呼叫）、資源 list/read、prompt 斜線命令 +
渲染、對 mock 的 registry 搜尋、伺服器推送的漂移（持久化 +
重新啟動 + 重新探索）、edit/respawn、供開機還原的 spawn 引數持久化，
以及移除。兩個回歸測試釘住行程衛生修正：被 SIGKILL 的守護行程必須不留下任何孤兒 MCP 伺服器（核心 `PDEATHSIG`），而
失敗的 add 必須不留下任何記錄。Go 單元測試（`make gotest`）涵蓋
SDK 的凍結註冊閘門（`Announce` 在延遲註冊時 panic；
就緒後呼叫會以 `not-ready` 失敗）、名稱/契約驗證、registry
形狀解析、傳輸憑證/重新導向規則，以及取消管線。

## Progressive tool discovery

預設直接工具仍為八個：`bash`、`read`、`edit`、`write`、`replace_across`、`grep`、`discover`、`invoke`。精簡描述保留路由與選用/預設參數。精簡 schema 和系統提示詞只影響未來會話，不改寫既有凍結快照。結果路由提示附加至工具歷史，絕不注入易變前綴。

狀態：**已實作**。

Niffler 維護一份完整的全域目錄，同時對每個會話只暴露一組小型、不可變的元件集。額外的結構描述會透過 `discover` 進入僅可附加的訊息歷史；對這些元件的呼叫則經由固定的 `invoke` 閘道。這能在不削弱核心核准或逾時政策的前提下減少提示詞膨脹。

### Model

#### Existence is global; exposure is per conversation

當元件在匯流排上存活時，它就存在。`reg.publish` 會將其所有工具插入 core 的目錄；`reg.depart` 或 supervisor 清理則會移除它們。`var/bin` 下的二進位檔在 manifest 自動啟動、`core.spawn` 或外掛安裝啟動它之前都是靜止的。

暴露範圍是另一回事：

| Level | Schema metadata | Direct LLM schema | Discovery | Invocation |
|---|---|---|---|---|
| direct | 缺少 `x-harness.onDemand` | 包含在新的會話快照中 | 提示 + 結構描述查詢 | 直接或 `invoke` |
| on demand | `x-harness.onDemand: true` | 省略 | 提示 + 結構描述查詢 | `invoke`（當會話沒有工具允許清單時，以裸名稱呼叫也會進行分派） |
| hidden | `x-harness.hidden: true` | 省略 | 省略，包括明確查詢 | 僅限 components/core |

若兩個旗標同時存在，hidden 優先。一個同時帶有 `x-harness.runner: true` 的 hidden 工具，會豁免於子代理的凍結工具允許清單——這是可替換的 runner 機制（compactor）如何觸及一個在其存在之前工具集就已凍結的子代理。這兩個旗標必須同時具備：一個帶有 `runner` 但沒有 `hidden` 的 on-demand 工具**不會**豁免，並且會像任何其他不在其 `tools` 清單中的工具一樣，在允許清單會話中被拒絕。暴露範圍不是 ACL：
完整目錄在路由上仍具權威性。面向 LLM 的
`invoke` 閘道會拒絕 hidden 目標，而元件仍可直接透過 NATS 請求 hidden 工具。

#### Full catalog and projections

- `catalog {op: "snapshot"}` 傳回完整的元件註冊與
  結構描述。會話 runner 會從中為其本機目錄建立種子。
- `catalog {op: "components"}` 傳回 CLI 所使用的完整
  元件對工具名稱對應。
- `catalog {op: "list"}` 傳回*新*會話目前依名稱排序的直接投影。
  它不是既有會話的工具集。
- 分派、核准、`x-harness.timeoutMs` 以及元件對元件的呼叫
  一律查詢完整目錄。

### Declared configuration (the `config` component)
擁有設定（settings）的元件繼續擁有它：值保存在該元件自己的 store 記錄中，並由它自己的工具寫入。可選的 `config` 元件在其上增加探索、驗證與一個統一的編輯 API，這樣無論是人或模型都不必知道哪個元件擁有哪個開關。

Core 與 `heartbeat` 也擁有已宣告的 domain。`config_patch core` 設定 `attachBudget`、`emptyReplyRetries` 與 `stubDerivable`（`next turn` 生效）；`config_patch heartbeat` 設定 `enabled`、`tickMs` 與 `maxPerDay`（`immediate`）。每個都保留其歷史 `NIF_*` 拼寫作為遷移回退，因此從不 patch 該 domain 的部署行為與以前相同。

擁有者會在啟動時發佈一份*宣告*（`config_declare`，hidden —— 屬於基礎設施，不是模型工具）：一個穩定的 domain id、它使用的 store kind、負責回應 `get`/`patch`/`reset` 的工具、用於取值的 JSON Schema 子集，以及每個屬性的 `x-config` 中介資料（`title`、`description`、`secret`、`readOnly`、`humanOnly`、`application`）。宣告是持久的，所以已停止的擁有者仍然會出現在清單中。

| 工具 | 作用 |
|---|---|
| `config_list` | 列出每個已宣告的 domain：標題、擁有者、屬性數量、擁有者目前是否回應 |
| `config_get {domain}` | 一併回傳目前值、預設值、revision 與 schema，另外還有 `timings`（生效時機與 domain 不同的屬性）與 `humanOnly`（只有人類才能修改的名稱）；**secret 只回報 `{"set": true}`，絕不回報其值**；擁有者缺席時回報為不可用，而不是用預設值頂替 |
| `config_patch {domain, patch, expectRev?}` | 驗證 merge patch（type、enum、bounds、required、未知屬性、read-only 與 human-only 欄位），然後轉送給擁有者，由擁有者執行 compare-and-set 寫入；回覆中的 `applies` 說明每個被修改的屬性何時生效 |
| `config_reset {domain, properties?, expectRev?}` | 刪除明確設定的值，使宣告的預設值重新生效 |

這四個工具都是 on-demand（先 `discover` 再 `invoke`）：修改設定是一次刻意的繞行，而不是每個對話都應該背在凍結 prompt 前綴裡的工具。patch 與 reset 都帶 `x-harness.approval: "always"`。`config` 絕不寫入其他元件的記錄 —— 擁有者的不變量（憑證處理、衍生快取、遷移）仍然由擁有者自己強制執行。如果一份宣告使用了本介面無法強制執行的 schema 關鍵字，它會在**宣告時被拒絕**：靜默忽略一條約束，等於回報了一次從未發生過的驗證。`scope` 僅支援 `instance`；請求 `shared` 的宣告會被拒絕，直到該設計落地。任何值都不會進入凍結的 prompt 前綴 —— 變更會在擁有者的下一次呼叫時可見。契約見：[research/CONFIG-CONTRACT.md](research/CONFIG-CONTRACT.md)。

一份宣告必須指明 domain 的 `application` 生效時機 —— `immediate`、`next turn`、`next conversation` 或 `component restart`；沒有預設值。每個屬性的 `x-config.application` 可以覆寫它。`config_get` 會在 `timings` 覆寫項旁回報 domain 的時機，`config_patch` 回傳的 `applies` 會指出每個被修改屬性何時生效；真正遵守該時機的是擁有者，而不是 `config`。

**`humanOnly` —— 核准是必要條件，而不是充分條件。** 對於含義為*這是人類決定的*的欄位（付費呼叫閘門、權限擴大、預算），核准提示會送到委派任務的那一方，而不是擁有該設定的人類，因此一個 agent 的「是」可能代表另一個 agent 同意。這類屬性只能從人類自己的對話中寫入，或透過一次直接的（無對話的）呼叫寫入 —— 例如 CLI、腳本、維運人員。呼叫方依據 core 所擁有的資訊分類：注入的 `__session.session` 加上它在 `sessionmeta.parent` 中的血緣記錄。子 agent 會被以 `code: "human-only"` 拒絕；血緣記錄無法讀取的對話同樣被拒絕（讀不到不等於它是根）。一般屬性仍然可以由正在工作的子 agent 編輯。無限制的 `config_reset` 會針對每一個可寫屬性做檢查，因此它無法清掉窄路徑檢查所保護的閘門。

### Instance identity

`NIF_NAME` 是實例標籤（預設主機名）。catalog 亦回傳穩定的 `instanceId`，
儲存在 `var/instance-id`；重啟和改名不改變 ID。遷移實例時保留此檔案，
建立新實例時不要複製。檔案損壞會拒絕啟動，不會靜默更換身分。
ID 是路由中繼資料，不是身分驗證；匹配的 TUI 在匯入回執與重新連線時固定並驗證身分。

### Persistent server lifecycle

`bash scripts/bootstrap.sh --server <root>` 建置伺服器，不安裝 TUI、PATH
包裝器或選用附加項。既有檢出僅採用，不執行 pull；更新另行決定。
供應商憑證須在該根目錄的 `.env` 中明確設定，不從其他實例複製。

Linux 上用 `bash scripts/server.sh install <root>` 安裝並啟用根目錄專屬的
使用者 systemd 單元，但不啟動。隨後用同一助手的 `start`、`status`、`logs`、
`stop` 操作。根目錄和 HOME 僅允許字母、數字、`/`、`.`、`_`、`-`。
衝突或符號連結單元會被拒絕，不覆寫。服務執行正常 manifest，明確設定
NIF_ROOT，停用 UI 自動退出和自動核准，使用核心擁有的隔離回環 NATS；
位址寫入 `<root>/var/nats-url`。不安裝公開監聽器，用戶端斷線不會停止服務。

`bash scripts/server.sh linger <root>` 單獨回報 linger。未啟用時無法保證
登出或重新開機後持續執行；請向管理員詢問 `loginctl enable-linger`。助手不
修改 linger，也不使用 sudo。在 SSH/VM 目標執行這些生命週期操作前須取得
人類核准。測試使用假的 systemd 命令，不操作主機服務管理器。

常駐服務在**任何**結束碼上都會重新啟動（`Restart=always`），不只是失敗時：
崩潰、OOM 被殺、誤送 SIGTERM 造成的乾淨結束都會讓它回到服務狀態。顯式的
`server.sh stop`（或 `systemctl --user stop`）是操作者的決定，systemd 會遵從。
`Restart=always` 必然是無條件的——若行程因為儲存檔案被另一個 harness 鎖住
而結束，它就會循環重啟，因此每個根目錄只執行一個 harness。

讓這樣一個實例始終可達取決於三件互相獨立的事：容器或 VM 必須在主機開機時
啟動（Incus 容器需要 `boot.autostart=true`——容器不啟動就不會執行 systemd；
`fleet_install` 會設定它，並在採用既有容器時修補它；Lima 沒有按 VM 的等價項）、
其使用者必須啟用 linger、單元必須已啟用。

`bash scripts/server.sh persist <root>` 直接回報這些就緒狀態，而不留給人工檢查：
它核對已安裝單元與其應對應的檢出、啟用狀態、執行狀態、重啟策略和 linger，
並為每項失敗給出修正命令。主機開機策略只按其真實狀態回報
（`boot=container (lxc) - verify on the management host: incus config get <container>
boot.autostart`），絕不在 guest 內部聲稱已驗證。只要還有未證實的項目，它就以非零碼結束。

當檢出中的 `server.sh` 發生變化後，`install` 會**拒絕**它先前寫下的單元
（比較渲染文字，從不接管——這正是防止繼承外來服務的手段）。顯式前進的方式是
`bash scripts/server.sh refresh <root>`：它先證明檔案由本檢出寫下，停止舊行程，
重寫並重新啟用，且從不啟動。`fleet_update` 在把 guest 推進到新修訂時會自動
執行 `refresh`。

### SSH and Lima provisioning

選用 **Nim `fleet` 元件**透過普通 SSH 或 `limactl shell` 安裝或採用 Linux
實例。本機和遠端均不需要 Python。SSH、Bash 和目標建置依賴仍是必要條件；
Lima (limactl >=2.2.1) 為選用依賴。元件由 make build 建置，不自動啟動。明確啟用後，
將下列 JSON 傳給 fleet_install：

```bash
./var/bin/cli call spawn '{"name":"fleet","binary":"var/bin/fleet","policy":"on-failure"}'
```

```json
{"transport":"ssh","target":"ubuntu@worker","root":"/home/ubuntu/niffler","revision":"<full-published-commit-sha>","profile":"var/fleet/worker.json"}
```

VM 使用 `transport:"lima"`，target 為 VM 名，可設定 cpus、memory、disk。
新安裝須固定 gokr/niffler 已發布的完整 40 位提交。既有完整安裝僅採用，
不拉取或重建；無關或不完整根目錄拒絕覆寫。目標需要 git；bootstrap 安裝
其餘依賴，可能需要 sudo。供應商憑證須明確設定，不自動複製。SSH 的 linger 不自動啟用；Lima/Incus 安裝啟用 guest ubuntu linger。

fleet_install、fleet_start、fleet_stop、fleet_vm_stop 透過標準 harness 核准門，
目標、根目錄、版本和資源由參數展示。不再使用獨立 tty 核准協定；人類明確
選擇的標準自動核准策略仍適用。fleet_probe、fleet_status、fleet_logs 為唯讀，
使用 `{profile:"/absolute/path/to/receipt.json"}`。不要公開 NATS 監聽器。

SSH 保留別名、金鑰、ProxyJump 和 known_hosts，停用 agent 轉送。Lima
不掛載主機、不提取金鑰。無刪除或 purge 工具。0600 原子回執固定 root 和
instanceId，身分變化拒絕寫入；固定 VM 消失時不自動重建。失敗保留部分狀態。
停止 Niffler 與停止 VM 是分別核准的操作，用戶端斷線不會停止常駐服務。

匹配的 TUI 可用 `niffler-tui --instance worker --instance-import /path/to/worker.json`
匯入回執，再以 `niffler-tui --instance worker` 連線。/niffler 列出或切換遠端。
SSH 使用原生轉送；Lima 使用遠端原生 cli relay，須更新兩端，無 Python
回退。遠端停用本機路徑補全。TUI 獨立發布；Fleet 任務委派已提供受限的唯讀委派切片，背景核准尚未實作。
make test-fleet 使用假傳輸，不操作真實主機或 VM。

### Fleet tasks

選用 fleet 提供 `fleet_task_submit`、`fleet_task_continue`、`fleet_task_status`、
`fleet_task_result`、`fleet_task_receipt`、`fleet_task_cancel`，加上本地的
`fleet_task_inbox` 清單，不與服務生命週期 `fleet_status`/`fleet_stop` 混用；
worker 一側另加 `fleet_delegation_set`/`fleet_delegation_get`。
提交須經人類核准，需要冪等的 `requestId`、`content`、遠端 `cwd`，以及一個註冊的
`instance`（名稱或身分）或私有的已驗證 `profile` 回執。`ask` 與 `unattended` 模式
要求明確的 `tools` 清單（1..16）與三個正數預算：`maxRounds`（≤32）、
`maxCalls`（≤100）、`maxTokens`（≤100000）。`delegate` 模式下工具與預算是選用的
——省略的取 worker 設定的上限，指定的只能收窄（`maxRounds` ≤32、`maxCalls` ≤500、
`maxTokens` ≤2000000）。預設（`ask`）的唯讀切片只允許 `read`、`grep` 與唯讀
`git_*` 檢查工具（status/diff/log/show/blame）；該切片內拒絕 shell、儲存、間接呼叫、
本機/遠端委派與編排。對端必須發布 `taskScopeVersion:1`；較舊的對端在派發前就拒絕。
這是能力範圍界定，不是作業系統沙箱：請稽核所選遠端工具與工作區。

`fleet_instances {}` 列出已註冊的路由 —— 穩定的 32 位十六進位身分、名稱、root、
傳輸方式與固定 revision —— 用戶端讀它而不是本機 `instances.json`，`instance`/`identity`
參數也據此解析。它只是路由清單，從不是權限、也從不表示存活：每個動作仍會在寫入前
證明即時身分，項目也不聲稱對端目前可連或已授權（收件匣刻意會繼續顯示項目已被移除的工作）。
`fleet_instance_import` 是從回執檔案時代的明確一次性遷移；`fleet_remove` 只忘記註冊表項目
—— 對端繼續執行、保有自己的回執檔案，且從不被聯繫。

`fleet_notices {session, peek?, ack?}` 是 **runner 的**收件匣，不是用戶端的：hidden、
`runner` 豁免、read-effect，並歸屬於必須接收結算的那個會話。讀取不消費；`ack` 只為該擁有者
標記已投遞，而 runner 會在 ack *之前*先把通知持久化進 transcript，所以附加失敗絕不會 ack，
重試可以恢復。重放會對照規範歷史去重，這也正是它能跨重啟或投影壓縮存活的原因。
開輪呼叫與 would-stop 排空都參與；閒置喚醒嘗試使用既有的有界 `NIF_AGENT_WAKES` 准入，
被拒絕的喚醒會讓通知留在拉取通道裡。它完全不碰凍結前綴 —— 只有附加的通知訊息進入模型歷史
（docs/WIRE.md "Settlement notices"）。

擁有者來自注入的對話上下文。工作、擁有者、路由與實例身分在派發前持久化；
修改回執不能重新導向現有工作。相同請求識別碼配不同工作會遭拒絕。
傳輸逾時不是工作硬時限；輪數、呼叫數、權杖預算按執行器既有邊界執行，
不授予自動核准或牆鐘硬上限。

僅 `queued` 可派發；`submitting`/`unknown` 即使重啟也不重播。
無法連線、身分不符或缺少完成回執不表示中斷或成功。`settled` 只證明觀察到
持久化回合回執，不證明工作結論正確。僅接受首次完成序號；若人類後續回合已取代最新回執，工作保留 unknown，不能歸因到後續回合。取消僅支援派發前；派發後須在對端
明確取消遠端對話。

完成與 UTF-8 安全摘要（2048 位元組前綴及可選省略號）先儲存再喚醒。
執行器先持久化附加通知再確認，透過規範歷史在重啟與壓縮後去重。
忙碌對話在普通與即將停止邊界排空；閒置對話使用 `NIF_AGENT_WAKES` 預算；
拒絕喚醒會保留通知。人類活動已讀狀態獨立，凍結前綴不變。
結果工具傳回快取有界報告，不阻塞管理通道；完整記錄保留在對端 remoteSession。
尚不支援通用信箱、成品傳輸或不確定工作自動重試。

`make test-fleet-tasks` 是雙實例真實 NATS/模擬模型隔離冒煙測試，不執行 SSH/VM。
`NIF_FLEET_TASK_WORKERS=0` 可停用傳輸工作行程，但仍投遞待處理通知。

#### Durable admission (F1)

每個任務攜帶一個冪等鍵（即任務 id 本身），工作端在任何回合執行之前就記錄它
（見 docs/WIRE.md "Durable task admission"）：

```json
{"admission": {"key": "fleet-<jobid>", "policyVersion": 1}}
```

工作端的記錄保存正規化後的出生設定及其摘要，因此重試只可能回傳既有的接受記錄或
終態回執 —— 絕不會啟動第二個回合，也絕不會把同一個鍵重新解釋為不同的工作。
這正是「遺失的回覆」可以被對帳而不是被猜測的原因：往返中斷的提交可以查詢，無需猜。

實際上會看到的三種結果：

- **對端缺少該能力。** catalog 的 `components`/`snapshot` 會攜帶
  `admissionPolicyVersion`；版本不是 1 的對端在**派發之前**就被拒絕，而不是
  在任務已經開始之後。
- **准入被重播。** 任務以工作端回執結束（`admissionReplay: true`），不產生任何開銷。
- **啟用已在執行。** 任務刻意保持 unknown：`fleet_task_receipt {jobId}`
  （以及工作端自己的 `admission_get {session, key}`）顯示接納了什麼、最近一次
  啟用做了什麼。這兩個工具都不會啟動、恢復或修復工作。

已結算的准入仍然不等於已驗證的任務：`transcriptCommitted` 只說明工作端歷史已持久化，
不說明其報告正確。`transcriptCommitted` 為 false 的回合（或任何合理預算之後仍停留在
`running` 的啟用）保持 unknown；在重複使用同一個鍵之前，請先檢查工作端會話。
把准入當作**權限**回執同樣不成立：摘要記錄的是被接受的設定，它絕不會擴大對端的上限。

`make test-fleet-admission` 涵蓋記錄/冪等契約，`t_fleet_admission_e2e` 涵蓋
真實 store 加執行器在使用模擬模型下的行為。

#### Updating a provisioned instance

`fleet_install` 從不更新：重跑只是收養。把既有實例向前推進是一個獨立的、需核准的動作：

```json
{"profile":"var/fleet/worker.json","revision":"main"}
```

`fleet_update` 先透過即時目錄驗證實例身分（已停止的固定 guest 需要管理員啟動），解析 ref，
然後在主機上拒絕符號連結的、無關的或**本機已修改**的 checkout —— 實例上未提交的工作是維運者的，
不是更新可以丟棄的東西。否則它會取得、checkout 解析出的 commit、原地執行 `make build`
（絕不用 `bootstrap.sh`：更新不應該在非互動的 SSH 會話裡索要 sudo）、重新安裝並重啟使用者服務，
之後才探測**更新後**的實例，並把回執裡固定的 `gitHash` 推進。失敗的更新會讓回執繼續描述最後一次
真正驗證過的內容。更新到已經固定的 revision 會回報 `changed: false` 且不碰任何東西。

`fleet_install`、`fleet_update`、`fleet_start`、`fleet_stop`、`fleet_vm_start`、
`fleet_vm_stop` 和 `fleet_remove` 都要求 harness 常規的審批閘門。審批請求透過其參數
指出目標、root、revision 與資源。不存在第二套 tty 同意協定。人類明確選擇時，
標準 harness 自動審批策略仍然適用。`fleet_probe`、`fleet_status` 與 `fleet_logs`
是唯讀的；生命週期與探測工具都接受 `{profile:"/absolute/path/to/receipt.json"}`。
絕不要把 NATS 公開暴露。

SSH 支援別名、金鑰、ProxyJump 與 known_hosts，並關閉 agent forwarding。
Lima 使用原生 limactl shell，不做主機掛載，也不抽取金鑰。不存在刪除/清除 guest 的工具：
`fleet_remove` 只忘記註冊表項目 —— 對端繼續執行、保有自己的回執檔案，且從不被聯繫。
名稱有歧義時會拒絕而不是隨便選一個，`expectRevision` 則守護同一身分下重新置備的實例。

#### Delegating a goal to a trusted worker
最簡單的方式：指名一個已註冊工作端，給出目標。工作端自行決定步驟，使用其正常能力，
以文字報告結果 —— 例如「已修復 #123，已開設草稿 PR #456，#124 需要澄清」。
無需 task profile，也無需必須提供工具清單或預算。這是推薦的委派方式；下方 (F2)
的 profile 機制是更舊的、更窄的形式。

```bash
# 在工作端執行一次（其操作員，需核准 —— 絕不是模型決定）：
./var/bin/cli call fleet_delegation_set '{
  "enabled": true,
  "tools": ["read", "grep", "edit", "write", "bash", "git_status", "git_diff"],
  "roots": ["/home/ubuntu/work"]}'

./var/bin/cli call fleet_delegation_get '{}'   # 本機接受什麼
```

```jsonc
// 從請求端對話（fleet_task_submit，需核准）：
{"instance": "worker", "requestId": "fix-123", "mode": "delegate",
 "cwd": "/home/ubuntu/work",
 "content": "修復失敗的測試並執行測試套件。報告你改動了什麼。"}
// 選用："tools": ["read","edit","bash"], "maxTokens": 200000
//  —— 你指定的任何值只能收窄工作端設定的上限。
```

後續請求會延續**同一個**工作端對話，因此首輪建立的上下文仍然存在 —— 這是請求處理審查
意見的正常方式：

```jsonc
// fleet_task_continue（需核准），針對已結算的目標：
{"jobId": "fleet-…", "requestId": "fix-123-review",
 "content": "處理該 PR 的審查意見，然後再次執行測試套件。",
 "close": true}   // 選用：此回合之後不再接受後續
```

只有指令可以改變。指定工作區、工具、預算或另一台機器都會被拒絕，因為這些在目標被接納
時已固定 —— 重定向它們的後續請求就是披著舊對話 id 的另一份授權。每次後續都是一個獨立
激活，擁有自己的准入鍵，因此重試絕不會把工作跑兩遍；父目標的報告保持原樣：後續的
答案記錄在新的任務上。

依賴它之前值得了解三個誠實的限制：

- **信任按機器劃分，且匯流排上的呼叫方標識是自述的。** `enabled: true` 信任的是
能存取該私有匯流排/SSH 路由的人，而不是每個請求者的憑證。停用它只影響**未來**的
委派；正在執行的任務保留其被接納時的權限。
- **擁有 `bash` 與自身 GitHub 憑證的工作端可以推送並開 PR。** 這是普通的 shell
權限；沒有可單獨撤銷的推送許可，也不宣稱任何沙箱。只把 `bash` 授予你信任其能做到
這一點的機器。
- **結果是工作端的聲明**，而不是已驗證的事實。報告是文字；請閱讀它。當工作區是
檢出倉庫時，通知中會出現選用的 Git 中繼資料（基點、提交、diffstat、驗證結束碼），
但它們刻意不作為任務完成的前提。

若未儲存任何設定，委派目標會在工作端**啟動任何回合之前**被拒絕 —— 絕不會出現
靜默等待永遠無人核准的核准的任務。缺少 `delegationPolicyVersion` 的舊工作端也會
被請求端以同樣理由拒絕。

#### Unattended coding tasks (F2)

唯讀任務是預設行為。更窄的基於 profile 的形式：工作端操作員宣告一個**命名**
profile，由人工針對該 profile 核准每個任務：

```bash
# 1. 在 WORKER 上（其操作員，需匯流排存取權）—— 每個 profile 一次：
./var/bin/cli call task_profile_set '{
  "name": "coding",
  "tools": ["read", "grep", "edit", "write", "bash", "git_status", "git_diff"],
  "roots": ["/home/ubuntu/work"],
  "maxRounds": 8, "maxCalls": 40, "maxTokens": 200000}'

./var/bin/cli call task_profile_list '{}'    # 本機允許什麼
```

```jsonc
// 2. 從請求端會話（fleet_task_submit，需核准）：
{"profile": "var/fleet/worker.json", "requestId": "fix-123",
 "mode": "unattended", "taskProfile": "coding",
 "content": "Fix the failing test in this checkout and run the suite.",
 "cwd": "/home/ubuntu/work",                    // 必須位於 profile 的 roots 之下
 "tools": ["read", "edit", "bash"],             // 必須在 profile 的 tools 之內
 "maxRounds": 4, "maxCalls": 20, "maxTokens": 50000}
```

兩個決定在工作端求交集：操作員的 profile 是上限，人的授權是本任務可用的範圍。
呼叫方只能收窄 —— 索取超出上限的工具或預算會被帶上理由拒絕，絕不會被悄悄裁剪到
剛好符合。沒有 profile（或 profile 不允許無人值守執行）意味著明確拒絕，**而不是**
讓任務啟動後一直等待一個根本不會出現的核准。對端從不設定 `NIF_AUTO_APPROVE`，
拒絕發生在任何工作執行之前。

一個會話一旦成為無人值守任務，其權限就固定為它被接納時的那次啟用。後續攜帶不同
`task` 的呼叫會被拒絕，而不會重新解釋先前工作所依據的授權；**僅含內容、含圖片的
回合以及自主喚醒同樣會被拒絕**（`task-policy-continuation-required`）：已儲存的策略
是被核准內容的證據，不是繼續執行更多工作的長期許可，而且即使操作員刪除了 profile，
它依然會被拒絕。需要更多工作請開新會話。用同一個准入鍵做**完全相同**的重新提交
則不同 —— 它回傳既有回執且什麼都不執行，因此在回覆遺失後重試是安全的。

派發之前，請求端會把已核准的權限雜湊進任務記錄，工作端會依據實際收到的內容重新計算。
中途被改動的授權會被拒絕（`task-policy-grant-mismatch`），而不會在無人核准的權限下執行。

回傳的通知會說明**改了什麼**，而不只是工作端聲稱做了什麼。編碼任務的結果就是它
產生的提交，因此通知會攜帶一個 `artifact`，指明它開始時的基準版本、提交本身、
diffstat、工作樹是否被留下未提交狀態，以及實際執行的驗證命令及其退出碼 —— 另加
一行摘要：

```
artifact: commit 56fe18a "fix the note file" (1 file changed)
https://github.com/gokr/niffler/commit/56fe18a…
```

連結才是重點：點開它來審閱改動。把 diff 貼到終端通知裡只會是噪音，所以只顯示
檔案數量；若該程式庫沒有可瀏覽的 origin，則完全不給出連結，而不是給出一個壞連結。

如果任務把工作留在未提交狀態，通知會說 `no commit`（附帶 dirty 或未追蹤檔案警告），
而不會暗示成功；如果提交替換了基準而不是在它之上建置，通知會說
`NOT built on the approved base`。無論哪種情況，失敗的驗證命令都會被顯示出來。
這些都不評判改動**是否正確** —— 那仍是你的審閱工作 —— 但你現在可以用真實的東西來
核對聲明，而不必開啟遠端會話來查看實際發生了什麼。

通知也會說明本次工作所依據的權限，以及工作是否被隔離。本版本中 `unconfined`
是誠實的答案，而且這一點很重要：

> **無人值守編碼是可信但未隔離的執行。** `bash` 是對機器的廣泛存取。工具白名單、
> 核准模式和 workspace 根目錄都是**權限範圍劃定**，不是沙箱：沒有任何東西阻止被授予的
> shell 讀取 `roots` 之外的內容，workspace 標籤也不是邊界。只在你願意接受這種風險的
> 機器和程式碼庫上授予編碼工具。

控制面工具在任何模式下、無論 profile 怎麼寫都不會被授予：委派類（`fleet_*`、`agent*`、
`invoke`、`fabric`）、自我重配置類（`spawn`、`builder`、`plugins`、`mcp`、`toolset`）
以及記錄維護通道（`admission_get`、`taskprofile`、`put`/`del`）。這使任務保持單跳，
並防止它給自己重新授權。

常見拒絕及含義：

| 拒絕 | 含義 |
|---|---|
| `no task profile … unattended authority is off` | 工作端操作員尚未配置；請詢問他們，不要重試 |
| `tool 'x' is not permitted by the worker's profile` | 把 `tools` 收窄到 `task_profile_list` 顯示的範圍 |
| `workspace … is outside the worker's approved task roots` | 選擇位於 profile `roots` 之下的 `cwd` |
| `… is control-plane machinery` | 該工具永遠不是任務權限；不要再請求 |
| `this conversation is already an unattended task` | 需要新的授權請開新會話 |
| `task continuation requires a fresh activation grant` | 對已完成任務的跟進/喚醒：提交新任務，不要重用該會話 |
| `… does not match the authority the requester recorded` | 授權在核准後被改動；重新提交，讓人核准新的授權 |
| `confinement 'sandbox' is not enforced` | 從 profile 中去掉 `confinement`，直到沙箱切片交付 |

`make test-taskpolicy` 涵蓋該交集及其拒絕（隔離執行）；`t_taskpolicy_e2e` 執行真實的
無人值守任務（被授予的 `edit` 會執行，控制面 `put` 不會，重試重播回執，跟進與被篡改的
授權會被拒絕）；`t_fleet_tasks` 經由請求端驗證同樣的事，包括編碼工具確實執行了。


### Incus and remote guest management

Fleet 現支援 `transport:"incus"` 和 Incus/Lima 可選 `host:"operator@hypervisor"`；省略 host 表示本機。收據綁定路由，漂移或已固定訪客遺失會拒絕操作。Incus 使用固定 Ubuntu 24.04 非特權系統容器，普通 ubuntu 使用者及 `/home/ubuntu/niffler`；明確啟用訪客 linger，臨時 sudo 安裝規則於退出時清理（SIGKILL/主機故障需人工檢查），不使用主機 sudo 或掛載。incus-admin 等同主機 root 權限；必須先手動安裝/初始化 Incus 並驗證無密碼 SSH 和 known_hosts。完整安裝、Lima、更新與安全預檢步驟見英文手冊對應段落。


```bash
# 以下為管理員明确执行的設定示例，不由 Fleet 自动在主機执行。
sudo apt install incus
sudo incus admin init
sudo usermod -aG incus-admin "$USER"
# 重新登入後驗證；該组權限等同主機 root。
incus --force-local --project default list
# Ubuntu 上的 Lima 替代方案：limactl --version
ssh -T -o BatchMode=yes -o ForwardAgent=no operator@hypervisor 'incus --force-local --project default list'
```

首先手动確認 SSH known_hosts 與金鑰认证；不儲存密碼或转发 agent。
非交互 PATH 必須能找到 CLI。直接 SSH 使用 target，不允许 host；須预装 git、
Bash，準備可寫的獨立根目錄與使用者 systemd 管理器，並明確準備免互動安裝所需依賴的
sudo 或预装建置工具。直接 SSH 不自动啟用 linger。

```bash
./var/bin/cli call spawn '{"name":"fleet","binary":"var/bin/fleet","policy":"on-failure"}'
```

经人工核准，将以下參數传给 fleet_install（本機省略 host；Lima 改 transport
和 target 為 VM 名）：

```json
{"transport":"incus","target":"worker","host":"operator@hypervisor","root":"/home/ubuntu/niffler","revision":"main","profile":"var/fleet/worker.json"}
```

固定映像 images:ubuntu/24.04，預設 2 CPU、4GB 記憶體、20GB 根磁碟；不支持磁碟
配额的後端直接报错，不靜默取消限制。Incus 在無法執行的池上也會記錄 `root,size=`，
因此 Fleet 先校驗池：`btrfs`/`zfs`/`lvm` 會執行限制，`dir` 僅在檔案系統掛載了
項目配额（`prjquota`）時執行；一般 ext4 上的 `dir` 池會在建立前拒絕。所有 Incus 命令固定使用
`incus --force-local --project default`，即选定管理主機上的本機 daemon/default
project。NIC 僅允许橋接/p2p 或已驗證的托管橋接網路，不允许 physical/SR-IOV。
安装明确啟用訪客 ubuntu linger 與使用者管理器；僅新建安装需要 root 准备依賴，
然後通过 runuser 和明确 HOME 以普通 ubuntu 使用者安装/執行服务。采用已建置根
目錄不執行 apt 或建立臨時 sudo 規則。強制中断可能遺留
/etc/sudoers.d/niffler-fleet-bootstrap；重试拒绝覆寫，須先確認安装器已停止，
在正确管理主機上用 `incus --force-local --project default exec worker -- cat
/etc/sudoers.d/niffler-fleet-bootstrap` 檢查，再手动刪除該規則。

更新呼叫 fleet_update：

```json
{"profile":"var/fleet/worker.json","revision":"main"}
```

更新拒绝遺失或身份漂移的訪客、拒绝未提交修改；不重建訪客，不使用 bootstrap
sudo。停止的已固定 Incus 或 Lima guest 必須由管理員先啟動再驗證身分。重建後停止/启动範圍使用者服务，僅在新版本驗證成功
後更新私有 0600 收據。服务停止與 fleet_vm_stop 的容器/VM 停止是獨立核准操作，
均不刪除。收據保存成功後仍須明确匯入 TUI：

```bash
niffler-tui --instance worker --instance-import /absolute/path/to/worker.json
niffler-tui --instance worker
```

### GitHub CLI and a token
`make install-tools` 会安装 [`gh`](https://cli.github.com) 二进制檔案，讓實例可以開 PR、讀 issue、查看 workflow 執行。只有二进制本身什么也做不了，而唯一值得弄明白的是*為什么*：

**`gh` 无法复用 SSH 密钥。** SSH 密钥只认证 **git 传输**（`git push`/`git clone` 走 `git@github.com:…`）。每条 `gh` 命令都访问 **REST API**，那需要 bearer token。所以一台透過 SSH 推送正常的機器，执行 `gh pr create` 仍会得到：

```
To get started with GitHub CLI, please run: gh auth login
Alternatively, populate the GH_TOKEN environment variable with a GitHub API authentication token.
```

這不是需要追查的設定錯誤 —— 而是两種协议使用两種不同的憑證。一個實例可以用自己的身份推送（機器使用者的 SSH 密钥，或部署密钥），却仍然无法開 PR。

#### Making a token
**以實例應当作為的身份**建立它 —— 不要用一個你不希望實例以其寫入的帳戶来签发。

> [!IMPORTANT]
> **细粒度（fine-grained）** 權杖无法寫入**另一個個人帳戶**拥有的儲存庫，即使該帳戶已被加入並以协作者身份接受了 `Contents: Read and write` 的邀請。GitHub 的 [Outside Collaborator support for Fine-grained PATs](https://github.com/github/roadmap/issues/601) 条目仍未關闭。症状令人抓狂，因為一切*看起来*都對：權杖列出了該儲存庫，儲存庫报告 `push: true`，權限也勾上了 —— 但每次寫入都返回 `403 Resource not accessible by personal access token`，而讀取成功、SSH 推送照旧可用（SSH 從不使用該權杖）。
>
> 這種情形（機器使用者：一個帳戶协作另一個帳戶的儲存庫）請改用带 `repo` 權限範圍的**经典**權杖，或在該儲存庫上安装 **GitHub App**，它独立于任何使用者行事。

否則優先使用細粒度個人存取權杖，並精確限定到任務所需：

1. GitHub → Settings → Developer settings → **Personal access tokens → Fine-grained tokens** → *Generate new token*（如果你設定的是機器使用者，就以它登入）。
2. **Repository access**：*Only select repositories* → 只选實例可以触及的儲存庫。无人值守的機器永远不要选 "All repositories"。
3. **Permissions**（仅這些）：
   - `Contents: Read and write` —— 推送需要，或只讀時用 `Read`。
   - `Pull requests: Read and write` —— 開 PR 與评论。
   - `Metadata: Read` 会自动添加且是必需的。
4. **Expiration**：设一個。没有有效期的實例憑證是一種没人会再审视的永久授权；90 天加一個日历提醒，胜过比實驗活得更久的權杖。
5. 一次性複製 `github_pat_…` 值 —— GitHub 不会再次显示它。

經典權杖（`repo`、`read:org` 等）同樣可用，而且**對該帳戶可見的每個儲存庫都生效**，這就是它的代價 —— 但它正是上面「外部協作者」情形所要求的形式，也是確認你撞到的是這條限制的最快方式。它也便於區分兩類權杖：`gh auth status` 對經典權杖會印出 `Token scopes: 'repo'`，對細粒度權杖則完全沒有 scope 列。

#### Where to put it
放在 `gh` 会查找、**且任何儲存庫都无法触及**的地方 —— 放在實例本机上，以執行 harness 的那個使用者（**不是** root，也不是管理主機：`gh` 從本地 `$HOME` 讀取設定，存在主機上的權杖對客户机里的 harness 是不可见的）：

```bash
# 在實例上，以 harness 使用者身份（開箱設定的機器上是 `ubuntu`）：
read -rs GH_TOKEN_PASTE        # 粘贴；不回显，不进入 shell 历史
printf '%s' "$GH_TOKEN_PASTE" | gh auth login --with-token
unset GH_TOKEN_PASTE
gh auth status                 # 確認是哪個帳戶、哪些 scope 在應答
```

`gh` 会把權杖寫入 `$XDG_CONFIG_HOME/gh/hosts.yml`（預設 `~/.config/gh/hosts.yml`，權限 0600），此後從那里讀取。該位置在任何 checkout 之外，這正是重点。

**用檔案，而不是匯出的環境變數。** `gh auth login` 寫入的是 `hosts.yml`，這是磁碟上的按使用者狀態，因此以該使用者執行的每個程序都能找到它 —— 包括 harness 自己的 `bash` 元件。你在互動式 shell 中 `export GH_TOKEN=…`，以 systemd 使用者單元啟動的 harness **看不到**：單元的環境是服務檔案中固定的 `Environment=` 清單，絕不是你的登入 shell。那種情況下你會以為自己已登入，而 agent 仍被告知 "run gh auth login"。（由 systemd 管理的 harness 可以用 `Environment=` 提供 `GH_TOKEN` —— 但那用一個 0600 檔案換來一個在 `/proc/<pid>/environ` 和 `systemctl show` 中都可見的值，所以優先使用 `hosts.yml`。）

**不要**把 GitHub 權杖放進 harness 根目錄的 `.env`。該檔案位於儲存庫目錄*內部*，會被每個元件的 dotenv 載入器讀取，也是隨手一個 `git add -A` 首先掃進去的東西。它適合放 LLM 金鑰；不適合放一個能改寫儲存庫的憑證。

如果你根本不想讓權杖落在磁盘上，可以在服務的環境里导出 `GH_TOKEN` —— 那样 `gh` 從不寫入它，但該值對以該使用者執行的任何东西都可透過 `/proc/<pid>/environ` 看到。在单租户機器上這是等价取舍；在共享機器上，`hosts.yml`（0600）更严格。

#### Scope it to what the instance is allowed to do
這與批准是同一個信任問題，並與它們叠加：一台執行 `NIF_APPROVALS_DEFAULT=auto` 的常驻實例（见[批准](#approvals)）会自动批准 `bash` 和 `git`，所以用它配一個可寫權杖意味着**无人值守的 agent 可以在没有人类参與的情况下開並推送 PR**。這是一種合理姿态，但要有意選擇。两個低成本的限制，按价值排序：

- **保护預設分支**（要求 PR + 评审）。這样權杖的寫權限产出的是*提案*，這正是你希望 worker 做的事，而 `main` 仍然需要人类。
- **把權杖限定到 worker 實際拥有的儲存庫**，並在只應提案之处只给 `Contents: Read` 加 `Pull requests: Read and write`。

### Scheduled turns (heartbeat)

heartbeat 由 `make build` 建置，僅透過獲准的 `spawn` 啟用，不自動啟動。
用 `heartbeat_set {id, session, prompt, intervalSec}` 設定，`heartbeat_list`
檢視，`heartbeat_remove` 刪除排程。修改需要核准；忙碌對話跳過觸發，不排隊。
`enabled`、`tickMs` 與 `maxPerDay` 是已宣告的 `heartbeat` domain
（`config_patch heartbeat`），立即生效。它們的歷史拼寫是遷移回退：
`NIF_HEARTBEAT=0` 暫停；`NIF_HEARTBEAT_TICK_MS` 預設 30000 毫秒；
`NIF_HEARTBEAT_MAX_PER_DAY` 預設每筆記錄滾動 24 小時內四次。
runner 獨立驗證記錄並在推理前記錄准入。
發布前預留嘗試，當機可能漏掉一次但不會重複執行。狀態只表示嘗試，不表示完成；
結果在對話記錄中。heartbeat 不授予核准權限，也不維持 harness 存活。
伺服器常駐執行時不要設定 `NIF_AUTOSTART=1`。詳見元件指南。

### Agent definitions

persona 是提示文字（persona 儲存文件：{name, body}）。agent 是技術定義，
引用 persona 和 toolset，並可提供 model、provider、thinking、tools、cwd、
maxRounds、maxCalls、maxTokens 預設值。透過 put {kind:"agent", id:"reviewer",
value:…} 儲存；新對話用 session {agent:"reviewer"}，新子代理用
agent_run / agent_spawn {agent:"reviewer", task:…}。明確參數（包括空值）優先。
定義僅在建立時解析；續接不重新套用。定義不能設定 approvals，自動核准仍須
人類明確選擇。toolset 是原 profile 工具的新名稱；舊工具、參數、NIF_PROFILE
及儲存文件仍相容。匹配的 TUI 已支援 /agent、/toolset，新選擇僅用於新對話；/profile 保留相容。

### Core tools

`session_branch` 是僅供用戶端使用的隱藏工具。例如 `cli call session_branch '{"sessionId":"conv-example","from":3}'` 會在同一工作區建立獨立的根對話，複製前三個已完成回合，不呼叫模型、不修改來源對話或檔案。`from` 也可以是回合結束訊息的 ID，省略時使用最近完成的回合。回合中途的切點會傳回 `branch-boundary-invalid`。新對話首次開啟時自行凍結提示與工具集。透過 `session_info` 的 `origin` 和 `branch` 查看來源。

`discover` 與 `invoke` 在每個新會話中都是直接的核心工具。`profile` 是一個 on-demand 核心工具，用於管理具名工具設定檔；`session.profile` 會在會話首次建立時選取一個。Web UI 或 TUI 中的 `/profile` 會設定 `/new` 所使用的用戶端預設值。
`session_info`（onDemand）會摘要一個會話（標頭欄位、
各角色的訊息計數、累計完成權杖數）；`prompt_preview`
（onDemand）會顯示組合請求的來源——系統提示詞來自何處、有多少專案脈絡檔案餵入它、凍結的直接工具名稱
與目前為止已發現的結構描述、訊息／權杖計數——而不傳送
任何內容。`doctor`（onDemand）是一份一次性、機器可讀的健康報告：
儲存可達性、llm 註冊、作用中的提供者、systemprompt
是否存在、目錄大小、會話計數，外加一輪自我測試扇出——
每個註冊標準 `selftest` 工具（docs/WIRE.md）的元件
都會被要求自我檢查，其各項檢查結果會收集於
報告中（沒有此工具的元件會列為未實作）。使用
`deep: true` 時，探測會實際上線——lsp 元件會針對拋棄式 fixture 啟動每個已設定的語言伺服器（乾淨檔案 → 0 個診斷、hover 有回應、損壞檔案 → 錯誤），repomap 檢查會對一個拋棄式
工作區建立映射，並斷言兩個附加閘門都會觸發，儲存則會在其引擎上執行完整的
put/get/rev/list/del 往返。快速模式維持低成本
（僅二進位解析）；可作為 CI 存活閘門或第一個
診斷步驟。UI 將其暴露為 `/doctor`。報告也會在 `text` 中帶有一份
渲染後的 Markdown 表格（即 `/doctor` 顯示的內容），而 `ask: true`
會加入一個 `userMessage`（docs/WIRE.md 慣例），讓用戶端以使用者回合提交
一個解讀請求。

#### Explicit client commands

聊天用戶端會暴露相同的目錄狀態，而不需要 LLM 回合：

- `/components [all|direct|discovered|undiscovered]` 列出存活元件，並依每個工具在目前會話中的暴露範圍進行篩選。`direct` 表示結構描述位於請求的 tools 陣列中；`discovered` 表示它已在歷史中為人所知，且可透過 `invoke` 呼叫；`undiscovered` 表示它已上線但尚未暴露給此會話。
- `/discover COMPONENT` 或 `/discover tool=NAME` 會執行明確的探索請求，並將傳回的結構描述記錄到會話的持久探索摘要中。它不會將工具提升到直接陣列；當需要直接暴露結構描述時，請在 `/new` 使用設定檔，或使用帶有 `sticky: true` 的 `invoke`。
- `/profile NAME` 會為新會話選取具名設定檔；`/profile default` 會清除選取。變更它永遠不會改寫既有會話的凍結暴露範圍。

Web Components 面板提供相同的 all/direct/discovered/undiscovered 篩選器以及文字搜尋。Hidden 工具仍屬內部，永遠不會被 `/discover` 列出。

#### Hints

```json
{"query": "web"}
```

`query` 是選用的，會以不區分大小寫的方式比對元件名稱、工具名稱與描述。多字查詢是合取：每個以空白分隔的字都必須出現在元件名稱或工具
名稱／描述中——像 "mechanical fan-out" 這樣的關鍵詞片語即使沒有任何描述逐字包含它，也會相符。結果是確定性的：元件與工具會
依名稱排序，描述是經空白正規化、上限為
200 字元的單行提示，且會排除諸如 pid 與註冊時間等易變欄位。

**空查詢**回傳能力登錄表，只包含至少一個可見工具的元件；按名稱排序，保留版本、`tools`（拆為 `direct`/`onDemand`）和最多三個路由 `hints`，優先使用宣告的 `x-harness.hint`。為滿足含游標中繼資料的 6000 編碼位元組上限，先從三個提示減至一個，再縮短提示，最後確定性分頁，不會捨棄路由提示。部分頁帶 `hasMore`、`nextAfter`；僅用 `discover {after: "<nextAfter>"}` 繼續。`limit` 已公布，限制每個暴露組的摘要（0 為全部，最大 200）。`tools: []` 等同省略。查詢無匹配時會提示關鍵詞採用 word-AND，可減少關鍵詞或查看登錄表。

```json
{
  "components": [
    {
      "name": "fetch",
      "version": "0.1.0",
      "tools": 1,
      "onDemand": 1,
      "direct": 0,
      "hints": [{"tool": "fetch", "hint": "Fetch a web page or API endpoint..."}]
    }
  ],
  "count": 1
}
```

**非空查詢**會傳回相符的元件，並附上其相符非 hidden 工具的完整描述
（`direct`/`onDemand` 陣列，每項為 `{name, description}`）。
`discover {component: "fetch"}` 會以相同形狀傳回該單一元件，置於頂層 `component` 鍵下；
`query` 在其中篩選，`limit` 為每個陣列設限。`component` 單獨呼叫回傳摘要；
`tools` 請求回傳完整結構描述。沒有非 hidden 工具的元件會被省略。

#### Schemas

只請求下一步所需的工具，一次最多 16 個：

```json
{"component": "fetch", "tools": ["fetch"]}
```

結果包含正規化後的完整結構描述，依工具名稱排序：

```json
{
  "component": "fetch",
  "tools": [
    {"name": "fetch", "schema": {"type": "object", "properties": {}}}
  ]
}
```

未知與 hidden 工具請求具有相同的錯誤形狀，因此探索
不是 hidden 工具存在性的預言機。

沒有 `component` 的 `tools` 會搜尋每個存活元件——呼叫者通常
知道工具名稱但不知道其擁有者。每個傳回的結構描述接著會帶有
擁有它的 `component`，而沒有可探索工具的名稱會列在
`notFound` 中（空結構描述集是會指出所請求工具的錯誤）。

#### Invocation

透過固定閘道呼叫已發現的結構描述：

```json
{
  "tool": "fetch",
  "arguments": {"url": "https://example.com"}
}
```

`invoke` 會遞迴進入正常的 `dispatchToolCall` 路徑。因此目標
工具的核准對話框、逾時、元件路由與錯誤的行為
與直接呼叫完全相同。它也可以觸及一個在會話開始時不存在、新註冊的非 hidden
工具。

### Session state and caching

提供者提示詞快取包含頂層工具定義。將已發現的
具體結構描述加入後續的 `tools` 陣列會改變前綴並使累積的快取失效。僅以工具結果形式傳回結構描述是僅可附加的，
但模型仍需要一個已宣告的函式來呼叫它；這就是
`invoke` 固定且通用的原因。

在第一回合，會話 runner 會：

1. 計算 `Catalog.promptTools()`；
2. 將確切且有序的結構描述儲存在儲存種類 `session`、id
   `<sessionId>:tools` 之下；
3. 在每個 LLM 回合以及 runner 重新啟動後使用該快照。

文件形狀為：

```json
{
  "version": 1,
  "direct": [
    {"component": "bash", "name": "bash", "schema": {}}
  ],
  "discovered": [
    {"component": "fetch", "name": "fetch"}
  ],
  "initializedAt": 0,
  "updatedAt": 0
}
```

`direct` 帶有結構描述，因為它是可安全恢復的提供者快照。
`discovered` 是供檢查與 UI 狀態使用的持久摘要；結構描述
本身則存在於已持久化的工具結果訊息中。只有成功的
完整結構描述 `discover` 呼叫會更新它。提示搜尋與失敗的查詢則不會。

元件註冊的變動永遠不會改變既有會話的直接
陣列。較晚出現的元件會透過 `discover` 找到，並透過
`invoke` 呼叫。如果一個直接元件離開，其凍結的結構描述會留在該
會話中以維持快取穩定性；呼叫會透過正常路由失敗，
而目前的探索會反映它已不存在。

### Shipped policy

在完整的隨附 manifest 下，有 7 個工具是直接的（設定檔或 `invoke
{sticky: true}` 可為單一會話擴大該集合）：

- Core：`discover`、`invoke`。
- 例行工作：`bash`、`grep`，以及檔案工具
  `read`/`edit`/`write`（`edit` 元件）。

長尾則是 on demand：

- 搜尋與檢查：`files`（排序清單）、git
  工具、`undo_last_edit`、`context_recall`（指出某個通知所命名之被取代
  內容的目標）、`repo_map`（模型明確要求的加權工作區映射），以及 `observe_*` 診斷加上
  logfile 的 `logfile_search`/`logfile_paths`。
- 狀態與內省：儲存 `get`/`list`、`session_info`，以及
  技能進入點 `skill_list`/`skill_load`（工作流程指南只會在
  適合任務時載入）。
- 協調：`fabric`、`agent_*` 與 `expert_*` 工具，以及實驗性的建議對
  `jev_*` / `von_status`（僅在詞法探索匹配較弱時載入 — 見[建議式探索](#advisory-discovery-jev-and-the-von-launcher)）。
- 核心生命週期／狀態／目錄、builder、外掛與 fetch。
- 模型與提供者管理。
- 技能資源、線上搜尋、安裝與移除。

內部工具仍為 hidden：核心 `session`/`session_prepare`、儲存
`del`、LLM `chat`/`llm_resolve`、systemprompt 提示詞、compaction 接縫的
`compaction_propose`，以及
帶有憑證的提供者工具（`provider_update`、
`provider_use_environment`、`provider_status`、`provider_active`、
`provider_get`、`provider_oauth_start`、`provider_oauth_complete`、
`provider_oauth_cancel`）。儲存 `put` 是 on demand（它帶有
`x-harness.sessionId`，用於凍結工具集快照）。

缺少 `onDemand` 中介資料時仍為直接，以維持第三方相容性。在會話開始後才生成的元件仍不會變更該會話的
凍結直接陣列；discover/invoke 是新能力的握手。

### UI

Live Components 面板會將全域 `core.status` 資料與作用中
會話的暴露範圍文件結合。工具標籤使用文字加顏色：

- `direct`：位於不可變的提供者工具陣列中；
- `seen`：其結構描述已在此會話中成功探索；
- `demand`：已上線且非 hidden，但未在此會話中暴露；
- `internal`：對 LLM 隱藏。

元件存活狀態仍是獨立的狀態點。面板會在選取會話、目錄變更、discovery/done 事件、重新連線以及週期性
輪詢時重新載入。刪除會話也會刪除其暴露範圍文件。

### Verification

`tests/t_discover.nim` 是端對端契約。它證明確定性的
投影與探索、完整目錄保留、hidden 不揭露、
透過 invoke 保留核准與逾時、實際的會話 runner LLM
承載、跨較晚註冊的不可變行為、訊息歷史中的結構描述持久化，
以及持久的 UI 暴露範圍中介資料。

單獨執行請用 `make test-discover`；它也是 `make test` 的一部分。

---

## Model catalog (`models`)

`models` 元件是 Niffler 可替換的 provider/model 中介資料平面。它不屬於核心，也不是通用的推論轉接器。它回答有哪些 provider 與 model 存在、如何定址、支援什麼，以及其限制與價格。`llm` 元件仍負責實際的 wire protocol、驗證流程、請求轉換與串流。

此設計借鏡 Pi 與 OpenCode 中實用的共同形狀：

- models.dev 是廣泛的策劃基準。
- 一個小型內嵌種子讓首次離線開機仍可用：刻意極小 —— 僅隨附 `deepseek` provider 與 `deepseek-chat`、`deepseek-reasoner`，讓已設定的預設值在離線時持續運作。其餘一切會在基準被抓取，或由來源／覆寫提供後出現。
- 最後一次驗證過的下载會以原子方式寫入，並在失敗時保留。
- 修正與 provider 探索是確定性的層，而非對下载檔案的編輯。
- 使用者提供的 model id 會嚴格解析；有歧義的裸 id 絕不會依目錄順序被選中。

### Merge order

有效目錄依此順序重建：

1. `NIF_MODELS_PATH`、快取的 models.dev 目錄，或內嵌種子。
2. 已註冊的 `x-models-source` 外掛，依 `priority` 升冪，再依 `component/tool` 排序。因此較大的 priority 勝出。`x-embed-source` 宣告以同樣方式註冊，但只作用於獨立的嵌入檢視（見下文 “Embed model sources”），絕不作用於聊天目錄。
3. `NIF_MODELS_OVERRIDE`，永遠最後。

外掛與本機層是 JSON Merge Patch（RFC 7396）：物件合併，陣列與純量值取代，`null` 刪除鍵。完整的 models.dev 形狀會被保留，包括 Niffler 尚未使用的欄位 —— 因此一個 patch 可以新增整個 provider、在既有 provider 下新增 model，或變更任何欄位。省略 `id`/`name` 的 provider 或 model 會由其 map 鍵填入，非物件項目會在正規化期間被丟棄。

此元件會在啟動時、每當元件目錄變更（註冊或離開）時，以及接著依 `NIF_MODELS_REFRESH_INTERVAL`（預設一小時；`0` 停用週期性 tick）重新整理。當 models.dev 的快取未滿五分鐘時會跳過下载。HTTP 抓取有界限（16 MiB，每次請求 12 秒），最多重試三次，退避 200/400 ms，用戶端錯誤時快速失敗，會驗證（沒有可用 model 項目的目錄會被拒絕，因此格式錯誤的回應無法取代 last-known-good 快取），並以原子方式
重新命名至 `var/models/api.json`。每個已註冊的外掛來源也有一份 last-known-good patch，名為 `<component>--<tool>.json`，位於 `var/models/sources/` 之下（`A-Za-z0-9-_.` 以外的任何字元會變成 `_`）；當來源暫時失敗時會使用該 patch，但僅在來源元件仍保持註冊期間 —— 移除元件會一步移除其註冊、狀態與快取 patch，因此已離開的來源無法繼續影響目錄。本機覆寫在檔案於重寫中途無法讀取時會保留其先前的 patch。失敗的重新整理會自動重試（30 秒或設定的間隔，取較早者），因此沒有 `reg.depart` 的當機協調不會被擱置到下一次每小時 tick。`ev.sys.drain` 會取消重新整理工作並關閉此元件。

### Tools

| Tool | Purpose |
|---|---|
| `models_providers` | provider 連線中介資料與已設定狀態，絕不含機密值 |
| `models_list` | 帶有 capabilities、modalities、limits 與 costs 的篩選 model 搜尋；產生嵌入的 model 會標記 `embedding: true`，`embed: true\|false` 可只篩出這些或只篩聊天 model |
| `models_get` | 供其他元件使用的精確 provider/model 描述元 |
| `models_resolve` | 嚴格的 `provider/model` 或全域唯一裸 id 解析 |
| `models_refresh` | 將 models.dev 與每個作用中的擴充來源排入重新整理佇列：它會立即回傳*當前* provenance 報告以及 `queued` 與 `force`，工作以非同步方式進行（註冊爆量會在 150 ms 內合併），因此請再次讀取 `models_sources` —— 或等待 `ev.models.updated` —— 以查看結果；`force: true` 會繞過快取 TTL |
| `models_sources` | provenance、freshness、stale fallback 與錯誤診斷 |

全部六個工具都是 `onDemand`：它們不存在於會話凍結的直接工具集中，因此 model 需透過 `discover` + `invoke` 才能觸及它們。元件與 `cli call` 會直接以名稱定址它們。這裡沒有任何項目是 `hidden`，因此 `/discover tool=models_sources` 會列出它們。

`models_resolve` 絕不猜測：存在於多個 provider 下的裸 id 會回傳 `found: false` 與 `matches`，未知參照會回傳 `found: false` 與最多十個 `suggestions`；前綴不是已知 provider id 的 `provider/model` 字串會以字面裸 id 查詢，因此打錯的 provider 看起來就像缺少的 model。成功時答案會帶有選定的 `provider`、`model`、`reference`、`configured` 與目錄 `updatedAt`。

`models_list {status: "active"}` 也會符合 status 欄位不存在的 model（models.dev 對一般 model 會省略該欄位）。列表結果在會超過匯流排酬載限制時會被裁剪，而過大的單一描述元會報錯，而非在 wire 上逾時。描述元中介資料會遞迴遮蔽：類機密鍵（api keys、tokens、passwords、credentials、authorization headers、private keys、cookies）絕不會到達呼叫者，無論在 provider 或 model 層級。引數形狀：`models_list` 接受 `status`、`provider`、`query`、`embed` 與 `limit`（預設 50，最大 5000）；`models_get` 需要 `provider` + `model`；`models_providers`/`models_sources` 不接受引數。列表式結果為 `{models|providers, count, total}`，並在會超過匯流排酬載限制時以 `truncated: true` 裁剪，而過大的單一 `models_get` 描述元會報錯，而非在 wire 上逾時。

即時來源：models.dev 是中介資料權威（limits、pricing），但 provider 實際提供的 id 來自 provider 本身。存在兩個互補介面 —— `provider` 元件的 `provider_models` 工具會以已儲存或明確的憑證隨需探測端點（connect form），而 `llm` 元件的隱藏 `llm_models_source` 工具會註冊為 `x-models-source` 外掛（priority 150），其 patch 會新增每個 provider 被觀察到提供的 id。其背後的探測是每個目錄 provider + base-URL 鍵每 10 分鐘一次背景 `GET {baseUrl}/models`（8 秒逾時；id 僅存在於記憶體中，因此重新啟動會忘記它們，直到下一次聊天，且該工具在探測成功前會回答 `no live model data yet`；Codex 通道被排除，因為 ChatGPT 後端未暴露此類路由），因此整個目錄會收斂到端點實際列出的內容。兩者都是盡力而為：失敗絕不影響聊天或目錄基準。

`llm` 會向 `models_get` 詢問所選 model 的 context window。明確的 provider `context` 與 `NIF_OPENAI_CONTEXT` 仍優先，且若 `models` 被移除，既有的小型 fallback 仍可用。Provider 端點依主機名稱分類，而非 URL 子字串。互動式用戶端應呼叫隱藏、免憑證的 `llm_resolve {model?}`，而非複製此優先順序：它會報告有效的全域 provider、選用的會話 model 覆寫、目錄、context，以及每個值的 provenance。

### Source plugins

model 來源是透過 `plugins` 安裝的普通元件。一個隱藏工具帶有此註冊擴充：

```json
{
  "x-models-source": {"version": 1, "priority": 200},
  "x-harness": {"hidden": true}
}
```

契約：`x-harness.hidden` 旗標是慣例，`x-models-source` 擴充才是註冊該工具者；`version` 必須正好是 1，否則該工具會被跳過；`priority` 預設為 100，相同 priority 依 `component/tool` 排序。`models` 會從 `reg.publish` 與核心的完整目錄快照探索被標記的工具，因此元件開機順序無關緊要。它會以 `{"version": 1}` 與 30 秒期限呼叫該工具；沒有 `patch` 物件的結果算作失敗，會保留 last-known-good patch。結果是 JSON Merge Patch（RFC 7396）：

```json
{
  "patch": {
    "openai": {
      "models": {
        "model-with-wrong-limit": {"limit": {"context": 200000}},
        "retired-model": null
      }
    }
  }
}
```

一個完整的實作範例來源元件 —— 標記、工具、套件配置與驗證 —— 位於 [MODEL_SOURCES.md](MODEL_SOURCES.md)。

將來源放在一般的 `niffler.json` 套件中。安裝、更新、移除、行程隔離與持久化已由既有的 `plugins` 與核心生命週期處理。移除來源元件會立即從有效目錄移除其 patch。核心不會新增任何 model 專屬的擴充機制。

### Embed model sources

models.dev 無法發現嵌入 model：它的 `modalities.output` 即使對 `text-embedding-3-large` 也是 `["text"]`，因此基準幾乎不包含它們。外掛以**中介資料、而非實作**的方式填補這個空缺 —— 它宣告某個 provider 提供哪些嵌入 model、其維度與上下文視窗，而沒有任何呼叫會透過它分派推論：

```json
{
  "x-embed-source": {
    "version": 1,
    "priority": 120,
    "provider": "synthetic",
    "models": [
      {"id": "hf:nomic-ai/nomic-embed-text-v1.5", "dimensions": 768, "context": 8192}
    ]
  },
  "x-harness": {"hidden": true}
}
```

上面的擴充是元件為人類與 `models_sources` 提供的*宣告*；承載它的工具呼叫方式與模型來源完全相同（`{version: 1}`），回傳一個以 provider 為鍵、作用於**嵌入檢視**的 JSON Merge Patch：

```json
{
  "patch": {
    "synthetic": {
      "available": {
        "hf:nomic-ai/nomic-embed-text-v1.5": {"id": "hf:nomic-ai/nomic-embed-text-v1.5",
                                              "dimensions": 768, "limit": {"context": 8192}}
      }
    }
  }
}
```

該檢視依 provider 由以下內容建構：(a) provider 設定的 `embedModel` —— 即使別處沒有任何中介資料也永遠存在；以及 (b) 目錄中 `modalities.output` 含 `embedding` 的 model，然後由每個 `x-embed-source` 依優先順序打補丁。它刻意**不是**聊天目錄：`models_list {embed: false}` 證明了這個區別，嵌入 model 永遠不會成為聊天選項。`models_list`、`models_get` 與 `models_resolve` 會讀取該檢視，因此嵌入 model 會在它所屬的聊天 model 旁邊被發現，並標記為 `embedding: true`。離開的元件會一步捨棄它的補丁與其 model，與聊天來源完全相同。

信任邊界正是重點：`llm` 自行解析 provider 並直接向它的端點發出請求，所以嵌入呼叫絕不會在請求中途穿過外掛程式碼。中介資料是一次讀取；委派則意味著一個逾時預算與一條權限邊界，而在存在既不支援 OpenAI 相容、也無法用一般 HTTP POST 觸及的 provider 之前，它毫無收益。

### Configuration

設定變數（`NIF_MODELS_*`）列於上方的總表 [Environment variables](#environment-variables)。

修正或新增中介資料最便宜的方式是 JSON Merge Patch 檔案：

```json
{ "deepseek": { "models": { "deepseek-chat": { "limit": { "context": 131072 } } } } }
```

由 `NIF_MODELS_OVERRIDE=/abs/path/override.json` 指向（僅限環境變數，因此變更它意味著 `core.kill` + `core.spawn`）。它會在每次重建時重新讀取，在所有外掛 patch 之後合併，且 `null` 會刪除鍵。在重寫中途無法讀取的檔案會保留先前的 patch，並由 `models_sources` 回報為 `stale`。上述外掛路徑仍是耐久、可分享的選項。

此元件只會回報 provider 使用哪些憑證環境變數名稱，以及是否已設定其一，於呼叫時計算並附加至 provider 與 model 結果。*已設定* 意指：provider 的 `env` 名稱之一已設定，或該 id 以暱稱出現在 `NIF_LLM_PROVIDERS` 中，或 —— 對隨附的 `deepseek` 項目 —— `NIF_OPENAI_API_KEY` 已設定。它絕不回傳憑證值。Provider 專屬的
OAuth、環境憑證、headers、請求轉換與原生 API 行為屬於推論轉接器元件，這些元件可獨立於此目錄隨附或安裝為外掛。

#### Verification

`make test-models` 會以本機 fixture 目錄啟動私有 harness，並證明註冊、嚴格解析，以及已建置來源外掛的 patch 會在 spawn 時出現、在移除時消失。對作用中的 harness，`./var/bin/cli call models_sources '{}'` 會印出 provenance，而
`./var/bin/cli call models_get '{"provider":"deepseek","model":"deepseek-chat"}'`
會印出一個描述元。

---

## System prompt (`systemprompt`)

狀態：由 `systemprompt` 元件**已實作**。

### Boundary

system prompt 不是 LLM 呼叫的工具 —— 它是每個會話開始時所處的常設指令集。它存在於元件中，而非核心：核心只保留最小的結構性 fallback，而會話執行器每個會話會從 `svc.systemprompt.call` 抓取真正的 constitution 一次。替換 constitution 是正常的 Niffler 操作：撰寫一個在同一 subject 上回應的元件 —— subject 由元件名稱衍生，因此它必須註冊為 `systemprompt` —— `build` 它，`kill` 舊的（`core.spawn` 會拒絕已被監督的名稱），然後 `spawn` 你的。不過，此替換只維持到下一次開機：在 `manifest.yaml` 中宣告的元件會先被還原，而同名的已儲存記錄會被跳過，因此永久替換意味著編輯 `manifest.yaml`。agent 可以對自己做這件事。

### How it works

- **每個會話凍結。** 解析後的 prompt 會在第一次回合時持久化於會話標頭（`systemPrompt` 欄位），並在任何 runner 行程中的每次恢復時逐字重用。prompt 前綴保持穩定，因此 provider 會重用它；在會話中途死亡或變更的元件絕不會重寫執行中會話的指令。
- **Fallback。** 元件不存在、緩慢（500 ms 探測，接著當目錄顯示它已註冊時有 8 秒預算），或損壞 → 核心內建的極簡 prompt。核心絕不為了開機而硬依賴元件。
- **上限。** 答案會在 200 KB 截斷（雙方）—— 元件本身會在 200 000 位元組停止（標記 `[systemprompt: truncated at 200000 bytes]`；核心會加上自己的），並最多收集 16 個 context 檔案。兩個數字都是編譯期常數，沒有環境變數旋鈕：不同的上限意味著重建元件。
- **Agent 預先抓取。** `agent` 元件會在其子代理的第一回合前為它們請求 prompt，並透過會話呼叫的 `systemPrompt` 欄位傳遞（盡力而為 —— runner 自身的 fallback 會涵蓋缺少的元件）。
- **依大小閘控的審查指引。** 全新對話的第一則使用者訊息會以 `firstMessage`
  引數一併送往 `svc.systemprompt.call`（恢復會逐字讀取已儲存的提示，因此
  屆時不會傳遞）。當該訊息至少 1200 字元時（`NIF_REVIEW_HINT_MIN_CHARS`
  可覆寫；`<= 0` 停用），預設元件會插入一段獨立審查指示——為 diff 引入第二位
  閱讀者（`agent_spawn` 一個只看請求與 `git diff` 的子代理），並修好它發現的
  問題。冗長的開場訊息通常是需求清單，而漏掉一個子句正是這類工作失敗的方式。
  指示落在提示中段，拼接於產品提示的 "Working on Niffler itself:" 錨點處、緊鄰
  變更範圍與驗證指引，以純文字呈現（無 XML 包裹）——並點明：當沒有任何
  build、測試或 linter 能涵蓋該變更時，這項審查就是你唯一的檢查。最終訊息必須
  報告審查的發現，或寫明 `no review: <reason>`，讓跳過可見而不是無聲。短請求
  不付出任何代價。
- **Prompt slots（擴充接縫）。** 元件與外掛透過隱藏工具 `prompt_hint {slot, content, source?, key?, mode?}` 貢獻片段：具名 slot（`tool_usage`、`efficient_tools`、`after_instructions`）會以確定性順序（依 `source`，再依 `key`）渲染為 `<prompt_slot name="…">` 區塊；`mode: aggregate`（預設）保留每個貢獻，而 `mode: singleton` 只保留該 slot 最後註冊的一個，而沒有貢獻的 slot 不會渲染任何內容。註冊是元件本機狀態，且只影響在其*之後*組成的 prompt —— 凍結的會話絕不會被重寫。`prompt_hint` 也是 `x-harness.hidden`，因此它與 `systemprompt` 都不會出現在 LLM 工具集中。

### The default component's prompt assembly

1. `components/systemprompt/baseprompt.txt` —— 產品 prompt
   （變更範圍紀律、工具選擇指引、文件指標），
   在編譯期透過 `staticRead` 逐字內建於二進位檔中 —— 沒有
   替換，也沒有模板。編輯它意味著
   重建 + 重新 spawn；沒有執行時檔案依賴。
   產品 prompt 也是教導 model 被替換內容
   救濟途徑的地方：被修剪的工具結果、溢出的指令輸出與壓縮
   檢查點可透過 `context_recall` 取回，方法是逐字傳入通知中引用的 ref —— 削弱那句話，每個修剪、溢出與
   壓縮通知就不再被遵循。
2. 儲存庫的本機 context 檔案，Pi 風格，在產品 prompt 之後以
   `<project_context>`/`<project_instructions path="...">` 標籤包住：
   - 每個目錄，先命中者勝：`AGENTS.override.md`、`AGENTS.md`、
     `AGENTS.MD`（每個目錄一個主要檔案；跟隨符號連結；
     不再自動載入 `CLAUDE.md` 和 `CLAUDE.MD`；
     `AGENTS.local.md` 是額外加入，絕不作為候選：它絕不
     遮蔽主要檔案，且會為走訪的每個目錄收集，而非僅
     延遲收集）；
   - 從會話的 cwd **向上走到 harness 根目錄
     （含）**的祖先走訪，根目錄優先，依檔案身分（device:inode ——
     符號連結農場無法將同一檔案注入兩次）去重；較接近 cwd 的檔案
     較晚出現，因此最具體的指令是 model 最後讀到的內容。位於 harness 根目錄**之外**的工作區只走訪自己的
     目錄，因此 `$HOME` 中無關的 `AGENTS.md` 絕不會洩漏進
     prompt；
   - worktree 遮蔽規則：當 harness 根目錄是主儲存庫下的 `git worktree` 時，主儲存庫根目錄的 context 檔案會被跳過 ——
     否則祖先走訪會將同一邏輯儲存庫範圍套用兩次；
   - 延遲載入：進入 harness 根目錄*之下*目錄的 `read` 會為路徑上的目錄附加任何新發現的 `AGENTS.override.md`/`AGENTS.md`/
     `AGENTS.MD`（+ `AGENTS.local.md`），每個以 `<lazy_project_instructions
     path="…">` 包住，每個會話一次 —— monorepo 子樹會留在
     凍結的頭部之外，直到 model 實際進入它。
3. 每個會話的 `<workspace>` 尾端，僅在會話的 cwd **不是** harness 根目錄時附加：它會指出工作
   目錄（相對路徑從它解析）與 harness 根目錄，因此
   從根目錄之外的工作區，`docs/`、`components/` 與 `sdk/` 會以絕對路徑解析。上述凍結的頭部無論如何都保持無路徑 ——
   根目錄是每個會話的事實，對同一台機器上的每個會話都相同，因此 provider 快取前綴仍會對齊。

該工具是 `x-harness.hidden` —— 它絕不會出現在 LLM 工具集中；它是
基礎設施，僅核心與元件可觸及。

## Observation and logs

狀態：由 `observe` 與 `logfile` 元件**已實作**。

### Boundary

觀察匯流排，而非元件內部。這兩個元件都是建構於 SDK 之上的普通 NATS 公民；核心從不匯入它們。唯一的核心整合是選用的 nats-server HTTP 監控：當核心擁有匯流排時，它會配置第二個回送埠，並在伺服器上線後寫入 `var/nats-monitor-url`。

觀察是一項行政能力。匯流排擷取可能包含工具引數、模型輸出、核准，以及來自每個會話的資料。Niffler 目前的信任模型是單一受信任使用者/管理員；請勿將 observe 服務或擷取目錄暴露給不受信任的匯流排用戶端。它也無法被複製：環、探針與元件普查都是行程本地的，因此複本會將單一檢視拆分為數個，並正好放大那樣的暴露——基於這個理由，manifest 讓 `replicas` 保持未設定。

**不是稽核軌跡。** 這些元件都不是決策的持久記錄：`observe` 保留一個有界的記憶體內環，會隨元件一同消亡，`logfile` 是盡力而為（至多一次，預設為 `ev.log.>`），`console` 列印後即遺忘，而 `hooks` 不記錄任何內容。核准閘門唯一持久的產物是用戶端寫入的授權記錄（儲存種類 `approval`）以及核心寫入 `var/approval-sources/<digest>.nim` 的程式原始碼——不存在請求/裁決歷史。

### `observe`: bounded live inspection

`observe` 有一個原始的 `>` 訂閱。它保留原始 JSON 節點，包括未知的信封欄位與裸註冊承載。它的同類 `console` 會解碼每一則訊息：信封會呈現為 `call`/`result`/`error`/`event`，而裸承載（`reg.publish` / `reg.depart` 註冊）會呈現為 `event <subject>` 後接物件本身，而結果行會帶上它所回應的工具（縮短的信封 id；歸屬來自已呈現呼叫的 id→tool 對應——SDK 的回覆信封不帶工具名稱）。格式錯誤的 JSON 在為有效 UTF-8 時會保留為 `{raw, decodeError}`；任意位元組則改用無損的 `rawBase64`。過大的訊息會以有界的 base64 預覽表示，而不是讓單一訊息耗盡行程。

全域環同時受訊息數與近似線路位元組數限制——預設為 2 000 則訊息與約 16 MiB（`NIF_OBSERVE_RING`，夾限於 1..10000；`NIF_OBSERVE_RING_BYTES`，64 KiB..100 MiB），單一保留訊息上限為 64 KiB（`NIF_OBSERVE_ENTRY_BYTES`，1 KiB..1 MiB——較大者會以 base64 預覽保留）。每個目標探針有獨立的計數與位元組界限——至多 2 000 個項目與 2 MiB（`cap`，夾限於 1..2000；`NIF_OBSERVE_PROBE_BYTES`，64 KiB..16 MiB）——而探針數量也上限為 32（`NIF_OBSERVE_MAX_PROBES`，1..256），因此第 33 個 `observe_listen`/`observe_trace` 會失敗，直到移除其中一個。已停止的探針在 `observe_remove` 釋放其記憶體之前仍可查詢。

| 工具 | 用途 |
|---|---|
| `observe_subjects` | 當核心可達時列出權威的元件/服務檢視（`session-<id>` 元件對應至 `svc.session.<id>.call`）、固定的已知事件集（`reg.publish`、`reg.depart`、`ev.sys.drain`、`ev.catalog.updated`、`ev.llm.token`、`ev.session.>`、三個 `ev.approval.*` 主體、`svc.approval.>.request`、`ev.log.>`、`ev.models.updated`、`llm.cancel.>`），以及最常被觀察到的具體主體（前 100 名，排除 `_INBOX.*`）；核心檢視是盡力而為的 250 ms `catalog` 請求，而 `*Truncated`/`dropped*` 計數器會說明答案何時不完整 |
| `observe_listen` | 為權杖正確的 NATS 模式（`*` 與結尾 `>`）加上選用 regex 啟動有界擷取；`cap` 預設為 500 並夾限於 1..2000，而傳回的 `probeId` 為 `pr-<id>`（`observe_trace` 亦同） |
| `observe_trace` | 擷取對單一元件的呼叫，並依信封 id 關聯結果/錯誤 inbox 回覆——它監看 `svc.<component>.call` 與具範圍的 `svc.<component>.<id>.call` 形式，`toolRegex` 依工具名稱篩選，`cap` 預設為 500（最大 2000），而每個關聯的回覆會帶有來自單調時鐘的 `elapsedMs` |
| `observe_probes` | 檢視探針狀態、保留位元組、上限與待處理追蹤 |
| `observe_stop` | 凍結探針，同時保留其項目 |
| `observe_remove` | 刪除探針並釋放其記憶體 |
| `observe_events` | 查詢探針或全域環，最新優先，附時間/種類/元件/主體/regex 篩選；`kind` 為 `call|result|event|error`，`component` 符合 `svc.<component>.*`、`ev.log.<component>` 或信封自身的 `component` 欄位，`subject` 為確切的具體主體，而 `limit` 夾限於 1..500 |
| `observe_logs` | 查詢記憶體中最近的 `ev.log.*` 事件——僅限環，若需持久歷史請使用 `logfile_search`；項目帶有 `component`、`level`、`msg`，以及發出者的 `at` 作為 `emittedAt`，並在存在時帶有 `ctx`，而 `limit` 夾限於 1..500 |
| `observe_dump` | 經核准閘門的單一探針匯出，位於 `NIF_OBSERVE_CAPTURE_DIR` 之下（檔案為 `<captureDir>/<probeId>.jsonl`，每個擷取項目一個 JSON 物件，位於以僅限使用者建立的目錄中——0700，檔案 0600——符號連結目標會被拒絕，較舊的擷取會依最舊優先修剪至位元組配額與 256 檔案上限；當即使修剪也無法容納傾印時，工具會以 `capture directory quota is exhausted` 失敗）；不接受任意輸出路徑 |
| `observe_monitor` | 讀取 nats-server 連線/訂閱計數與訂閱最多的模式；經核准閘門——它借用操作者的監控端點 |
| `observe_send` | 將事件發佈至具體的 `ev.*` 或 `llm.cancel.*` 主體；經核准閘門 |
| `observe_request` | 對具體的 `svc.*.call` 進行診斷請求/回覆；經核准閘門。請求等待夾限於 100–30000 ms（`timeoutMs`），而工具呼叫本身帶有 `x-harness.timeoutMs: 35000` |

`observe_send` 無法傳送 call/result/error 信封或註冊。`observe_send`、`observe_request`、`observe_monitor` 以及會變更檔案系統的 `observe_dump` 帶有 `x-harness.approval: always`，因此 LLM 路徑必須通過核心的人工閘門。直接與 `svc.observe.call` 對話的用戶端已是受信任的匯流排同儕，並繞過核心政策，正如它可以直接呼叫任何其他服務主體一樣。產生的擷取會依最舊優先修剪至位元組配額與 256 檔案上限。

追蹤請求會在 60 秒後從待處理關聯表過期。探針主體、標籤與正規表示式有固定的輸入限制；過大的探針項目會被丟棄並計數，而不是保留在位元組預算之外。工具回應會在線路約 64 KiB 內嵌結果慣例之前停止，並回報 `truncated`（或大型診斷回覆的值位元組中繼資料），而不是傳回無界資料。

### `logfile`: rotating JSONL persistence

`logfile` 是盡力而為的行程本地持久化，不是稽核日誌。核心 NATS 為至多一次：在啟動前或重新啟動期間發出的記錄會遺失。保證重播需要明確的 JetStream 設計。

預設輸入為 `ev.log.>`。每個符合 `[a-z0-9-]{1,64}` 的元件名稱一個檔案，位於 `NIF_LOGFILE_DIR` 之下（預設為 `$NIF_ROOT/var/logs`；絕對值會如實使用，相對值會對照 harness 根目錄解析）：

```text
var/logs/bash.jsonl
var/logs/bash.jsonl.1
...
```

`NIF_LOGFILE_SUBJECTS` 可以選取其他主體。非日誌流量，包括全匯流排 `>`，會進入單一 `bus.jsonl`；因此動態 inbox 主體不會產生無界的檔案描述元或檔名。元件日誌檔的數量有上限，而過量/偽造的元件主體也會退回 `bus.jsonl`。多個已設定的模式會被視為一個本地篩選的聯集，因此重疊的模式會將每個相符的發佈恰好持久化一次。清單會在開機時驗證：格式錯誤或超過 512 位元組的模式、超過 64 個唯一模式，或空結果，都會使元件以非零值結束。使用多個模式時，tap 為 `>`，比對在本機進行；單一模式則以其本身訂閱。

每一行記錄 sink 時間與原始線路資料：

```json
{"receivedAt": 1780000000.25, "subject": "ev.log.bash", "message": {"v": 1, "id": "...", "kind": "event", "payload": {"level": "info", "msg": "..."}}}
```

格式錯誤的 UTF-8 輸入使用無損的 `rawBase64`；文字性格式錯誤的輸入使用 `raw` 與 `decodeError`。sink 會開啟、附加、沖刷並關閉每一筆記錄。輪替會在重新命名已關閉檔案之前比較 `current size + record size`，因此精確邊界的寫入不會留下過期的檔案控制代碼。大於已設定檔案大小的單一記錄會保留為作用中檔案，並在下一筆記錄之前輪替。`NIF_LOGFILE_KEEP=0` 不保留任何輪替世代。輪替世代命名為 `<file>.1` … `<file>.<KEEP>`，而每次開機都會刪除編號高於目前 `NIF_LOGFILE_KEEP` 的任何世代——調降此旋鈕會在下次啟動時銷毀歷史。開機時磁碟上已有的 `.jsonl` 檔案也會計入 `NIF_LOGFILE_MAX_FILES`。

`logfile_search` 只從保留的檔案讀取有界的尾端，依 `receivedAt` 最新優先排序相符記錄，並回報 `truncated`、`scannedBytes`、格式錯誤行數與讀取錯誤。結果也有編碼後的回應位元組預算。結構化日誌記錄會暴露 `component`、`level`、`msg`、`ctx` 與選用的發出者時間；原始匯流排記錄會暴露保留的訊息。搜尋從不信任發出者提供的時間戳作為 `since`/`until` 視窗。目錄列舉受 `NIF_LOGFILE_DIRECTORY_ENTRIES` 限制，並在存在更多檔案時回報 `directoryTruncated`；搜尋仍會檢查有界的子集。

兩個讀取工具都是 `onDemand`，且不宣告任何 `x-harness.effect`，因此 fabric 批次主機會將即使是讀取也排程為寫入。`logfile_search` 接受 `{component?, level? (debug|info|warn|error), regex? (≤1024 bytes), since?, until? (epoch seconds, `since ≤ until`), limit? (default 100, cap 500)}`；無效引數會以 *成功* 結果內的 `{"error": …}` 傳回，而不是以錯誤信封傳回，且在 schema 上沒有 `timeoutMs` 時，呼叫會依核心的 120 秒預設期限執行。

`logfile_paths` 回報最多 500 個保留檔案，以及 `writeErrors`、`lastError`、`lastErrorAt`、`maxBytes`、`keep`、`subjects` 與元件檔案計數。檔案系統失敗也會輸出至 stderr。**日誌目錄**在平台允許時以僅限使用者建立（0700，檔案 0600），而日誌路徑上的作用中符號連結會被拒絕。

### SDK APIs

三個 SDK 都暴露相同的觀察/日誌與原始信封 API：

```nim
type TapHandler* = proc(c: Component, subject: string, data: string)
proc tap*(c: Component, pattern: string, handler: TapHandler): Component
proc log*(c: Component, level, msg: string, ctx: JsonNode = nil)
proc publishEnvelope*(c: Component, subject: string, env: Envelope)
proc requestEnvelope*(c: Component, subject: string, env: Envelope,
                      timeoutMs: int = 5000): Envelope
```

```go
func (c *Component) Tap(pattern string, h TapHandler) *Component
func (c *Component) Log(level, msg string, ctx any) error
func (c *Component) PublishEnvelope(subject string, env Envelope) error
func (c *Component) RequestEnvelope(subject string, env Envelope, timeout time.Duration) (Envelope, error)
```

```ts
comp.tap(pattern, handler)
comp.log(level, msg, ctx?)
comp.publishEnvelope(subject, envelope)
await comp.requestEnvelope(subject, envelope, timeoutMs?)
```

每個 SDK 都讓 NATS 執行主體比對，並只分派綁定至傳遞該訊息的訂閱的處理常式。這避免了先前的交叉乘積，即一次呼叫可能透過 call、event 與 tap 路徑多次傳遞。Nim 保持無回呼且無執行緒；Go 使用其現有的互斥鎖，而 TypeScript 使用其 promise 鏈。關機時，Go 會先排空訂閱（至其有界的關閉寬限期），然後停止每個元件的傳遞迴圈並等待每個仍在執行的處理常式完成，以保留欠給呼叫方的回覆——已接受但從未開始的呼叫會被拒絕，而不是被靜默丟棄；而 TypeScript 會等待已排入佇列的處理常式，且不會使明確關閉自身元件的處理常式死鎖。

#### Re-attaching after a bus outage
NATS 用戶端會透明地重連至相同 URL，但匯流排在其重連預算之後仍不可達——或 harness 在新連接埠上重啟——過去會讓元件**存活卻失聰**：訂閱不再傳遞，未送出 `reg.depart`，目錄仍公告著無人能觸及的工具，恢復只能靠殺掉行程。Nim、Go 與 TypeScript SDK 現在會監視連線健康（每 2 秒一次 flush 探測；TypeScript 使用週期性 `flush()`），一旦連線不健康持續 `NIF_RECONNECT_GRACE_S`（預設 180 秒，刻意高於用戶端自身的耐心），便**重新接入**：重新解析匯流排 URL（`NIF_NATS_URL` → `$NIF_ROOT/var/nats-url`，絕不猜測眾所周知的連接埠）、在訂閱前用 core 公告的 root 驗證每個候選、重新撥號（Nim 與 TypeScript 採指數退避；Go 在候選被拒絕時會在其健康 tick 上繼續重試探索）、重建每個訂閱（call、event 與 tap）並重新發佈 `reg.publish`——無需重啟行程。匯流排已消失的元件會以「無處可去」明確失敗，而不會遷移到回應眾所周知連接埠的任何 harness 上。

延遲公告的元件（Go SDK 的 `DeferAnnounce`，例如 `mcp-bridge`）必須在全新連線上重新發佈自己的契約，因為它可能在不健康期間已經漂移；以 `onReattached`（Go 為 `OnReattached`，TypeScript 為 `onReattached`）註冊它。一般元件無需鉤子——重新接入已重新公告它們凍結的契約。

```nim
proc onReattached*(c: Component, handler: ReattachedHandler): Component
```

```go
func (c *Component) OnReattached(h func(*Component)) *Component
```

```ts
onReattached(handler: (c: Component) => void | Promise<void>): this
```

前述的重新接入只有在寬限期過後才會觸發。若 Go 用戶端必須在*任何*已恢復的連線上協調持久狀態——包括短暫的 NATS 重連（例如重新掃描 activity feed）——請註冊 `OnReconnected`：它會在元件鎖之外執行，初始 `Connect` 不會呼叫它，且重複的恢復提示無害。

```go
func (c *Component) OnReconnected(h func(*Component)) *Component
```

#### Idle work (`onIdle`)

三個 SDK 都暴露相同的 *閒置接縫*——一個用於沒有請求能承載之工作的回呼（收割背景子行程、健康探針、快取重新整理）。`components/processes` 用它來在無人輪詢的情況下察覺背景子行程的結束，這正是使其結束通知成為可能的原因。

```nim
proc onIdle*(c: Component, intervalMs: int, handler: IdleHandler): Component
```

```go
func (c *Component) OnIdle(interval time.Duration, handler func(*Component)) *Component
```

```ts
comp.onIdle(intervalMs, handler)
```

API 是對映的；*執行模型* 是各執行時自身的，因此契約依 SDK 分別陳述：

| SDK | 執行於 | 互斥 |
|---|---|---|
| Nim | pump 迴圈，在每次傳遞之間 | 絕不在處理常式執行時——該迴圈是序列化的 |
| Go | 其自身的 ticker goroutine | 取得序列處理常式鎖；`ToolConcurrent` 處理常式只持有讀取鎖，因此它可能與那些重疊 |
| TS | promise 鏈，如同每個處理常式 | 絕不與另一個處理常式交錯 |

三者共通：在 connect/run 之前註冊，每個元件一個處理常式（第二次註冊會取代第一個），間隔下限為 10ms，計時器隨連線啟動並在關閉時停止，而恐慌的閒置處理常式會被記錄，絕不致命。當你只需要「每 N 秒」時，優先使用它而非元件執行緒。

Nim 的任意信封請求輔助程式在等待時會泵送原始 tap 訂閱並重入地服務排隊的呼叫（受 `maxReentrantDepth` 限制，且在 `withExclusive` 內被抑制），因此處理常式在同一執行緒上堆疊，而非保持非巢狀。觀察者可以在 `observe_request` 期間為目標請求與回覆加上時間戳。追蹤持續時間與過期使用單調時鐘；顯示的 `at` 值仍為牆鐘 epoch 秒。

結構化日誌會以 `{component, level, msg, ctx?, at}` 在確切主體 `ev.log.<component>` 上發佈事件。等級為 `debug`、`info`、`warn` 與 `error`。`NIF_LOG_LEVEL` 預設為 `info`，並在每個 SDK 中於發佈前抑制較低等級。無效的發出等級會失敗；無效的閾值會退回 `info`。

核心的 `--log=<level>` 旗標（`debug`、`info`、`warn`、`error`）為核心及其產生的所有元件設定 `NIF_LOG_LEVEL`，子程序繼承核心的環境。因此，`niffler --log=debug` 會啟用解釋一輪耗時的逐呼叫計時行：`llm` 元件的 `chat timing pre/setup/post/total`、核心的 `dispatch <tool> wait=` 與 runner 的 `session: llm call dur=`。`llm` 行寫入 `var/logs/llm.jsonl`；dispatch 計時寫入執行分派的程序的 `.log`，session 計時寫入 `var/logs/session-<id>.log`（參見 `bench/README.md` 的「Model-call overhead」）。

### Monitoring

當核心生成 nats-server 時，它使用不同的回送用戶端與 HTTP 埠，然後寫入（二進位檔始終是來自 `components/nats` 的已建置元件 `var/bin/nats-server` —— 沒有 PATH 後備；缺失時會明確要求執行 `make build`）：

```text
var/nats-url
var/nats-monitor-url
```

監控探索檔案只在用戶端連線成功後寫入。NATS 自行配置埠：核心傳遞 `--ports_file_dir <tmp>`，並從它寫入的 `*.ports` 檔案讀回用戶端與監控埠（有界的 4 秒等待），因此並行的 harness 無法贏得綁定-關閉-啟動的競爭。核心在 home 埠空閒時傳遞它，並在啟動隔離匯流排時傳遞 `-1`（隨機埠）。重複使用或遠端的匯流排沒有可探索的 HTTP 端點；請明確設定 `NIF_OBSERVE_MONITOR_URL`。`NIF_NATS_SPAWN=1` 會強制在隨機埠上使用隔離的核心擁有匯流排（主要用於測試與診斷）——絕不是 4222；環境中明確的 `NIF_NATS_URL` 優先。

一個請求承載整個對話，因此隨附的匯流排以 `max_payload: 8388608` 啟動（8 MiB——約 2M 權杖的 JSON；超過此值 nats-server 只會警告）：隨附的 `var/bin/nats-server` 將它作為額外旗標。當核心附加至非它生成的匯流排時，它會讀取伺服器的真實上限，並在開機時於低於 8 MiB 時警告——這樣的匯流排會在發佈時拒絕大型回覆，而呼叫者會等待完其完整逾時，這看起來像元件懸置而非匯流排限制。

`observe_monitor` 為每個請求使用全新的 HTTP 用戶端讀取 `/subsz` 與 `/connz`。它會回報訂閱詳細資料是否被截斷；`mostSubscribed` 意指訂閱者密度，而非訊息輸送量。

所有 `NIF_OBSERVE_*`、`NIF_LOGFILE_*` 與 `NIF_LOG_LEVEL` 變數都列於上方的總表 [Environment variables](#environment-variables) 中。

所有界限都會在啟動時驗證；無效設定會以非零值結束，而不是默默替換為預設值。

### Verification

`tests/t_observe.nim` 涵蓋恰好一次的 tap、萬用字元邊界、註冊擷取、上限/位元組逐出、診斷請求期間的單調追蹤關聯、格式錯誤呼叫回覆、逾時行為、內嵌 NUL 與無效 UTF-8 原始資料、回應界限、核准中繼資料、配額修剪的安全傾印、監控探索與無效設定。

`tests/t_logfile.nim` 涵蓋 SDK 日誌篩選、最新優先查詢、時間/regex 篩選、編碼回應與實際磁碟讀取界限、恰好一次的重疊主體模式、已關閉檔案輪替、零保留、內嵌 NUL 全匯流排保留、有界路徑列表、sink 健康與無效設定。兩個測試都使用隔離的暫存輸出目錄，並且是 `make test` 的一部分。

## Fabric and subagents

`fabric` 元件加入了可程式化的工具呼叫：模型撰寫一支 Nim 程式，由程式本身驅動 Niffler 工具，而只有程式的 `finish()` 值會進入會話。`agent` 元件則把會話變成子代理。完整設計與威脅模型：
[research/FABRIC.md](research/FABRIC.md)（形塑此設計的外部審查：
[research/FABRIC_FEEDBACK.md](research/FABRIC_FEEDBACK.md)）。含提示措辭與實作範例的使用者指南：
[FABRIC_GUIDE.md](FABRIC_GUIDE.md)。

| Tool | What it does |
|---|---|
| `fabric {code | name, tools?, strings?, timeoutMs?, maxCalls?}` | 執行一支由 LLM 撰寫的 Nim 程式：`var/bin/fabric-exec` 會將它編譯成一個私有行程（沒有內嵌 VM；相同的程式會快取於 `var/fabric-cache`，自我上限為 64 筆 / 128 MB，淘汰最久未存放者）。`code` 是內嵌的程式原始碼；`name` 則改為執行來自模型策劃的 `fabricprog` 函式庫中的已存放程式。搭配 `tools` 時，選定的 schema 會被固定，並產生經編譯期檢查的 `tools.<name>(...)` 包裝函式；允許清單中的 `callTool` 仍為後備方案。只有 `finish(value)` 會進入會話。已核准的原生程式碼屬於 bash 等級的信任，而非沙箱。預算：`maxCalls` 預設為 200（上限 1000），`timeoutMs` 預設為 240 秒（硬上限 300 秒，亦會被夾限至呼叫端剩餘的會話期限）；每個巢狀呼叫都繼承該次執行的剩餘時間，而過大的 `finish()` 值會溢出至 `var/fabric-artifacts/<run>.json`（[FABRIC_GUIDE.md](FABRIC_GUIDE.md)，「Budgets and limits」）。 |
| `fabric_help {topic?}` | 從元件內部讀取 Fabric 客體參考與實作範例原始碼；空的 `topic` 會回傳參考加上範例索引，指定 topic 則回傳該程式。僅供探索：當你即將撰寫程式時，透過 `discover` + `invoke` 觸及它，如此你永遠不必自行定位元件檔案。 |
| `agent_run {task, session?, close?, fork?, model?, modelTier?, thinking?, tools?, maxRounds?, maxCalls?, maxTokens?, timeoutMs?}` | 在子代理會話中執行一項任務並回傳其最終回覆。沒有 `session` 時，它會啟動一個**全新的**子項（自有 runner、自有迴圈）：其 `model`/`modelTier`/`thinking`/`tools`/預算來自此次呼叫，並在其第一個回合凍結，正如延續會話的設定一樣。有 `session`（先前回傳的 `sessionId`）時，它會給該**既有子項另一個回合**——其會話、模型、思考、工具與預算都在其第一個回合凍結，因此呼叫端的 model/thinking/tools/budget 引數會被忽略，而結果會回報子項的 `effective` 控制項；該子項必須屬於此會話、不得已關閉，且不得處於回合進行中（那會以 `code: "busy"` 拒絕——請改用 `agent_spawn` 排入佇列）。全新執行可選的逐工作預算：`maxRounds`（每回合的工具輪數，1–`NIF_MAX_TURN_ROUNDS`）、`maxCalls`（工具分派總數，1-500）、`maxTokens`（累計 token）——耗盡會以預算耗盡失敗結束該回合。`model` 是精確的 id，而 `modelTier`（`weak`/`medium`/`strong`）會透過 `NIF_AGENT_MODEL_*` 解析，並被夾限至父項的層級——兩者互斥。`close: true` 會在此回合後退場該子項（不會刪除任何東西；之後的延續會拒絕）。 |
| `agent_spawn {task, session?, close?, fork?, model?, modelTier?, thinking?, tools?, maxRounds?, maxCalls?, maxTokens?, timeoutMs?}` | 在背景啟動同類任務；立即回傳 `{jobId, sessionId}`。沒有 `session` 時，它會啟動一個全新子項；有 `session` 時，它會為既有子項**排入**另一個回合（與 `agent_run` 相同的凍結控制項規則，但處於回合進行中的子項無妨——該回合會接著執行；只有血緣上的父項可以延續）。`close: true` 會在排入佇列／背景的回合結束後退場該子項。`timeoutMs` 是工作預算：一旦超過，該工作會在其下次被觀察時被取消（agent_stop 語意）。 |
| `agent_status {jobId}` | 非阻塞的持久工作查詢（running/done/failed/stopped + 回覆或錯誤）。 |
| `agent_wait {jobId, timeoutMs?}` | 阻塞直到背景工作進入終態；較晚的等待會讀取持久記錄。 |
| `agent_stop {jobId}` | 真正取消執行中的工作：子項的 LLM 請求會被中止，其回合會迅速結束，而進行中的 bash 命令會被終止（整個行程樹）。終態記錄會標示「stopped」。 |
| `agent_steer {session_id, message}` | 將訊息注入執行中背景工作的回合（在 LLM 輪次之間汲取）。 |
| `agent_ask {session, question, timeoutMs?}` | 向子項提問並取得其回答。閒置的子項會直接回答——這是一般的延續（`timeoutMs` 界定等待，預設 300 秒）——而處於**回合進行中**的子項無法開始第二個回合，因此問題會以父項郵件排入佇列，並隨其下一個延續送達（結果會標示 `queued: true`、`deliveredVia: "next-turn"`）。與 `agent_run` 相同的血緣授權適用：未知、外來與已關閉的子項會拒絕。受核准閘控。 |
| `agent_list {scope?}` | 呼叫端的子代理名冊，衍生自持久血緣：每個子項一列，含其 `sessionId`、`jobId`、`task`，以及以駐留狀態為基礎的 `status`——`running`（正在工作）、`idle`（回合之間駐留）、`ready`（僅儲存；**可續行，尚未完成**）。`scope: "descendants"` 會走訪你下方的整棵樹，而預設的 `children` 是深度 1 的視圖；一旦 `NIF_AGENT_MAX_DEPTH` 提高到 1 以上，真正的巢狀就會存在。子項結束時你會被告知，所以這是用來定位，而非輪詢。 |
| `agent_notices {session?, peek?}` | 汲取此會話待處理的子代理**結束通知**——每個已完成、已停止或失敗的背景子項一筆。通知會自動送達（見下文）；這是用於在會話閒置時送達的通知，而 `peek` 只查看不消耗。 |

### Settlement notices

進入終態的背景子項會告知其**父會話**，而不只是 UI（`ev.agent.done` 僅供觀察）。該通知是一筆持久的 `agentnotice` 記錄，在任何送達嘗試之前寫入，且它是*指標*，而非回覆本身：

- 當父項的回合正在執行時，通知會立即被折入（steer 通道）為一則結構化標記的使用者訊息；would-stop 點也會汲取通知，因此回合無法在最後一步期間完成的子項之上收束（`NIF_AGENT_NOTICE_HOLD=0` 只停用該保留）；
- 否則父項會被**喚醒**：agent 元件會啟動一個回合，其唯一工作就是折入待處理的通知，因此結束無須人類詢問即可見。喚醒受 `NIF_AGENT_WAKES` 界定（預設 3 個連續喚醒回合；人類的下一則訊息會重設預算，`0` 停用喚醒）。被拒絕的喚醒不持久化任何東西，而父項的下一個回合會在回合開頭汲取每一筆待處理通知（pull 通道）——因此模型永遠不必輪詢；
- 無論哪種方式，通知都帶有具界的 `summary`、`replyBytes`（未截斷的長度）與 `fullReplyIn: "agent_status"`，因為完整回覆已持久於 `agentjob` 記錄中，只差一次呼叫。

通知是盡力而為：無法觸及的儲存或 agent 元件只會損失一則通知，絕不會損失一個回合。

### Continuation (sessions with memory)

兩個驅動程式都接受 `session`：先前回傳的 `sessionId` 會給該子項另一個回合，而非鑄造一個全新的。子項會保留其會話——只傳送新任務。授權是持久血緣關係（`sessionmeta.parent`），因此只有子項自己的父會話可以延續它，而每個失敗都會明確拒絕：未知會話、根會話、外來子項、已關閉子項與無法觸及的儲存都會回傳不同的錯誤，而非默默啟動一個全新子項。

兩個驅動程式恰好在其承諾不同之處有所差異：

- `agent_run {session}` 承諾**現在**就有結果，因此處於回合進行中的子項會被拒絕（`code: "busy"`，並指名 `agent_spawn`/`agent_wait`/`agent_status`）；
- `agent_spawn {session}` 承諾工作**會發生**，因此它會排入佇列——子項的 runner 會序列化回合，並接著執行排入佇列的那個。

延續是僅附加的歷史：後續任務會持久化為下一則使用者訊息（無前言、無系統提示），因此子項的快取前綴得以存續。每個回合都會推進子項的啟用帳冊（`sessionmeta.activations`，含 `firstActivationAt`），而背景延續會在其 `agentjob` 記錄上蓋上 `continued`/`activation`。`close: true` 會在回合後退場子項（`sessionmeta.closed`）——記錄與逐字稿存續；只有進一步的延續會拒絕。

### Delegation depth

`NIF_AGENT_MAX_DEPTH`（預設 **1**）界定委派可巢狀的深度，於分派時走訪 `sessionmeta.parent` 連結來評估。`0` 完全禁止委派。生成工具在上限處仍保持可見：被拒絕的啟動會回傳一個指名該限制與呼叫端深度的錯誤，因此模型得以得知原因。將其提高到 1 以上是刻意的行為——子項的同步 `agent_run` 會由 agent 元件以可重入方式服務（見 WIRE.md「Delegation depth」），而來自子項的 `agent_spawn` 完全不需要可重入性（背景工作從不持有幫浦）。

### Fork (a child that has read the discussion)

`fork: true | {"lastK": n} | {"maxChars": n}`——僅在**全新生成**時（fork 是誕生，不是延續；`fork` + `session` 會被拒絕）——在其第一個請求之前，以本會話的**已完成回合**播種子項的訊息日誌，因此子項是*讀過*討論，而非被告知討論。結果與 `session_info` 會帶有出處（`{source, uptoId, copied}`）。

- **切點是平衡的且從 0 起連續**：它只落在已完成回合的邊界上——絕不在工具輪次中途——而種子是能以有效供應者訊息清單重放的最長逐字稿前綴（每個 `tool_calls` 都有其工具記錄應答，沒有孤立的工具記錄）。尾端進行中的回合會被排除；崩潰在歷史中途留下的懸置會在此截斷 fork（失敗關閉勝過複製不平衡的前綴）。
- **預算在回合邊界切分**，而捨棄一切的選擇會失敗關閉——一個空的子項會看似成功卻是錯的。
- **不會複製的內容**：逐訊息的 `usage` 計量（子項的記帳是它自己的）、`summary`/`error` 角色記錄（summary 是對原始複製之記錄的衍生；error 記錄是父項的稽核）、工具集快照（`<session>:tools`），以及標頭的控制欄位——fork 是誕生：呼叫端的 `tools`/`maxRounds`/… 引數會從此次呼叫凍結子項的控制項，絕非父項的。
- **冷啟動**：子項的第一個請求會以未快取方式重放繼承的歷史；從第二個回合起才暖。那是*判斷*繼承的代價，且只有在序言否則必須敘述脈絡時才是正確的取捨。不需要判斷的大量傳輸，正是 `fabric` 的用途。

### Fabric (programmable tool calling)

- **治理，而非沙箱**：客體處於 bash 的信任等級——人類核准該程式一次（`x-harness.approval: always`）。每個巢狀呼叫都會穿越會話巢狀呼叫代理（`svc.session.<id>.tool`），重新進入單一分派閘門（核准、完整 schema 驗證、期限）。執行器子項不持有 NATS 連線、不持有憑證，也不繼承 `NIF_*` 環境：它只看得到 `PATH`、一個臨時 `HOME`/`TMPDIR` 與快取路徑。
- **核准清單**：程式核准會顯示來源摘要、`var/approval-sources/<digest>.nim` 下的完整程式（模式 0600）、選定的工具，以及宣告的預算。持久化的自動核准以 `fabric:<digest>` 為鍵——核准一支程式絕不會涵蓋另一支不同的程式。
- **防護**：代理會拒絕隱藏工具與內部／遞迴介面（`fabric`、`agent`、`chat`、`session`、`invoke`、`session_prepare`）；逐回合租約會使過期請求失效；在具型別模式中，每個呼叫都會對照固定的元件指紋檢查，因此執行中途被替換的元件會以 `catalog-changed` 失敗，而非呼叫一個已漂移的工具；`maxCalls` 界定呼叫數；
  `x-harness.noSpawn` 會在分派時拒絕來自子代理的子代理生成。
- **感知效應的批次處理**：`batch()` 在匯流排上同時最多保留 4 個呼叫。每個工具依 `x-harness.effect` 分類（任何未宣告者都算作寫入）；讀取可以一起填滿上限，寫入則是全域互斥，而非逐目標。
- **脈絡經濟**：中間結果永不進入會話；過大的 `finish()` 值會溢出至 `var/fabric-artifacts/<run>.json`（模式 0600），而工具結果會指向該路徑。
- **客體 API**：`import fabricguest` 提供結構化的 `call(tool, JsonNode) ->
  JsonNode`、`batch`、`finish(JsonNode)`、`log`/`logg`、`stringArg`/`inputs`（加上舊式的 `callTool`/`j*` 字串輔助函式）。`fabricmeta.nim` 會把固定的執行時 schema 轉成輸入具型別的包裝函式；除非工具宣告了純量 `outputSchema`，否則結果為 `JsonNode`。`fabric_help` 工具會從元件內部回傳參考與範例原始碼，無須定位檔案。實作範例：`components/fabric/examples/`。
- **何時用什麼**：逐步判斷的工作用直接迴圈；機械式、已知形狀的編排用 `fabric`；需要自有脈絡的探索性子任務用 `agent_run`；混合程式可以呼叫 `agent_run`。

## Expert advisory peer (`expert`)

`expert` 元件是一個非互動式的諮詢同儕（設計：
[research/EXPERT.md](research/EXPERT.md)——§2 知識前綴、§4 排程、
§5 判斷契約、§6 回合界線建議、§8 成本與可觀察性）。它會並行跟隨一個或多個工作
會話——以 `expert_follow {session_id}` 明確武裝
（受核准閘控、預設關閉，且隨需啟用：以 `discover` +
`invoke` 武裝它，或從 shell 以 `./var/bin/cli call expert_follow
'{"session_id": "conv-…"}'`），或在啟用下文可選加入的自動跟隨後對符合條件的根會話自動武裝；否則該元件是惰性的——觀察
每個被跟隨會話的
`ev.session.<id>.*` 事件（toolcall 開始／完成——判斷觸發器——回合
開始／完成、助理文字、token 差異的推理尾端，以及視窗 80 % 處的
脈絡壓力觸發）進入一個具界的逐會話記憶體內當前回合框架，該框架在回合完成時清除，因此任何證據永遠不會
跨越回合，並詢問一個 LLM 評判者（一個無狀態的隱藏 `chat` 呼叫：固定的
快取穩定知識前綴——依 `llm.llm_resolve` 調整至評判者視窗的 80 % 減去 8 000 token 保留量，用於觀察與裁決，
並逐跟隨快取——加上一個短暫的觀察，無工具）該
證據是否值得一則 steer。只有指名現行、
非隱藏工具的高信心 steer 會被送達，且僅在閘門成立時：該 steer 帶有
非空的 `tools` 清單與在 `MaxMessage` 上限內的非空訊息，每個
名稱都會被正規化（去除反引號、`component.tool` 縮減為工具）、
必須對該會話可見、必須出現在訊息文字中，且其中至少
一個必須是工作者在此回合尚未使用的工具——一則只指名
框架中已有工具的 steer 會被讀作沉默，而非工具
的改變。送達是透過回合界線的
`svc.session.<id>.advise` 請求／回覆介面：runner 僅在該確切回合仍在執行時
接受建議——遲到的建議會被拒絕
（`stale-turn`/`no-active-turn`，加上 `wrong-session`、`empty` 與 `duplicate`
用於對上一則建議的精確重複，以及 `advisory-limit` 一旦該回合已有
一則），永不排入下一個回合。被接受的
建議會折入為一則標記的使用者訊息（`[Niffler advisor: expert] ...`）、
持久化，並在 `ev.session.<id>.advice` 上公告。評判通道本身保持
全域：一次判斷在途、共享冷卻、逐會話最新狀態合併。每個被解析的判斷——包含沉默——都會以
`ev.log.expert` 行發布（動作、原因、訊息），這是操作者回答
「它為何沉默？」的方式。已發布的數字：每回合最多 2 次判斷
（`MaxJudgmentsPerTurn`），彼此至少間隔 8 秒（`EvalCooldownMs`）；
框架保留 8 筆近期工具活動（`MaxActivities`）、每個欄位截斷於
400 字元（`MaxField`）、保留 2 000 字元的推理尾端（`MaxReasoningTail`）
並將建議訊息上限設為 1 200 字元（`MaxMessage`）。評判呼叫
本身上限為 1 536 個輸出 token（`JudgeMaxOutputTokens`）、要求
`reasoning_effort: "low"`（`JudgeReasoningEffort`）並在 120 秒後逾時
（`ChatTimeoutMs`）——三者皆為編譯期常數，因此更改其一即意味著
編輯 `components/expert/main.nim` 並重建。token 上限是
盡力而為：閘道可能會忽略它。

| Tool | What it does |
|---|---|
| `expert_follow {session_id, model?, provider?}` | 跟隨一個會話（多目標：每個被跟隨的會話保留其自有框架、知識前綴、判斷預算與逐跟隨指標）；重新跟隨會重設其框架。判斷呼叫必須同時有 model 與 provider：來自參數，或來自 `expert.follow` 設定中的 `judgeModel` / `judgeProvider`。兩者缺一時跟隨被拒絕（`code: judge-unconfigured`）——評判者絕不回退到恰好處於作用中的供應者。明確跟隨會清除先前的人類退出選擇。受核准閘控。 |
| `expert_unfollow {session_id?}` | 有 `session_id` 時：捨棄該跟隨。沒有時：捨棄所有跟隨並丟棄其框架。 |
| `expert_reload` | 從現行目錄重建每個被跟隨會話的知識前綴（新的快取世代）。 |
| `expert_status {session_id?}` | 有 `session_id` 時：該跟隨的框架、知識版本、有效評判者（`model`/`provider`）及其逐跟隨覆寫（`overrideModel`/`overrideProvider`）、逐會話計數器（judgments、silences、steers、accepted、rejected、staleDrops、errors）、前綴診斷（`liveTools`、`skills`、`prefixChars`、`prefixBudgetTokens`）與評判 token 總計（`tokens {prompt, cached, completion}`）。沒有時：被跟隨的目標加上生命期診斷（相同的計數器與 token 總計，生命期）。 |

**自動跟隨（`expert.follow`）。** 同儕可以自行武裝：宣告的
`expert.follow` 域（`expert_config`，`config_list`/`config_patch`）包含
`auto`（預設 `false`，也可用 `NIF_EXPERT_AUTO=1`）、`judgeModel` 與
`judgeProvider`（兩者都必須設定——沒有共用的預設評判者，因為 expert
可以同時跟隨使用不同模型的多個會話，而 harness 目前作用中的提供者是完全不同的後端）、
`minToolCalls`（預設 4）、`maxFollows`（預設 3）與 `skipPrefixes`
（預設 `bench-,test-`）。未設定評判者時開啟 `auto`（或在 `auto` 開啟時清除任一評判者
欄位）會被所有者以 `code: judge-unconfigured` 拒絕。啟用 `auto` 後，會話僅在符合
以下條件時被自動跟隨：是**根**會話（無 sessionmeta parent——略過子代理）、
已經投入工作（至少 `minToolCalls` 次工具呼叫且跨至少兩個回合）、
不符 `skipPrefixes`、未被人類 `expert_unfollow` 選擇退出（持久記錄，
儲存 kind `expert-optout`），且未超過 `maxFollows` 上限。
每次跟隨／取消跟隨／steer 都會發出 `ev.expert.follow` /
`ev.expert.unfollow` / `ev.expert.steer`（`{sessionId, auto, reason, …}`）。

該元件自己的配置是宣告的 `expert.follow` 域（`expert_config`；以
`config_list`/`config_patch`、`/config expert.follow` 或 `/expert config`
編輯）：`auto`、`judgeModel`、`judgeProvider`、`minToolCalls`、`maxFollows`
與 `skipPrefixes`，各自都有 `NIF_EXPERT_*` 環境變數後備
（`NIF_EXPERT_AUTO`、`NIF_EXPERT_JUDGE_MODEL`、`NIF_EXPERT_JUDGE_PROVIDER`、
`NIF_EXPERT_MIN_TOOL_CALLS`、`NIF_EXPERT_MAX_FOLLOWS`、
`NIF_EXPERT_SKIP_PREFIXES`）。`NIF_LOG_LEVEL` 只決定其自有的
`ev.log.expert` 行是否可見。

設計不變量：工作會話永不等待 expert
（盡力而為、冷卻、最新狀態合併）；沒有增長的 expert
逐字稿（每次判斷都是無狀態的），且元件本身不持久化任何東西——框架、前綴與計數器都活在行程中，因此重啟會丟棄
每個跟隨，而重新武裝是明確的；被接受
steer 的唯一存放產物是被跟隨會話中折入的訊息記錄）；失敗關閉
（任何解析／驗證／
傳輸錯誤都是沉默）；expert 永不採取行動——它只建議，而
受核准閘控的工作仍留在工作會話的人類閘門。

知識前綴持有該元件自己的判斷政策與上文所述的知識，接著是被觀察會話
自己的工具視圖：其凍結的直接曝露與工具允許清單（讀自
`core.prompt_preview`）加上它可 `discover` 的隨需工具。絕非全域 LLM
工具集——那會誇大一個較舊或受允許清單限制的會話實際能呼叫的內容。

## Advisory discovery (`jev`) and the Von launcher

`jev` 元件是一個可選加入的實驗性 spike（設計與誠實的極限：
[docs/research/JEV-SPIKE.md](research/JEV-SPIKE.md)）：一個小候選清單之上的
精簡、可替換的顧問，由本機決策模型支撐。它是三個隨需、讀取效應的工具：

- `jev_recommend {task, query, kind: "tools"|"skills"}` — 可用的一步路徑：
  從 `core.discover`（隨需提示）或 `skill_list` 取得全新候選清單，然後詢問
  後端哪一項合適。查詢必須狹窄且非空（1–24 個候選；過大的集合拒絕而非
  截斷，空清單或空建議是有效答案）。
- `jev_suggest {task, candidates}` — 給自帶 1–24 項候選清單的呼叫方；在
  一個請求中配對 `noul`（有任何能力有幫助嗎？）與 `choice`。
- `jev_decide {state, questions}` — 原始的 System One 類型化問題
  （`noul`/`choice`/`score`），有界 state，無副作用。

它們**僅供建議**。不載入 schema、不載入技能、不呼叫任何東西、不授予
任何權限，回報的是未經校準的實驗性訊號 — 絕不是策略，絕不是核准閘門。
派送與核准仍是唯一的執行路徑，因此行動前必須用 `discover` ＋ `invoke`（或
`skill_load`）確認答案。後端故障是失敗開放的結果：繼續用普通探索。端點
在構造上僅限本機（`NIF_JEV_URL` 必須是不重導向的回環 `/v1/systemone`
URL），因為決策輸入攜帶私有倉庫脈絡 — 絕不要在 `task` 中傳遞秘密或
檔案內容。

推薦的整合方式是 **fabric 程式**，而不是直接迴圈：候選清單和原始答案留在
guest 中，只有已驗證的結果進入會話。`components/fabric/examples/
advisory-ranking.nim` 是可執行的形態（顧問 → 驗證 → 同一程式內的詞法後備，
因此決策模型的缺失絕不決定探索是否發生）；
`fabric_help {topic: "advisory-ranking"}` 返回其原始碼。

**影子實驗。** 為了在不打擾任何人的情況下收集證據，`jev` 還會在背景
判斷每次回合開始（預設開啟；`NIF_JEV_SHADOW=0` 關閉）：一個觀測已安裝的
技能清單，一個觀測可發現的隨需工具，使用該回合的請求（上限 2,000 位元組），
以及 — 除非設定了 `NIF_JEV_SHADOW_TOOL_QUERY` — 由其最長單詞衍生的詞法
查詢。每個候選集上限 24；過大的集合記錄為 `no-candidates`，絕不截斷。
不向模型暴露任何內容，不觸碰任何轉錄，會話的凍結前綴不受影響（整個元件
唯一的提示快取效應是在明確呼叫這些工具時附加的 tool history）。結果落在
儲存 kind `jevshadow`（`<sessionId>:<turnId>:<kind>`，可與轉錄 join），
攜帶候選快照、原始答案、`elapsedMs`/`queueMs`、終止 `status`（`done`、
`error`、`no-candidates`、進行中的 `pending`、回合先關閉時的 `stale`）與
`turnClosed`；judge 作為獨立的 PDEATHSIG 子行程執行（12 秒硬限制，一次
一個，有界佇列），因此 NATS 泵保持回應。**後端缺席是原裝安裝的預設狀態，
而不是實驗資料**：刪除進行中的標記，一則 `ev.log.jev` 警告標記中斷，
後續判斷暫停 60 秒冷卻並靜默重試 — 因此後端一旦應答，影子會自動恢復。
記錄包含任務文字 — 按敏感資料處理。

**啟動後端。** [Von](https://github.com/wfzyx/von) 是獨立的 Python 執行時，
刻意置於 `make build` 之外：

```bash
make install-jev   # idempotent: uv venv var/jev-venv + von-sdk (~5.4 GB)
make von-up        # enable the supervised launcher (persisted spawn record)
make von-down      # disable again (stops it, deletes the record)
```

`make install-jev` 從不屬於 `make setup`（體積與選用性就是原因）。`von`
**不在 manifest 中** — 啟用是一條持久化的 `core.spawn` 記錄，與外掛完全一樣，
因此監督器像管理任何元件一樣管理啟動器（PDEATHSIG、重啟原則、drain），
原裝 harness 從不為該執行時付費。啟動器以內核清理的子項
（`setpriv --pdeathsig`，監督器自己的包裝）啟動 venv 二進位檔，收養已在
端點應答的 Von 而不是重複啟動，並在閒置接縫上重新檢查稍後的
`make install-jev`。用 `von_status` 詢問它在做什麼：`starting`（Von 正在
載入權重 — 首次 serve 會下載模型，CPU 試驗中約 115 秒，因此在依賴 `jev`
前先輪詢）、`serving`（端點應答）、`absent`（venv 二進位檔缺失）或 `failed`
（子項退出；有上限的退避）。狀態只是啟動器自身視角的聲明 — 真正的
探針是 `jev` 呼叫。因為啟動器是普通的 spawn 記錄，LLM 也可以在會話中
啟用它：`discover` ＋ `invoke spawn {name: "von", arguments…}` — 與每個
`spawn` 一樣受核准閘控。

## Recovery

`var/` 包含持久儲存與基準資料。`make clean` 僅刪除
`var/bin/`、`var/nimcache/` 和 `nimcache/`，絕不要整體刪除 `var/`；而一個拒絕啟動的 `store` 意味著另一個行程仍持有鎖
（`var/store.db.lock`），而非一個過期檔案：`make down`
或殺掉過期的 store，核心便會釋放它。如果 agent
（或某個 bug）弄壞了隨附元件——覆寫了 `var/bin` 中的二進位檔、
損毀了某個生成元件的記錄，或某個自行新增的元件在開機時崩潰——請以復原模式啟動 Niffler：

```bash
make recover        # stops anything running, then ./var/bin/niffler --recover
```

`--recover` 依序做三件事：

1. **從原始碼重建隨附的二進位檔**（`make build`，退回
   至 `nimble all`）——修復被覆寫／損毀的 `var/bin/*`。
2. **抹除儲存的元件記錄**——沒有殘留的持久化額外元件
   形狀可供還原。
3. 啟動所請求的設定檔（通常是完整的互動式 harness；
   `--recover --minimal` 選取最小設定檔）。**會話與
   訊息存續**——只有元件形狀被重設。

對於*原始碼*的損壞（有人編輯了 `components/`、`core/`、`sdk/`、
`manifest.yaml` 或 `Makefile`）：

```bash
# stop the harness first (close the UI, or Ctrl-C ./var/bin/niffler)
git restore components/ core/ sdk/ manifest.yaml Makefile   # or: git checkout -- .
make build
./var/bin/niffler                       # or just reopen the UI
```

## The store

`store` 就像其他任何元件一樣——一個位於匯流排上的文件儲存，具備
`put` / `put_many` / `get` / `list` / `search` / `del` 以及以 rev 為基礎的樂觀並行控制
（`put` 接受 `expectRev`，不符時以 `rev-conflict` 失敗）。`put_many`
在單一交易中寫入同一 kind 的一批文件（全有或全無，每個條目適用同樣的
`expectRev` 規則）——一個隱藏的引擎內部工具，讓批次複製（如 fork 的逐字稿）
每批只需一次往返，而不是每份文件一次。每個引擎還註冊了一個隱藏的 `selftest` 工具——一次真正的 put/get/rev/list/`del` 往返，`/doctor` 可以呼叫它。
`put`、`get` 和 `list` 是隨選工具；`del` 是隱藏的——由 core 刪除
記錄，模型無法。`put` 也帶有 `x-harness.sessionId`，這正是讓下方
寫入圍籬得以成立的原因。**受會話綁定的呼叫者只能寫入精選的種類**
（目前是 `fabricprog`）：其他每個種類都由 harness 管理，並以
`forbidden-kind` 拒絕，因此任何執行中的會話都無法損毀逐字稿或元件
記錄。直接的匯流排呼叫者（cli、測試、core）保有完整存取權。
core 及其元件使用中的種類（store 工具自身的 docstring 只列出
其中一部分——這張表才是完整清單）：

| Kind | Id | Value |
|---|---|---|
| `conversation` | `conv-<ts>` | `{createdAt, model, title}`——會話標頭（也帶有凍結的系統提示、模型／思考選擇、各會話的預算控制與 token 計量器） |
| `message` | `<convId>:<seq>`（序號補零至六位數——id 順序即訊息順序） | `{conversationId, role, content, ...}` |
| `component` | `<name>` | `{name, binary, policy, addedAt}`——開機時還原的持久化形狀 |
| `plugin` | `<pkg name>` | `{name, repo, ref, dir, version, components, addedAt}`——`plugins` 元件的安裝記錄 |
| `provider` | 暱稱（加上 `active` 標記文件） | `provider` 元件的 LLM 供應商登錄。憑證以**明文**儲存——儲存檔案本身就是機密——而遮蔽只發生在工具回應中（`provider_list`；`mcp_servers` 同樣會遮蔽 `mcp` 記錄的 `env`/`headers`）。這涵蓋了兩種種類的機密，因此任何 `var/store.db` 的副本都是它們的副本 |
| `session` | `<sessionId>:tools` | 該會話凍結的直接工具集快照（見 [Progressive tool discovery](#progressive-tool-discovery)） |
| `slash` | `slash` | UI 所渲染的合併斜線指令表（見 [WIRE.md](WIRE.md)） |
| `agentjob` | `<jobId>` | 持久的背景 `agent_spawn` 工作記錄（續延會蓋上 `continued`、`activation`，以及佇列 `close`） |
| `agentnotice` | `<parentSession>:<seq>` | 子代理結算通知（摘要 + 指向完整回覆的追索；`deliveredAt`/`deliveredVia` 標記遞送） |
| `sessionmeta` | `<sessionId>` | 子代理血統／執行器中介資料：生成時為 `{parent}`；續延會加入 `activations`（回合數，從 1 起算）與 `firstActivationAt`；`close: true` 退役會設定 `closed` |
| `fabricprog` | 程式名稱 | 由模型精選的 fabric 程式庫（`fabric {name}` 執行其中一個） |
| `profile` | 設定檔名稱 | `profile` core 工具的具名工具設定檔選擇器清單；在其第一個回合時解析一次並寫入會話的直接工具集 |
| `approval` | `<sessionId>:<key>` | 用戶端的「不要再問」授權（以工具為鍵，或程式形狀的呼叫為 `tool:<digest>`）；core 讀取它以跳過核准閘門 |
| `contextreceipt` | `<convId>:<requestId>` | 溢位復原嘗試（每個邏輯請求一個，每次嘗試前重寫）的要求範圍收據，在耗用之前寫入，並以結果更新 |
| `compaction_input` | `<convId>:<attemptId>` | 分頁的壓縮前快照，壓縮元件據以驗證、執行器據以提交（分頁為 `<id>:p<idx>`）。短暫性：嘗試一結算即刪除，而因當機或逾時的嘗試而孤兒化的分頁會在 600 秒後清掃——任何東西都不得將其視為持久（只有 `context_projection` 才是） |
| `context_projection` | `<convId>` | 每個會話一份文件——已提交的上下文投影（`version`、`generation`、`canonicalHigh`、`renderer`、正規化的 `checkpoint`、持久的 `covered` 正規範圍、`retained` id、`prunes`、`measurements`、`provenance`），執行器在壓縮後重用。以前一代的 `expectRev` 寫入一次；它是重新啟動時重建供應商視圖的真相來源，而當通知指名 `checkpoint` 參照時，回想解析器會讀取它的 `checkpoint`/`generation` |
| `spill` | `<convId>:<n>` | 一個被提升出上下文視窗的過大工具結果，可用 `context_recall {"ref": {"source": "spill", "id": "…"}}` 定址。提升在附加時為盡力而為（失敗會保留暫存檔指標且不加入參照）；缺失、空或格式錯誤的 spill 文件會被大聲拒絕，而非以空成功回應，且修剪閘門在修剪前會重新驗證該文件，因此損壞的 spill 絕不可能賠上最後一份副本 |
| `mcp` | 伺服器名稱 | `mcp` 元件的 MCP 伺服器設定記錄（見 [External MCP servers](#external-mcp-servers-mcp)） |
| `jevshadow` | `<sessionId>:<turnId>:<kind>`（`kind` = `tools`/`skills`） | 建議式探索實驗（`jev`）的每回合影子觀測：候選快照、原始答案、`elapsedMs`/`queueMs`、`status`/`turnClosed`。絕不向模型暴露，也絕不寫入轉錄；後端缺席時**不**寫任何記錄（見[建議式探索](#advisory-discovery-jev-and-the-von-launcher)）。記錄包含任務文字 — 按敏感資料處理 |
| `edit-undo` | `<session>:<絕對路徑>` | 檔案的最後編輯前位元組，供 `undo_last_edit` 使用（單層，按會話 + 檔案）。在編輯*之前*寫入；寫入失敗會拒絕編輯，而不是失去撤銷歷史。作用域限於擁有它的會話——沒有會話的呼叫方（cli 指令碼）共用一個 `__standalone` 作用域。由 `conversation_delete` 清理 |
| `edit-seen` | `<session>:<絕對路徑>` | 會話最後觀察到的檔案狀態（`digest`/`bytes`/`lines`/`full`），支撐未變更讀取 stub 與 `E_STALE` 閘門。僅確認記錄已有內容的讀取不寫入；更正（或任何修改）才寫入。store 不可達時讀取結果為「從未查看」——這是安全的方向（見上文[儲存](#the-store)）。由 `conversation_delete` 清理 |
| `diagnostic` | `<session>:<id>` | 為顯示/儲存而持久化的非同步 LSP 判定（`{sessionId, path, bytes, text, clean, createdAt}`）。`clean: true` 的整檔判定僅供介面/儲存使用，絕不進入模型歷史——它在執行器閒置時仍會遲到傳遞；其他判定還會追加到轉錄。由 `conversation_delete` 清理 |
| `selftest` | store 自我測試探針 | 用後即丟——由 store 自身的自我測試往返寫入並刪除 |

後端是所選的引擎——預設為位於 `var/store.db` 的 SQLite，或
DSN 共享的 TiDB 引擎（`NIF_STORE_TIDB_DSN`，無 flock——由資料列鎖與
rev 計數器在 harness 之間仲裁）。**恰好只有一個 `store` 行程服務一個
harness**——絕不要對同一個資料庫執行兩個以檔案為後端的 `store` 行程（對同一個
root 開機的第二個 core 就會這麼做；實驗時請使用暫存的 `NIF_ROOT`
副本）。Core 在該 store 訂閱之前拒絕第二個 `store` PID 的匯流排准入，
即使它來自另一個 root；這是協作式准入，因此請一起升級並重新啟動 core 與 store。

`list` 是一頁，不是完整視圖（見 [Store engines](#store-engines)）：
core 中所有必須看見整個種類的東西都走 `storeListAll`——
單一有上限的 `list` 在續接時曾悄悄截斷長逐字稿。`search` 則把「哪些對話提到過 …」變成伺服器端查詢，而不是先下載再過濾：`cli call search '{"kind":"conversation","query":"…"}'`（要在逐字稿文字中查找則用 `message`）返回與 `list` 相同的分頁結構。

## Testing

基準適配器在私有匯流排上等待全部八個直接工具、`systemprompt.systemprompt` 和 manifest 中每個 required autostart 元件，並在建立會話前檢查目錄 root 與物件 schema。上下文排除項不變，包括 `AGENTS.md` 與 `AGENTS.local.md`；就緒檢查不允許將 harness 貢獻者上下文注入基準任務。

```bash
make test           # the full gate: the bus-contract suite (Nim/Go only)
make test-server    # ... bus and Go tests; no bench adapters or frontend toolchain
make test-bench     # ... Node adapter readiness and telemetry tests only;
                    #     NOT part of `make test` — it SIGKILLs matched
                    #     processes. Skips cleanly when Node is absent
make test-bash      # ... or just one — `make help` lists every target
                 # (test-uireg, test-autostart, test-<component>); the full
                 # bus suite is `make test-server`
```

`make test-server` 透過 `scripts/run-tests.sh` 在有界池中執行約 60 個
測試二進位檔（預設一半的 core——池中的每個作業不是單一行程：它會啟動自己的 core/store/llm 子行程，且若干測試會用 `nim c` 編譯 fixture，因此每個 core 一個作業會讓機器過載）：測試各自擁有私有的 NATS
伺服器與暫存 root，因此它們能安全地重疊。每個測試的輸出會擷取到
`var/test-logs/<name>.log`，其牆鐘時間在完成時印出，摘要則列出最慢
者——可用 `TEST_JOBS=N`（或直接對腳本用 `NIF_TEST_JOBS=N`）覆寫；
`TEST_JOBS=1` 是舊的循序執行，而無論哪種方式日誌都保持逐測試。
`NIF_TEST_VERBOSE=1` 會將每個測試擷取的輸出交錯在其行之後。

每個測試都會啟動真正的元件二進位檔（Nim、Go *以及* TypeScript——
信封就是產物，因此一個 harness 測試每個 SDK），並透過每個測試為
自己啟動的私有 nats-server 驅動它們（`NIF_NATS_SPAWN` 式的隔離）。
這個閘門是自足的：不需要瀏覽器、Wails 或前端工具鏈。（實驗性的桌面 UI 位於
[gokr/niffler-ui](https://github.com/gokr/niffler-ui)，在該處執行它自己的檢查。）
以 core 為基礎的測試會將其所需的二進位檔快照到唯一的暫存
`NIF_ROOT`；外掛複製、生成的元件、日誌與快取因此都被隔離。
個別的 `make test-*` 目標可以彼此並行執行，也可以與執行中的開發
harness 並行——`scripts/run-tests.sh` 正是靠這點來池化整套件。儲存庫
建置寫入（`make build`、`make clean`）由 `scripts/with-build-lock.sh`
序列化；執行時的 `builder.build` 不取該鎖，因此在第二個終端機的
`make clean` 會在執行中的建置底下刪除 Make 管理的二進位檔（但保留外掛和 `var/build` 原始碼）。
代理建置的測試元件使用沙箱本地的 Nim 快取。

有幾個測試帶有自己的 fixture，而非真正的模型：
`components/ctxtest/` 是一個 stub-LLM 元件（一個隱藏的 `chat`，會依
會話 id 播放腳本化的回合），它也提供真正的工具無法隨選產生的契約
fixture——參數名稱改寫、schema 衝突、目錄重新發布的擾動、供 fabric
批次主機使用的 `effect: "read"` 項目、純量 `outputSchema`——外加
`ctxecho`，這個 `sessionContext` 探針證明 harness 私有上下文會從巢狀
呼叫中被剝除；`components/ctxtest/sink.nim` 註冊了第二個元件
（`ctxsink`，會回報 `sawSession`）以供同一項檢查使用。
`tests/mock_llm.nim` 和 `tests/mock_parallel_llm.nim` 是 `llm`
二進位檔的對等替身。它們都不在 `manifest.yaml` 中，也不由
`make build` 建置：每個測試將所需的那一個編譯進其私有的沙箱
`NIF_ROOT` 並在該處啟動它。

`/doctor deep` 另外會透過匯流排（`comp.selfTest`）向每個元件自身的
自我測試展開：例如 `bash` 真的會透過其行程群組路徑執行一個指令，
然後在 1 秒預算下證明逾時終止，預期結束碼為 124。未實作自我測試的
元件會列在 `selftestMissing` 之下（並作為一列
`selftest (not implementing)` markdown 列）——這是涵蓋範圍資訊，絕非
失敗的檢查。

壓縮契約有它自己的驗證通道：
`make test-compaction` 執行端對端的 propose/commit/restart/reload
fixture，而 `make test-conformance --bin:<path> --tool:<name>` 將同一套
contract-v1 套件指向替代的壓縮器——這是第三方摘要器的驗收測試
（兩者都搭上萬用字元的 `t_*` 套件，因此 `make test-server` 也會執行
它們）。`make live-smoke` 是選擇加入的實時閘門：對真正的供應商進行
真正的摘要，`SYNTHETIC_API_KEY=...`，在套件之外。

網路選擇加入：`NIF_TEST_INSTALL=1` 執行真正的
`cli install gokr/niffler-weather` + 工具驗證；`NIF_TEST_NETWORK=1`
對 GitHub 執行 `plugin_search`、對 skills.sh 執行 `skill_search`，以及
TypeScript builder 建置（npm registry）。安裝管線本身由 `t_plugins`
透過本地的 `file://` git 儲存庫以密封方式涵蓋。
觀察／日誌檔測試使用暫存輸出目錄，且絕不刪除開發者的 `var/logs` 或
`var/captures`。外部網路選擇加入即使其本地狀態已隔離，仍可能共用
供應商的速率限制。

## Starting and stopping

沒有啟動器腳本——二進位檔自己擁有生命週期：

- **使用 `ensureHarness` 的啟動器**——`niffler-tui` 包裝器就是隨附的例子（桌面啟動器會是另一個）。它的第一個動作是 SDK 的 `ensureHarness`：探測 `NIF_NATS_URL` → `var/nats-url` → 127.0.0.1:4222，尋找服務**此 root** 的 core（目錄帶有擁有該 harness 的 root；外來複製的 core 絕不會被採用）；若無人回應，則以 `NIF_AUTOSTART=1` 分離啟動 `var/bin/niffler`。這些探測很有耐心：附加會以 200 毫秒重試約 10 秒，而啟動的 core 必須在 20 秒內回應，否則 `ensureHarness` 會以 `spawned core did not answer within 20s — check <root>` 失敗（若 Nim SDK 先前在同一次會話中啟動的 core 已退出，它會先回收它）。
- **互動式外掛**（例如 `niffler-tui`）——它們**不會**呼叫
  `ensureHarness`，也絕不啟動 harness：它們探測執行中的匯流排
  （`NIF_NATS_URL` → `$NIF_ROOT/var/nats-url` → `./var/nats-url` →
  127.0.0.1:4222），連線並註冊 `client: true`（因此自動啟動的 core
  在她們執行期間保持運作）。與 `ensureHarness` 不同，它們**不會**
  檢查回應的 core 服務哪個 root，因此 TUI 可以加入會做 root 檢查的啟動器會拒絕的
  外來 harness 匯流排。這條鏈是逐用戶端的：Nim 用戶端（`cli`、
  `console`）探測 `NIF_NATS_URL` → `<NIF_ROOT 或其自身複製>/var/nats-url`
  → 127.0.0.1:4222，絕不探測 cwd，而 bash `dialog` 使用
  `NIF_NATS_URL` → `./var/nats-url`（僅 cwd）→ 127.0.0.1:4222。請先
  啟動 harness——桌面 UI 或 `./var/bin/niffler`。
- **終端機管理殼層**——直接執行 `./var/bin/niffler`，或
  `./var/bin/niffler --minimal` 以使用三元件開機設定檔。手動啟動的
  core 絕不會自行終止；以 Ctrl-C / SIGTERM 停止它。環境中的
  `NIF_AUTOSTART=1` 會覆寫殼層——即使在 tty 上該 core 也是服務模式
  ——而當它停在提示字元時，它會持續服務 `svc.core.call`，因此 UI 可以
  附加到 tty 啟動的 core。

互動式前端會註冊 `"client": true`（SDK 的 `interactive()` /
`Component.Client` 標記）。`console` 和 `dialog` 依此定義並非互動式
前端：兩者都不註冊 `client: true`，因此自動啟動的 core 可能在它們
底下結束（當新的 harness 出現時，`console` 會自行重新連線）。該標記
是註冊，不是租約：未經 `reg.depart` 就被殺掉的用戶端會讓自動啟動的
core 保持運作——並讓 core 相信有人類可達以供核准——直到目錄將其
移除（`ui` 登錄的 20 秒租約是另一個時鐘，見
[Clients and the UI registry](#clients-and-the-ui-registry)）。**自動
啟動**的 core 會計數它們：當最後一個離開時，它會在
`NIF_AUTOSTART_IDLE_S`（預設 10 秒——重新啟動的 UI 會在该視窗內重新
註冊）之後關閉，並帶走其元件與啟動的匯流排；若從未有任何一個到來，
它會在 `NIF_AUTOSTART_BOOT_S`（預設 60 秒）之後放棄。關閉附加到
*手動*啟動 core 的 UI 不會改變任何事——core 保持運作。
`NIF_ENSURE_ATTACH=0` 讓 `ensureHarness` 無條件啟動（測試）。
明確的 `NIF_NATS_URL` 則以另一種方式短路：用戶端只附加到那個匯流排，
不探測也不啟動任何東西。（`NIF_NATS_SPAWN=1` 是 core 端的孿生項
——一個在隨機埠上、由 core 擁有的隔離匯流排，絕不使用 4222；見
[Environment variables](#environment-variables)。）

在核心層級，同一條規則成立，只有一個刻意的例外：core 本身沒有
父行程死亡訊號——自動啟動的 core 必須比啟動它的 UI 活得久——而它
啟動的每個子行程都有。受監督的子行程（元件、會話執行器）在
util-linux 的 `setpriv` 位於 `PATH` 時會被包在
`setpriv --pdeathsig TERM` 中，SDK 在其啟動的元件中設定
`PR_SET_PDEATHSIG`，而隨附的 `nats-server` 在其自身的 `main` 中設定
它，因此即使 SIGKILL 也沒有東西能在其 harness 之後存活。包裝器依能力
選擇，每個行程只探測一次：不接受 `--pdeathsig` 的 `setpriv`（原生 Alpine
上的 BusyBox applet）會被略過，子行程直接啟動，依靠 SDK 自身的
`PR_SET_PDEATHSIG`（`apk add setpriv` 可恢復包裝）。在 Linux 之外（或沒有
可用的 `setpriv`）兩種機制都不存在，這就是孤兒匯流排的成因
（見 Troubleshooting）。

## Common tasks

```bash
./var/bin/niffler             # full harness in a terminal (admin shell)
./var/bin/niffler --minimal   # store + bash + llm only at boot
niffler-tui                   # the client; autostarts the full profile
make build          # rebuild what changed
make install        # PATH entries (niffler, niffler-cli, niffler-console,
                    # niffler-tui wrapper on request — never component
                    # binaries such as the `grep` tool (`var/bin/grep`, which
                    # shells out to `rg`), so PATH cannot shadow grep/git/...)
make install-tui    # same, installing the niffler-tui terminal client quietly
                    # (= make install WITH_TUI=1)
make uninstall      # remove those PATH entries again
make install-lsp    # install the lsp component's default language servers
make install-jev    # 安裝 jev 背後的 Von 執行時（選用，約 5.4 GB；
                    # 不屬於 `make setup`）
make von-up         # 啟用受監督的 Von 啟動器（持久化 spawn 記錄；
                    # `make von-down` 再次移除）
make test           # the full gate: the bus-contract suite
make test-server    # the bus-contract suite alone (each test owns a private bus)
make doctor         # 回報先決條件和選用功能
make doctor-build   # 檢查建置相依項目，無需先編譯
make doctor-runtime # 檢查隨附和登記的可執行檔，不重新啟動
make ram            # RAM of running stacks (harness + components + nats + clients)
make down-here      # stop this checkout's harness, components and spawned bus
                    # only — bench worktrees and other clones survive
make clean          # remove Make-owned binaries and caches; preserve plugins and data
```

- **無頭服務模式**（無 tty，供 UI／自動化使用）：
  `NIF_NATS_URL=... NIF_OPENAI_API_KEY=... ./var/bin/niffler < /dev/null`
  ——服務 `svc.core.call`；需要核准的工具會被拒絕，除非有 UI 附加或
  設定了 `NIF_AUTO_APPROVE=1`。
- **附加到任何匯流排**：`NIF_NATS_URL=nats://host:4222`（甚至遠端）。
  未設定它時，只有當回應的 core 服務**此 root** 時，core 才會重用
  `127.0.0.1:4222` 上的匯流排；
  外來 harness，或上面沒有 core 的裸 nats-server，會讓 core 發出警告
  並改為啟動隔離的匯流排（指名此 root 自身某個匯流排的殘留
  `var/nats-pid` 會先被回收）。若要刻意強制使用某個匯流排，請設定
  `NIF_NATS_URL`。
- **在沒有 LLM 的情況下探測匯流排**：`tests/` 中的一次性
  `nim c -r` 腳本（見 AGENTS.md 的「Debugging the bus」）。
- **Wails 套件用 `wails build` 建置，絕不要用 `go build`**：單純的
  `go build` 會寫出一份 stub 二進位檔。Wails 用戶端的套件配方必須在 Linux 上執行
  `wails build -tags webkit2_41`。（本專案唯一已知的 Wails 套件是實驗性的
  桌面 UI——gokr/niffler-ui，它不屬於發佈內容。）
- **監控**執行中系統的 RAM，使用 `make ram`（或
  `watch -n5 scripts/niffler-ram.sh`）：每個堆疊的總計——你的複製、
  `nifflerprod`，以及每個 bench 私有 harness 分別計算——涵蓋 harness
  + NATS + 所有啟動的元件 + 會話執行器 + 用戶端。成員資格依可執行檔
  路徑（`*/var/bin/*`、`niffler-ui`），而非行程樹：tui 是自動啟動
  harness 的*父行程*，而 bench 執行的私有匯流排屬於 bench 驅動程式，
  因此 PPID 走訪會兩者都漏掉。讀取 PSS，而非 RSS：共用同一份
  `var/bin` 建置的堆疊會在 RSS 中重複計算檔案支撐的頁面。`bash` 工具
  的工作負載子行程（編譯器、測試二進位檔）依設計被排除。

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| UI 在桌面應用程式內顯示「Running in a browser」 | `nats.ts` 綁定不符——`window.go.main.Bridge` 必須符合 Go 結構名稱（見該 UI 自己的 README；Wails 用戶端是實驗性的 gokr/niffler-ui） |
| UI 橫幅：匯流排無法觸達 | core 自動啟動仍在進行或已失敗——在終端機中啟動 `./var/bin/niffler` 以查看開機錯誤 |
| 開機時出現 `core: WARNING missing binary for <name>` | 執行 `make build` |
| llm 錯誤 HTTP 401/403 | 先檢查作用中供應商的 key 或 token（`provider_status` 可看生效內容的遮蔽視圖，`provider_list` 可看 `expiresAt`）；只有在沒有已儲存的供應商作用中時，`.env` 或殼層環境中的 `NIF_OPENAI_API_KEY` 才會決定 |
| 無頭模式中出現「approval denied」 | 預期行為：沒有可達的人類。附加 UI、使用 `make run`，或在知情的情況下設定 `NIF_AUTO_APPROVE=1` |
| 兩個 store 爭奪同一個資料檔（`var/store.db`） | 單一寫入者規則——每個 root 只有一個 core；在暫存的 `NIF_ROOT` 副本中實驗 |
| 開機拒絕：「this harness has conversation history in var/barrel-db」 | barrel 儲存已在 0.4.0 移除：引擎只有 SQLite（預設）與 TiDB。用 0.3.x 檢出搬移舊資料（`niffler-store-migrate`），或從空庫開始——`var/barrel-db` 不會被改動 |
| 孤兒化的 `nats-server` | 手動啟動的 `nats-server`、非 Linux 主機（沒有 PDEATHSIG 可回收它），或 SIGKILL 留下的殘留 `var/nats-pid`——檢查 pid 檔（core 會驗證 pid + comm，因此殘留檔案會被忽略），然後 `pkill -f nats-server` |
| 元件在開機時當機，在退避迴圈中重新啟動 | 透過 UI／終端機 `core.remove` 它，或 `make recover` |
| 代理修改過的原始碼 | `git restore components/ core/ sdk/ manifest.yaml Makefile` 然後 `make build`（見 Recovery） |
| 某個回合被取消但編譯持續執行 | `build` 未宣告 `x-harness.sessionId`，且 `builder` 未訂閱 `cancel.build`，因此取消被丟棄：編譯器執行到自己的截止時間，只有回覆被放棄。取消前先等待工具結果，或 `core.kill {name: "builder"}` |
| 會話呼叫失敗：「session runner binary missing」 | `var/bin/session` 從未建置——`make build` |
| `spawn` 失敗：「spawn failed — tool '<t>' already provided by <owner>」 | 註冊被拒絕——幾乎總是已存在的工具名稱（名稱全域唯一；請以元件名稱作為你的前綴）。修正名稱、重新建置並再次 `spawn`：失敗的嘗試已被回滾（複本已停止，未持久化任何東西），因此該名稱立即空出。在 core 的 stdout 上，同樣的拒絕讀作 `catalog: rejecting <name> — …` |
| `spawn` 失敗：「did not register within <n> ms」 | 元件未及時宣告自己——可能是啟動緩慢的元件，或是在途中死掉的二進位檔（core 會將 `var/logs/<name>.log` 的有界尾端附加到錯誤中）。修正原因並再次 `spawn`（該嘗試已被回滾），或為真正緩慢的元件提高 `NIF_SPAWN_WAIT_MS` |

#### Lima VM policy

Lima 需要 2.2.1 或更新版本，transport 為 `lima`，root 固定 `/home/ubuntu/niffler`。原生 `limactl create/start/stop/shell` 支援可選 SSH host。預設 2 CPU、4GiB RAM、20GiB disk；無主機掛載、憑證複製、agent 轉送或自動 port forwarding。Ubuntu 24.04 amd64/arm64 映像固定 release-20260926 並驗證 SHA256，無浮動 fallback；URL/digest 更新須人工審查。guest ubuntu 保留 Lima 標準 passwordless sudo，安裝啟用 guest linger 和持久 user service，不更改主機 sudo。舊 Multipass 回執與 registry 欄位明確拒絕：建立新 Lima guest 並匯入新驗證回執，勿更名舊 transport 或複製 instance-id。停止的已固定 guest 須由管理員啟動後驗證身分。真實 VM smoke 尚未授權執行；詳見 English manual 的 Lima VM policy。

### SSH nodes without systemd

SSH 安裝可明確選擇 `service: "process"`。目標 Linux 主機需預先安裝 Bash、git、
相容的 Nim/Nimble、Go、專案 Nimble 依賴，以及 `flock`、`setsid` 和支援 `--pdeathsig`
的 `setpriv`。Fleet 在任何複製或建置之前先檢查這些前提，接著複製並建置固定的公開版本，
再於 `var/fleet-process` 安裝私有服務管理器；不複製憑證。預設模式仍為 `systemd`。

在 Alpine Linux 上，BusyBox 的 `flock` 和 `setsid` 即可滿足（建置鎖使用 BusyBox 也支援的
`flock` 檔案描述符形式），但 BusyBox 的 `setpriv` 沒有 `--pdeathsig`：需安裝 util-linux
版本（`apk add setpriv`），否則預檢會拒絕。

該 supervisor 能在 SSH 中斷後維持運作並重啟 Niffler 子程序（崩潰循環時退避至 60 秒；`var/fleet-process/service.log` 每次啟動時輪替，保留一個舊檔），但不提供主機重啟自動啟動。
啟動、停止、狀態和日誌操作使用 receipt 固定的服務模式，拒絕模式變更。
此模式的升級目前需人工維護，`fleet_update` 會明確拒絕，而不退回 systemd。
已安裝的管理器若與控制端副本不同會被拒絕，絕不覆寫。要改用目前的管理器：先 `fleet_stop`，
在主機上刪除 `<root>/var/fleet-process/manager.sh`，再以同一 profile 重新執行
`fleet_install`；它會接管該根目錄、安裝目前的管理器、啟動並重新驗證身分。
它也不會使供應商的 SSH 閘道新增連接埠轉送能力；Fleet 任務透過 SSH 命令執行。
只有實際節點 catalog 回應後才儲存已驗證 receipt。路由保留於私有 receipt，
不改變模型的固定提示前綴，任務結果繼續附加到歷史。

> 語義檢索：memory 驗證分支新增 `memory.embedProvider`，透過提供方嵌入模型查詢 SQLite 向量；空值使用文字排序，失敗時回退。`make install-embed` 安裝無需 Ollama 的本機 nomic，`make embed-up` 啟用監督啟動器；安裝本身不會啟動服務或修改提供方。自動召回仍是有界的常駐事實。詳見英文手冊 “Retrieval, honestly labelled”。
