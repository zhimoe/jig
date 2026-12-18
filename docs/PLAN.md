# jig 演进计划

基线为 2026-12-17 的 `main`。研究结论与竞品对照见 [调研报告](RESEARCH.md)。下文的里程碑是建议顺序，未承诺发布日期。[功能快照](FEATURES.md)记录已有能力，[测试说明](../tests/README.md)列出能复现的证据。

## 当前开发计划：会话设置持久化与 Resume 体验

**目标：** 恢复一个会话时同时恢复会话级设置（provider/model/effort/mode），让 TUI `/resume` 可浏览、搜索和预览历史会话，并确保缺凭据、损坏/中断 transcript、显式 resume 失败都有明确行为。保持 session v1 文件向后兼容。

### P0 · 会话设置与恢复正确性

- [x] **P0-1 Session schema 扩展**（`src/agent/session.zig`）
  - 增加 `provider`、`settings`（`effort`、`mode`，可选 `goal`）、`title_source`、`preview`、`parent_session_id` 字段；旧 v1 文件缺字段按默认值读取。
  - `save()`/`parseStored()` 保持原子写与只读降级；`fork()` 复制 settings、清空 parent/scope 相关字段。
  - 不持久化 API key 和进程级安全/能力开关（`no_mcp`/`no_skills`/`no_plugins`/`codemode`/`web_tools`/`browser_tools`/`subagents`/`read_only`）。
  - 单测：旧 v1 读取、保存/加载 round-trip、fork 继承与隔离。

- [x] **P0-2 统一 hydrate 路径**（`src/agent/session.zig` / `src/agent/host.zig` / `src/provider/config.zig` 边界内的共享 helper）
  - 按 session 的 provider/model 调用 `config.resolveModel`，凭据从 `auth.json`/env 重新解析，不把 key 写入 session。
  - 区分显式 CLI flags 与默认值（`Options`/`Settings` 增加显式标记或等价机制）；优先级：显式 CLI > 会话设置 > config/env 默认。
  - CLI headless、TUI 启动/`/resume`、HTTP 打开已有会话、RPC、ACP、SDK/libjig 共用同一恢复路径；frontend 不各自实现 agent 逻辑。
  - 单测/e2e：会话 A/B 使用不同 model/effort/mode，切换与重启后互不串用；旧会话无 settings 仍可打开。

- [x] **P0-3 设置变更持久化**
  - TUI `/model`、`/mode`、`/thinking`、`/goal` 更新后写回当前 session。
  - HTTP `POST /api/sessions/:id/{model,mode,thinking}` 写回 session；live session 与磁盘一致。
  - fork 后设置独立；CLI 一次性 flags 默认只覆盖本次运行（不污染会话）。
  - 单测/e2e：TUI/HTTP 切换设置后重启或 `/resume` 恢复原值；写回失败返回明确错误且不出现半更新状态。

- [x] **P0-4 缺凭据与坏 resume 行为**
  - 加载历史不要求凭据成功；`auth_missing` 时 TUI/Web 仍可打开并显示 warning，新 turn 返回明确的缺 key 错误与 TUI 提示 `/login <provider>`，其他前端提示 `jig login <provider>`。
  - CLI 带 prompt 且缺 key 时直接报错；显式 `--resume <id>` 找不到会话时报错退出，不静默新建；`-c` 无历史时行为明确。
  - e2e：缺 key 打开历史、新 turn 报错；无效 session id 不产生新 session 文件。

- [x] **P0-5 Transcript 修复**
  - 加载/import 前清理：未完成 `tool_use`（或合成错误结果）、孤立 `tool_result`、只有 thinking/空白的 assistant 消息；末尾 user 无响应标记 interrupted 或注入明确 continuation。
  - 保留消息 ID 与 changes 映射，rewind 仍可用；退化为只读时不覆盖原文件。
  - 单测：各类损坏 transcript 可安全加载并通过 rewind preflight 验证。

