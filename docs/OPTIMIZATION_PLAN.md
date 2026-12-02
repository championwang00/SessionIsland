# Session 灵动岛（SessionIsland）深度审计报告与分阶段优化计划

> 审计时间：2026-12-02 · 审计方：Claude Code（只读审计，未改动任何源码）
> 执行方：Antigravity 任务 `eef3b4fb`「MacOS Native Session Manager App」按本文件 P0 → P1 → P2 顺序实施
> 本机环境：macOS（Darwin 27）· 主屏 Studio Display 2560×1440 @2x 60Hz（菜单栏 30pt，无刘海）· 副屏 32G2WG3 1920×1080 @1x 165Hz，原点 (-1920, 204)，**该屏无菜单栏**（visibleFrame == frame）

---

## 〇、执行前必读：红线（原 3 条 + 本次新增 4 条）

| # | 红线 | 来源 |
|---|---|---|
| R1 | 严禁 `tccutil reset`、严禁 `rm -rf /Applications/SessionIsland.app`、严禁 Ad-hoc `--sign -`；只能原地替换二进制并保留 Hardened Runtime 正式签名（`scripts/build_and_install.sh` 现状合规） | 原 |
| R2 | 进行中 / 待处理 / 未读必须 100% 跟随原客户端真相源，禁止本地记账或**超时时间窗口**掩盖 | 原 |
| R3 | 静止态窗口 `NSRect` 严格贴合黑色轮廓，外部 0 像素透明热区 | 原 |
| R4 | **对 `/Applications/*.app` 只允许只读探查**：`plutil -p`、`plutil -extract <key> <fmt> -o - <file>`（必须带 `-o -`）、`defaults read`。`plutil -extract` 不带 `-o -` 会**原地覆写输入文件** | 新增，见 §1.0 事故 |
| R5 | **禁止对客户端的锁文件做 `flock(LOCK_EX)` 抢占式探测**（DeepSeek 用非阻塞 `flock(2)` 判定单写者，灵动岛抢锁窗口内会让客户端误判会话被他人占用） | 新增，见 §1.3 |
| R6 | **禁止 SQLite `immutable=1` 读取正在被写入的库**（会忽略 `-wal`，读到旧状态 = 状态不准） | 新增，见 §1.4 |
| R7 | 改动前先 `git init` 并提交基线（当前工作区不是 git 仓库，无法回滚/对比） | 新增 |

---

## 一、实读 + 实探发现（附量化与代码级证据）

### 1.0 【环境级 P0 事故】Antigravity.app / Antigravity IDE.app 的 Info.plist 已被毁

- **现象**：`/Applications/Antigravity.app/Contents/Info.plist` 只剩 100 字节 JSON：
  `[{"CFBundleTypeRole":"Editor","CFBundleURLName":"Antigravity","CFBundleURLSchemes":["antigravity"]}]`；
  `Antigravity IDE.app` 同样只剩 108 字节。两者 mtime 均为 **2026-12-02 12:01:53**。
- **后果**：`codesign --verify --strict /Applications/Antigravity.app` → `invalid Info.plist (plist or signature have been modified)`。当前进程（12-01 22:46 启动）尚在内存中正常运行，但**下次冷启动可能失败或丢失 bundle 身份**（CFBundleIdentifier / CFBundleExecutable 均已不存在）。
- **根因（已定位）**：本任务 `eef3b4fb` transcript 第 7 步执行了：
  ```bash
  for app in "/Applications/Antigravity.app" "/Applications/Antigravity IDE.app" "/Applications/ChatGPT.app" "/Applications/DeepSeek Harness.app" "/Applications/Claude.app"; do
    plutil -extract CFBundleURLTypes json "$app/Contents/Info.plist"   # ← 缺 -o -，原地覆写
  done
  ```
  有 `CFBundleURLTypes` 且目录可写的两个 Antigravity 包被覆写；ChatGPT/DeepSeek 无该键未写入；Claude.app 因系统 App Management 保护未被写入（实测完好）。
- **修复路径**（需用户操作，Agent 不得自行退出宿主 App）：
  1. `Antigravity.app`：ShipIt 已暂存官方 2.37.0 更新于 `~/Library/Caches/com.google.antigravity.ShipIt/update.3ZH9vq1/Antigravity.app`（已实测 `codesign --verify --strict` 通过、Info.plist 完整）。**等本任务告一段落后退出 Antigravity 再打开**，ShipIt 会整包替换，随后执行 `codesign --verify --strict /Applications/Antigravity.app` 确认。
  2. `Antigravity IDE.app`：无暂存更新，需从官方渠道重新安装。
  3. 之后所有探查遵守 R4。

### 1.1 性能：常驻 CPU 约 10%–17%，主因是采集链路而非 UI

