# 竞品调研：会话恢复、设置与扩展能力

本文整理 2026-12-17 对 Codex、Claude Code、Antigravity CLI（agy）与 mote 的调研结果，聚焦会话恢复（resume）、会话级设置持久化、标题/选择器体验以及 Windows 沙盒实现，并给出 jig 的差距与方案。内容仅涉及公开源码/文档与本地可观察数据结构，不包含任何私有凭据或个人路径。

## 调研对象

| 项目 | 版本/来源 | 重点参考 |
| --- | --- | --- |
| Codex | 最新 `main`（2026-12-17） | `codex-rs/tui/src/resume_picker*.rs`、`app/thread_title.rs`、`app/resume_config.rs`、`session_resume.rs`、`app_server_session.rs`、`protocol/src/protocol.rs`、`core/src/session/*` |
| Claude Code | `claude-code-src` v2.1.87 复原源码 | `utils/sessionStorage.ts`、`utils/sessionRestore.ts`、`utils/conversationRecovery.ts`、`components/LogSelector.tsx`、`screens/ResumeConversation.tsx`、`utils/sessionTitle.ts`、`main.tsx`、`cli/print.ts` |
| agy | Antigravity CLI 1.5.32（闭源二进制） | `agy --help`、官方 CLI 文档、本机数据目录的 SQLite 表结构与缓存 JSON |
| mote | 近期提交 `3112a2e`、`00fcddd`（及 `46669b1` 的恢复重建） | 会话设置持久化、resume picker 预览/元数据 |
| jig | 当前 `main` | `src/agent/session.zig`、`src/frontends/{cli,tui,server}.zig`、`src/provider/config.zig`、`src/agent/host.zig` |

## 1. 会话与恢复（Resume）

### 1.1 能力对照

| 维度 | Codex | Claude Code | agy | jig |
| --- | --- | --- | --- | --- |
| 存储 | rollout JSONL 事件流 + state SQLite 索引 | 按项目 JSONL transcript + head/tail lite meta | 每会话 SQLite + 中央 summary DB + FTS5 | 单文件 `sessions/<id>.json` |
| 列表性能 | 索引分页 | 首尾 64KB 轻量读取，按 mtime 排序 | summary DB / FTS5 | `session.list` 整文件读取解析 |
| 会话设置恢复 | 完整：每轮 `TurnContextItem` 持久化 model、effort、approval_policy、permission_profile、cwd、collaboration_mode、disabled_plugin_ids；恢复用 `RestoreFromThread`，显式 launch 参数才覆盖 | 恢复消息、file history、attribution、context collapse、todos、skills、plan、agent setting/agent model、会话 metadata、worktree cwd、PR 链接；通用 model/effort 不按会话恢复 | 会话摘要保存 title/preview/step count/workspace/project/agent/mode 等；model/effort 主要为全局 `settings.json` 默认 + 单次 CLI 覆盖 | 仅 id/title/cwd/model id/created/updated/messages/changes；恢复时只加载 messages+changes |
| Resume 查找 | 分页 picker，搜索，按 cwd/repo/all 过滤，active/archived，Updated/Created 排序，provider 过滤，密度切换，展开最近 transcript 预览，archive/unarchive，resume/fork | picker：lite 加载，搜索标题/摘要/首 prompt/分支/tag/项目，tag tab、branch 过滤、worktree、all projects，Ctrl+V 完整预览，Ctrl+R 重命名，fork 分组；支持 UUID、自定义标题、`-c`、`--fork-session` | picker：最近排序，搜索标题/首 prompt 首行/会话 ID，左右翻页，Ctrl+F 按 workspace 分组/平铺，F2 重命名，F4 删除，Tab 导入桌面会话；支持唯一前缀与 `-c`/`--conversation`/`--resume` | `/resume <id>` 必须手动输入 ID；`/sessions` 仅文本列表；`/resume` 无参数报错；显式 `--resume` 找不到会话时静默新建 |
| 标题 | 模型生成标题（失败回退首 prompt，Markdown 清洗、60 字符截断；生成标题最多 36 字符），手动 rename 取消 pending 请求 | Haiku 生成标题；优先级 `customTitle` > `aiTitle` > `summary` > `firstPrompt`；跳过命令/IDE 标签 | title/preview 来自历史摘要；picker 内 F2 重命名；列表显示首 prompt 预览/标题/步数/时间 | 第一行 72 字节作为标题；TUI 首轮会更新标题；server 的 `"web session"` 不会自动派生 |
| 历史修复 | rollout 重建、未完成 turn 关闭、rollback/fork 边界 | resume 时过滤未完成 tool_use、孤立 thinking、空白 assistant；检测中断 turn 并注入 continuation/sentinel | SQLite 保存 step/trajectory | `rebuildFromMessages()` 直接重建，缺少未完成工具配对/孤立消息修复 |
| 其他 | fork/rollback、remote/cloud thread、unread/archive、分页 | file history、worktree 恢复、跨项目/worktree resume、PR 过滤、agentic session search、tags | workspace 作用域 `last_conversations.json`、conversations list/clean/compact（保留备份）、导入 App 会话、fork/rewind | fork/rewind、CLI sessions list/search/rename/export、HTTP `?q=` 搜索 |

