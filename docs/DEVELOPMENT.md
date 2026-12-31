# Tiquota 开发文档

> 状态：阶段 1 到 5 已完成。最后更新：2026-12-31
>
> 文中标有「实测」的结论来自本机环境：macOS 27.3.1、Claude Code 2.1.358、codex-cli 0.180.0、agy 1.6.6。标有「待验证」的内容还没有数据支撑，实现前必须先确认。

## 1. 目标与范围

Tiquota 是一个 macOS 原生菜单栏应用，用来查看 AI 编程工具的额度、本地用量、成本和生成速率。

### 1.1 首版功能

| 编号 | 功能 | 说明 |
|---|---|---|
| F1 | 用量查询 | 显示 Claude、Codex、Antigravity 的 5 小时和每周额度，刷新频率可设置 |
| F2 | 本地会话分析 | 按日期、项目、模型、会话统计 token 和成本 |
| F3 | 价格表 | 在后台自动更新，用来计算成本，界面上不显示 |
| F4 | 实时速率 | 显示活跃会话的 tok/s 和 tok/min |
| F5 | 可扩展 | 新增一家工具时不改核心模块和界面主流程 |

### 1.2 不做的事

- 不读取、保存或刷新任何一家的登录凭据，不导入浏览器 Cookie。
- 不拦截网络流量，不做本地代理。
- 不修改 Claude、Codex、Antigravity 的配置文件和会话数据。
- 首版不做多账号切换、多设备同步、桌面小组件。

### 1.3 默认决定

以下几项按默认值推进，可以随时调整。

| 事项 | 默认值 |
|---|---|
| 分发方式 | 在 GitHub Releases 发布，MIT 许可证。使用自签名证书，没有经过 Apple 公证，首次打开需要手动放行 |
| 最低系统版本 | macOS 26 |
| 构建工具 | 不装 Xcode，使用 Command Line Tools 和 SwiftPM |
| 界面语言 | 简体中文，文案集中管理，方便以后加语言 |
| 默认刷新间隔 | 5 分钟 |

## 2. 技术选型

| 部分 | 选择 | 理由 |
|---|---|---|
| 语言 | Swift 6，开启严格并发检查 | 原生，编译期发现数据竞争 |
| 界面 | SwiftUI，菜单栏和面板用 AppKit（`NSStatusItem`、`NSPanel`） | 菜单栏文字需要精细控制和高频更新 |
| 图表 | Swift Charts | 系统自带 |
| 存储 | 系统 SQLite3 | 数据量适合，读 Antigravity 会话库也要用到 |
| 文件监听 | FSEvents | 可以递归监听目录 |
| 解压 | 内置 zstd 解码器 C 源码 | 系统的 Compression 框架没有公开 zstd 支持（实测） |
| 测试 | Swift Testing | 不装 Xcode 也能运行（实测） |

除 zstd 外不引入第三方依赖。

### 2.1 不装 Xcode 的构建限制

- macOS 27 SDK 把 `@State` 改成了宏，Command Line Tools 没有带对应插件，编译会失败（实测）。
- 构建脚本固定使用 `/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`。该 SDK 下 `MenuBarExtra`、`@State`、`@Observable`、Charts 和 Swift Testing 的最小工程可以编译并通过测试（实测）。
- 编译器自动查找宏插件不可靠，编译测试时可能报 `plugin for module 'TestingMacros' not found`。`scripts/test.sh` 已显式加载该插件，所以要用脚本运行测试，不要直接用 `swift test`。
- 没有 SwiftUI 预览，也不能使用 27 SDK 新增的 API。以后安装 Xcode 时，工程结构不用改。

### 2.2 自己写还是参考开源

自己搭骨架，难啃的部分参考或移植开源代码，不 fork 整个项目。CodexBar 约 30 万行 Swift，大部分功能用不上；token-monitor 是 Electron 项目，只能借鉴算法。

| 部分 | 做法 |
|---|---|
| 灵动岛、菜单栏、分析窗口 | 自己写，样式参考 QuotaView |
| Provider 协议、调度、存储 | 自己写 |
| 三家额度查询 | 自己写，错误关键词参考 CodexBar |
| Claude、Codex 日志解析 | 自己写，完成后对照 CodexBar 的实现和测试查漏 |
| 价格与成本 | 自己写，数据用 LiteLLM |
| 实时速率 | 用 token-monitor 的算法，以 Swift 重写 |
| Antigravity 会话解析 | 移植 CodexBar 的相关代码 |
| zstd 解码 | 直接用 CodexBar 内置的官方 C 源码 |

CodexBar 和 token-monitor 都是 MIT 许可，zstd 是 BSD 许可。移植的文件在开头注明来源，许可证统一放在 `Resources/THIRD_PARTY_NOTICES.md`。

## 3. 总体架构

```text
┌──────────────────────────── Tiquota（App）─────────────────────────────┐
│  灵动岛        菜单栏面板      分析窗口        设置                     │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ @Observable 状态（主线程）
┌───────────────────────────────┴──────── TiquotaCore ───────────────────┐
│  QuotaScheduler    LogIngestor     RateTracker     PricingCatalog      │
│  定时查额度        增量读日志      计算速率        价格与成本          │
│                         UsageStore（SQLite）                           │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ 协议：QuotaSource / SessionLogSource
┌───────────────────────────────┴────── TiquotaProviders ────────────────┐
│        Claude               Codex               Antigravity            │
└───────────────┬───────────────────────────────────┬────────────────────┘
          官方 CLI（查额度）              本地会话日志（只读）
```

额度和日志是两条独立的数据流，一条出错不影响另一条。

### 3.1 目录结构

```text
Package.swift
Sources/
  CZstd/                 zstd 解码器和许可证
  TiquotaCore/           数据模型、调度、存储、价格、速率、应用更新；不依赖 SwiftUI
  TiquotaProviders/
    Claude/  Codex/  Antigravity/
    ProviderRegistry.swift
  tiquotactl/            命令行工具，没有界面时查看和验证数据
  TiquotaUI/             灵动岛、菜单栏、设置和应用状态；拆成库以便测试
  Tiquota/               应用入口
Tests/
  TiquotaCoreTests/  TiquotaProvidersTests/  TiquotaUITests/
Resources/
  Info.plist  THIRD_PARTY_NOTICES.md  首次打开说明.txt
scripts/
  build.sh  test.sh  install.sh  release.sh 等，见 11.1
docs/
```

依赖方向固定为 `Tiquota → TiquotaUI → TiquotaProviders → TiquotaCore`，不允许反向引用。

## 4. Provider 扩展机制

每家工具由一个描述对象和几种可选能力组成。只支持其中一种能力的工具也能接入。

