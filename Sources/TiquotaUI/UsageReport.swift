import Foundation
import TiquotaCore

enum UsagePeriod: Int, CaseIterable {
    case day = 1, week = 7, month = 30, year = 365

    var title: String {
        switch self {
        case .day: "日"
        case .week: "周"
        case .month: "月"
        case .year: "年"
        }
    }
}

/// 一段时间的合计。
struct UsageTotal: Equatable {
    var tokens = TokenCounts()
    /// 已定价部分的成本
    var usd = 0.0
    var requests = 0
    var unpricedRequests = 0

    mutating func add(_ day: DailyUsage) {
        tokens = tokens + day.tokens
        usd += day.usd
        requests += day.requests
        unpricedRequests += day.unpricedRequests
    }

    /// 未定价的不能当作 0：全部未定价时直接写明，部分未定价时加上“+”，表示实际更高。
    var cost: String {
        if unpricedRequests > 0, unpricedRequests == requests { return "未定价" }
        return DisplayText.money(usd) + (unpricedRequests > 0 ? "+" : "")
    }

    var costHelp: String {
        "按 API 价格折算，不是订阅的实际扣费"
            + (unpricedRequests > 0 ? "\n另有 \(unpricedRequests) 次请求未定价，没有计入" : "")
    }

    /// 缓存命中率，0–100。没有输入时为 nil。
    var cacheHitRate: Double? {
        tokens.context > 0 ? Double(tokens.cacheRead) / Double(tokens.context) * 100 : nil
    }
}

/// 用量页的全部统计。由每日明细在内存里计算，切换范围和工具时不用再查数据库。
struct UsageReport: Equatable {
    /// 图表里的一天。`total` 为空表示当天没有用量。
    struct Day: Equatable {
        let date: Date
        let total: UsageTotal
    }

    struct Share: Equatable, Identifiable {
        let id: ProviderID
        let tokens: Int
        let fraction: Double
    }

    let today: Date
    /// 查询时启用的工具
    let providers: [ProviderID]
    private let days: [ProviderID: [Date: UsageTotal]]
    private let calendar: Calendar

    init(_ rows: [DailyUsage], providers: [ProviderID] = [], now: Date, calendar: Calendar = .local) {
        self.calendar = calendar
        self.providers = providers
        today = calendar.startOfDay(for: now)
        var days: [ProviderID: [Date: UsageTotal]] = [:]
        for row in rows {
            guard let date = Self.date(row.day, calendar: calendar) else { continue }
            days[row.provider, default: [:]][date, default: UsageTotal()].add(row)
        }
        self.days = days
    }

