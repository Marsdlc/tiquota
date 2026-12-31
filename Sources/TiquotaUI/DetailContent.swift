import Foundation
import TiquotaCore

/// 日历上的一天，与时区无关。
struct CalendarDay: Hashable, Comparable {
    let year: Int, month: Int, day: Int

    init(_ date: Date, calendar: Calendar = .local) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        (year, month, day) = (parts.year!, parts.month!, parts.day!)
    }

    func start(in calendar: Calendar) -> Date {
        let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? .distantPast
        return calendar.startOfDay(for: date)
    }

    static func < (a: CalendarDay, b: CalendarDay) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }
}

/// 明细页的时间范围。
enum DetailRange: Hashable {
    case today, week, month
    /// 起止日期都包含在内。保存日期而不是时刻，切换时区后仍是选中的那几天
    case custom(CalendarDay, CalendarDay)

    /// 对应的时间段 `[from, to)`。
    func interval(now: Date, calendar: Calendar = .local) -> (from: Date, to: Date) {
        let today = calendar.startOfDay(for: now)
        func day(_ date: Date, _ offset: Int) -> Date {
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: date) ?? date)
        }
        return switch self {
        case .today: (today, day(today, 1))
        case .week: (day(today, -6), day(today, 1))
        case .month: (day(today, -29), day(today, 1))
        case .custom(let a, let b): (min(a, b).start(in: calendar), day(max(a, b).start(in: calendar), 1))
        }
    }
}

struct DetailFilter: Equatable {
    var provider: ProviderID?
    var project: ProjectIdentity?
    var model: String?

    var isEmpty: Bool { self == DetailFilter() }
}

enum DetailGrouping: String, CaseIterable {
    case project, model, session

    var title: String {
        switch self {
        case .project: "项目"
        case .model: "模型"
        case .session: "会话"
        }
    }

    var columns: [DetailColumn] {
        switch self {
        case .project: [.tools, .sessions, .requests, .tokens, .cost, .lastUsed]
        case .model: [.tools, .requests, .input, .cacheRead, .cacheWrite, .output, .cost]
        case .session: [.tools, .mainModel, .requests, .tokens, .cost, .lastUsed]
        }
    }

    /// 默认显示的行数，其余收进“其他”。
    var visibleRows: Int {
        switch self {
        case .project: 9
        case .model: .max
        case .session: 10
        }
    }
}

enum DetailColumn: String {
    case name, tools, mainModel, sessions, requests, tokens, input, cacheRead, cacheWrite, output, cost, lastUsed

    var title: String {
        switch self {
        case .name: "名称"
        case .tools: "工具"
        case .mainModel: "主要模型"
        case .sessions: "会话"
        case .requests: "请求"
        case .tokens: "Token"
        case .input: "输入"
        case .cacheRead: "缓存读取"
        case .cacheWrite: "缓存写入"
        case .output: "输出"
        case .cost: "等价成本"
        case .lastUsed: "最近使用"
        }
    }

    var isSortable: Bool { ![.name, .tools, .mainModel].contains(self) }
}

struct DetailRow: Equatable, Identifiable {
    let id: String
    let title: String
    let subtitle: String
    var providers: [ProviderID] = []
    /// 花费最多的模型，只有会话才有
    var mainModel: String?
    /// 涉及的会话。同一个会话可能出现在多行里，合并时要去重
    var sessions: Set<LiveSession.ID> = []
    var total = UsageTotal()
    var lastUsedAt = Date.distantPast
    /// 只有会话才有，用来读取标题
    var session: LiveSession.ID?
    var logPath: String?

    func value(_ column: DetailColumn) -> Double {
        switch column {
        case .name, .tools, .mainModel: 0
        case .sessions: Double(sessions.count)
        case .requests: Double(total.requests)
        case .tokens: Double(total.tokens.total)
        case .input: Double(total.tokens.input)
        case .cacheRead: Double(total.tokens.cacheRead)
        case .cacheWrite: Double(total.tokens.cacheWrite + total.tokens.cacheWrite1h)
        case .output: Double(total.tokens.output)
        case .cost: total.usd
        case .lastUsed: lastUsedAt.timeIntervalSince1970
        }
    }
}

