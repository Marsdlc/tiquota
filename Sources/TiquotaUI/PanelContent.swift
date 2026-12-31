import Foundation
import Synchronization
import TiquotaCore

/// 面板和菜单栏要显示的内容。只有数据和文字规则，不涉及界面，方便测试。
struct PanelContent: Equatable {
    enum Level: Int, Comparable {
        case normal, warning, critical

        init(percent: Double) { self = percent >= 90 ? .critical : percent >= 75 ? .warning : .normal }
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    struct Cell: Equatable {
        /// 已用百分比，nil 表示未知。界面上显示的是剩余
        let percent: Double?
        /// 窗口名称，例如“5 小时”“每周”
        let name: String
        /// 重置倒计时，例如“2 小时 46 分”
        let note: String
        var help: String
        /// 数据已经过时，应变淡显示
        var isStale = false
        /// 每周等较长的窗口，与 5 小时用不同颜色
        var isLong = false
        var level: Level { percent.map(Level.init(percent:)) ?? .normal }
        var remaining: Double? { percent.map { 100 - $0 } }
    }

    /// 一行额度：左边是当天内重置的窗口，右边是更长的窗口。
    struct Row: Equatable, Identifiable {
        let id: String
        let provider: ProviderID
        /// 需要区分时才有，例如 `Antigravity · Gemini` 中的 `Antigravity`
        let prefix: String?
        let title: String
        var short: Cell?
        var long: Cell?
        /// 数据已经过时，应变淡显示
        var isStale = false
        /// 采集时间，例如“12 分钟前”。同一家有多行时只在第一行显示
        var staleNote: String?
        var help: String
        var cells: [Cell] { [short, long].compactMap { $0 } }
        /// 最紧张的一个窗口
        var tightest: Cell? { cells.filter { $0.percent != nil }.max { $0.percent! < $1.percent! } }
    }

    /// 没有额度可以显示时的说明。
    struct Notice: Equatable, Identifiable {
        let provider: ProviderID
        let title: String
        let text: String
        /// 需要用户到设置里指定路径
        let opensSettings: Bool
        var id: String { provider.rawValue }
    }

    enum Item: Equatable, Identifiable {
        case row(Row), notice(Notice)
        var id: String {
            switch self {
            case .row(let row): "row-" + row.id
            case .notice(let notice): "notice-" + notice.id
            }
        }
    }

    struct Session: Equatable, Identifiable {
        let id: LiveSession.ID
        let phase: SessionPhase
        /// 会话标题，没有时使用项目名
        let title: String
        /// 标题已经是项目名时为 nil
        let project: String?
        let model: String?
        let elapsed: String?
        let rate: String?
        let isRateActive: Bool
        /// 最近的输出速率，决定光束的快慢。过期后保留最后的数值，避免生成较长的内容时忽快忽慢
        let outputPerSecond: Double?
        let tokens: String?
        let help: String

        var status: String { phase.title }
    }

    static let maximumSessions = 5

    var items: [Item] = []
    /// 最紧张的额度，显示在左上角
    var tightest: Cell?
    var sessions: [Session] = []
    var hiddenSessions = 0
    var cost = "—"
    var costHelp = ""
    /// 统计不完整时的说明
    var costWarning: String?
    /// 数据库无法使用时的说明
    var usageProblem: String?
    var updateNote = ""
    var isRefreshing = false
    /// 全部会话的数量和状态，例如“3 个会话”“1 生成中 · 1 执行工具”
    var sessionCount = ""
    var sessionStates = ""

    func rows(of provider: ProviderID) -> [Row] {
        items.compactMap { if case .row(let row) = $0, row.provider == provider { row } else { nil } }
    }

    func notice(of provider: ProviderID) -> Notice? {
        items.lazy.compactMap { if case .notice(let notice) = $0, notice.provider == provider { notice } else { nil } }.first
    }
}

extension SessionPhase {
    var title: String {
        switch self {
        case .generating: "生成中"
        case .runningTool: "执行工具"
        case .idle: "空闲"
        }
    }
}

/// 灵动岛收起时，刘海两侧显示的内容。没有需要显示的内容时，只剩下刘海本身。
struct WingContent: Equatable {
    enum Symbol: Equatable {
        case phase(SessionPhase)
        /// 剩余额度，0–1
        case quota(Double)
    }

    let symbol: Symbol
    let left: String
    let right: String
    var isLeftCritical = false
    var isRightCritical = false
    /// 额度数据已经过时
    var isStale = false
    /// 正在计时，需要每秒更新
    var isCounting = false