| 指标 | 实测值 | 方法 |
|---|---|---|
| 常驻进程累计 CPU | 运行 12m10s 累计 2m03s（**≈17% 平均**） | `ps -o etime,time` |
| 瞬时 CPU | 0% → 2.5% → 8.9% → 11.5% → 10.8% → 11.3% | `top -l 6 -s 2` |
| 单次全量采集（CLI） | 0.08–0.10 s real，1.10e9 instructions | `/usr/bin/time -l --dump-recent` |
| 4 秒 `sample` 热点 | `SessionMonitor.refreshNow` 闭包 ≈182 样本；`CodexGPTProvider.fetchLocalThreads` 54；`AntigravityProvider.collect` 41；`GrokBotProvider.collect` 30；`DateParser.parseTimestamp`（ISO8601DateFormatter）21；`FileLockProbe.modificationDate`（`attributesOfItem`）22；`inspectReplicaTail` 全量 JSON 解析 22 | `sample <pid> 4` |

成因（代码级）：
- `SessionMonitor.swift:207` 2.0s 定时器 + `:619-629` 文件事件 0.5s 去抖叠加 → 活跃期每秒最多约 2 次**全量**采集；`:302` 每次都 `includeIdleHistory: true`，即使面板收起、不在「最近」页也做全部历史计算。
- 每轮 SQLite 打开约 10 次连接（`CodexGPTProvider.swift:33-46` 内 7 次、Antigravity 2 次），每次 `sqlite3_open_v2` + 重新解析 schema（`state_5.sqlite` 的 `threads` 表有 27 个索引），用完即关（`SQLiteReader.swift:82-97`）。
- `ViewReceiptStore.swift:39-46` `recordRunningNow` 每个运行中会话每轮都 `defaults.set` 整个字典（cfprefsd IPC），`:114-125` 新 key 也立即写盘。
- `SQLiteReader.swift:167-222` `DateParser` 全局 `NSLock` + `ISO8601DateFormatter`，Antigravity 每轮 52 行 × 2 个时间戳。
- `FileLockProbe.swift:36-42` 用 `FileManager.attributesOfItem`（创建整张属性字典）取 mtime，Codex 最多 250 个 rollout、Claude 55 个 jsonl 每轮都调。
- `GrokBotProvider.swift:505-512` 每个候选 agent 每轮**整文件**读取+解析 replica JSON（最大 blob 205KB），无 mtime 缓存。
- `AntigravityProvider.swift:64` 每行读 `.pbtxt` + 2 次正则；`:121` 每个非运行行读 transcript 尾部 + 列 brain 目录 + 读所有 `*.metadata.json`。
- `CodexGPTProvider.swift:467-490` 每轮完整解析 32KB 的 `electron-thread-read-state-v1` JSON；`:244` `mergedByKey.keys.contains(where: hasSuffix)` 为 O(n²)。

UI 侧次要成本：
- `NotchShape.swift:185` `PulseDotView` 用 `TimelineView(.periodic 1/24s)`，紧凑态 + **每个运行中行**各一个 24fps 定时器，且每帧带 `.shadow`（离屏渲染）。
- `NotchIslandView.swift:7-8` 根视图 `@ObservedObject` 整个 `SessionMonitor`，`lastUpdated`、`isHoveringIsland` 等任一变化都会重算外壳 Shape 与两套内容树；`:554-558` 每次渲染新建 `DateFormatter`。
- `NotchPanel.swift:30-68 / 852-862` 鼠标移动被「HostingView 追踪区 + 全局监视器 + 本地监视器」三路同时触发 `evaluateMouseHover`；展开态全局 mouseMoved 无短路，每个事件都 `computeTargetFrame`（遍历 `NSScreen.screens`）。
- `NotchPanel.swift:1116-1124` `items` 每变一次就 `rebuildStatusMenu()` 整个重建 NSMenu。

### 1.2 状态准确度：已实测到误报

**Claude（最严重）**——`--dump-sessions` 与 Claude 官方进程注册表对比：

| 灵动岛判定 | 会话 | 官方 `~/.claude/sessions/<pid>.json` |
|---|---|---|
| running「session 管理」 | 85929058 | busy ✅ |
| running「medeo-fe」 | 87c4b21f | busy ✅（但标题错，真实标题「[修复中] 穿搭衣橱全链路只读审计」） |
| running「**[Request interrupted by user]**」 | a3c9e343 | **无进程 → 误报** |
| running「**[Request interrupted by user]**」 | 50f12f46 | **无进程 → 误报** |
| （漏）| 520028d4「[待决] medeo-fe 设计系统遵循治理计划」 | idle，进程存活 |

根因：
- `ClaudeProvider.swift:156-160` 尾部最后一条 `type == "user"` 即判 running；用户中断时 CLI 写入的 `[Request interrupted by user]` 恰是 user 消息 → 10 分钟内持续误报（`:69` `age <= 600` 窗口）。
- `:92` `age <= 3600` 才算未读、`:69` `age <= 600` 才算运行 → **违反 R2（时间窗口掩盖）**。
- `:81-83` 只要 Claude.app 在前台，就把**所有** Claude 会话本地标为已读 → 违反 R2（本地记账压制）。
- `:158` 标题取尾部窗口里第一条 user 文本 → 出现「[Request interrupted by user]」或工作区名充当标题。
- `:194-199` `decodeClaudeProjectFolder` 把所有 `-` 换成 `/`，含连字符/空格/中文的路径全部解错（如 `-Users-chaopiwang-Desktop-session---`）。
- `:10-12` 只监听 `~/.claude/projects` 顶层目录：目录级 `DISPATCH_VNODE_WRITE` 只在**条目增删改名**时触发，子目录 jsonl 追加写**不会**触发 → Claude 只能靠 2s 轮询。