### P1 · Resume 体验与索引

- [ ] **P1-1 轻量会话索引**
  - 增加 `<id>.meta.json` 或统一 `sessions/index.json`（原子写）：`id/title/preview/title_source/cwd/provider/model/message_count/created_ns/updated_ns/parent_session_id`。
  - `session.list`、TUI picker、HTTP `GET /api/sessions` 优先读 meta，缺失时回退完整解析并回填。
  - 单测/e2e：大量会话下列表不读取完整 session 文件；meta 损坏/缺失可回退。

- [ ] **P1-2 标题与 preview 统一派生**
  - generic title 集合：`""`、`"untitled"`、`"(untitled)"`、`"cli session"`、`"new session"`、`"new chat"`、`"web session"`。
  - 首轮 user prompt 时由 agent/session 层派生标题：压缩空白、清理 Markdown/控制字符/ANSI、Unicode/显示宽度截断约 60 + `…`；`title_source` 保护手动 rename。
  - server 的 `"web session"` 同样派生；`preview` 取首条非空 user 文本（跳过 tool_result/空白）。
  - 单测：CJK、Markdown、控制字符、长文本、占位标题。

- [x] **P1-3 TUI `/resume` picker**
  - `/resume` 无参数打开 picker，`/resume <id>` 直接恢复（可选唯一前缀），默认按 `updated_ns` 倒序并按当前 cwd 过滤（可 toggle all）。
  - 每项两行：标题或 preview；meta 为 `cwd · 更新时间 · 消息数 · provider/model`；输入过滤 title/preview/cwd/id/model；Enter 恢复、Esc 关闭。
  - 恢复后 hydrate settings、重建 transcript，显示 `Resumed session <shortid> · <title>`；忙碌时禁止切换。
  - 补充 TUI `/name <title>` 重命名并持久化 `title_source=user`。
  - e2e：PTY picker 过滤/选择/历史回放/设置恢复；旧 session 占位标题回退 preview。

### P2 · 后续增强

- [ ] 会话归档/删除/清理/压缩（保留备份、active session 检测）。
- [ ] 多级上下文压缩（413 reactive compact、tool output budget、max-output 恢复）与 TUI `/context` 面板。
- [ ] 大量会话的全文检索索引（FTS/本地索引）与按需 transcript 预览。
- [ ] 可选独立模型生成标题（失败回退首 prompt）。
- [ ] Windows 原生沙盒调研后续：WSL2 文档明确化；评估 `srt-win` 账户/restricted token/WFP/ACL 方案或 MXC BaseContainer 的可行性与成本（见 [RESEARCH.md](RESEARCH.md) §3）。

### 验收与验证

每项完成必须运行：

```bash
zig fmt src/
python3 scripts/check_deprecated.py src
python3 scripts/check_arch.py
python3 scripts/check_arch_ratchet.py
zig build test
zig build test-core
zig build -Doptimize=ReleaseSafe --prefix zig-out/safe
python3 tests/e2e.py zig-out/safe/bin/jig
JIG_BIN=$PWD/zig-out/safe/bin/jig python3 -m unittest discover -s sdk/python/tests -v
```

补充测试要求：旧 session v1 兼容、跨会话隔离（A/B model/effort/mode）、缺凭据可读历史、无效 resume 报错、TUI picker、transcript 修复；协议/字段变化同步更新 HTTP/STDIO/Web 文档。

## 既有路线图（基线 0.3.0）

基线为 2026-12-16 的 0.3.0 工作树。下文的里程碑是建议顺序，未承诺发布日期。[功能快照](FEATURES.md)记录已有能力，[测试说明](../tests/README.md)列出能复现的证据。

**近期目标是让用户能放心地中断、恢复和撤回一次跨工具任务。** jig 已能从终端、浏览器和编辑器驱动同一个 Agent。最值得先解决的是工作区可能丢失用户后续编辑、不同入口对取消的响应不一致，以及长会话压缩后如何追溯修改。现有离线测试尚未覆盖这些长期会话问题。