    /// 只在左侧显示时的文字。图标的颜色已经能区分状态，所以优先显示速率或时长
    var single: String { isLeftCritical || right.isEmpty ? left : right }

    func with(right: String, isCounting: Bool = false) -> WingContent {
        WingContent(
            symbol: symbol, left: left, right: right, isLeftCritical: isLeftCritical,
            isRightCritical: isRightCritical, isStale: isStale, isCounting: isCounting)
    }
}

struct ProviderInfo: Equatable, Identifiable {
    let id: ProviderID
    let name: String
    let command: String
    /// 能否统计本地用量
    var hasUsage = true
}

/// 菜单栏项的内容。
struct MenuBarContent: Equatable {
    /// 最紧张的剩余额度，例如 `22%`
    var percent: String?
    /// 额度数据已经过时，应变灰
    var isStale = false
    /// 图标里两条进度的长度，0–1
    var bars: [Double] = [0, 0]
    /// 速率，或者“生成中 23 秒”
    var rate: String?
    /// false 时变灰，表示速率已经过期
    var isRateActive = false
    /// 正在计时，需要每秒更新
    var isCounting = false
    /// 长时间没有会话，已暂停自动刷新
    var isDormant = false
}

/// 生成显示内容所需的全部数据。
struct DisplayInput {
    var providers: [ProviderInfo] = []
    var states: [ProviderID: QuotaState] = [:]
    var live = LiveSnapshot.empty
    var titles: [LiveSession.ID: String] = [:]
    var sessionTokens: [LiveSession.ID: Int] = [:]
    var todayCost: UsageSummary?
    var problem: String?
    var unreadableFiles = 0
    var isDormant = false
    var settings = AppSettings()
    var now = Date()

    var enabled: [ProviderInfo] {
        providers.filter { !settings.disabledProviders.contains($0.id) }
    }

    /// 最近一次额度重置的时间。到时百分比就不再有效，需要更新显示。
    var nextReset: Date? {
        enabled.flatMap { states[$0.id]?.snapshot?.windows ?? [] }.compactMap(\.resetsAt).filter { $0 > now }.min()
    }

    /// 最紧张的一个窗口，说明里带上工具名称和数据的采集情况。
    private var tightest: PanelContent.Cell? {
        let candidates = allRows.compactMap { row in row.tightest.map { (row, $0) } }
        guard let (row, cell) = candidates.max(by: { $0.1.percent! < $1.1.percent! }) else { return nil }
        var result = cell
        result.isStale = row.isStale
        let name = [row.prefix, row.title].compactMap { $0 }.joined(separator: " · ")
        result.help = [name, cell.help, row.help].filter { !$0.isEmpty }.joined(separator: "\n")
        return result
    }

    private var allRows: [PanelContent.Row] {
        enabled.flatMap { provider in
            states[provider.id].flatMap { state in
                state.snapshot.map { rows($0, provider: provider, state: state) }
            } ?? []
        }
    }

    // MARK: - 灵动岛两侧

    func wings() -> WingContent? {
        let critical = tightest.flatMap { $0.level == .critical ? $0 : nil }
        let generating = live.sessions.filter { $0.phase == .generating }
        let working = live.sessions.filter { $0.phase != .idle }
        guard let phase = generating.isEmpty ? working.first?.phase : .generating else {
            return critical.map {
                WingContent(
                    symbol: .quota($0.remaining! / 100), left: DisplayText.percent($0.remaining), right: $0.note,
                    isLeftCritical: true, isRightCritical: true, isStale: $0.isStale)
            }
        }
        // 工作时额度快用完，用百分比替换状态文字
        let left = critical.map { DisplayText.percent($0.remaining) } ?? (phase == .generating ? "生成中" : "工具")
        var content = WingContent(symbol: .phase(phase), left: left, right: "", isLeftCritical: critical != nil, isStale: critical?.isStale == true)
        if settings.showsRateInMenuBar, let rate = live.rate, rate.isActive {
            content = content.with(right: DisplayText.rate(rate, unit: settings.rateUnit))
        } else if working.count > 1, generating.isEmpty {
            content = content.with(right: "\(working.count) 个会话")
        } else if let since = (generating.isEmpty ? working : generating).map(\.since).min() {
            content = content.with(right: DisplayText.elapsed(since: since, now: now), isCounting: true)
        }
        return content
    }

    // MARK: - 菜单栏