**Codex/GPT**：
- `FileLockProbe.swift:45-57` `readTail` 从固定字节偏移截断后 `String(data:encoding:.utf8)`，落在多字节字符中间即返回 nil → 实测最新 30 个 rollout 中 **3 个（10%）解码失败**，这些线程的「进行中/待审批」检测整段失效。
- `CodexGPTProvider.swift:594` `mtimeAge > 900` 强制 `isRunning = false`、`:395` `active_chat_turns` 1800s 窗口 → 违反 R2；长时间静默跑的工具（如长构建）会被提前判停。
- `:588-590` 只要尾部出现过 `function_call` 就判运行，未检查是否已有对应 `function_call_output`/`task_complete`。
- `:21-23` 监听 `.codex-global-state.sqlite-wal`，但实测该库 `journal_mode=delete`，**-wal 永远不存在**，该监听项无效。

**Antigravity**：
- `AntigravityProvider.swift:121` `waitingInput` 要求 `isUnreadInApp`：用户看过一次后，即使 agent 仍在等用户回答也会降级为已读。需对照 Antigravity UI 的「需要你处理」语义再定。
- `:203-213` 只要 brain 目录任一 `*.metadata.json` 曾含 `requestFeedback: true` 就判待处理，历史计划审批过后仍可能残留（当前实测 0/77 命中，属潜在风险）。
- 实测父会话 `eef3b4fb` 状态 `IDLE` 但 `not_fully_idle=1`（子代理 `ee4addd2` 在跑）→ 被判「进行中」，与 Antigravity 侧栏表现需核对一致性。

**DeepSeek**：
- `DeepSeekProvider.swift:113` `age <= 7200` 窗口 + `:86-92` 本地 ack → 违反 R2 的风险点（DeepSeek 无原生已读，需在 R2 框架下单独定义，见 P0-A4）。

**「全部标为已看」按钮**：`NotchIslandView.swift:532-540` → `SessionMonitor.swift:563-568` 对所有 provider 写本地 ack，但 Antigravity/GPT/Grok 根本不读本地 ack → 点了无效、用户困惑。

### 1.3 对客户端的副作用：抢锁探测

- `FileLockProbe.swift:28` 对目标文件 `flock(LOCK_EX | LOCK_NB)`，成功后立即释放。
- Antigravity：每轮对 `presence/*.lock` 逐行探测（实测 55 个锁文件）。
- DeepSeek：`DeepSeekProvider.swift:201-218` 每轮遍历 `~/.dsh/sessions/*/*/session.lock` 逐个探测。
- 实证：DeepSeek Harness 内置文档写明「内核锁（`session.lock` 上的非阻塞 `flock(2)`）排除其他所有实例与进程；锁在以写模式打开既有产物时立即获取」。灵动岛持锁的瞬间若恰逢 DeepSeek 打开会话，DeepSeek 的非阻塞 flock 失败 → 可能把会话当成被别的实例占用。

### 1.4 SQLite 读取

- `SQLiteReader.swift:74-79` 普通只读打开失败时退化为 `?immutable=1`：immutable 会**完全忽略 -wal**，读到 checkpoint 之前的旧数据 → 正是「状态偶发回跳/不准」的来源之一（违反 R6）。
- `:99 + :145-151` `busy_timeout 400ms` 外加手写 20×10ms 重试，最坏单查询阻塞约 600ms。
- `.codex-global-state.sqlite` 是 rollback journal 模式：读事务持 SHARED 锁会短暂阻塞 Codex 写入，查询务必短、连接务必复用。

### 1.5 跳转链路

| 客户端 | 当前方式 | 实探到的原生能力 | 问题 |
|---|---|---|---|
| Codex | `codex://threads/<id>` ✅ | — | `activateApp` 激活不可靠（见下） |
| Grok Bot | `grokbot://app/v1/agent?id=<id>` ✅ | — | 同上 |
| Antigravity | AX 三级 | 2.36 主进程 `open-url` → 渲染进程 `deep-link` IPC；渲染端仅支持 `antigravity://open?prompt=&project=`（主页/项目）、`plugin(s)`、`customizations/marketplaces/...`、`teleport`；**无 `/c/<id>` 会话级深链**（路由 `/c/$cascadeId` 只在前端内部） | 侧栏是 TanStack Virtual 虚拟列表，可视区外的行**不在 AX 树里** → 第一级精确 AXLink 必然失败 → 掉到搜索框兜底 |
| DeepSeek | `dsh://open` + AX 标题 | `dsh://open` 仅 `focusPrimaryWindow()`（asar 源码），无会话参数；DeepSeek 进程监听 `127.0.0.1:59469`（内部 API，待研究） | 标题模糊匹配可能误点正文 |
| Claude | 仅激活 App | **`claude://code/continue?session=local_<uuid>`**、**`claude://code/needs-input?session=local_<uuid>`**（主进程 `claudeURLHandler`，校验正则 `^local_[A-Za-z0-9-]{1,64}$`） | 完全没用上 |