### 1.2 结论

- **Codex 是会话设置持久化与恢复的标杆**：按轮持久化 `TurnContextItem`，恢复时由服务端按会话保存的设置重建，显式 launch 参数才覆盖；cwd 支持 `current | session` 恢复模式。
- **Claude Code 强调完整会话状态恢复**：消息、文件历史、todos、plans、skills、agent、worktree、metadata 等均可恢复，并做 transcript 清洗与中断恢复；model/effort 一般沿用当前配置或 agent 绑定模型，而非通用会话级存储。每条 user message 记录 `permissionMode`，用于 rewind 恢复。
- **agy 强调会话管理与 picker 体验**：workspace 作用域、summary DB + FTS5、分组 picker、重命名/删除、clean/compact 备份、唯一前缀恢复；配置以全局默认 + 单次覆盖为主，文档未承诺按历史会话恢复 model/effort/tools。
- **mote 的两个提交是轻量基础版**：`3112a2e` 持久化并隔离会话设置（model、thinking、mode、disabled tools、plan、agent scope）；`00fcddd` 为 `/resume` picker 增加首 prompt 预览、workspace/时间/完整 ID 元数据、过滤与标题回退。
- **jig 的主要差距**：
  1. `Session` 只保存单个 `model` id，未保存 provider；加载后也没有任何地方使用它；
  2. 没有会话级 `effort/mode` 等设置，TUI `/model` `/mode` `/thinking` 和 HTTP `/api/sessions/:id/{model,mode,thinking}` 只改内存；
  3. 显式 resume 找不到会话时 CLI 静默新建，容易误导；
  4. 缺凭据时在加载历史前退出，无法先查看历史；
  5. `/resume` 无 picker，`/sessions` 与 CLI list 信息有限且列表整文件解析；
  6. 占位标题（`untitled`、`"web session"`、`CLI Session` 等）无首条用户消息回退；
  7. 加载旧 transcript 时不做未完成 tool_use/孤立消息修复。

## 2. 其他能力差距

| 能力 | Codex | Claude Code | agy | jig |
| --- | --- | --- | --- | --- |
| 会话列表轻量索引 | ✅ SQLite + rollout 索引 | ✅ lite head/tail | ✅ summary DB + FTS5 | ❌ 整文件解析 |
| Transcript 修复/中断恢复 | ✅ | ✅ | ✅ | ❌ |
| 上下文/压缩 | 多轮 compaction、rollout 历史、用量 | 4 层压缩、413/max-output 恢复、context collapse、`/context` | 自动压缩 checkpoint、`/context` 可视化、模型窗口 | 单层摘要压缩（65% / cap），无 `/context` 与请求失败自愈 |
| 权限/审批 | approval_policy、permission profiles、sandbox | 7 种权限模式、bash 解析安全分析、auto classifier、sandbox | default/auto/accept-edits/plan + 规则 + sandbox | 仅 auto/yolo + 规则 + Seatbelt/Landlock（无 Windows sandbox） |
| Hooks/扩展 | 多生命周期 hooks、plugin/connectors、app-server、多代理 | 27 类 hook 事件、plugin bundle（agents/skills/hooks/MCP）、skills、memory、worktree | plugin bundle（rules/skills/subagents/hooks/MCP）、projects、remote、schedule、voice、swarm/teamwork | 4 类 hooks、MCP、skills、plugins、subagents、codemode、LSP、browser；无 plugin bundle/远程/定时/语音 |
| 远程/多客户端 | app-server、cloud/remote、daemon | SDK/stream-json、remote/teleport、IDE/web | ACP、stream-json、hub Web UI、remote-control/remote-agent | HTTP/SSE + Web UI、RPC、ACP、Python/TS/Zig SDK；无 remote/daemon 级会话恢复 |
| 会话清理/归档 | archive/unarchive | fork/delete/rename | clean/compact/备份/active 检测 | rename/fork/export，无 archive/clean/compact |