    func menuBar() -> MenuBarContent {
        var content = MenuBarContent(isDormant: isDormant)
        if let row = allRows.filter({ $0.tightest != nil }).max(by: { $0.tightest!.percent! < $1.tightest!.percent! }) {
            content.percent = DisplayText.percent(row.tightest?.remaining)
            content.isStale = row.isStale
            content.bars = [row.short, row.long].map { ($0?.remaining ?? 0) / 100 }
        }
        guard settings.showsRateInMenuBar else { return content }
        // 速率只在响应完成时才有新值。过期后不再挂着旧数字，改为显示正在生成多久
        let generating = live.sessions.filter { $0.phase == .generating }.map(\.since).min()
        if let rate = live.rate, rate.isActive || (generating == nil && live.sessions.contains { $0.phase == .runningTool }) {
            content.rate = DisplayText.rate(rate, unit: settings.rateUnit)
            content.isRateActive = rate.isActive
        } else if let generating {
            content.rate = "生成中 " + DisplayText.elapsed(since: generating, now: now)
            content.isRateActive = true
            content.isCounting = true
        }
        return content
    }

    // MARK: - 面板

    func panel() -> PanelContent {
        var content = PanelContent()
        for provider in enabled {
            guard let state = states[provider.id] else { continue }
            if let snapshot = state.snapshot {
                content.items += rows(snapshot, provider: provider, state: state).map(PanelContent.Item.row)
            } else {
                content.items.append(.notice(notice(for: state, provider: provider)))
            }
        }

        content.tightest = tightest

        let names = Dictionary(uniqueKeysWithValues: enabled.map { ($0.id, $0.name) })
        let sessions = live.sessions.filter { names[$0.id.provider] != nil }
        content.sessions = sessions.prefix(PanelContent.maximumSessions).map { session($0, name: names[$0.id.provider]!) }
        content.hiddenSessions = max(0, sessions.count - PanelContent.maximumSessions)
        content.sessionCount = sessions.isEmpty ? "没有进行中的会话" : "\(sessions.count) 个会话"
        content.sessionStates = [SessionPhase.generating, .runningTool].compactMap { phase in
            let count = sessions.filter { $0.phase == phase }.count
            return count > 0 ? "\(count) \(phase.title)" : nil
        }.joined(separator: " · ")

        content.usageProblem = problem
        if let problem {
            content.cost = "—"
            content.costHelp = problem
        } else {
            var total = UsageTotal()
            if let todayCost {
                (total.usd, total.requests, total.unpricedRequests) =
                    (todayCost.usd, todayCost.requests, todayCost.unpricedRequests)
            }
            content.cost = total.cost
            content.costHelp = total.costHelp
        }

        if unreadableFiles > 0 { content.costWarning = "有 \(unreadableFiles) 个日志文件无法读取，统计不完整" }

        let active = enabled.compactMap { states[$0.id] }
        content.isRefreshing = active.contains(where: \.isRefreshing)
        let failures = active.filter { $0.error != nil }.count
        content.updateNote = if content.isRefreshing {
            "正在更新"
        } else if failures > 0 {
            failures == active.count ? "更新失败" : "部分更新失败"
        } else if let latest = active.compactMap(\.lastAttemptAt).max() {
            DisplayText.ago(latest, now: now) + "更新"
        } else {
            ""
        }
        if isDormant, !content.isRefreshing {
            content.updateNote = [content.updateNote, "休眠中"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return content
    }

    private func rows(
        _ snapshot: QuotaSnapshot, provider: ProviderInfo, state: QuotaState
    ) -> [PanelContent.Row] {
        var groups: [String?] = []
        for window in snapshot.windows where !groups.contains(window.group) { groups.append(window.group) }
        let stale = staleNote(state)

        var result: [PanelContent.Row] = []
        for group in groups {
            let windows = snapshot.windows.filter { $0.group == group }
            let short = windows.filter { ($0.duration ?? .infinity) < 86_400 }
            let long = windows.filter { ($0.duration ?? .infinity) >= 86_400 }
            for index in 0..<max(short.count, long.count) {
                let left = index < short.count ? short[index] : nil
                let right = index < long.count ? long[index] : nil
                // 第二行起是附加窗口，例如“每周 · Sonnet”，用后半部分作标题
                let extra = index == 0 ? nil : (left ?? right)?.label.components(separatedBy: " · ").last
                let title = extra ?? group.map(DisplayText.groupName) ?? provider.name
                result.append(PanelContent.Row(
                    id: "\(provider.id)-\(group ?? "")-\(index)", provider: provider.id,
                    prefix: title == provider.name ? nil : provider.name, title: title,
                    short: left.map(cell), long: right.map(cell),
                    isStale: stale != nil, staleNote: result.isEmpty ? stale : nil, help: help(state)))
            }
        }
        return result
    }

    private func cell(_ window: QuotaWindow) -> PanelContent.Cell {
        // 已经过了重置时间，手上的百分比属于上一个周期。新的用量还不知道，不能当成 0
        let isExpired = window.resetsAt.map { $0 <= now } ?? false
        let countdown = isExpired
            ? "已重置，待更新" : window.resetsAt.map { DisplayText.countdown(to: $0, now: now) } ?? ""
        // 附加窗口的名称已经写在标题里，这里只留“·”之前的部分
        let name = window.label.components(separatedBy: " · ")[0]
        let help = window.resetsAt.map { "\(name)额度，\($0.formatted(DisplayText.dateStyle)) 重置" } ?? "\(name)额度"
        return PanelContent.Cell(percent: isExpired ? nil : window.usedPercent, name: name, note: countdown, help: help,
            isLong: (window.duration ?? .infinity) >= 86_400)
    }

    /// 查询失败，或者数据明显比刷新间隔旧，都要标出采集时间。
    /// Claude 断网时返回缓存而不报错，只能靠采集时间发现。
    private func staleNote(_ state: QuotaState) -> String? {
        guard let snapshot = state.snapshot else { return nil }
        guard let capturedAt = snapshot.capturedAt else { return "采集时间未知" }
        let interval = settings.refresh.interval(for: state.provider).seconds
        let limit = interval.map { max($0 * 2, 10 * 60) } ?? 30 * 60
        guard state.error != nil || now.timeIntervalSince(capturedAt) > limit else { return nil }
        return DisplayText.ago(capturedAt, now: now)
    }

    private func help(_ state: QuotaState) -> String {
        var lines: [String] = []
        if let captured = state.snapshot?.capturedAt { lines.append("数据采集于 \(captured.formatted(DisplayText.dateStyle))") }
        if let error = state.error { lines.append("上次更新失败：\(error.localizedDescription)") }
        return lines.joined(separator: "\n")
    }

    private func notice(
        for state: QuotaState, provider: ProviderInfo
    ) -> PanelContent.Notice {
        var opensSettings = false
        let text: String
        switch state.error {
        case nil: text = state.isRefreshing ? "正在查询…" : state.lastAttemptAt == nil ? "尚未查询" : "没有数据"
        case .executableNotFound(let command):
            text = "未找到 \(command) 命令"
            opensSettings = true
        case let error?: text = error.localizedDescription
        }
        return PanelContent.Notice(provider: provider.id, title: provider.name, text: text, opensSettings: opensSettings)
    }

    private func session(_ session: LiveSession, name: String) -> PanelContent.Session {
        let project = session.projectPath.map { URL(filePath: $0).lastPathComponent }
        let title = titles[session.id]
        return PanelContent.Session(
            id: session.id, phase: session.phase, title: title ?? project ?? "未知项目",
            project: title == nil ? nil : project, model: session.model.map(DisplayText.modelName),
            elapsed: session.phase == .idle ? nil : DisplayText.elapsed(since: session.since, now: now),
            rate: session.rate.map { DisplayText.rate($0, unit: settings.rateUnit) },
            isRateActive: session.rate?.isActive == true, outputPerSecond: session.rate?.outputPerSecond,
            tokens: sessionTokens[session.id].map { DisplayText.tokens($0) + " tok" },
            help: [title, name, session.model, session.projectPath].compactMap { $0 }.joined(separator: "\n"))
    }
}

/// 数字和时间的文字格式。
enum DisplayText {
    static let dateStyle = Date.FormatStyle(locale: Locale(identifier: "zh_CN"))
        .month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)

    /// 与剩余百分比对应的已用百分比。由显示出来的剩余值推算，两个数字相加才会是 100%。
    static func used(remaining: Double?) -> String? {
        guard let remaining else { return nil }
        let text = percent(remaining)
        return text == "<1%" ? ">99%" : Int(text.dropLast()).map { "\(100 - $0)%" }
    }

    /// 例如“12月30日”
    static func date(_ date: Date) -> String {
        let parts = Calendar.local.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }

    /// - Parameter rounded: 占比用四舍五入；额度不能进位，否则会显示成比实际更多
    static func percent(_ value: Double?, rounded: Bool = false) -> String {
        guard let value else { return "—" }
        if rounded { return value > 0 && value < 0.5 ? "<1%" : "\(Int(value.rounded()))%" }
        // 不能四舍五入成 100%，也不能把很小的用量显示成 0%。
        // 换算会带来极小的误差，例如 42 变成 41.99999999999999，先修正再取整
        let nearest = value.rounded()
        let exact = abs(value - nearest) < 1e-6 ? nearest : value
        if exact > 0, exact < 1 { return "<1%" }
        return "\(Int(exact))%"
    }

    static func countdown(to date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "已重置" }
        let minutes = Int(seconds / 60)
        switch minutes {
        case 0: return "不到 1 分"
        case ..<60: return "\(minutes) 分"
        case ..<1440:
            let rest = minutes % 60
            return "\(minutes / 60) 小时" + (rest > 0 ? " \(rest) 分" : "")
        default: return "\(minutes / 1440) 天"
        }
    }

