import Foundation
import Testing
@testable import TiquotaCore
import TiquotaProviders
@testable import TiquotaUI

private let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/New_York")!
    return calendar
}()

private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

private func row(_ day: String, _ provider: ProviderID, _ tokens: Int, usd: Double = 1, cached: Int = 0) -> DailyUsage {
    DailyUsage(day: day, provider: provider, tokens: TokenCounts(input: tokens - cached, cacheRead: cached), usd: usd, requests: 2, unpricedRequests: 1)
}

@Suite struct UsageReportTests {
    // 2026-12-31 是星期四
    private let report = UsageReport([
        row("2025-12-31", .codex, 1000), row("2026-12-01", .codex, 200), row("2026-12-02", .codex, 100),
        row("2026-12-25", .claude, 40, cached: 30), row("2026-12-31", .claude, 10, usd: 2.5), row("2026-12-31", .codex, 5),
        row("坏数据", .codex, 9),
    ], now: date(2026, 12, 31, hour: 23), calendar: calendar)

    @Test func 各时间范围包含今天() {
        #expect(UsagePeriod.allCases.map { report.total($0).tokens.total } == [15, 55, 155, 355])
        #expect(report.total(nil).tokens.total == 1355 && report.total(nil, provider: .claude).tokens.total == 50)
        #expect(report.total(.day).usd == 3.5 && report.total(.day).unpricedRequests == 2)
        #expect(report.total(.week, provider: .claude).cacheHitRate == 60)
        #expect(report.total(.day, provider: .antigravity).cacheHitRate == nil)
    }

    @Test func 未定价的成本不显示成零() {
        #expect(UsageTotal(usd: 0, requests: 0).cost == "$0.00")
        #expect(UsageTotal(usd: 0, requests: 2, unpricedRequests: 2).cost == "未定价")
        #expect(UsageTotal(usd: 1.5, requests: 3, unpricedRequests: 2).cost == "$1.50+")
        #expect(UsageTotal(usd: 1.5, requests: 3).cost == "$1.50")
        #expect(UsageTotal(requests: 3, unpricedRequests: 2).costHelp.contains("2 次请求未定价"))
    }