代码级问题：
- `SessionNavigator.swift` 全文**没有 `AXUIElementSetMessagingTimeout`**（默认 6 秒）：目标 App 卡顿时，AX 调用把 `axQueue`/主线程阻塞到秒级。`SessionMonitor.swift:510` 在主线程调用 `isAccessibilityTrusted()`，其内部 `:49-62` 会做跨进程 `AXUIElementCopyAttributeNames` 实时探测。
- `:337-350` `activateApp` 用 `NSRunningApplication.activate(options: [.activateAllWindows])`；灵动岛是 `LSUIElement` + `.nonactivatingPanel`，自身不是活跃 App，macOS 14+ 协作式激活下可能被系统拒绝 → 偶发「点了没反应/没切到前台」。
- `:549 / :636 / :857` BFS 用 `Array.removeFirst()`（O(n)）遍历 4000–8000 节点 → O(n²)；每节点 3 次跨进程 IPC（role、URL、children）。
- `:682-746` 搜索框兜底：只保存/恢复剪贴板的 `.string` 类型（图片/文件/RTF 会丢）；`:741-742` 找不到精确链接时盲按回车并**照样上报成功**，命中率无从统计。
- `:359` `pendingAXWork?.cancel()` 只能取消最外层 work item，内部 `asyncAfter` 链取消不了 → 快速连点会并发两条跳转序列。
- `:876-887` 标题模糊匹配兜底（`contains`），DeepSeek 可能点中消息正文里的同名文本。

### 1.6 事件驱动边界

- `SessionMonitor.swift:600-601` 启动时 `fileExists` 不满足的路径直接跳过（如当时不存在的 `-wal`），之后永不补挂。
- `:606-614` `O_EVTONLY` 绑定的是 inode：收到 `.delete/.rename`（原子替换写）后没有重新 open，后续事件全部丢失，只剩 2s 轮询兜底。
- Claude projects、Grok persistence、DeepSeek projcache、Antigravity annotations 都是**目录**级监听，只感知条目增删改名，感知不到文件内容追加。

### 1.7 UI 拖拽 / 液态动效

- `NotchPanel.swift:139-176` 每个 `leftMouseDragged` 同步 `setFrameOrigin`（WindowServer 立即生效），而 `dockProgress/squishScale` 由 SwiftUI 弹簧在下一次 CA commit 才上屏 → 吸附/挣脱瞬间存在 1 帧位置与形变不同步（微撕裂）。165Hz 副屏上拖拽事件频率远高于 SwiftUI 动画时钟，差异更明显。
- `:497 + :524` 进入拖拽时同一 tick 内无动画地改 `stageSize` 并 `setFrame(dragCanvas)`，从展开态拖动时会「跳一下」。
- `:409-418` `computeTargetFrame` 只用 `screen.frame` 夹取，未使用 `safeAreaInsets` / `auxiliaryTopLeftArea/RightArea` → **对刘海屏无感知**（本机无刘海，但带刘海 MacBook 上 208×30 的胶囊会被摄像头区域遮住中段）。副屏无菜单栏（visibleFrame == frame），`snapAndSavePosition` `:637` 的「吸附到菜单栏底」分支在该屏永不生效，属预期但需显式处理。
- `SessionMonitor.swift:479-503` `setHovering` 是死代码（全工程无调用），与 `NotchPanel` 的悬停逻辑并存，易误改。
- `NotchPanel.swift:1093-1124` `.receive(on: RunLoop.main)`：状态栏菜单打开（event-tracking 模式）期间回调被延后。

### 1.8 可观测性

- 全工程无 `os_signpost` / `Logger`，无跳转命中率统计，无一致性自检；`runtime_status.json` 只记 AX 诊断。
- `--dump-sessions` 不输出判定依据（哪个真相源、哪个字段触发了该 phase），排查只能靠猜。

---

## 二、分阶段优化计划

### P0：状态不准 / 跳转失败 / 卡顿（先做，逐项可独立合入）

#### P0-0 基线与环境（0.5h）
- `git init && git add -A && git commit -m "baseline before optimization"`（R7）。
- 提醒用户按 §1.0 修复两个 Antigravity 包；在 `scripts/` 增加 `check_env.sh`：对 5 个客户端执行 `codesign --verify --strict`，只读输出。