jig 已具备且有竞争力的部分：文件级 rewind（crash-safe recovery journal、预检冲突）、HTTP/SSE + Web UI、RPC/ACP、多代理与后台任务、MCP resources/prompts/sampling/OAuth、LSP、codemode、browser、审计哈希链、workspace trust、secret redaction、跨平台单二进制。

## 3. Windows 沙盒调研

### 3.1 Claude Code 内置 Bash sandbox

当前 Claude Code CLI（`claude-code-src` v2.1.87 及官方文档）：

- 内置 Bash/PowerShell/Monitor sandbox 仅支持 macOS（Seatbelt `sandbox-exec`）、Linux 与 WSL2（bubblewrap + socat + 可选 seccomp）；
- **原生 Windows 不支持**：`SandboxManager.isSupportedPlatform()` 排除 native Windows；PowerShellTool 在 Windows 上强制 `shouldUseSandbox=false`；若企业策略要求 sandbox 且禁止 unsandboxed 命令，则直接拒绝执行；
- Windows 用户应使用 **WSL2**（在 WSL2 内用 Linux bubblewrap），或容器/VM；WSL1 明确不支持；
- WSL2 内限制：沙盒命令不能直接调用 `cmd.exe`/`powershell.exe`/`/mnt/c/*`（走 Unix socket），需加入 `excludedCommands` 或放宽隔离。

### 3.2 `@anthropic-ai/sandbox-runtime` 的原生 Windows alpha（`srt-win`）

最新 `anthropics/sandbox-runtime`（0.0.83）在 `vendor/srt-win-src/` 提供原生 Windows alpha 后端：

- **账户与启动**：安装 `srt-sandbox` 本地账户和 `sandbox-runtime-users` 组，密码 DPAPI 加密保存在 HKLM；broker 用 `CreateProcessWithLogonW`（`seclogon`、`LOGON_WITH_PROFILE`）启动 runner，runner 在 `srt-sandbox` 身份下创建 restricted token，再用 `CreateProcessAsUserW` 启动目标：
  - `LUA_TOKEN | WRITE_RESTRICTED`
  - 禁用 Administrators 与 logon SID，删除除 `SeChangeNotifyPrivilege` 外的权限，Medium IL
  - restricting SIDs 包含会话 `allowWrite` 根目录的 capability SID、sandbox SID、Everyone、RESTRICTED
  - 子进程放入 Job Object（`KILL_ON_JOB_CLOSE`、禁止 breakaway、UI 限制），非交互桌面、mitigation policies、显式 handle 白名单