    @Test func 统计使用公历() {
        // 数据库给出的是公历日期，与系统日历设置无关
        #expect(Calendar.local.identifier == .gregorian && Calendar.local.timeZone == .current)
        let now = Calendar.local.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12))!
        #expect(UsageReport([row("2026-12-31", .claude, 7)], now: now).total(.day).tokens.total == 7)
        #expect(DisplayText.date(now) == "12月31日")
    }

    @Test func 工具日期或时区变化后失效() {
        let now = date(2026, 12, 31, hour: 23)
        let report = UsageReport([], providers: [.claude], now: now, calendar: calendar)
        #expect(report.isValid(providers: [.claude], now: now, calendar: calendar))
        #expect(!report.isValid(providers: [.claude, .codex], now: now, calendar: calendar))
        #expect(!report.isValid(providers: [.claude], now: now + 3600, calendar: calendar))
        var other = calendar
        other.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        #expect(!report.isValid(providers: [.claude], now: now, calendar: other))
    }

    @Test func 累计包含图表之前的用量() {
        #expect(report.cumulative(weeks: 3) == [1300, 1340, 1355])
        #expect(report.cumulative(weeks: 3, provider: .claude) == [0, 40, 50])
    }

    @Test func 悬停位置对应的格子() {
        let grid = HeatGrid(columns: 38, width: 516)
        for (column, row) in [(0, 0), (37, 3), (20, 6)] {
            // 格子的左上角和右下角都属于自己
            for inset in [0.1, grid.side - 0.1] {
                let point = CGPoint(x: CGFloat(column) * grid.step + inset, y: CGFloat(row) * grid.step + inset)
                #expect(grid.cell(at: point, rows: 7)! == (column, row))
            }
        }
        #expect(grid.cell(at: CGPoint(x: -1, y: 0), rows: 7) == nil && grid.cell(at: CGPoint(x: 0, y: 200), rows: 7) == nil)
    }

    @Test func 来源占比按固定顺序() {
        let shares = report.shares(.day, order: [.claude, .codex, .antigravity])
        #expect(shares.map(\.id) == [.claude, .codex] && shares.map(\.tokens) == [10, 5])
        #expect(abs(shares.reduce(0) { $0 + $1.fraction } - 1) < 1e-9)
        // 用量大的不会排到前面，颜色和位置保持不变
        #expect(report.shares(.year, order: [.claude, .codex]).map(\.id) == [.claude, .codex])
        #expect(UsageReport([], now: Date()).shares(.year, order: [.claude]).isEmpty)
    }

    @Test func 按周排列从星期一开始() {
        let weeks = report.weeks(3)
        #expect(weeks.map(\.count) == [7, 7, 4])
        #expect(weeks[2].map(\.date) == (28...31).map { date(2026, 12, $0) })
        #expect(weeks[1][4].total.tokens.total == 40 && weeks[2][3].total.tokens.total == 15)
        #expect(report.tokens(before: weeks[0][0].date) == 1300)
        #expect(report.recent(30).count == 30 && report.recent(30)[0].total.tokens.total == 100)
    }

    @Test func 夏令时切换不会漏天或重复() {
        // 2026-11-01 有 25 小时，2026-03-08 只有 23 小时
        for now in [date(2026, 11, 3, hour: 1), date(2026, 3, 10, hour: 1)] {
            let days = UsageReport([], now: now, calendar: calendar).recent(10).map(\.date)
            #expect(Set(days).count == 10 && days.allSatisfy { calendar.startOfDay(for: $0) == $0 })
        }
    }

    @Test func 热力图深浅() {
        #expect(HeatLevel.levels([0, 1, 2, 3, 4]) == [0, 1, 2, 3, 4])
        #expect(HeatLevel.levels([0, 0]) == [0, 0] && HeatLevel.levels([5]) == [4] && HeatLevel.levels([]) == [])
        // 相同的值深浅相同
        #expect(Set(HeatLevel.levels([7, 7, 7, 7])).count == 1)
    }
}

@MainActor @Suite struct UsageObservationTests {
    private func wait(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func 停用工具后不再使用旧统计() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        let name = "tiquota-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
        for (index, provider) in [ProviderID.claude, .codex].enumerated() {
            let event = UsageEvent(
                provider: provider, key: "1", sessionID: "s", projectPath: nil, model: "m", startedAt: nil,
                endedAt: Date(), tokens: TokenCounts(input: index + 1))
            try await store.commit(
                LogFileRecord(
                    path: "/\(index)", provider: provider, inode: 1, size: 1, modifiedAt: 1, parserVersion: 1,
                    cursor: LogCursor(offset: 0, state: Data()), fingerprint: Data()),
                events: [PricedEvent(event: event, usd: 1, priceRevision: "v")], replacing: false)
        }
        let model = AppModel(defaults: defaults)
        model.providers = [.claude, .codex].map { ProviderDescriptor(id: $0, displayName: $0.rawValue) }
        func tokens() -> Int? { model.report(now: Date())?.total(nil).tokens.total }

        // 数据库还没准备好时没有统计，也不会报错
        let early = Task { await model.observeUsage() }
        try await Task.sleep(for: .milliseconds(30))
        #expect(tokens() == nil && model.problem == nil)
        early.cancel()
        await early.value
        model.store = store

        // 两个面板同时打开，关掉一个后另一个仍会更新
        let first = Task { await model.observeUsage() }, second = Task { await model.observeUsage() }
        #expect(await wait { tokens() == 3 })
        first.cancel()
        await first.value
        model.settings.disabledProviders = [.claude]
        #expect(tokens() == nil)
        #expect(await wait { tokens() == 2 })

        // 全部关闭后修改设置，旧统计立即失效，重新打开时再读取
        second.cancel()
        await second.value
        model.settings.disabledProviders = []
        try await Task.sleep(for: .milliseconds(50))
        #expect(tokens() == nil)
        let third = Task { await model.observeUsage() }
        #expect(await wait { tokens() == 3 })
        third.cancel()
        await third.value
    }
}