```swift
public struct ProviderDescriptor: Sendable {
    public let id: ProviderID            // "claude" / "codex" / "antigravity"
    public let displayName: String
    public let command: String           // 命令行程序的名称，例如 "agy"
    public let quota: (any QuotaSource)?
    public let logs: (any SessionLogSource)?
    public let titles: (any SessionTitleSource)?   // 会话标题
}

public protocol QuotaSource: Sendable {
    /// 查询一次额度。实现方负责超时和取消，不得弹出登录界面。
    func fetch() async throws(QuotaError) -> QuotaSnapshot
}

public protocol SessionLogSource: Sendable {
    var provider: ProviderID { get }
    /// 解析规则变化时加 1，已有文件会自动重新解析。
    var parserVersion: Int { get }
    /// 价格表中的供应商，只在这些供应商里查价。
    var priceVendors: [String] { get }
    /// 需要监听的目录，不存在的目录由调用方忽略。
    var roots: [URL] { get }
    /// 实际监听的目录，默认与 roots 相同。
    var watchedDirectories: [URL] { get }
    func canParse(_ file: URL) -> Bool
    /// 与日志属于同一份数据的附属文件，例如 SQLite 的 -wal，以及反向查找。默认没有。
    func companions(of file: URL) -> [URL]
    func owner(ofCompanion file: URL) -> URL?
    /// 从上次的位置继续解析，返回新事件和新位置。同一输入重复解析，结果必须相同。
    func parse(_ file: URL, from cursor: LogCursor?) throws -> ParsedBatch
    /// 读到这个位置时会话所处的状态。不支持时返回 nil。
    func activity(of file: URL, at cursor: LogCursor) -> SessionActivity?
}
```

新增一家工具的步骤：

1. 在 `TiquotaProviders` 下新建目录，实现需要的协议。
2. 在 `ProviderRegistry` 注册。
3. 补充样本和测试。

设置页、面板和统计都从注册表生成，不写死工具名称。

## 5. 数据模型

```swift
public struct QuotaSnapshot: Sendable {
    public let provider: ProviderID
    public let windows: [QuotaWindow]
    public let capturedAt: Date?         // 数据的采集时间，可能早于查询时间，见 6.1；nil 表示未知
}

public struct QuotaWindow: Sendable, Identifiable {
    public let id: String                // 例如 "session"、"codex-primary"、"gemini-5h"
    public let group: String?            // 额度分组，例如 "Gemini Models"；只有一组时为 nil
    public let label: String             // 按窗口长度生成，例如“5 小时”“每周”
    public let usedPercent: Double?      // nil 表示未知，不能当作 0
    public let resetsAt: Date?
    public let duration: TimeInterval?   // 秒
}

public struct UsageEvent: Sendable {     // 一次模型响应
    public let provider: ProviderID
    public let key: String               // 去重键，见 7.2
    public let sessionID: String
    public let projectPath: String?
    public let model: String
    public let endedAt: Date
    public let startedAt: Date?          // nil 时不参与速率计算
    public let tokens: TokenCounts
    public let priceTags: [String]       // 影响单价的标记，例如 "priority"、"fast"、"us"
}

public struct TokenCounts: Sendable {    // 各项互不重叠
    public var input: Int                // 不含缓存
    public var cacheRead: Int
    public var cacheWrite: Int           // 默认时长；Claude 为 5 分钟
    public var cacheWrite1h: Int
    public var output: Int               // 含推理 token
    public var reasoning: Int            // output 的子集，只用于展示
}

public struct SessionActivity: Sendable { // 一个日志文件当前的状态
    public let provider: ProviderID
    public let sessionID: String
    public let projectPath: String?
    public let model: String?
    public let phase: SessionPhase       // generating / runningTool / idle
    public let since: Date               // 进入当前状态的时间
    public let updatedAt: Date           // 最后一条日志的时间
    public let isSubtask: Bool           // 子任务与主会话共用会话 ID
}
```

额度数据来自外部程序，`QuotaWindow` 创建时统一检查范围：百分比、窗口长度、重置时间不合理时一律视为未知，不能崩溃，也不能显示成 0%。

各家日志的统计口径不同，**必须在 Provider 内部换算成上面的口径**，核心模块不处理差异。

## 6. F1 用量查询

### 6.1 数据来源

| 工具 | 命令 | 返回格式 |
|---|---|---|
| Claude | `claude -p "/usage" --output-format json --no-session-persistence --setting-sources= --strict-mcp-config` | JSON，额度在 `result` 文本里 |
| Codex | `codex app-server`，依次发送 `initialize`、`initialized`、`account/rateLimits/read` | JSON-RPC |
| Antigravity | `agy usage --json` | JSON，额度在 `command.data.groups` |

Claude 和 Antigravity 的查询本身都不消耗 token（实测，返回的用量为 0）。

**Claude**

- `--setting-sources=` 不能省。不加时每次查询都会触发用户配置的 `SessionStart` hook，加上后不触发，额度照常返回（实测）。
- `--strict-mcp-config` 也不能省。只加 `--setting-sources=` 时仍会加载 2 个 MCP 服务，两者都加后为 0 个（实测）。
- 需要解析的文本格式如下。标签、百分比、重置时间分别提取，年份和时区都可能出现：

  ```text
  Current session: 23% used · 4h 39m of 5h · resets Dec 30 at 6:40pm (Asia/Taipei)
  Current week (all models): 6% used · day 3 of 7 · resets Jan 4, 2027 at 4am (Asia/Taipei)
  ```

- **断网时不报错，而是返回本地缓存**（实测）。所以采集时间取自 `~/.claude.json` 的 `cachedUsageUtilization.fetchedAtMs`，不能用查询时间。该文件含账号信息，只解码这一个字段。读取失败时显示“采集时间未知”，不能用查询时间代替。联网时，几十秒内的缓存会直接复用，更旧的会重新拉取。
- **未登录时退出码仍为 0，`is_error` 为 false**，只是内容换成了 `Estimated cost: …` 的费用统计（实测）。使用 API Key 时预计相同，所以提示为“未登录订阅账号，或正在使用 API Key”。
- `/usage` 后半部分是用量分析，也含有很多百分比。只识别以 `Current session` 或 `Current week` 开头的行。
- 文本格式没有稳定性承诺。解析不到任何额度行时返回 `unrecognizedFormat`，界面提示格式变化，不显示 0%。

**Codex**

- 使用 `rateLimits.primary` 和 `secondary`，窗口长度取 `windowDurationMins`，不按字段名推断。
- `rateLimitsByLimitId` 中的其他额度作为附加窗口显示。
- 未登录时返回错误 `codex account authentication required to read rate limits`（实测）。
- 会话日志的 `token_count` 事件也带 `rate_limits`。解析日志时顺便更新额度，以采集时间较新的为准。

**Antigravity**

- 返回的是剩余比例 `remaining_fraction`，换算为 `已用 = 1 - 剩余`。
- 按 `groups[].buckets[]` 展示，Gemini 与 Claude/GPT 是两组独立额度。
- 比例明显超出 0–1 时视为未知；`status` 存在且不是 `SUCCESS` 时按失败处理。
- 环境变量加 `AGY_CLI_DISABLE_AUTO_UPDATE=true`，避免后台查询触发自动更新。
- 断网时退出码为 1，原因在标准错误里（实测）。未登录时的输出尚未实测，关键词参考自 CodexBar。