#### P0-A 状态准确度（R2 合规）
| 项 | 涉及文件 | 改造设计 | 风险 | 验证 |
|---|---|---|---|---|
| A1 Claude 运行态改用官方进程注册表 | `ClaudeProvider.swift` | 读 `~/.claude/sessions/<pid>.json`：`status ∈ {busy, idle, waiting}`、`waitingFor`（"input needed" / "dialog open" / "sandbox request" / "worker request" / "goal proposal"）、`sessionId`、`hostSessionId`、`entrypoint`、`name`；`kill(pid,0)` 校验存活，并用 `procStart` 防 PID 复用。running ⇔ `status == busy` 且进程存活；删除 `:69` 的 600s 与 `:156-160` 的「末行 user 即运行」 | 注册表字段为 CLI 内部格式，版本升级可能变 → 解析失败时回退旧逻辑并在诊断中标记 | `--dump-sessions` 与 `cat ~/.claude/sessions/*.json` 逐条一致；中断一个会话后 2s 内消失 |
| A2 删除 Claude「前台即全部已读」 | `ClaudeProvider.swift:81-83` | 删除；未读改由 P1 原生字段决定 | 无 | 切到 Claude.app 后其他会话未读不被清 |
| A3 Codex 去时间窗 + 修 function_call 判定 | `CodexGPTProvider.swift:395, 588-596` | running 真相 = `active_chat_turns` 存在 ∨ `chatgpt_async_status != 0` ∨ 自动化 RUNNING ∨（rollout 尾部 open turn 且 **ChatGPT.app 进程存活**）。`function_call` 需配对 `function_call_output`/`task_complete` 才算结束 | 客户端崩溃残留 `active_chat_turns` → 用 App 存活兜底，不用时间窗 | 长时间静默构建全程显示进行中；退出 ChatGPT.app 后立即消失 |
| A4 DeepSeek 未读语义收敛 | `DeepSeekProvider.swift:86-119` | DeepSeek 无原生已读：保留「用户点击卡片」本地回执（R2 允许的唯一例外，已在 `ViewReceiptStore` 声明），**删除 `age <= 7200` 窗口与「前台+持锁即已读」**；运行/待处理只看 `turnBoundary.openTurnStartSeq`、`plan.running/wanted`、`userQuestions.active` | 无原生已读 → 文档里明确这是「点击回执」而非已读 | 构造 3 个会话分别处于 open turn / 有问题 / 已完成，逐一核对 |
| A5 `readTail` UTF-8 安全 | `FileLockProbe.swift:45-57` | 读出 Data 后丢弃首个 `\n` 之前的残行，再用 `String(decoding:as:UTF8.self)`（容错）解码 | 无 | 对最新 30 个 rollout 解码失败数 3 → 0 |
| A6 SQLite 去掉 immutable 回退 | `SQLiteReader.swift:74-79` | 打开失败返回 nil → `CollectorCache` 复用上一帧（已有机制） | 无 | 人为删除 `-shm` 后不出现旧状态回跳 |
| A7 「全部标为已看」只作用于无原生状态端 | `SessionMonitor.swift:563-568`、`NotchIslandView.swift:532` | 仅对 `.deepseek`（及 P1 后仍无原生未读的 Claude CLI 会话）生效；无可作用项时隐藏按钮 | 无 | 点击后计数与客户端一致 |
| A8 Antigravity 待处理语义核对 | `AntigravityProvider.swift:121, 203-213` | 以 transcript 末行为准（末行是 ask_question / RequestFeedback 且之后无 user）；**去掉 `&& isUnreadInApp`** 需先对照 Antigravity UI 实测再决定；metadata 只认最新一份 | 需与 UI 对照 | 制造一个等待回答的会话，看过后仍显示「待处理」直到回答 |

#### P0-B 跳转成功率
| 项 | 涉及文件 | 改造设计 | 验证 |
|---|---|---|---|
| B1 AX 超时保护 | `SessionNavigator.swift`、`GrokBotProvider.swift` | 每个 `AXUIElementCreateApplication` 之后立刻 `AXUIElementSetMessagingTimeout(app, 0.35)`；主线程只用本地 `AXIsProcessTrusted()` 判权限，跨进程 live probe 移到后台并缓存 30s | 对挂起的目标 App（`kill -STOP`）点击，主线程无卡顿 |
| B2 激活可靠性 | `SessionNavigator.swift:337-350` | 改用 `NSWorkspace.shared.openApplication(at:configuration:)`（`activates = true`），URL 跳转统一走 `NSWorkspace.shared.open(_:configuration:)`；若需要，先 `NSApp.yieldActivation(toApplicationWithBundleIdentifier:)` | 50 次连续跳转，目标 App 全部到前台 |
| B3 Antigravity 虚拟列表定位 | `SessionNavigator.swift:454-598` | ① 项目内会话：先发官方深链 `antigravity://open?project=<projectId>` 把侧栏切到该项目（列表短、目标靠前），再精确找 AXLink；② 仍未命中：定位侧栏 `AXScrollArea`，以 `AXScrollDownByPage` 动作或写其 `AXVerticalScrollBar.AXValue` 分步滚动（每步 60ms 内重搜 `/c/<id>`），**全程不弹 Search Conversations**；③ 搜索框只作最后兜底 | 对 30 天前的会话跳转，不弹搜索框；命中率日志 ≥ 95% |
| B4 AX 遍历提速 | 同上 | 索引游标队列替代 `removeFirst()`；`AXUIElementCopyMultipleAttributeValues` 一次取 role/URL/description/children；只遍历侧栏 landmark（`AXLandmarkNavigation/Complementary`），跳过主内容 `AXWebArea` 子树 | 单次 Pass 耗时下降（打点对比） |
| B5 跳转序列可取消 + 真实成功判定 | 同上 | 引入 `jumpGeneration` 计数器，新点击使旧序列所有后续步骤失效；成功判定 = 目标窗口 AXWebArea 的 `AXURL` 含 `/c/<id>`；回车兜底后若校验失败记为 miss，**不再无条件上报成功** | 快速连点两条会话，只落到最后一条 |
| B6 剪贴板无损 | `SessionNavigator.swift:704-731` | 优先 `AXUIElementSetAttributeValue(focused, kAXValue)` 写入搜索框；必须粘贴时完整备份 `NSPasteboard.general.pasteboardItems` 的全部类型并恢复，用 `changeCount` 校验 | 剪贴板里放图片后触发兜底，图片仍在 |
| B7 DeepSeek 只做精确匹配 | `SessionNavigator.swift:847-896` | DeepSeek 只在侧栏会话行（role 过滤）做**全等**标题匹配，去掉 `contains` 模糊兜底；同时研究 `127.0.0.1:59469` 内部 API 是否有按 sessionId 打开会话的接口（只读研究，不得写入） | 不会误点正文 |