- **文件系统**：NTFS 增量继承 ACE；`allowWrite` 写 MODIFY ALLOW（不含 `FILE_DELETE_CHILD`），`allowRead` 写 READ|EXECUTE，`denyRead/denyWrite` 写 DENY ACE 及父目录 `FILE_DELETE_CHILD` DENY；凭据文件写 DENY；`allowWrite` 根目录授权跨会话保留，用每根 capability SID 隔离写权限；支持可选的 profile read grant（排除凭据库/浏览器缓存等）。
- **网络**：安装时写机器级持久 WFP 过滤器：对 `srt-sandbox` 用户 SID 的 `ALE_AUTH_CONNECT_V4/V6` 连接 BLOCK；仅 PERMIT loopback 到代理端口范围（默认 `60080–60089`）；可选 `--allow-loopback` 打开除端口 1 外的全部 loopback。进程只能通过本地 HTTP/SOCKS5 代理出入；直接连接被内核拦截；每次 initialize 做 connect probe 验证。
- **TLS**：Schannel 客户端在 restricted token 下无法完成 HTTPS（`curl.exe`、PowerShell `Invoke-WebRequest`、.NET、`winget`、cargo 等失败）；自带 TLS 栈的 Node/Python/Java/Go/msys2 curl/Git(OpenSSL) 可通过环境变量 CA bundle 工作。
- **替代后端 MXC**：`windows.backend: "mxc"` 使用 `@microsoft/mxc-sdk` BaseContainer 由 OS 应用文件和网络策略，无需安装用户/WFP/ACL；需 Node 24+，不支持 `tlsTerminate`，MSYS2 程序（Git Bash 等）会崩溃。
- **已知限制**：整体 alpha；匿名 token / deny-only token 可绕过 WFP（只能报告 residual）；系统服务代发流量（SMB、WSL）不受过滤；DNS 通过 Dnscache 不受过滤；mapped drive cwd 不支持；`seclogon` 需可用；proxyAuthToken 出现在 runner 命令行。
- 版本说明：`claude-code-src` v2.1.87 依赖的 `@anthropic-ai/sandbox-runtime ^0.0.44` 没有原生 Windows 分支，当前 Claude Code 官方文档仍建议 Windows 使用 WSL2；`srt-win` 是更新版 sandbox-runtime 的独立能力，是否被某版本 Claude Code 集成取决于依赖版本。

### 3.3 对 jig 的参考

jig 当前无 Windows 沙盒（仅有 macOS Seatbelt 与 Linux Landlock）。可选路线：

1. 短期：文档明确 Windows 使用 WSL2 + Linux sandbox，不引入原生 Windows 代码；
2. 长期：若做原生 Windows，`srt-win` 方案的账户 + restricted token + Job Object + NTFS ACL + WFP + 本地代理工程量与审计成本较高；MXC BaseContainer 可作为后续更轻量的探索方向。

## 4. jig 方案设计

### 4.1 Session schema 扩展（向后兼容）

在 `<agent_dir>/sessions/<id>.json` 增加非敏感字段，旧 v1 文件缺失字段按默认值处理：

```json
{
  "version": 1,
  "id": "s...",
  "title": "修复 resume 设置丢失",
  "title_source": "auto",
  "preview": "修复 resume 设置丢失",
  "cwd": "/path/to/ws",
  "provider": "deepseek",
  "model": "deepseek-flash",
  "settings": {
    "effort": "high",
    "mode": "auto",
    "goal": ""
  },
  "parent_session_id": "",
  "created_ns": 0,
  "updated_ns": 0,
  "messages": [],
  "changes": [],
  "pending_rewind": null
}
```

原则：

- 仅持久化会话级选择（provider/model/effort/mode，可选 goal）；绝不写 API key；
- 不持久化进程级安全/能力开关（`no_mcp`、`no_skills`、`no_plugins`、`codemode`、`web_tools`、`browser_tools`、`subagents`、`read_only` 等），避免 resume 放大权限；
- custom provider 的 `base_url`/`wire` 由 `config.json` 的 `providers.<name>` 解析；session 只记录 provider + model 选择，凭据从 `auth.json`/env 重新解析；
- `title_source` 区分用户 rename 与自动派生，自动标题不得覆盖用户重命名。

### 4.2 统一 hydrate 与优先级

所有入口共用同一恢复路径（放在 session/agent/host 层，frontend 不重复实现）：

```text
load session
  -> 解析 session settings（缺失取默认）
  -> 用 session.provider/model 调 config.resolveModel（不要求 key 存在）
  -> 合并显式 CLI 覆盖（仅覆盖真正传入的 flags）
  -> 构造 agent.Model + agent.Settings + mode
  -> import/repair messages + changes
  -> auth_missing 时仍允许打开历史；首次发消息时明确报错
```