/// 图表里的一根柱子。
struct DetailBucket: Equatable {
    enum Unit { case day, week, month }

    let start: Date
    let label: String
    var totals: [ProviderID: UsageTotal] = [:]
}

/// 明细页显示的全部内容。各个表格、图表和总计都来自同一批记录，明细之和必然等于总计。
struct DetailContent: Equatable {
    var total = UsageTotal()
    var sessions: Set<LiveSession.ID> = []
    var rows: [DetailGrouping: [DetailRow]] = [:]
    var buckets: [DetailBucket] = []
    /// 筛选菜单的选项，不受当前筛选影响，按成本从高到低
    var projects: [ProjectIdentity] = []
    var models: [String] = []

    init() {}

    init(
        _ details: [UsageDetail], resolver: ProjectResolver, filter: DetailFilter, order: [ProviderID],
        interval: (from: Date, to: Date), calendar: Calendar = .local
    ) {
        var projectCosts: [ProjectIdentity: Double] = [:], modelCosts: [String: Double] = [:]
        for detail in details {
            projectCosts[resolver.identity(of: detail.project), default: 0] += detail.usd
            modelCosts[detail.model, default: 0] += detail.usd
        }
        projects = projectCosts.sorted { ($1.value, $0.key.name, $0.key.id) < ($0.value, $1.key.name, $1.key.id) }.map(\.key)
        models = modelCosts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)