#### P0-C 卡顿与 CPU（目标：空闲 < 1%，活跃 < 3%）
| 项 | 涉及文件 | 改造设计 |
|---|---|---|
| C1 去抢锁探测（R5） | `FileLockProbe.swift`、`AntigravityProvider.swift:96`、`DeepSeekProvider.swift:201-218` | 用 libproc：`proc_listpids` 找到目标 App pid → `proc_pidinfo(PROC_PIDLISTFDS)` → `proc_pidfdinfo(PROC_PIDFDVNODEPATHINFO)` 收集该进程打开的 `*.lock` 路径集合，每轮每个 App 只扫一次，零锁竞争 |
| C2 回执存储不再每轮写盘 | `ViewReceiptStore.swift:39-46, 114-125` | `lastSeenRunningAt` 只放内存；ack/baseline 变更后 2s 去抖合并写盘；`registerBaselineIfNeeded` 也纳入裁剪 |
| C3 廉价元数据 | `FileLockProbe.swift:36-42`、`SQLiteReader.swift:167-222` | mtime 用 `stat()`/`lstat()`；时间戳手写解析（固定格式 `YYYY-MM-DD HH:MM:SS.ffffff+00:00`）或按字符串缓存 |
| C4 按 mtime 缓存解析结果 | Grok replica、Antigravity annotation/transcript、DeepSeek projcache | 缓存键 `(path, inode, size, mtime_ns)`，未变直接复用 |
| C5 历史计算按需 | `SessionMonitor.swift:297-336` | 面板收起且不在「最近」页时 `includeIdleHistory = false`；展开/切到「最近」时再补算 |
| C6 脉冲点改为 CA 驱动 | `NotchShape.swift:177-209`、`SessionRowView.swift:92-94` | 去掉 `TimelineView`，改 `.animation(.easeInOut(duration:0.9).repeatForever(autoreverses:true), value:)`，并去掉逐帧 `.shadow`（改静态光晕） |
| C7 悬停事件去重 | `NotchPanel.swift:30-68, 852-862, 890-984` | 只保留全局 + 本地监视器其一（面板内用追踪区，面板外用全局），展开态加「远离安全区」短路；`NSScreen.screens` 几何在屏幕参数变化时缓存 |
| C8 视图失效面收窄 | `NotchIslandView.swift`、`NotchPanel.swift:1116-1124` | 根视图只订阅 `motionState`，计数/横幅拆成独立的小 ObservableObject；`DateFormatter` 静态化；状态栏菜单改 `menuNeedsUpdate` 懒构建 |

**P0 整体验证**：`top -l 30 -s 2` 观察 1 分钟（目标均值 < 3%）；`sample` 4s 中 collector 样本数下降 ≥ 70%；`--selftest`（见 P2-4）全部通过。

---

### P1：Claude 全链路补全与深度集成

**本机实探到的 Claude 真相源**（Claude.app 18.19841.1，Claude Code 2.1.334）：

| 层 | 路径 | 关键字段 | 用途 |
|---|---|---|---|
| 进程注册表（CLI 与桌面托管会话都有） | `~/.claude/sessions/<pid>.json` | `pid`、`procStart`、`sessionId`（=CLI jsonl id）、`hostSessionId`（=桌面 `local_<uuid>`）、`entrypoint`（`claude-desktop` / CLI）、`status`（busy/idle/waiting）、`waitingFor`、`name`、`statusUpdatedAt`、`messagingSocketPath` | 实时运行 / 等待 |
| 桌面端会话记录 | `~/Library/Application Support/Claude/claude-code-sessions/<accountUuid>/<orgUuid>/local_<uuid>.json` | `title`、`isArchived`、`cwd`、`cliSessionId`、`turnOpenAt`（存在即回合进行中）、`lastTurnEdgeAt`、`lastFocusedAt`、`lastActivityAt`、`completedTurns`、`turnWrapUp.needsUser`（回合结束时向用户提问）、`interruptedAwaitingPerson`、`lastTurnStopped/CutShort` | 标题、归档、运行、待决、未读 |
| Cowork 会话 | `~/Library/Application Support/Claude/local-agent-mode-sessions/<acct>/<org>/…` | 结构待细查 | P1-6 |
| CLI 转录 | `~/.claude/projects/<编码路径>/<sessionId>.jsonl` | 末尾消息 | 仅作预览文本与纯 CLI 会话兜底 |
| 深链 | `claude://code/continue?session=local_<uuid>`、`claude://code/needs-input?session=local_<uuid>` | 主进程 `claudeURLHandler`，`local_` 正则校验 | 单会话精准跳转 |
| 原生「等待你」判定 | 主进程 `bka()`：`!isArchived && pendingToolPermissions.length > 0` | **仅在内存**（81 份磁盘记录均无该字段） | 只能间接获取，见 P1-3 |