    /// 数据库给出的日期，例如 `2026-12-31`，换算成当天零点。
    static func date(_ day: String, calendar: Calendar) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
            .map { calendar.startOfDay(for: $0) }
    }

    static func == (a: UsageReport, b: UsageReport) -> Bool {
        a.today == b.today && a.providers == b.providers && a.calendar == b.calendar && a.days == b.days
    }

    /// 工具、日期或时区变化后，之前的统计不能再用。
    func isValid(providers: [ProviderID], now: Date, calendar: Calendar = .local) -> Bool {
        self.providers == providers && self.calendar == calendar && today == calendar.startOfDay(for: now)
    }

    /// 最近 `period` 天的合计，包含今天。nil 表示全部时间。
    func total(_ period: UsagePeriod?, provider: ProviderID? = nil) -> UsageTotal {
        let start = period.map { date(daysAgo: $0.rawValue - 1) } ?? .distantPast
        var result = UsageTotal()
        for (id, values) in days where provider == nil || provider == id {
            for (date, value) in values where date >= start && date <= today { result.merge(value) }
        }
        return result
    }

    /// 各工具的 token 占比，顺序由调用方指定，不随用量变化。没有用量的不包含在内。
    func shares(_ period: UsagePeriod, order: [ProviderID]) -> [Share] {
        let values = order.map { ($0, total(period, provider: $0).tokens.total) }.filter { $0.1 > 0 }
        let sum = Double(values.reduce(0) { $0 + $1.1 })
        return values.map { Share(id: $0.0, tokens: $0.1, fraction: Double($0.1) / sum) }
    }

    /// 最近若干天，从早到晚，每天一项。
    func recent(_ count: Int, provider: ProviderID? = nil) -> [Day] {
        (0..<count).reversed().map { day(date(daysAgo: $0), provider) }
    }

    /// 最近若干周，每周 7 天，从星期一开始。本周还没到的日子不包含在内。
    func weeks(_ count: Int, provider: ProviderID? = nil) -> [[Day]] {
        // 1 是星期日
        let weekday = (calendar.component(.weekday, from: today) + 5) % 7
        return (0..<count).map { week in
            (0..<7).compactMap { index in
                let ago = (count - 1 - week) * 7 + weekday - index
                return ago >= 0 ? day(date(daysAgo: ago), provider) : nil
            }
        }
    }

    /// 早于这一天的累计 token，用来画累计曲线的起点。
    func tokens(before date: Date, provider: ProviderID? = nil) -> Int {
        days.filter { provider == nil || provider == $0.key }
            .reduce(0) { $0 + $1.value.reduce(0) { $1.key < date ? $0 + $1.value.tokens.total : $0 } }
    }

    /// 每周结束时的累计 token，包含图表范围之前的用量。
    func cumulative(weeks count: Int, provider: ProviderID? = nil) -> [Int] {
        let weeks = weeks(count, provider: provider)
        var total = weeks.first?.first.map { tokens(before: $0.date, provider: provider) } ?? 0
        return weeks.map { week in
            total += week.reduce(0) { $0 + $1.total.tokens.total }
            return total
        }
    }

    private func day(_ date: Date, _ provider: ProviderID?) -> Day {
        var total = UsageTotal()
        for (id, values) in days where provider == nil || provider == id {
            if let value = values[date] { total.merge(value) }
        }
        return Day(date: date, total: total)
    }

    /// 按日历计算，夏令时切换当天不是 24 小时。
    private func date(daysAgo count: Int) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .day, value: -count, to: today) ?? today)
    }
}

extension Calendar {
    /// 统计用的日历：固定为公历，使用当前时区。
    ///
    /// 数据库按公历给出日期。系统设置为佛历、民国历等时，不能用 `Calendar.current` 解释这些数字。
    static var local: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}

/// 活动图的格子排列。
struct HeatGrid {
    static let gap: CGFloat = 3
    let columns: Int
    let width: CGFloat

    var step: CGFloat { (width + Self.gap) / CGFloat(columns) }
    var side: CGFloat { step - Self.gap }

    /// 鼠标所在的格子，超出范围时为 nil。
    func cell(at point: CGPoint, rows: Int) -> (column: Int, row: Int)? {
        guard step > 0, point.x >= 0, point.y >= 0 else { return nil }
        let column = Int(point.x / step), row = Int(point.y / step)
        return column < columns && row < rows ? (column, row) : nil
    }
}

extension UsageTotal {
    mutating func merge(_ other: UsageTotal) {
        tokens = tokens + other.tokens
        usd += other.usd
        requests += other.requests
        unpricedRequests += other.unpricedRequests
    }
}

/// 热力图的深浅，0 表示没有用量，1–4 按四分位划分。
///
/// 用量通常相差几十倍，按数值直接换算时大部分日子会看不出区别。
enum HeatLevel {
    static func levels(_ values: [Int]) -> [Int] {
        let sorted = values.filter { $0 > 0 }.sorted()
        guard !sorted.isEmpty else { return values.map { _ in 0 } }
        return values.map { value in
            guard value > 0 else { return 0 }
            // 不超过这个值的占比
            var low = 0, high = sorted.count
            while low < high {
                let middle = (low + high) / 2
                if sorted[middle] <= value { low = middle + 1 } else { high = middle }
            }
            return min(4, (low * 4 + sorted.count - 1) / sorted.count)
        }
    }
}