        let selected = details.filter { detail in
            (filter.provider == nil || filter.provider == detail.session.provider)
                && (filter.model == nil || filter.model == detail.model)
                && (filter.project == nil || filter.project == resolver.identity(of: detail.project))
        }
        for detail in selected { total.add(detail) }
        sessions = Set(selected.map(\.session))
        for grouping in DetailGrouping.allCases {
            rows[grouping] = Self.rows(selected, by: grouping, resolver: resolver, order: order)
        }
        buckets = Self.buckets(selected, interval: interval, calendar: calendar)
    }

    private static func rows(
        _ details: [UsageDetail], by grouping: DetailGrouping, resolver: ProjectResolver, order: [ProviderID]
    ) -> [DetailRow] {
        let groups = Dictionary(grouping: details) { detail in
            switch grouping {
            case .project: resolver.identity(of: detail.project).id
            // 同一个模型在不同工具里分别计价，分开列出
            case .model: detail.session.provider.rawValue + "/" + detail.model
            case .session: detail.session.provider.rawValue + "/" + detail.session.sessionID
            }
        }
        return groups.map { id, items in
            let first = items[0]
            // 会话中途可能切换目录，以累计花费最多的为准
            let costs = Dictionary(items.map { (resolver.identity(of: $0.project), ($0.usd, $0.tokens.total)) }) {
                ($0.0 + $1.0, $0.1 + $1.1)
            }
            let project = costs.max { ($0.value.0, $0.value.1, $1.key.id) < ($1.value.0, $1.value.1, $0.key.id) }!.key
            var row: DetailRow
            switch grouping {
            case .project:
                let worktrees = Set(items.compactMap(\.project).filter(resolver.isWorktree)).count
                row = DetailRow(
                    id: id, title: project.name,
                    subtitle: [DisplayText.path(project.id), worktrees > 0 ? "含 \(worktrees) 个工作树" : ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
            case .model:
                row = DetailRow(id: id, title: DisplayText.modelName(first.model), subtitle: first.model)
            case .session:
                let costs = Dictionary(items.map { ($0.model, ($0.usd, $0.tokens.total)) }) { ($0.0 + $1.0, $0.1 + $1.1) }
                row = DetailRow(id: id, title: "", subtitle: project.name)
                row.mainModel = costs.max { ($0.value.0, $0.value.1, $1.key) < ($1.value.0, $1.value.1, $0.key) }.map { DisplayText.modelName($0.key) }
                row.session = first.session
                row.logPath = items.compactMap(\.logPath).min()
            }
            for item in items { row.total.add(item) }
            let providers = Set(items.map(\.session.provider))
            row.providers = order.filter(providers.contains)
            row.sessions = Set(items.map(\.session))
            row.lastUsedAt = items.map(\.lastUsedAt).max() ?? .distantPast
            return row
        }
        // 字典的顺序每次都不同，固定下来才能判断内容有没有变化
        .sorted { $0.id < $1.id }
    }

    /// 天数较多时按周或按月合并，柱子才不会太细。没有用量的日子也保留位置。
    private static func buckets(
        _ details: [UsageDetail], interval: (from: Date, to: Date), calendar: Calendar
    ) -> [DetailBucket] {
        let days = calendar.dateComponents([.day], from: interval.from, to: interval.to).day ?? 0
        let unit: DetailBucket.Unit = days <= 62 ? .day : days <= 370 ? .week : .month
        func start(_ date: Date) -> Date {
            switch unit {
            case .day: return calendar.startOfDay(for: date)
            case .week:
                // 从星期一开始
                let weekday = (calendar.component(.weekday, from: date) + 5) % 7
                return calendar.startOfDay(for: calendar.date(byAdding: .day, value: -weekday, to: date) ?? date)
            case .month: return calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
            }
        }
        var result: [DetailBucket] = [], positions: [Date: Int] = [:]
        var date = start(interval.from)
        while date < interval.to {
            positions[date] = result.count
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            result.append(DetailBucket(
                start: date, label: unit == .month ? "\(parts.year!)年\(parts.month!)月"
                    : "\(parts.month!)月\(parts.day!)日" + (unit == .week ? " 起一周" : "")))
            let next = switch unit {
            case .day: calendar.date(byAdding: .day, value: 1, to: date)
            case .week: calendar.date(byAdding: .day, value: 7, to: date)
            case .month: calendar.date(byAdding: .month, value: 1, to: date)
            }
            guard let next, next > date else { break }
            date = start(next)
        }
        for detail in details {
            guard let day = UsageReport.date(detail.day, calendar: calendar), let index = positions[start(day)] else { continue }
            result[index].totals[detail.session.provider, default: UsageTotal()].add(detail)
        }
        return result
    }
}

extension UsageTotal {
    mutating func add(_ detail: UsageDetail) {
        tokens = tokens + detail.tokens
        usd += detail.usd
        requests += detail.requests
        unpricedRequests += detail.unpricedRequests
    }
}

struct DetailSort: Equatable {
    var column = DetailColumn.cost
    var isDescending = true

    /// 再次点击同一列时反向。
    mutating func toggle(_ column: DetailColumn) {
        self = DetailSort(column: column, isDescending: column == self.column ? !isDescending : true)
    }

    func apply(_ rows: [DetailRow]) -> [DetailRow] {
        rows.sorted { a, b in
            let (x, y) = (a.value(column), b.value(column))
            // 数值相同时按固定顺序，避免刷新后跳动
            return x == y ? a.id < b.id : isDescending ? x > y : x < y
        }
    }
}

/// 表格里显示的行。放不下的合并成一行，保证各行之和等于合计。
struct DetailTable: Equatable {
    var rows: [DetailRow]
    var others: DetailRow?

    init(_ sorted: [DetailRow], grouping: DetailGrouping, order: [ProviderID], isExpanded: Bool) {
        // 只差一行时直接显示，不必折叠
        guard !isExpanded, grouping.visibleRows < .max, sorted.count > grouping.visibleRows + 1 else {
            rows = sorted
            return
        }
        rows = Array(sorted.prefix(grouping.visibleRows))
        let rest = sorted.dropFirst(grouping.visibleRows)
        var row = DetailRow(id: "others", title: "其他 \(rest.count) 个\(grouping.title)", subtitle: "点击展开")
        for item in rest { row.total.merge(item.total) }
        let providers = Set(rest.flatMap(\.providers))
        row.providers = order.filter(providers.contains)
        row.sessions = rest.reduce(into: []) { $0.formUnion($1.sessions) }
        row.lastUsedAt = rest.map(\.lastUsedAt).max() ?? .distantPast
        others = row
    }
}

/// 图表的纵轴：从零开始，最多四条刻度线。
struct AxisScale: Equatable {
    let step: Double
    let maximum: Double

    /// - Parameter isInteger: 数值只能是整数，刻度也不能出现小数
    init(_ value: Double, isInteger: Bool = false) {
        guard value > 0, value.isFinite else { (step, maximum) = (1, 1); return }
        let raw = value / 4, power = pow(10, floor(log10(raw)))
        let candidates = [1, 2, 2.5, 5, 10].map { $0 * power }.filter { !isInteger || $0 == $0.rounded() }
        step = candidates.first { $0 >= raw * (1 - 1e-9) } ?? 1
        maximum = (value / step).rounded(.up) * step
    }

    /// 区分相邻刻度需要的小数位数。
    var fractionDigits: Int {
        (0...12).first { digits in
            let scaled = step * pow(10, Double(digits))
            return abs(scaled - scaled.rounded()) < 1e-6 * max(scaled, 1) && scaled >= 1
        } ?? 12
    }

    var ticks: [Double] { Array(stride(from: step, through: maximum * (1 + 1e-9), by: step)) }
}

/// 筛选菜单的选项。名称相同的加上完整的路径或编号，否则无法分辨。
enum FilterOptions {
    static func names(_ options: [(name: String, detail: String)]) -> [String] {
        let counts = Dictionary(options.map { ($0.name, 1) }, uniquingKeysWith: +)
        return options.map { counts[$0.name]! > 1 && !$0.detail.isEmpty ? "\($0.name)（\($0.detail)）" : $0.name }
    }
}

enum DetailCSV {
    static func make(_ rows: [DetailRow], grouping: DetailGrouping, titles: [LiveSession.ID: String]) -> String {
        var header = [grouping.title]
        switch grouping {
        case .project: header += ["目录", "工具", "会话数"]
        case .model: header += ["工具"]
        case .session: header += ["会话 ID", "项目", "工具", "主要模型"]
        }
        header += ["请求数", "未定价请求数", "输入", "缓存读取", "缓存写入", "输出", "Token 合计", "等价成本（美元）", "最近使用"]
        let lines = rows.map { row -> [String] in
            let tools = row.providers.map(\.rawValue).joined(separator: " ")
            var fields: [String]
            switch grouping {
            case .project: fields = [row.title, row.id, tools, "\(row.sessions.count)"]
            case .model: fields = [row.subtitle, tools]
            case .session:
                fields = [
                    row.session.flatMap { titles[$0] } ?? "", row.session?.sessionID ?? "", row.subtitle, tools, row.mainModel ?? "",
                ]
            }
            let tokens = row.total.tokens
            fields += [
                "\(row.total.requests)", "\(row.total.unpricedRequests)", "\(tokens.input)", "\(tokens.cacheRead)",
                "\(tokens.cacheWrite + tokens.cacheWrite1h)", "\(tokens.output)", "\(tokens.total)",
                String(format: "%.15g", row.total.usd),
                time(row.lastUsedAt),
            ]
            return fields
        }
        // 开头的标记让 Excel 按 UTF-8 打开，否则中文会变成乱码
        return "\u{FEFF}" + ([header] + lines).map { $0.map(escape).joined(separator: ",") + "\r\n" }.joined()
    }

    /// 本地时间，例如 `2026-12-31 09:08:55`
    private static func time(_ date: Date) -> String {
        let parts = Calendar.local.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d-%02d-%02d %02d:%02d:%02d", parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!)
    }

    static func escape(_ field: String) -> String {
        // 标题可能来自提示词。以这些字符开头时，表格软件会当成公式执行，前面有空白也一样
        var text = field
        if let first = text.unicodeScalars.first(where: { !$0.properties.isWhitespace }), "=+-@".unicodeScalars.contains(first),
           Double(text) == nil { text = "'" + text }
        // 按 Unicode 标量判断：逗号后面跟着组合字符时，会被合并成一个字符而漏掉
        let special: Set<Unicode.Scalar> = [",", "\"", "\n", "\r"]
        guard text.unicodeScalars.contains(where: special.contains) else { return text }
        var quoted = "\"".unicodeScalars
        for scalar in text.unicodeScalars {
            if scalar == "\"" { quoted.append(scalar) }
            quoted.append(scalar)
        }
        quoted.append("\"")
        return String(quoted)
    }
}