### 6.2 子进程规范

- **查找可执行文件**：从 Finder 启动的应用拿不到终端的 `PATH`。依次查找用户设置的路径、`~/.local/bin`、`/opt/homebrew/bin`、`/usr/local/bin`，最后查找登录 shell 的 `PATH`。手动指定的路径无效时直接报错，不换用其他版本。
- **环境变量**：通过登录 shell 读取一次并缓存，只传递白名单内的变量。代理设置常写在 `.zshrc` 里，不读取会导致从 Finder 启动后无法联网。代理变量整组取自同一来源，不能混用。
- **隔离**：工作目录用专用空目录，关闭标准输入，避免把用户项目的配置带进来。每个子进程在独立会话中运行，没有控制终端，无法弹出登录提示。
- **限制**：Claude 和 Codex 超时 30 秒，Antigravity 超时 60 秒，输出上限 1 MB。超时后结束整个进程组。对话类查询拿到回复后不再受超时和输出上限影响。
- **错误分类**：先判断代理错误，再判断未登录。代理的 407 错误也含有 `authentication required`，顺序反了会误报为未登录。
- **日志**：不记录原始输出，其中可能有账号信息。

### 6.3 调度

- 可选间隔：手动、1、2、5、15、30 分钟。手动模式只在启动时查一次。有一个全局值，每家可以单独覆盖。
- 同一家同时只允许一个查询，重复触发会合并到进行中的查询。
- 各家查询时间错开几秒，避免同时启动多个进程。
- 连续失败时间隔翻倍，上限 60 分钟；成功或手动刷新后恢复，手动刷新合并到进行中的查询时也一样。
- 系统睡眠时暂停。唤醒后等网络恢复，再补查一次。断网期间失败的查询，联网后立即重试，不等退避时间。
- 某个窗口到达重置时间后，安排一次查询，不直接把界面归零。
- **休眠**：默认 30 分钟没有会话后停止定时查询，可以改为 15 分钟、1 小时、2 小时或不休眠。是否休眠由 `AppModel` 根据 `LiveMonitor` 判断，启动后和会话消失后开始计时，之后系统睡眠的时间也算在内；睡眠前还有会话时，从唤醒后会话消失算起。停用的工具不算；数据库无法使用时不知道有没有会话，不休眠。
  - 出现新会话时立即醒来，补查已经到期的工具。
  - 休眠时窗口重置后仍要查询，否则额度用完后等恢复的人收不到通知。查询失败或 CLI 返回旧缓存时继续重试，间隔随重置后的时间变长，上限 60 分钟；查到新额度后停止。
  - 休眠时打开面板，补查已经到期的工具，但不醒来。手动刷新不受影响。
  - 只能看到本机的会话。在网页或其他电脑上使用时，休眠期间的额度变化要等打开面板或手动刷新才会显示。

### 6.4 额度提醒

判断规则在 `QuotaAlertTracker`，由 `AppModel` 在额度变化时调用。

- 同一个周期里，每个阈值只提醒一次；一次跨过多个阈值时只提醒最低的。
- 只有提醒过的额度才通知恢复。进入新周期，或者周期中途回升到 90% 以上（服务端提前重置），才算恢复。只回升一部分时重新开始判断，但不通知。
- 新周期按重置时间判断：到了原来的重置时间，并且新的重置时间推后了半个周期以上。重置时间会有一两分钟误差，不能只看是否变化。
- 已过重置时间的数据、比上次更早的缓存都不参与判断。
- **能显示的时候才生成提醒**：界面调用 `nextAlert` 按最新额度取一条，显示完再用 `finishAlert` 记为提醒过。锁屏、息屏、没有刘海、面板已展开、没有通知权限或中途退出时都不算提醒过，之后会按当时的额度补上。所以不需要队列，也不会显示过时的内容。
- 灵动岛和系统通知分别记录，互不影响。记录保存在应用设置里，重新启动后不会重复提醒。关闭提醒时清空。
- 默认开启，阈值为剩余 25% 和 10%，与界面变黄、变红的界线一致。停用的工具不提醒。
- 灵动岛提醒显示 6 秒，鼠标停在上面时不收起，点击后打开对应工具的用量页。
- 系统通知默认关闭，首次开启时请求权限。没有应用包时系统不提供通知，访问通知中心会崩溃，所以要先判断。

### 6.5 状态与错误

| 状态 | 界面表现 |
|---|---|
| 正常 | 百分比、重置倒计时、更新时间 |
| 查询失败，有旧数据 | 保留旧数据并变灰，显示采集时间和原因 |
| 未安装 CLI | 提示未找到命令，可手动指定路径 |
| 未登录 | 提示在终端登录，应用不发起登录 |
| 格式无法识别 | 提示 CLI 格式可能已变化，显示 CLI 版本 |

## 7. F2 本地会话分析

### 7.1 读取流程

1. 启动时扫描全部目录，对比文件记录，只处理新增或变化的文件。最近修改过的先处理，每批 12 个，批次之间可以插入刚刚变化的文件，所以首次扫描不会挡住实时更新。
2. FSEvents 监听目录，延迟设为 0.3 秒。
3. 从上次的字节位置继续读，只处理以换行结尾的完整行，剩余部分留到下次。
4. 事件和读取位置在同一个 SQLite 事务中写入，崩溃后不会丢失或重复。
5. 只有文件变长、且已读部分没有变化时才接着读；变短、等长改写或 inode 变化时，从头重新解析。去重键保证结果不会翻倍。判断方法是比较读取位置之前 1 KB 内容的 SHA-256 摘要，数据库只保存摘要。
6. 每 10 分钟做一次低优先级全量检查，弥补漏掉的文件事件。

行的类型只看顶层的 `type` 和 `payload.type`，由一个小型扫描器读取，不解码整行。不能用搜索字符串的方式判断：工具参数里可能有同名字段，字段顺序也可能变化。

单行解析失败时跳过并计数，不中断整个文件。日志字段一律按可选处理，未知类型直接忽略。

### 7.2 各家解析规则

#### Claude