优先级：**显式 CLI flags > 会话设置 > 全局 config/env 默认**。

- `Options` 增加“是否显式传入”的意识，区分默认 `effort="high"` 与用户真正传入 `--thinking`；
- TUI/HTTP 的 `/model`、`/mode`、`/thinking`、`/goal` 更新同步写回 session；CLI 一次性 flags 默认仅覆盖本次运行；
- fork 复制 settings，清空 parent/subagent scope（若后续引入）；
- 显式 `--resume <id>` 找不到会话必须报错，不静默新建；
- 凭据缺失时 TUI/Web 可打开历史并显示 warning，禁止新 turn 并提示 `jig login <provider>`（TUI 内为 `/login <provider>`）；CLI 带 prompt 运行时直接报缺 key。

### 4.3 索引、标题与 preview

- 短期：为每个 session 写轻量 `<id>.meta.json`（原子写）或统一 `sessions/index.json`，包含 `id/title/preview/title_source/cwd/provider/model/message_count/created_ns/updated_ns/parent_session_id`；`session.list`、TUI picker、HTTP 列表优先读 meta，缺失时回退完整解析并回填；
- `preview` 取首条非空 user 文本（跳过 tool_result、空白、steer/compaction）；
- generic title 集合：`""`、`"untitled"`、`"(untitled)"`、`"cli session"`、`"new session"`、`"new chat"`、`"web session"`；
- 首轮 user prompt 时，若当前为 generic title 且没有历史用户消息，派生标题；归一化空白、清理 Markdown/控制字符/ANSI、按 Unicode/显示宽度截断约 60 并加 `…`；server 创建 `"web session"` 后走同一路径；
- `/resume` 展示时 title 仍是 generic 则回退 `preview`；
- 长期可考虑 append-only JSONL + 首尾 64KB lite 读取，替代单文件全量解析。

### 4.4 TUI `/resume` picker

- `/resume` 无参数打开 picker，`/resume <id>` 直接恢复，可选支持唯一前缀；
- 默认按 `updated_ns` 倒序、默认过滤当前 cwd（可 toggle all）；
- 每项两行：标题或 preview；meta 为 `cwd · 更新时间 · 消息数 · provider/model`；
- 输入即过滤 title + preview + cwd + id + model；Enter 恢复，Esc 关闭；
- 恢复后 hydrate settings、重建 transcript，并显示 `Resumed session <shortid> · <title>`。

### 4.5 Transcript 修复

加载/import 前执行 sanitize/repair：

- 丢弃没有对应 `tool_result` 的 `tool_use`（或合成明确错误结果）；
- 丢弃孤立的 `tool_result`；
- 丢弃只有 thinking/空白文本的 assistant 消息；
- 最后一条是 user 且没有 assistant 响应时标记 interrupted，不直接再次发送非法历史；
- 保留 message ID 与 changes 映射，确保 rewind 仍可用。

## 5. 参考来源

- Codex 源码：`codex-rs/tui/src/resume_picker*.rs`、`app/thread_title.rs`、`app/resume_config.rs`、`session_resume.rs`、`app_server_session.rs`、`protocol/src/protocol.rs`、`core/src/session/*`
- Claude Code 源码：`utils/sessionStorage.ts`、`utils/sessionRestore.ts`、`utils/conversationRecovery.ts`、`components/LogSelector.tsx`、`screens/ResumeConversation.tsx`、`utils/sessionTitle.ts`、`main.tsx`、`cli/print.ts`
- Claude Code sandbox 文档：[Bash sandboxing overview](https://code.claude.com/docs/en/sandboxing)、[Choose a sandbox environment](https://code.claude.com/docs/en/sandbox-environments)
- Sandbox runtime：[anthropics/sandbox-runtime](https://github.com/anthropics/sandbox-runtime)（含 `vendor/srt-win-src/`、Windows alpha 文档）
- agy 官方 CLI 文档：resume/conversations/modes/effort/settings/headless/acp/reference
- mote 提交：`3112a2e feat(session): persist and isolate per-session settings`、`00fcddd feat(tui): show prompt preview and metadata in resume picker`
