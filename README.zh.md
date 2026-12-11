# Niffler

[English](README.md) · 简体中文 · [繁體中文](README.zh-TW.md) ·
[网站](https://niffler.flatout.works) · [Discord](https://discord.gg/ThJFEAJUAk)

> 🤖 AI 自动翻译，可能与英文版存在偏差；以 [English](README.md) 为准。
> 章节标题保留英文，以便跨文档锚点保持有效。

Niffler 是一个极简、可自我扩展的 agent harness。核心和每项能力都作为独立
进程运行，通过 NATS 上的 JSON 信封通信。Agent 可以在对话进行期间编译并启动
新的组件。项目应从自己的 clone 中运行，该 clone 是实例的 home。

## Why Niffler

- **模块化到进程边界。** 类似 Pi 和 DeepSeek Harness，但低一个层级：每项能力都是独立的操作系统进程，位于同一套线协议之后（通过 NATS 传输的 JSON 信封），智能体在对话过程中构建、生成和移除组件——无需拆卸代码，不会泄漏子进程。参见 [ARCHITECTURE.md](docs/ARCHITECTURE.md)。
- **开箱即用。** `fabric`（可编程工具调用）、`agent`/`expert`（子智能体和咨询对等体）、`git`（检查加上 worktree/merge 动词）、`memory`（按仓库划定范围的持久事实）、`mcp`、`lsp`、`repomap`（Aider 的 tree-sitter + PageRank 移植）、`skills`、`plugins`、`config`、`processes`、`observe`/`logfile`——其他 harness 留给插件完成的工作。参见[随附组件](docs/MANUAL.md#shipped-components)。
- **同级 worktree 是一等工作流。** `git_worktree add|remove|prune` 加上 `git_merge_preview`/`git_merge`/`git_commit`、一个持久的所有权账本、每对话隔离与 peer fork 溯源——因此实验在自己的检出中运行，并回到发起它的对话中收尾。参见 [worktree 教程](docs/WORKTREES-TUTORIAL.md)。

- **实验性功能保持可选加入。** `jev`（基于本地决策模型的建议式发现）以惰性的按需顾问形式随附在清单中，其运行时是你用 spawn 记录启用的受监督启动器——`make build`/`make setup` 从不被迫承担重量级依赖。参见[建议式发现](docs/MANUAL.md#advisory-discovery-jev-and-the-von-launcher)。
- **开放模型，支持所有提供商。** 任何 OpenAI 兼容端点——本地、开放权重或托管——通过 `.env` 或存储支持的提供商注册表；ChatGPT/Claude 订阅 OAuth 和 models.dev 支持的目录。参见[提供商](docs/MANUAL.md#provider-registry-provider)和[模型目录](docs/MANUAL.md#model-catalog-models)。
- **渐进式工具披露。** 一个小的、冻结的直接工具集；其他一切只需一次 `discover`/`invoke`，作为历史追加而非提示膨胀。参见 [MANUAL](docs/MANUAL.md#progressive-tool-discovery)。
- **人类始终在环。** 审批门控工具，带清单摘要和每会话的 `ask`/`auto` 模式；当无法联系到人类时，调用被拒绝，绝不静默允许。参见[审批](docs/MANUAL.md#approvals)。
- **可选的命令围栏，诚实标注。** 可选的 Linux shell 守护在 bubblewrap 下以两种 reach 之一运行 `bash`——`compat`（主机可读、写入受限）或 `strict`（仅工作区与已批准根）——而每对话沙箱策略（人类专属、带 revision、出生时继承）让前台 `bash` 调用以 strict 运行并遮罩其 deny 模式。进程内的文件系统工具（`read`、`edit`、`write`、`replace_across`、`undo_last_edit`、`grep`、`files`）执行同一策略；回读仍对整个对话报告 `enforced: false`，并列出 `{filesystem, shell}` 两个 enforcement 接缝；参见[Shell guard and read masks](docs/MANUAL.md#shell-guard-and-read-masks)。
- **多语言。** 主要是 Nim 和 Go，但没有组件绑定到某种语言：Nim、Go 和 TypeScript 的 SDK，以及一个完全不用 SDK 的树内 bash 演示（`examples/dialog`）。参见 [ARCHITECTURE.md](docs/ARCHITECTURE.md)。
- **总线即 API。** `niffler-tui`、桌面 UI、`cli` 和 `console` 是平等的总线客户端；多个可以同时连接，各自独立构建和安装（TUI 本身就是一个插件）。参见[启动和停止](docs/MANUAL.md#starting-and-stopping)。
- **为长时间运行而构建。** 冻结的提示/工具前缀保持提示缓存热；持久压缩和有界溢出恢复保持会话存活；软 `/limit` 预算与硬失控防护并存。参见[上下文窗口](docs/MANUAL.md#context-window)。
- **本地优先，克隆即实例。** 对话和组件状态位于 `var/`（默认 SQLite），harness 运行自己的 NATS 总线，没有中心服务。参见[布局](docs/MANUAL.md#layout-of-a-running-system)。

当前版本是 [v0.7.0](https://github.com/gokr/niffler/releases/tag/v0.7.0)。自该版本以来的变更参见 [CHANGELOG.md](CHANGELOG.md)。

## Quick start

要求：Nim 2.4.2+ 和 Go。`make setup` 安装这些以及其他平台先决条件（Ubuntu/macOS）、Nimble 依赖和 ripgrep（总线契约测试会调用 `rg`；`grep` 组件本身在没有它时会降级为可操作的错误）。Node.js 20+ 和 npm 是可选的——它们用于 TypeScript 组件、`npx` 技能和基于 npm 的 MCP 服务器。Niffler 使用纯 Nim 的 [natsnim](https://github.com/gokr/natsnim) 客户端；无需安装 `libnats` 或 `cnats`，总线本身就是本仓库构建到 `var/bin` 的 `nats-server`——绝不使用外部安装。

一行安装：`scripts/bootstrap.sh` 会找到或创建克隆、安装先决条件，然后运行 `make setup`，只构建一次优化版二进制文件，再安装 TUI 和 PATH 包装器：
`curl -fsSL https://raw.githubusercontent.com/gokr/niffler/main/scripts/bootstrap.sh | bash`。
以下为手动开发设置（改为构建调试二进制文件）：

```bash
git clone https://github.com/gokr/niffler.git
cd niffler
make setup                    # Ubuntu/macOS prerequisites and Nimble deps
cp .env.example .env          # add an LLM API key; edit other settings as needed
make install-tui              # builds debug binaries and installs the chat client
niffler-tui                   # terminal chat; boots this clone's harness
```

`make install-tui` 即 `make install WITH_TUI=1`：它将 `niffler`、`niffler-cli`、`niffler-console` 和 `niffler-tui` 包装器链接到用户 bin 目录（`NIF_BIN_DIR=~/bin` 覆盖位置）并安装 [niffler-tui](https://github.com/gokr/niffler-tui) 插件。普通的 `make install` 在终端上会询问该插件。

`niffler-tui` 是对话客户端；`niffler`（或 `./var/bin/niffler`）是终端管理 shell——状态、目录、会话，不是聊天 UI——而 `niffler --minimal` 仅启动最小 store/bash/LLM 配置文件。

存在一个基于 Wails 的桌面 UI，但它是位于独立仓库中的**实验性副项目**——[gokr/niffler-ui](https://github.com/gokr/niffler-ui)。它目前无人维护，也落后于 `niffler-tui`，因此本 harness 既不构建、也不安装、也不测试它（`make install-ui` 已移除；如需把玩，仍可用 `cli install gokr/niffler-ui` 作为包获取）。

`make doctor` 报告先决条件和可选功能。`make doctor-build` 在编译前检查构建依赖；
`make doctor-runtime` 检查随附组件、已安装插件和已登记组件的可执行文件。
后者需要当前检出正在运行的 harness 才能读取登记记录，不会启动或修复任何组件。
`make down-here` 仅停止此克隆的进程。

测试：`make test` 是完整的代码门禁（总线契约套件加 Go 单元测试，见下方命令表）；`make test-bench` 单独覆盖 Node 基准适配器测试；`make gotest` 运行 Go 测试、vet 和竞态检查。

## Commands

以下都是 `make` 目标（Makefile 是入口）；桌面 UI 已是独立插件
（`gokr/niffler-ui`），其自身的构建目标在那个仓库里。

| 命令 | 作用 |
|---|---|
| `make setup` | 安装平台依赖（Ubuntu/macOS）以及 Nimble 依赖包和 ripgrep |
| `make build` | core + 全部组件构建到 `var/bin`（不含 UI 工具链；同时构建捆绑的 `nats-server`） |
| `make all` | `build`（默认目标；桌面 UI 已是独立插件） |
| `make run` | 构建后启动 `./var/bin/niffler`（终端管理 shell） |
| `make install` | 安装 `niffler`、`niffler-cli`、`niffler-console` 的 PATH 入口（终端上会询问是否安装 TUI） |
| `make install-tui` | `make install WITH_TUI=1`：上面的全部，外加 `niffler-tui` 聊天客户端 |
| `make install-lsp` | 安装 `lsp` 组件的默认语言服务器 |
| `make install-tools` | agent 的 CLI 工具箱（经 bash 使用）：jq、yq、ripgrep、fd、fzf、bat、tree、htop、wget、zip、unzip、sqlite3 |
| `make install-tools-rg` | 仅 ripgrep（来自同一张表）；`make setup` 会运行它 |
| `make test` | 完整的代码测试门：总线契约测试套件加 Go 单元测试（UI 自身的测试与类型检查在 `gokr/niffler-ui`） |
| `make test-bench` | Node 基准适配器的就绪与遥测测试——独立于 `make test`，因为它会 SIGKILL 匹配到的基准进程；未安装 Node 时跳过 |
| `make test-server` | 总线契约测试套件（每个测试自建私有 NATS + `NIF_ROOT`） |
| `make test-<name>` | 单个组件的契约测试，例如 `make test-fetch` |
| `make gotest` | Go 单元测试与 vet（重要模块带 `-race`） |
| `make clean` | 仅删除二进制文件和编译缓存；保留存储、基准结果和运行时数据 |
| `make help` / `make help-tests` / `make help-advanced` | 按日常、测试和高级操作分组的命令 |
| `make stop` / `make stop-all` | 停止当前检出 / 所有检出（旧名：`down-here` / `down`） |
| `make down` | 停止机器上散落的 harness、组件和总线进程 |
| `make down-here` | 同上，但只限本 checkout（bench worktree 和其他 clone 不受影响） |
| `make recover` | 全部停止、重新构建、清理已 spawn 的组件记录、重新启动 |
| `make doctor` | 报告先决条件和可选功能 |
| `make doctor-build` | 无需编译，检查构建依赖 |
| `make doctor-runtime` | 检查随附、已安装插件和已 spawn 的可执行文件（登记检查需要当前检出的运行中 harness） |
| `make uninstall` | 移除已安装的 PATH 入口 |
| `make ram` | 报告正在运行的 stack（harness、组件、总线、客户端）的内存占用 |
| `make install-jev` | 安装 `jev` 顾问背后的 Von 运行时（可选，约 5.4 GB） |
| `make install-embed` / `make embed-up` / `make embed-down` | `memory` 的可选本地 nomic 嵌入器（约 107 MB，无需 Ollama）及其受监督启动器 |
| `make smoke` | 遗留的一次性端到端脚本（优先用 `make test`） |

### Chat commands (web UI and `niffler-tui`)

在输入框里敲 `/` — `Tab` 补全。`/help` 会实时打印下面这份清单，带每个命令的
参数和下一节的全部按键。内置命令：`/components`、`/discover`、`/profile`、
`/provider`、`/model`、`/effort`、`/approvals`、`/limit`、`/compact`、
`/connect`、`/status`、`/new`、`/session`、`/think`、`/tools`、`/locale`、
`/info` 和 `/help`；已安装插件贡献的命令会由 `/help` 列在独立标题下。

### Admin shell (`niffler`)

`niffler` 不是聊天 UI：它提供 `help`、`status`、`catalog`、`tools`、
`sessions`、`exit`/`quit`（或 `Ctrl-D`）。对话在 `niffler-tui` 和桌面 UI 里，
脚本化操作走 `niffler-cli`（`catalog` / `wait` / `call` / `install`）。

## Keyboard shortcuts

请使用客户端的 `/help` 查看当前命令和快捷键；受支持的终端客户端是 [niffler-tui](https://github.com/gokr/niffler-tui)。客户端键位表应由客户端仓库维护。管理 shell 使用 `↑`/`↓` 浏览历史、`Tab` 补全、`Ctrl-D`（或 `exit`/`quit`）退出、`Ctrl-C` 中断。

## Documentation

[文档索引](docs/README.md) — 区分操作说明、协议、当前状态和历史设计。

- [Manual](docs/MANUAL.md) — 安装细节、配置、工具、提供商、UI、恢复、测试和故障排除（还有[简体中文](docs/MANUAL.zh.md) · [繁體中文](docs/MANUAL.zh-TW.md)）。
- [Wire protocol](docs/WIRE.md) — JSON 信封、主题、错误、取消和会话上下文。
- [Architecture](docs/ARCHITECTURE.md) — 为什么核心、组件和 NATS 是分离的，以及贡献者必须保持的不变量。
- [Open work](docs/PLAN.md) — 写入仲裁、沙箱、memory 和 fleet 的状态、下一步建议与验收门槛。
- [Research index](docs/research/README.md) — 设计历史和先前技术研究；研究笔记不是操作说明。
- [Fabric guide](docs/FABRIC_GUIDE.md) — 可编程编排和子智能体。
- [Model source plugins](docs/MODEL_SOURCES.md) — 目录校正组件的完整示例。
- [Settings design](docs/research/SETTINGS.md) — 尚未发布的设置工作。

## Developing components

Nim、Go 和 TypeScript 组件使用 `sdk/` 中的 SDK。正常的扩展路径是：编写源代码，调用 `build`，然后调用 `spawn`。在更改架构或添加组件之前，请阅读[组件生命周期](docs/MANUAL.md#self-extension-and-component-lifecycle)、[线协议](docs/WIRE.md)和 [AGENTS.md](AGENTS.md)。

社区组件通过 `plugins` 组件安装；参见[手册的插件部分](docs/MANUAL.md#component-ecosystem-plugins)。

## Philosophies

- **开放模型，支持所有提供商。** 本地、开放权重和托管模型获得同等的一等路径：OpenAI 兼容默认、当供应商不提供其他方式时的订阅 OAuth，以及 models.dev 支持的目录，将限制、能力和价格作为数据保存。添加 OpenAI 兼容提供商是配置条目，而非代码路径。
- **改进是衡量的，而非断言的。** `bench/` 在相同任务和模型上运行 Niffler 对比 pi、opencode、DeepSeek Harness、CodeWhale、Droid 和 Claude Code，在 full31、SWE-bench Verified 和 DeepSWE 套件中比较 time-to-green、token 成本和补丁质量。功能基于该证据落地——有时还附带门控，比如 repo map 的自动追加，默认开启，但会扣下过小或空壳的 map，因为 A/B 测试结果不一致——报告提交在 `bench/reports/` 下。
- **中文在这里是一等语言。** README 有英文、简体和繁体中文，Web UI 完全本地化（`en`/`zh`/`zh-TW`）并带类型化目录——缺失翻译会导致类型检查失败。
- **带着自豪和感激地借鉴。** 我们采纳在其他 harness 中找到的最佳想法——Pi、DeepSeek Harness、CodeWhale、OpenCode、Reasonix、Aider、OpenHands 等——并在发布前对照 Niffler 的不变量重新检查每一项。研究注明其来源和固定提交，vendored 代码保留其许可证，一切都在 [docs/research/](docs/research/) 中。