- 位置：`~/.claude/projects/**/*.jsonl`，包含 `subagents` 子目录；设置了 `CLAUDE_CONFIG_DIR` 时使用该目录。
- 会话的项目取开始时的目录，中途切换目录不影响归属。
- 用量来自 `type == "assistant"` 的 `message.usage`，忽略模型为 `<synthetic>` 的记录。
- **必须去重**。一条响应会按内容块写成多行，每行都带完整用量。去重键为 `message.id + requestId`，重复时更新而不是累加。不去重时输出 token 会多算约 2.6 倍（实测）。
- 缓存写入分为 `ephemeral_5m_input_tokens` 和 `ephemeral_1h_input_tokens`，两者单价不同，分开保存。
- `usage.speed` 为 `fast`、`usage.inference_geo` 为 `us` 时单价不同，记为价格标记。
- `cost-state` 记录带有官方计算的成本，只用于对账，不计入统计。
- **日志不包含后台请求**。Claude Code 的一部分内部请求（多为重读已缓存的上下文）不写响应记录，只计入官方成本。本机 139 个会话中，日志覆盖官方成本的 92.1%（实测），所以统计出的 Claude 成本会偏低约 8%。这是数据源的限制，不是计算误差。联网搜索按次收费，也不在日志里。

#### Codex

- 位置：`~/.codex/sessions/**` 和 `~/.codex/archived_sessions/*`；设置了 `CODEX_HOME` 时使用该目录。
- 格式有 `.jsonl` 和 `.jsonl.zst`。本机 868 个文件中有 851 个是压缩格式（实测）。压缩文件整体流式解压，不做断点续读。
- 新格式：读取 `token_usage_record`，去重键为 `response_id`。
- 旧格式：用 `token_count` 的 `total_token_usage` 相邻差值，累计值不变时忽略。
- **两种格式要逐条区分，不能按文件区分**（实测）。新版本在每条 `token_usage_record` 之后都会再写一条 `token_count`，17755 条全部一一对应，跳过即可；但旧会话用新版本继续时，同一文件前半段只有旧格式，本机有 16 个这样的文件。
- 文件里第一条累计值可能包含之前的历史（27 个文件，实测），此时使用 `last_token_usage`，不能直接当成增量。
- 旧格式没有响应 ID，去重键由“最初的会话 ID + 重置次数 + 全部累计值”组成。最初的会话取自文件开头最后一条 `session_meta`，多级分叉时复制的历史也不会重复统计。本机没有带旧格式历史的分叉会话，这条规则只用构造的样本验证过。
- `raw_response_completed` 是自动审查等旁路请求。本机 20 条中有 19 条没有在别处记录（实测），所以计入统计，按响应 ID 去重。
- `token_usage_record` 可能没有 `model` 字段，此时取最近一条 `turn_context` 的模型。
- 服务等级取自 `thread_settings_applied` 的 `service_tier`。`priority` 的单价是标准价的 2 倍，不处理会低估成本。
- `input_tokens` 包含 `cached_input_tokens`，要减去后再存；`output_tokens` 已包含推理 token。
- `cache_write_input_tokens` 按包含在 `input_tokens` 内处理。本机 17768 条记录都满足 `total = input + output`，但该字段全部为 0，没有实际数据可以验证。
- 自动审查使用的模型名 `codex-auto-review` 没有公开价格，显示“未定价”。
- 会话归档后文件会移动并压缩，靠会话 ID 和响应 ID 去重，不依赖路径。

#### Antigravity

- 位置：`~/.gemini/{antigravity-cli,antigravity-acp,antigravity}/conversations/*.db`，以及 T3 Code 为每个账号单独建立的 `~/.t3/userdata/providers/antigravity/*/antigravity-acp/conversations/*.db`。
- 每个会话一个 SQLite 文件，内容是未公开的 protobuf。以下结论用本机 139 个会话、4796 次响应核对过（实测）。

  | 位置 | 含义 |
  |---|---|
  | `steps.metadata` 的 `1` / `6` / `8` | 开始、首字、结束时间 |
  | `steps.metadata` 的 `9` | 本次响应的用量，字段同下 |
  | `gen_metadata.data` 的 `1.4` | 用量：`1` 模型编号，`2` 输入，`3` 输出（含推理），`4` 缓存写入，`5` 缓存读取，`9` 推理，`10` 正文，`11` 响应 ID |
  | `gen_metadata.data` 的 `1.19` | 模型名 |
  | `trajectory_metadata_blob.data` 的 `1.1` | 工作目录 |

- `9 + 10 = 3` 在全部记录中成立；两张表按响应 ID 对应，各项用量完全一致。用量和时间取自 `steps`，模型名取自 `gen_metadata`。
- 压缩上下文的请求（`step_type` 23）只在 `steps` 里有，按模型编号找模型名。
- `step_type`：14 用户输入，15 模型响应，17 出错，23 压缩上下文，132 工具。`status`：3 完成，6 取消，7 失败。
- 模型名要去掉 `-high` 等推理强度后缀才能查到价格。`gemini-4-neon-c` 与 `gemini-4-neon` 的模型编号相同，按后者计价。
- 会话进行中时新内容先写入 `-wal`。主文件和 `-wal` 作为同一个会话处理：任何一个变化都重新解析，记录只归属主文件。
- `-wal` 为空时主文件不会变化，用 `immutable=1` 打开，不加锁，读完核对期间没有写入；其他情况用普通只读方式，全部查询放在一个读事务里。不修改对方的数据，但后一种方式 SQLite 可能更新用于协调的 `-shm`。
- T3 Code 的账号目录会增加，所以监听它们的上级目录。
- FSEvents 要等写入方关闭文件才会通知（实测），而 `-wal` 在会话期间一直打开。所以对一天内修改过的文件另用 kqueue 监听，最多 48 个，对三家都有效。
- 会话状态由最后一步推断，还没有在进行中的真实会话上验证。

### 7.3 存储

数据库位于 `~/Library/Application Support/Tiquota/tiquota.sqlite`，使用 WAL 模式。

| 表 | 主要字段 | 用途 |
|---|---|---|
| `usage_event` | `provider, key`（联合主键）、来源文件、会话、项目、模型、起止时间、各类 token、`price_tags`、`cost_usd`、`price_rev` | 每次响应一行 |
| `log_file` | 路径、inode、大小、修改时间、字节位置、内容摘要、解析器版本和状态 | 增量读取 |
| `quota_sample` | 工具、窗口、已用百分比、重置时间、采集时间 | 额度历史，供以后分析消耗速度 |

- 会话列表由 `usage_event` 汇总得出，不单独建表。
- 键相同时：同一会话的时间范围取并集，token 取更完整的一份；不同会话说明是分叉复制的历史，归最早的会话。结果与读取顺序无关。
- 时间按 UTC 保存，按本地时区的自然日统计。
- 解析规则变化时提高解析器版本号，自动重新解析对应文件，并替换这些文件之前产生的记录。token 没有变化的记录保留原来的成本，只有去重键变化时也一样。
- 应用和命令行可以同时使用数据库。切换 WAL 模式不受 `busy_timeout` 保护，要自己重试（实测）。
- 源日志被清理后，已经入库的统计仍然保留。
- 额度历史只在数值变化时写入，保留 90 天。
- `session_id` 有索引：有会话在工作时，每秒都要查询它们的累计 token，加索引后从 3.1 毫秒降到 0.09 毫秒（实测，3.5 万行）。
- **重新扫描**从头解析全部日志，保留源日志已删除的统计和没有变化的历史成本，与扫描排队执行。已用本机日志验证，三家的请求数、成本和 token 与原来一致（实测）。不提供清除数据：Claude Code 会清理 30 天前的日志，这部分统计只剩本应用里有。