注意：同一 orgUuid 会出现在多个 accountUuid 目录下（实测 3 个账号目录、记录重复）→ 必须按当前账号过滤（`~/Library/Application Support/Claude/config.json` 的 `lastKnownAccountUuid`；读取时**只取该键，勿读取或输出 `oauth:*` 等凭据字段**），再按 `sessionId` 去重。

**P1 任务**：
1. **P1-1 新 `ClaudeProvider` 三源合并**：以桌面记录为主键（`local_<uuid>`），用 `cliSessionId`/`hostSessionId` 关联进程注册表与 jsonl；纯 CLI 会话（无桌面记录，`entrypoint != claude-desktop`）以注册表 `sessionId` 为主键。过滤 `isArchived`，以及 `claude -p`/SDK 等非交互会话（注册表 `kind != interactive`）。
2. **P1-2 Phase 规则（R2 合规）**：
   - running：注册表 `status == busy` 且进程存活；或桌面记录 `turnOpenAt != nil` 且 Claude.app 存活。
   - waitingInput：注册表 `status == waiting`（含 `waitingFor`）；或桌面记录 `turnWrapUp.needsUser` 非空且 `lastFocusedAt < lastTurnEdgeAt`；或 `interruptedAwaitingPerson == true`。
   - completedUnread：桌面记录 `lastTurnEdgeAt > lastFocusedAt` 且非运行。**这是对侧栏未读点的推断，必须用 P1-5 的校准工具与 Claude 侧栏逐条比对后才能宣称 100% 一致**。
   - 纯 CLI 会话无原生未读：只显示运行/等待，不造未读。
3. **P1-3 工具审批阻塞（`pendingToolPermissions`）的获取**：内存态，三条路线按优先级实测——
   a) 桌面托管会话审批时观察 `~/.claude/sessions/<pid>.json` 的 `status/waitingFor` 是否变为 waiting（SDK 模式下可能仍是 busy）；
   b) 若 a 不成立：在用户**明确同意**后，于 `~/.claude/settings.json` 注册 `PermissionRequest` / `Notification` / `Stop` hooks，把事件写入 `~/Library/Application Support/SessionIsland/claude-events/<session_id>.json`（属于修改用户全局配置，必须先征得同意，且提供一键卸载）；
   c) 兜底：读取 Claude.app 的 AX 侧栏行描述（只读）。
4. **P1-4 精准跳转**：桌面会话 → `claude://code/continue?session=local_<uuid>`；处于 waitingInput 的 → `claude://code/needs-input?session=local_<uuid>`；纯 CLI 会话 → 由注册表 pid 沿 `ppid` 链（`proc_pidinfo(PROC_PIDTBSDINFO)`）找到宿主终端/IDE 的 `NSRunningApplication` 并激活（Terminal/iTerm/VS Code 等）。
5. **P1-5 校准工具**：`SessionIsland --calibrate-claude` 输出每个会话的原始字段 + 推断 phase；用户对照 Claude 侧栏标注，误差用例沉淀为测试 fixture。
6. **P1-6 Cowork 会话**：解析 `local-agent-mode-sessions`，规则同 bka() 的 cowork 分支（排除 `sessionType == "agent"`）。跳转路由主进程为 `/${Cowork}/<id>`，对应深链格式需实测确认后再接入。
7. **监听**：用 FSEvents 监听 `~/.claude/sessions`、桌面记录目录、`~/.claude/projects`（递归、文件级）。

**风险**：Claude 内部文件格式无公开契约 → 解析全部容错、字段缺失降级并在诊断中标红；深链需要 Claude.app 设置中的「entry points」开启（`vki()` 校验，关闭时深链被忽略）→ 跳转后校验 Claude 是否到前台，失败则退回激活 App。

**验证**：用 3 个真实会话（运行中 / 审批中 / 已结束未看）逐项比对灵动岛与 Claude 侧栏；深链 20 次跳转全部落到目标会话。

---

### P2：底层性能与架构重构