    static func ago(_ date: Date, now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        switch minutes {
        case 0: return "刚刚"
        case ..<60: return "\(minutes) 分钟前"
        case ..<1440: return "\(minutes / 60) 小时前"
        default: return "\(minutes / 1440) 天前"
        }
    }

    static func elapsed(since date: Date, now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(date)))
        return seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分 \(seconds % 60) 秒"
    }

    static func money(_ usd: Double) -> String {
        "$" + usd.formatted(.number.locale(Locale(identifier: "en_US")).precision(.fractionLength(2)))
    }

    static func rate(_ rate: LiveRate, unit: RateUnit) -> String {
        switch unit {
        case .perSecond:
            let value = rate.outputPerSecond
            return (value < 10 ? String(format: "%.1f", value) : "\(Int(value.rounded()))") + " tok/s"
        case .perMinute:
            let value = rate.tokensPerMinute
            let text = value >= 1e6 ? String(format: "%.1fM", value / 1e6)
                : value >= 1e4 ? String(format: "%.0fK", value / 1e3) : "\(Int(value.rounded()))"
            return text + " tok/min"
        }
    }

    /// 用户目录缩写成 `~`。
    static func path(_ path: String, home: String = NSHomeDirectory()) -> String {
        path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// 例如“今天”“昨天”“12月22日”，不是今年时带上年份。
    static func day(_ date: Date, now: Date, calendar: Calendar = .local) -> String {
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case 0: return "今天"
        case 1: return "昨天"
        default:
            let year = calendar.component(.year, from: date)
            let parts = calendar.dateComponents([.month, .day], from: date)
            return (year == calendar.component(.year, from: now) ? "" : "\(year)年") + "\(parts.month!)月\(parts.day!)日"
        }
    }

    static func tokens(_ count: Int) -> String {
        let value = Double(count)
        // 按进位后的结果选单位，避免出现 1000.0K
        switch value {
        case ..<1000: return "\(count)"
        case ..<999_500: return value < 99_950 ? String(format: "%.1fK", value / 1e3) : String(format: "%.0fK", value / 1e3)
        case ..<999_950_000: return String(format: "%.1fM", value / 1e6)
        default: return String(format: "%.2fB", value / 1e9)
        }
    }

    /// `claude-opus-5-6` → `Opus 5.6`，`gpt-6.3-astra` → `GPT-6.3 Astra`，`gemini-4-neon` → `Gemini 4 Neon`。认不出的保持原样。
    ///
    /// 正则很慢，而明细里每个会话都要用到，所以每个模型只处理一次。
    static func modelName(_ id: String) -> String {
        if let name = modelNames.withLock({ $0[id] }) { return name }
        let name = makeModelName(id)
        modelNames.withLock { $0[id] = name }
        return name
    }

    private static let modelNames = Mutex<[String: String]>([:])

    private static func makeModelName(_ id: String) -> String {
        if let match = id.wholeMatch(of: /claude-([a-z]+)-(\d{1,2})(?:-(\d{1,2}))?(?:-\d{8})?(?:\[\w+\])?/) {
            return match.1.capitalized + " \(match.2)" + (match.3.map { ".\($0)" } ?? "")
        }
        if let match = id.wholeMatch(of: /gpt-([\d.]+)((?:-[a-z]+)*)/) {
            return "GPT-\(match.1)" + match.2.replacing("-", with: " ").capitalized
        }
        if let match = id.wholeMatch(of: /gemini((?:-[\d.]+)?(?:-[a-z]+)+)/) {
            return "Gemini" + match.1.replacing("-", with: " ").capitalized
        }
        return id
    }

    /// `Claude and GPT models` → `Claude/GPT`
    static func groupName(_ name: String) -> String {
        name.replacing(/\ models$/.ignoresCase(), with: "").replacing(" and ", with: "/")
    }
}