**隐私**：不保存提示词、回复、工具参数、账号信息。项目路径只存在本地。会话标题可能来自提示词，只留在内存里，不写入数据库。

### 7.4 明细窗口

- 时间范围：今天、7 天、30 天、自定义（起止日期都包含）。筛选：工具、项目、模型。
- 总计：成本、token、请求数、缓存命中率。
- 趋势：按工具堆叠的柱状图，可切换成本和 token。62 天以内按天，370 天以内按周，更长按月。
- 明细：项目、模型、会话三个表格，支持排序和导出 CSV。项目和会话较多时只列前几名，其余合并成一行，点击展开。
- 数据库按“日期、会话、项目、模型”汇总后一次读出（实测全部历史约 1100 行、30 毫秒），筛选、排序和图表都在内存里计算。所有数字来自同一批记录，所以任意筛选下明细之和都等于总计。只有会话数例外：同一个会话可能涉及多个项目，合计里只算一次。
- 切换条件后旧内容立即失效，不能操作或导出；有新用量时最多每 2 秒刷新一次。
- 会话标题在行显示出来时才从日志读取，不入库。日志已经删除时显示项目名。读取历史标题用单独的实例，不影响灵动岛。
- 导出会话时要逐个读取标题，按钮上显示进度，关闭窗口时取消。
- 导出的文字以 `=`、`+`、`-`、`@` 开头时加上单引号，避免表格软件当成公式执行。

缓存命中率的定义为 `cacheRead / (input + cacheRead + cacheWrite)`。

**归并工作树**：编程工具会为每个任务建立临时工作树，直接按目录统计会把一个项目拆成几十个。`ProjectResolver` 依次按以下规则归并：

1. `<项目>/.claude/worktrees/…` 归到 `<项目>`。
2. 其他工具的工作树都在隐藏目录里，例如 `~/.t3/worktrees`，名字碰巧相同的普通目录不处理。工作树还在时，读取它的 `.git` 文件，找到原来的仓库。只读取当前范围里出现的目录。
3. 已经删除时，按 `worktrees/` 后面的项目名找唯一同名的项目；有重名时不猜，同名的工作树合并成一行。
4. `~/.t3/scratch` 下的目录合并为“T3 临时目录”。

## 8. F3 价格表

### 8.1 价格来源

优先级从高到低：