1. **P2-1 真正事件驱动**：新建 `FileEventHub`，用 `FSEventStreamCreate` + `kFSEventStreamCreateFlagFileEvents | NoDefer | WatchRoot`，latency 0.15s，监听各 Provider 声明的根目录（递归，天然覆盖 atomic rename / `-wal` 新建 / 子目录追加）；事件按路径前缀映射为 provider 脏标记，只重采脏 provider；2s 轮询降为 15s 兜底 + App 切换触发。
2. **P2-2 SQLite 增量**：每个库一条常驻只读连接（串行队列持有），每轮先执行 `PRAGMA data_version`，未变则整库跳过；Codex 的 `electron-thread-read-state-v1` 等大 JSON 按 data_version 缓存；`.codex-global-state.sqlite`（rollback 模式）读事务保持最短。
3. **P2-3 Provider 协议化 + 并发**：`protocol SessionProvider { kind; watchRoots; collect(ctx, dirty) async -> ProviderResult }`，`ProviderResult` 携带 items + diagnostics（耗时、所用真相源、降级原因）；`withTaskGroup` 并发，单 provider 超时 300ms 复用上一帧。AX 相关（Grok 侧栏、跳转）收敛到一个 `AXService` actor，统一超时、元素缓存（按 pid + window number）、`AXObserver` 监听 Grok 侧栏变化取代 4.5s 轮询。
4. **P2-4 测试与观测**：
   - `Tests/SessionIslandTests`：每个 provider 一组 fixture（脱敏样本 DB/JSON/jsonl）+ 期望 phase 的 golden 测试；新增 `swift test` 进构建脚本前置步骤。
   - `os_signpost`（subsystem `com.chaopiwang.SessionIsland`，category `collect`/`jump`/`ui`）给每个 provider 采集、每次跳转各阶段打点，可直接在 Instruments 看。
   - 跳转日志：`~/Library/Application Support/SessionIsland/metrics/jumps.jsonl`（provider、命中层级、耗时、是否校验成功），`--jump-stats` 汇总命中率。
   - 一致性自检：`--selftest` 把灵动岛结果与各端原生真相（Claude 注册表、Antigravity DB status、Codex active_chat_turns、Grok roster、DeepSeek turnBoundary）逐条比对，不一致即非 0 退出；`--dump-sessions --explain` 输出每条判定依据。
   - CI 式门禁：`build_and_install.sh` 先跑 `swift test` + `--selftest`，失败不安装（R1：安装方式保持原地替换 + 正式签名）。
5. **P2-5 窗口几何与动效统一**：
   - `ScreenGeometry` 缓存：`frame`、`visibleFrame`、菜单栏高度（`frame.maxY - visibleFrame.maxY`，副屏为 0）、`safeAreaInsets.top`、`auxiliaryTopLeftArea/RightArea`（刘海两侧可用区）、`backingScaleFactor`；`didChangeScreenParametersNotification` 时刷新。
   - 刘海屏：紧凑胶囊宽度 ≥ 刘海宽 + 两侧耳朵，高度对齐 `safeAreaInsets.top`，内容排在 aux 区域；非刘海屏保持现状。
   - 拖拽：用 macOS 14 `NSView.displayLink(target:selector:)` 把拖拽位移合并到显示器刷新节拍；窗口 frame 与 `dockProgress/squishScale` 在同一 `CATransaction` 内提交（或吸附/挣脱瞬间改用 `NSAnimationContext` 驱动窗口 + 同时长的 SwiftUI 动画），消除 1 帧错位；跨 60Hz/165Hz 屏时随 displayLink 自动切换节拍。
   - 进入拖拽：先在旧画布内用 0.12s 动画收缩 `stageSize`，完成后再 `setFrame(dragCanvas)`，避免「跳一下」。
   - 删除 `SessionMonitor.setHovering` 死代码，悬停状态机只留 `IslandWindowController` 一处。
   - 每次改动后跑 R3 自检：`CGWindowListCopyWindowInfo` 取窗口 bounds，与 `motionState.stageSize` 及屏幕坐标比对，静止态误差必须为 0。

---

## 三、推荐实施顺序与验收清单

1. P0-0 → P0-A5/A6（零风险修复）→ P0-C1/C2/C3（去抢锁、降 CPU）→ P0-A1/A2/A3/A4/A7/A8 → P0-B1/B2 → P0-B3–B7 → P0-C4–C8
2. P1-1 → P1-2 → P1-4 → P1-5 校准 → P1-3 → P1-6
3. P2-4（先建测试与打点，后续重构才有护栏）→ P2-2 → P2-1 → P2-3 → P2-5

每完成一个编号：`swift build -c release` 通过 → `scripts/build_and_install.sh`（原地替换 + 正式签名）→ `codesign --verify --strict /Applications/SessionIsland.app` → `--dump-sessions` 与原客户端对照 → git 提交（信息带编号）。

验收硬指标：
- 状态：五端 `--selftest` 全绿；Claude 不再出现「[Request interrupted by user]」类误报。
- 跳转：`--jump-stats` 各端命中率 ≥ 95%，Antigravity 不弹搜索框比例 ≥ 90%，Claude 100% 落到目标会话。
- 性能：空闲 CPU < 1%，活跃 < 3%；任意跳转主线程无 > 50ms 卡顿（signpost 验证）。
- 几何：静止态窗口 bounds 与黑色轮廓 0 像素误差（R3）。