### M0 · 建立回归基线

- 已有离线入口覆盖两种模型协议、工具、会话、审批、审计、MCP、PTY 和 HTTP 重放。按 [测试矩阵](../tests/README.md)选用例，保留失败时的非零退出码。
- 下一步给模型夹具增加可控制的分块停顿和断流，按请求记录次数，避免用固定睡眠猜测取消时机。验收时连续运行三轮，校验终止事件、工具执行次数与磁盘结果。归档只保存脱敏后的时序和计数。

### M1 · 优先保护文件和运行中的会话

1. **先做撤回预检。** 在 `Session.rewind` 前计算每条路径的预期末态和目标字节。同一路径多次编辑按逆序推演。路径越界、快照不可解码、当前字节不同或文件缺失时返回冲突清单，保持历史和文件原状。TUI 与 HTTP 共用结果，Web 展示冲突。
2. **再处理部分失败。** 当前实现先截断消息，忽略写入、删除和保存错误，计数仍可能增加。改为先保存恢复记录，执行时重新检查文件，成功后提交历史。注入第二个文件写入失败和进程重启，验证可继续恢复，已失败项不计成功。覆盖新增文件、人工改写、连续编辑、二进制内容和 fork 后独立撤回。
3. **统一忙碌状态。** RPC 的 `compact` 检查运行状态，`new_session` 却直接替换会话。ACP 在读请求的线程同步调用 `runTurn`。先禁止忙时替换会话，再让 ACP 读循环独立接收取消和审批，工作线程只调用现有 Agent。验收覆盖等待审批时取消、过期审批、重复取消和紧接着的下一轮。每个请求仅一个最终响应，拒绝后文件不变。

前两项可与第三项独立交付。协议变更须同步更新 HTTP、Web UI、RPC 和 ACP 的行为说明与测试。保留旧会话样本，升级失败时允许只读打开，避免自动覆盖原文件。

### M2 · 权限可解释，长会话可恢复

- **权限。** 在现有 `authorize` 上增加决策来源和理由，先支持用户级路径与工具规则。硬拒绝最高，规则冲突时拒绝优先，项目配置不能放宽用户限制。按规范化工作区记录信任，变更项目钩子时重新确认。用四模式矩阵覆盖路径别名、拒绝优先、非交互审批和日志脱敏。
- **上下文。** 给消息和文件变更引入稳定 ID，旧索引在加载时迁移。摘要保留用户约束、未完成目标、工具引用、被折叠 ID 和关联的文件变更。用同一会话连续压缩两次，再恢复、fork、撤回，核对文件字节和工具调用配对。若无法映射旧变更，禁止跨该边界撤回并解释原因。
- **流式调用。** 连接、空闲和总预算分别记录终止原因。两种适配器共用断流、限流、取消和重试夹具。已产生副作用的工具不得重复执行，首个可见增量后的失败必须能向客户端解释。

### M3 · 有数据再扩展

先记录相同机器、同一 ReleaseFast 构建的启动中位数、峰值 RSS、首个增量延迟和多文件读取耗时。只在独立只读调用上试验有界并发，保持结果顺序，每个任务独立分配，回收前复制结果。写操作、审批和钩子保持串行。若多文件用例没有稳定收益或增加内存超出预设预算，保留串行默认值。

后续按真实集成需求选择 HTTP MCP、图像输入或 SDK。每次只扩一条路径，先定义能力协商、资源限制、降级行为和模拟测试。Windows 沙箱需要原生运行验证，交叉编译只能证明可编译。

## 每轮如何决定是否发布

执行[本地验证](../tests/README.md)，记录失败、跳过和未覆盖平台。文件冲突被覆盖、审批被绕过、工具重复执行或无法加载旧会话均阻断发布，应先修复。