1. [LiteLLM 价格表](https://github.com/BerriAI/litellm/blob/main/model_prices_and_context_window.json)
2. [models.dev](https://models.dev/api.json)
3. 随应用打包的备用价格

以 LiteLLM 为主的原因：用 Claude 日志里的官方数据检查了 140 组“会话 + 模型”，LiteLLM 的误差为 0.0000%；models.dev 没有 1 小时缓存写入价和服务等级价，中位数低估 15%（实测）。models.dev 只用来补充 LiteLLM 没有的模型，其中 Anthropic 的 1 小时缓存写入按输入价的 2 倍计算。

### 8.2 规则

- 每 24 小时更新一次，使用 `ETag` 减少下载。失败时继续使用上次的有效版本。
- 新数据要通过校验才能替换旧数据：能解析、包含三家的模型、价格不为负。
- LiteLLM 的单位是美元/token，models.dev 是美元/百万 token，导入时统一换算成后者。
- 备用价格直接编译进程序，不使用 SwiftPM 的资源包：资源包缺失时，自动生成的代码会让程序崩溃。
- 按工具限定供应商查找，不做模糊匹配，避免把转售渠道的价格当成官方价。
- 下载时使用登录 shell 里的代理设置（包括 `no_proxy` 例外），请求中不带应用名称。
- 长上下文分档按整单计价：上下文（含缓存）超过阈值时，整个请求都按高档计价。已用 Haiku 的 10 万 token 分档验证，与官方成本完全一致（实测）。
- 按单次请求判断长上下文分档和服务等级，不能对汇总后的 token 套用分档价。
- 成本在入库时算好，并记录价格版本。之后官方调价不影响历史成本。
- 首次扫描时，历史记录按当时最新的价格计算，不还原更早的价格。
- 未知模型和无法识别的服务等级显示“未定价”，不按 0 计算；只有一部分未定价时在金额后加“+”，悬停显示次数。有价格后自动补算，失败时下次检查时重试。

界面统一使用“API 等价成本”这个名称，并说明它不是订阅的实际扣费。

## 9. F4 实时速率

### 9.1 数据的更新时机

- Claude 的助手消息在整条响应结束后才写入日志，流式输出期间日志里没有 token 数；请求开始的记录会立即写入，延迟约 0.1 秒（实测）。
- 因此速率在每条响应完成时更新，不会逐字变化。[token-monitor](https://github.com/Javis603/token-monitor) 也是对日志中的累计计数做差值。
- Agent 工作时会连续产生很多短响应。相邻更新间隔的中位数，Claude 为 8.5 秒，Codex 为 9.5 秒，两者都有约 33% 的间隔超过 15 秒（实测，只统计 5 分钟以内的间隔）。

### 9.2 计算方法

```text
tok/s   = 输出 token ÷ 响应耗时（秒）
tok/min = 全部 token ÷ 响应耗时（秒）× 60
```

| 工具 | 响应开始 | 响应结束 |
|---|---|---|
| Claude | 同一文件中最近一条 `api-request` 的时间 | 该消息最后一个内容块的时间 |
| Codex | 最近一条任务开始或工具返回的时间 | `token_usage_record` 的时间 |
| Antigravity | `steps` 的开始时间 | `steps` 的结束时间 |

- 这是包含排队和首字等待的端到端速率，不是模型的解码速度。Codex 的开始时间是推算的，两家不宜直接比较。
- 旧版 Claude 日志如果没有 `api-request`，改用上一条用户消息或工具结果的时间。
- 每个样本活跃 8 秒。菜单栏显示活跃样本的合并速率：`输出 token 之和 ÷ 耗时之和`。
- 超过 8 秒后数值变灰并保留，3 分钟后清除。
- 历史扫描得到的事件不进入实时速率，只处理结束时间在最近 10 秒内的响应。
- 全部样本过期后，继续显示最后一刻的数值，不重新平均。
- 没有输出、缺少开始时间或耗时不足 0.1 秒的响应不参与计算。
- 同一响应分几次读到时，按去重键覆盖，不重复计算。

### 9.3 活动状态

| 状态 | Claude | Codex |
|---|---|---|
| 生成中 | `api-request`；没有请求记录的旧日志用用户输入或工具结果 | `task_started`、`user_message`，或工具全部返回 |
| 执行工具 | 助手消息的 `stop_reason` 为 `tool_use` | `function_call`、`custom_tool_call` |
| 空闲 | 其他 `stop_reason`、合成消息、用户中断，或 10 分钟没有新日志 | `task_complete`、`turn_aborted`，或 10 分钟没有新日志 |

- Codex 按 `call_id` 配对工具的调用和返回，全部返回后才算开始生成。有编号但配不上的结果（迟到或重复）忽略；没有编号的是回合开始时注入的内容，仍作为请求的起点。
- 状态随读取位置一起保存。应用启动时，从 10 分钟内有动静的文件恢复状态。
- Claude 的子任务有单独的日志文件，但会话 ID 与主会话相同，合并成一行显示，依次取生成中、执行工具、空闲，相同时取最近有动静的。不能只看谁最近有动静：几个子任务并行时，其中一个先结束，会话并没有空闲。
- 主会话停下后，在那之前就没有动静的子任务视为已中断，直到它有新的动静才再显示。
- 有新内容的文件等解析后再上报状态，避免启动时先显示一个过时的状态。
- 用本机 1027 个历史文件检查，1015 个的最终状态为空闲；其余除当时正在运行的会话外，都是中途断开的旧会话，由 10 分钟规则排除（实测）。

生成中显示“生成中，已 N 秒”，由界面计时，不需要读取日志。`LiveMonitor` 只在内容变化时通知，并自己安排过期时间，界面不需要轮询。定时按系统时间计算，睡眠唤醒或调整时间后仍能及时更新。

### 9.4 为什么不做逐秒估算

曾尝试用系统统计的每个进程的接收字节数来估算生成过程中的速率，不需要读取内容。实测不可行：生成文字时每秒只有约 1 KB，而同一进程的其他流量可达每秒 100–250 KB；不同响应的“每 token 字节数”相差 3 倍；用 `nettop` 采样本身就占约 2% CPU。

### 9.5 延迟目标

日志写入到界面更新不超过 1 秒：FSEvents 延迟 0.3 秒，加上解析和刷新。实时速率直接从新事件计算，不等统计查询完成。

## 10. 界面

整体样式参考 QuotaView，布局、代码和素材都是自己做的。它当前版本是 GPL-3.0，不要复制代码；`v0.9.9-build.1` 及更早是 MIT，如需借用要在 `Resources/THIRD_PARTY_NOTICES.md` 注明来源。

额度一律显示**剩余**。内部仍保存已用百分比（`Cell.percent`），只在显示时换算。剩余 25% 以下为黄色，10% 以下为红色。

### 10.1 灵动岛

主界面，位于内置屏幕的刘海处，由 `IslandController` 管理。

- 收起时与刘海同高。有会话在工作时默认只向左伸出 94，右边停在刘海边缘，不挡住菜单栏图标（包括系统的折叠按钮）。图标颜色表示状态，旁边依次取有效的速率、会话数、已用时间。
- 可以在设置中改为两侧各伸出 78：左侧是状态，右侧是速率、会话数或时间。
- 不能自动避让：macOS 27 把全部菜单栏图标画在 `MenuBarAgent` 的一个窗口里，不申请“辅助功能”权限就读不到单个图标的位置（实测）。
- 只在左侧显示时，窗口不以刘海为中心。内容视图宽度固定，改变窗口大小时同时调整它的位置，内容在屏幕上才不会跳动。
- 剩余额度低于 10% 时，空闲也会显示百分比，两侧显示时还有重置倒计时；工作时用百分比替换状态文字。
- 没有内容时只剩刘海大小，看不出来，也不定时刷新。
- 鼠标停留 0.16 秒或点击后展开，宽 560。移开 0.35 秒或点击其他地方后收起，固定后不收起。可以在设置中关闭悬停展开。
- 窗口不获取焦点，不影响正在输入的程序。
- 窗口大小跟随内容：变大时先放大窗口再播放动画，变小时等动画结束再收紧，避免透明区域长时间挡住点击。
- 光球动画由 Core Animation 执行。实测正式版收起并计时时，20 秒内 CPU 时间为 0.08 秒。
- 光球是半透明的玻璃球，没有描边。悬停等效果不能对整张卡片加滤镜（如 `brightness`），否则系统会重新挂载光球，动画从头开始。
- 会话工作时，光束从光球向右飞（`PhaseStream`），空闲时停止。流速取最近的输出速率，50 token/秒为 1 倍，按 0.55 次方压缩并限制在 0.4–2.4 倍。没有用 `CAEmitterLayer`：它不能限制帧率，也不能让已经飞出去的一起变速。应用自己几乎不占 CPU；3 个会话同时工作并展开面板时，60 帧比没有光束多占 `WindowServer` 约 10% 单核，30 帧约 6%（实测）。
- 背景是整块深色液态玻璃（`DarkGlass`，用系统的 `glassEffect`），描边用纯色：渐变描边在高度变化的动画里每一帧都要用 CPU 重画，切换页面会卡顿（实测）。只在顶部留一段黑色与刘海衔接。中间压暗，最外 3 pt 压得少，露出玻璃边缘的亮光。开启“降低透明度”时改为不透明。
- 玻璃用 `.regular` 并固定深色。更透的 `.clear` 在前台窗口里完全不模糊，后面的文字会清楚地透出来，切到后台才模糊（实测），所以核对效果时前台和后台都要看。
- 动画集中在 `Motion.swift`：切换页面时内容依次淡入，圆环和柱子从零长出来，数字滚动，选中项滑动。只在切换或数据变化时播放，开启“减少动态效果”时关闭；一直循环的只有会话的光球和光束。会话换位置时不滑动，因为卡片是半透明的，交错经过时文字会叠在一起。明细窗口内容多，切换时间范围时不加过渡，也不滚动数字，否则每次切换要多卡 100 多毫秒（实测）。
- 压暗的程度按白色背景上的实测对比度决定，次要文字不低于 4.5:1。再调亮就不达标，修改 `DarkGlass`、`dimmed`、卡片或按钮的底色后要重新量。过时的数据只把图形变淡，文字用 `dimmed`。

### 10.2 面板内容

灵动岛和菜单栏面板共用 `BoardView`。内容只在打开时创建。打开时有会话则显示会话页，否则直接显示用量总览。

- **会话页**：每个会话一张卡片，显示标题、状态、项目、模型、时长、速率和累计 token，最多 5 张。标题来自 Claude 日志和 Codex 的 `session_index.jsonl`，没有时用项目名代替。Antigravity 只在会话开始时生成一次标题，通过 T3 Code 使用时得到的是初始化消息的标题，所以优先读取 T3 Code 的 `statev2.sqlite` 里对应线程的标题（只读，按 `nativeThreadRef.nativeId` 对应），没有时才用 `conversation_summaries.db`。底部是今日等价成本。
- **用量总览**：各家额度圆环（外环 5 小时，内环每周，中间是较紧张的一个；5 小时为绿色，每周为蓝色，剩余不足时都变黄、变红），以及 token 与成本合计、来源占比（默认当天）、活动图。每家最多显示两组额度，Antigravity 只显示自己的 Gemini 额度，不显示 Claude 和 GPT 的那一组；全部窗口在单个工具的页面里。
- **单个工具**：全部额度窗口、token 合计、缓存命中率、近 30 天成本、活动图。
- 成本全部未定价时显示“未定价”，部分未定价时在金额后加“+”，悬停说明次数。
- 统计固定使用公历和当前时区，不受系统日历设置影响。启用的工具、日期或时区变化后，旧统计立即失效并重新读取。
- 活动图按有用量的日子的四分位划分深浅，可以切换为每周和累计。图表悬停时显示具体数值。
- 更新失败，或数据比刷新间隔旧很多时，保留旧数据并变淡，标出采集时间。
- 停用的工具不显示，也不计入合并速率和成本；日志仍会读取，重新启用后统计是完整的。
- 屏幕放不下时限制高度，内容改为滚动。

### 10.3 菜单栏图标

- 两条横向进度，对应最紧张那一家 5 小时和每周的剩余额度。有灵动岛时只显示图标，否则加上百分比和速率。
- 休眠时右上角加上小小的 zzz，不遮住进度，图标不变淡。用量页底部的更新时间后面显示“休眠中”。
- 左键：与刘海在同一块屏幕时展开灵动岛，否则在图标下方打开内容相同的面板。右键显示菜单（立即更新、用量明细、设置、检查更新、退出）。
- 使用等宽数字，最多每秒更新一次；距离上次更新超过一秒时立即更新。
- 速率有效期（8 秒）过后，如果会话还在生成，显示已用时间；如果在执行工具，保留上一次的速率并变灰；都停下后不显示。
- 额度到达重置时间后，原来的百分比失效，显示为未知，不参与“最紧张”的比较。

### 10.4 设置

样式与明细窗口一致：深色液态玻璃，标签在标题栏中间，选项用玻璃卡片分组。宽 520，高度随页面内容变化，顶边不动，屏幕放不下时改为滚动。组件在 `SettingsComponents.swift`，不使用系统的 `Form` 和 `TabView`。

| 分组 | 内容 |
|---|---|
| 通用 | 刷新间隔、多久没有会话后休眠、收起时的内容位置、悬停展开、是否显示速率、速率单位、开机启动、版本和更新 |
| 工具 | 启用或停用、连接状态、单独的刷新间隔、可执行文件路径、全部检查 |
| 提醒 | 开关、额度阈值、恢复提醒、提醒方式（灵动岛、系统通知）、测试 |
| 数据 | 数据库大小和内容、重新扫描 |

## 11. 构建与测试

### 11.1 命令

| 命令 | 作用 |
|---|---|
| `scripts/build.sh` | 编译，固定 SDK 路径 |
| `scripts/test.sh` | 运行全部测试 |
| `tiquotactl quota [工具…] [--json]` | 查询一次额度，程序在 `.build/debug/` 下 |
| `tiquotactl watch [工具…] [--every 分钟]` | 按频率持续查询 |
| `tiquotactl usage [工具…] [--by 维度] [--days 天数]` | 读取日志并统计用量和成本 |
| `tiquotactl live [工具…]` | 实时显示活跃会话和速率 |
| `tiquotactl prices [模型…]` | 查看价格，`--update` 立即更新 |
| `scripts/update-pricing.sh` | 更新随应用打包的备用价格 |
| `scripts/bundle.sh` | 生成 `dist/Tiquota.app` 并签名；加 `--no-logos` 时不打包本机的标志图标 |
| `scripts/install.sh` | 打包并安装到 `/Applications`，替换旧版后重新打开 |
| `scripts/package.sh` | 生成 `dist/Tiquota-<版本>.dmg`（首次安装）和同名的 `.zip`（应用内更新） |
| `scripts/release.sh <版本>` | 运行测试、打标签、生成安装包，推送并上传到 GitHub Releases。更新内容取自 `CHANGELOG.md` |
| `scripts/reconcile.sh` | 用本机真实日志对账，只输出汇总数字 |

应用设置 `LSUIElement = true`，不在程序坞显示。因为要读取其他工具的目录并启动 CLI，所以不启用 App Sandbox，也就不能上架 Mac App Store。

**签名**：`scripts/signing.sh` 在首次打包时生成一张本地证书，放在 `~/Library/Application Support/Tiquota Signing` 的单独钥匙串里，不改动登录钥匙串和系统信任设置。每次打包的签名身份相同，系统会认作同一个应用。它不受 Apple 信任，下载后首次打开仍要手动放行；要避免拦截，需要 Developer ID 签名和公证。

发布版本使用的证书要一直保留并备份。删除后会生成新证书，已安装的旧版本无法再更新，通知权限也可能要重新授权。

**版本号**：取自最近的 `v*` 标签，构建号为提交总数。完整版本写入 `Info.plist` 的 `TiquotaRevision`，不在标签上时带有之后的提交数和编号，显示在设置的“通用”页底部。

**应用内更新**：由 `UpdateModel` 管理，网络请求和安装在 `TiquotaCore/Update`。没有使用 Sparkle：需要的功能不多，可以沿用现有的签名和界面，也不增加依赖。

- 检查：启动 10 秒后读取一次 GitHub 的 `releases/latest`，之后每天一次，失败时一小时后再试。地址写在 `Info.plist` 的 `TiquotaUpdateFeed`。请求不包含任何用户信息。
- 提示：设置按钮上显示圆点，右键菜单出现“更新到 x.y.z”。不会自动安装。
- 校验：解压后先检查代码签名，新版本必须满足当前应用的签名要求，即标识相同、证书相同；再核对版本号和最低系统版本，防止用旧版本冒充。
- 替换：用 `renamex_np(RENAME_SWAP)` 一步互换新旧两个应用，不会停在一半。下载期间应用被其他方式替换过时，不再覆盖。
- 重新打开：应用退出后，由独立的脚本打开新版本，并传入 `--update-marker <文件>`。新版本启动 3 秒后（或用户正常退出时）创建这个文件，脚本收到后才删除旧版本。30 秒内没有收到时换回旧版本，并在设置里说明。以后的版本必须保留这个约定，否则更新后会被还原。
- 只有打包后的应用可以更新。自行编译的版本签名不同，会提示从下载页手动安装。

**应用标识**：原来是 `local.tiquota.app`，现在是 `io.github.marsdlc.tiquota`。首次启动时复制旧标识下的设置，数据库位置不变。

### 11.2 测试要求

**样本**：全部人工构造，保留真实结构，不提交真实日志、路径和账号信息。

| 模块 | 必测内容 |
|---|---|
| 额度解析 | 正常、未登录、格式变化、缺少重置时间、跨年日期、不同时区 |
| Claude 日志 | 多行去重、半行写入、文件截断、5 分钟和 1 小时缓存 |
| Codex 日志 | 新旧格式、zstd、归档移动、缺少模型字段 |
| 价格 | 分档价、单位换算、未知模型 |
| 速率 | 8 秒过期、并发会话合并、历史事件不触发、缺少开始时间 |
| 调度 | 合并重复查询、失败退避、睡眠和唤醒、休眠 |
| 存储 | 重复解析结果不变、中断后恢复、数据库升级 |
| 应用更新 | 签名不同、内容被改动、版本不符、只读位置、替换后撤销、新版本无法打开 |

### 11.3 验收标准

| 项目 | 标准 |
|---|---|
| Claude 价格 | 官方 token 数按我们的价格计算，与 `cost-state` 的误差小于 1%。已达到：0.0000% |
| Claude 去重 | 没有会话的日志成本高于官方成本。已达到：0 个 |
| 重复扫描 | 统计结果完全一致 |
| 首次扫描 | 本机现有数据 10 秒内完成，期间界面不卡顿。已达到：1028 个文件约 3 秒，内存约 100 MB |
| 速率延迟 | 日志写入后 1 秒内更新。命令行实测 Claude 约 0.33 秒（4 次响应）；Codex 走相同流程，没有单独测量 |
| 空闲占用 | CPU 平均低于 1%，内存低于 150 MB。已达到：没有会话时约 8 分钟平均 0.15%；有会话在工作时 48 秒平均 0.73%，同一时段的旧版为 1.73%。实际内存（footprint）26 MB，长时间运行后约 46 MB。活动监视器或 `ps` 显示的 RSS 含系统共享库，会大很多 |

其余为目标值，在对应阶段测量后写回本文档。

## 12. 开发阶段

**当前进度（2026-12-31）**

- 阶段 1 到 5 已完成。
- 有会话工作时的 CPU 主要花在两处重复计算上，已经去掉：Antigravity 每次变化都要重新解析整个会话，其中模型名用正则表达式处理；每条响应查价时也用正则表达式。
- 还没有真机验证：灵动岛在外接屏、合盖、全屏和多个桌面空间下的表现，Codex 断网、Antigravity 未登录、Antigravity 会话进行中的状态、Codex 的速率显示延迟、真实的睡眠唤醒，本地签名的应用能否发送系统通知。
- 可选改进：用 `cost-state` 补上 Claude 日志没有记录的后台请求成本（约 8%）。是否要做还没有决定。

### 阶段 1：骨架与额度

数据层：

- [x] SwiftPM 工程、构建和测试脚本、`.gitignore`
- [x] 数据模型、Provider 协议和注册表
- [x] 子进程执行器和可执行文件查找
- [x] 三家额度查询和调度器
- [x] 命令行工具 `tiquotactl`

界面：

- [x] 菜单栏、额度面板、基础设置
- [x] 保存刷新频率等设置，接入睡眠、唤醒和网络事件
- [x] 打包脚本 `bundle.sh`

**完成标准**：三家额度与各自 CLI 显示一致；断网、未登录时提示正确；后台查询不触发用户 hook。

### 阶段 2：日志与成本

数据层：

- [x] SQLite 存储和升级机制
- [x] 增量读取和 FSEvents 监听
- [x] Claude、Codex 解析器和 zstd
- [x] 价格表和成本计算
- [x] 对账脚本，命令行显示今日成本

界面：

- [x] 面板显示今日成本

**完成标准**：11.3 中 Claude 价格和去重两项达标；重复扫描结果一致；7.2 中 Codex 的待验证项有结论。

### 阶段 3：实时速率

数据层：

- [x] 速率计算和活动状态，同时提供 tok/s 和 tok/min
- [x] 实时监视器 `LiveMonitor`，命令行实时显示

界面：

- [x] 菜单栏速率、活跃会话列表
- [x] tok/s 与 tok/min 切换

**完成标准**：Claude 和 Codex 同时运行时，会话分别显示，合并速率正确，延迟不超过 1 秒。

### 阶段 4：分析窗口

- [x] 总览、趋势和来源占比，放在灵动岛的用量页
- [x] 三个明细表，单独的明细窗口，用量页加上明细按钮
- [x] 筛选、排序、CSV 导出

**完成标准**：任意筛选条件下，明细之和等于总览。

### 阶段 5：完善

- [x] Antigravity 会话解析
- [x] 额度提醒（开机启动已在基础设置中完成）
- [x] 数据管理：数据库大小、重新扫描
- [x] 性能测量，补充使用说明（[README](../README.md)）和第三方许可

**完成标准**：11.3 全部达标。

## 13. 风险

| 风险 | 影响 | 应对 |
|---|---|---|
| Claude `/usage` 文本格式变化 | 额度无法显示 | 明确报错并保留旧数据；解析器独立，便于快速修复 |
| 日志格式变化 | 统计缺失 | 字段按可选处理；统计无法识别的记录并在设置中提示；定期运行对账 |
| Antigravity 数据格式未公开 | 统计或速率无法实现 | 放在最后阶段，与额度功能分开 |
| `codex app-server` 是实验功能 | 额度查询失效 | 用日志中的 `rate_limits` 作为后备 |
| 查询过于频繁被限流 | 额度更新延迟 | 最短 1 分钟，失败后拉长间隔 |
| 固定使用旧 SDK | 系统升级后可能不可用 | 构建脚本检查 SDK，缺失时给出提示；必要时安装 Xcode |

## 14. 合规与参考

- [Claude Code 法律与合规说明](https://code.claude.com/docs/en/legal-and-compliance)：不允许开发者收集、存储或中转 Claude.ai 凭据。
- [Antigravity 条款](https://antigravity.google/terms)：禁止在第三方软件中直接使用其凭据，允许通过官方支持的接口运行未修改的程序。
- [CodexBar](https://github.com/steipete/CodexBar)（MIT）：额度来源、Antigravity 字段、zstd 内置方式。
- [token-monitor](https://github.com/Javis603/token-monitor)（MIT）：实时速率的计算和展示方式。
- [zstd](https://github.com/facebook/zstd)（BSD）：随应用打包，需附许可证。

使用参考项目代码的规则见 2.2。

**各家标志**：Claude、OpenAI（用于 Codex）和 Antigravity 的标志是各公司的商标，不包含在本项目的授权里，仅用来标明对应的工具。没有取得各公司的书面许可（[OpenAI](https://openai.com/brand/)、[Anthropic](https://www.anthropic.com/legal/trademark-guidelines)、[Google](https://about.google/brand-resource-center/guidance/)），收到要求时应立即撤下。

- 图标放在本机的 `Resources/ProviderIcons`（`claude.svg`、`codex.svg`、`antigravity.svg`），已被 Git 忽略，只随安装包提供。需要撤下时发布一个新版本即可，不用清理历史。
- 没有这些文件，或者打包时加上 `--no-logos`，界面会自动改用几何图形。撤下时在 `scripts/release.sh` 里加上这个参数，并去掉对图标的检查。
