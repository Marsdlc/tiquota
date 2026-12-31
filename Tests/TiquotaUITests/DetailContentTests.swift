import AppKit
import SwiftUI
import Testing
@testable import TiquotaCore
import TiquotaProviders
@testable import TiquotaUI

private let calendar = Calendar.local
private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}
private let now = date(2026, 12, 31, 15)
private let order: [ProviderID] = [.claude, .codex, .antigravity]

private func detail(
    _ day: String, _ provider: ProviderID, _ session: String, _ project: String?, _ model: String, usd: Double,
    unpriced: Int = 0, tokens: Int = 100
) -> UsageDetail {
    UsageDetail(
        day: day, session: .init(provider: provider, sessionID: session), project: project, model: model,
        tokens: TokenCounts(input: tokens, cacheRead: tokens * 9, cacheWrite: 3, cacheWrite1h: 4, output: 5), usd: usd,
        requests: 2, unpricedRequests: unpriced, lastUsedAt: UsageReport.date(day, calendar: calendar)! + 3600, logPath: "/log/\(session)")
}

/// 三家工具、多个项目和模型的组合，会话会跨天、跨模型
private let details: [UsageDetail] = (0..<240).map { index in
    let provider = order[index % 3]
    return detail(
        "2026-12-\(String(format: "%02d", 2 + index % 30))", provider, "s\(index % 37)",
        index % 11 == 0 ? nil : index % 5 == 0 ? "/h/.t3/worktrees/p1/t\(index)" : "/w/p\(index % 17)",
        index % 13 == 0 ? "未知模型" : "claude-opus-5-\(index % 4)",
        usd: index % 13 == 0 ? 0 : Double(index % 29) / 4, unpriced: index % 13 == 0 ? 2 : 0, tokens: index * 17)
}
private let resolver = ProjectResolver(paths: details.compactMap(\.project)) { _ in nil }

private func content(_ filter: DetailFilter = DetailFilter(), _ items: [UsageDetail] = details, range: DetailRange = .month) -> DetailContent {
    DetailContent(items, resolver: resolver, filter: filter, order: order, interval: range.interval(now: now))
}

@Suite struct DetailContentTests {
    @Test func 任意筛选下明细之和等于总计() {
        let all = content()
        var filters = [DetailFilter()]
        for provider in order + [nil] {
            for project in [nil, all.projects[0], .unknown] {
                for model in [nil, all.models[0], "未知模型"] { filters.append(DetailFilter(provider: provider, project: project, model: model)) }
            }
        }
        for filter in filters {
            let content = content(filter)
            for grouping in DetailGrouping.allCases {
                let rows = content.rows[grouping]!
                for isExpanded in [true, false] {
                    let table = DetailTable(DetailSort().apply(rows), grouping: grouping, order: order, isExpanded: isExpanded)
                    var sum = UsageTotal()
                    (table.rows + (table.others.map { [$0] } ?? [])).forEach { sum.merge($0.total) }
                    #expect(sum.tokens == content.total.tokens && sum.requests == content.total.requests)
                    #expect(sum.unpricedRequests == content.total.unpricedRequests && abs(sum.usd - content.total.usd) < 1e-6)
                }
            }
            // 同一个会话会出现在多个项目里，去重后才等于合计
            for grouping in DetailGrouping.allCases {
                let table = DetailTable(content.rows[grouping]!, grouping: grouping, order: order, isExpanded: false)
                let sessions = (table.rows + (table.others.map { [$0] } ?? [])).reduce(into: Set()) { $0.formUnion($1.sessions) }
                #expect(sessions == content.sessions)
            }
            var chart = UsageTotal()
            content.buckets.flatMap(\.totals.values).forEach { chart.merge($0) }
            #expect(chart.tokens == content.total.tokens && abs(chart.usd - content.total.usd) < 1e-6)
            #expect(content.rows[.session]!.count == content.sessions.count)
            // 菜单选项不受当前筛选影响，否则选了一项之后就换不成别的
            #expect(content.projects == all.projects && content.models == all.models)
        }
        #expect(all.total.requests == 480)
    }

    @Test func 项目归并工作树() {
        let row = content().rows[.project]!.first { $0.id == "/w/p1" }
        #expect(row?.title == "p1" && row?.subtitle.hasPrefix("/w/p1 · 含 ") == true && row?.providers == order)
        #expect(content().rows[.project]!.allSatisfy { !$0.id.contains("worktrees") })
        #expect(content().rows[.project]!.contains { $0.title == "未知项目" && $0.subtitle.isEmpty })
    }

    @Test func 会话的主要模型和模型分工具列出() {
        let items = [
            detail("2026-12-30", .claude, "a", "/w/x", "claude-opus-5-6", usd: 1),
            detail("2026-12-31", .claude, "a", "/w/x", "claude-haiku-5-5", usd: 3),
            detail("2026-12-31", .antigravity, "a", "/w/x", "claude-haiku-5-5", usd: 0.5),
        ]
        let content = content(DetailFilter(), items)
        let sessions = DetailSort().apply(content.rows[.session]!)
        #expect(sessions.map(\.mainModel) == ["Haiku 5.5", "Haiku 5.5"] && sessions.map(\.total.usd) == [4, 0.5])
        #expect(sessions[0].session == items[0].session && sessions[0].logPath == "/log/a" && sessions[0].subtitle == "x")
        #expect(DetailSort().apply(content.rows[.model]!).map(\.providers) == [[.claude], [.claude], [.antigravity]])
        #expect(content.total.cost == "$4.50")
    }

    @Test func 时间范围() {
        func days(_ range: DetailRange) -> [Date] { let i = range.interval(now: now); return [i.from, i.to] }
        #expect(days(.today) == [date(2026, 12, 31), date(2027, 1, 1)])
        #expect(days(.week) == [date(2026, 12, 25), date(2027, 1, 1)])
        #expect(days(.month) == [date(2026, 12, 2), date(2027, 1, 1)])
        // 起止日期都包含，填反了也一样
        #expect(days(.custom(CalendarDay(date(2026, 3, 5, 9)), CalendarDay(date(2026, 2, 1, 20)))) == [date(2026, 2, 1), date(2026, 3, 6)])
    }

    @Test func 图表按天数合并() {
        func buckets(_ from: Date, _ to: Date) -> [DetailBucket] { content(DetailFilter(), [], range: .custom(CalendarDay(from), CalendarDay(to))).buckets }
        #expect(content(range: .today).buckets.count == 1 && content().buckets.count == 30)
        #expect(content().buckets.first?.label == "12月2日" && content().buckets.last?.start == date(2026, 12, 31))
        let weeks = buckets(date(2026, 1, 1), date(2026, 12, 31))
        // 2026-01-01 是星期四，从那一周的星期一开始
        #expect(weeks.first?.start == date(2025, 12, 29) && weeks.count == 53 && weeks[1].label == "1月5日 起一周")
        let months = buckets(date(2025, 6, 15), date(2026, 12, 31))
        #expect(months.count == 19 && months.first?.label == "2025年6月" && months.last?.start == date(2026, 12, 1))
    }

    @Test func 排序和折叠() {
        var sort = DetailSort()
        let rows = content().rows[.project]!
        #expect(sort.apply(rows).map(\.total.usd) == rows.map(\.total.usd).sorted(by: >))
        sort.toggle(.cost)
        #expect(!sort.isDescending)
        sort.toggle(.requests)
        #expect(sort == DetailSort(column: .requests, isDescending: true))
        // 数值相同时顺序固定
        #expect(sort.apply(rows).map(\.id) == sort.apply(rows.shuffled()).map(\.id))

        func table(_ count: Int, _ isExpanded: Bool = false) -> DetailTable {
            DetailTable((0..<count).map { DetailRow(id: "\($0)", title: "", subtitle: "", sessions: [.init(provider: .claude, sessionID: "\($0)")]) }, grouping: .project, order: order, isExpanded: isExpanded)
        }
        #expect(table(10).rows.count == 10 && table(10).others == nil)
        #expect(table(11).rows.count == 9 && table(11).others?.title == "其他 2 个项目" && table(11).others?.sessions.count == 2)
        #expect(table(11, true).rows.count == 11 && table(11, true).others == nil)
    }

    @Test(arguments: [(142.9, 50, 150), (0, 1, 1), (4, 1, 4), (0.037, 0.01, 0.04), (381e6, 1e8, 4e8), (9.1, 2.5, 10)] as [(Double, Double, Double)])
    func 坐标轴(value: Double, step: Double, maximum: Double) {
        let scale = AxisScale(value)
        #expect(abs(scale.step - step) < step * 1e-9 && abs(scale.maximum - maximum) < maximum * 1e-9)
        #expect(scale.maximum >= value && scale.ticks.count <= 4)
    }

    @Test func 小数值的刻度() {
        #expect(AxisScale(0.003).fractionDigits == 3 && AxisScale(142).fractionDigits == 0 && AxisScale(9.1).fractionDigits == 1)
        for value in 1...40 {
            let scale = AxisScale(Double(value), isInteger: true)
            #expect(scale.ticks.allSatisfy { $0 == $0.rounded() } && scale.maximum >= Double(value) && scale.ticks.count <= 4)
        }
    }

    @Test func 切换时区后自定义日期不变() {
        let day = CalendarDay(date(2026, 12, 31))
        for zone in ["Asia/Taipei", "America/Los_Angeles"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            let interval = DetailRange.custom(day, day).interval(now: now, calendar: calendar)
            #expect(CalendarDay(interval.from, calendar: calendar) == day && interval.to.timeIntervalSince(interval.from) == 86_400)
        }
    }

    @Test func 会话的项目按累计成本判断() {
        let items = [
            detail("2026-12-29", .claude, "a", "/w/x", "m", usd: 6), detail("2026-12-30", .claude, "a", "/w/x", "m", usd: 6),
            detail("2026-12-31", .claude, "a", "/w/y", "m", usd: 10),
        ]
        #expect(content(DetailFilter(), items).rows[.session]!.map(\.subtitle) == ["x"])
    }

    @Test func 同名的筛选项加上完整名称() {
        #expect(FilterOptions.names([("app", "~/a/app"), ("web", "~/web"), ("app", "~/b/app")]) == ["app（~/a/app）", "web", "app（~/b/app）"])
    }

    @Test func 导出() {
        #expect(DetailCSV.escape("\n =1") == "\"'\n =1\"")
        // 逗号后面跟着组合字符
        #expect(DetailCSV.escape("a,\u{301}b").unicodeScalars.first == "\"")
        let small = DetailCSV.make([DetailRow(id: "a", title: "a", subtitle: "", total: UsageTotal(usd: 0.0000004))], grouping: .model, titles: [:])
        #expect(small.contains(",4e-07,"))
        #expect(DetailCSV.escape("普通") == "普通" && DetailCSV.escape("a,b") == "\"a,b\"")
        #expect(DetailCSV.escape("他说\"好\"\n") == "\"他说\"\"好\"\"\n\"")
        // 不能让表格软件把标题当成公式
        #expect(DetailCSV.escape("=1+1") == "'=1+1" && DetailCSV.escape("@x,y") == "\"'@x,y\"" && DetailCSV.escape("-1.5") == "-1.5")
        let rows = content().rows[.session]!
        let csv = DetailCSV.make(rows, grouping: .session, titles: [rows[0].session!: "=标题"])
        let lines = csv.components(separatedBy: "\r\n")
        #expect(csv.hasPrefix("\u{FEFF}会话,会话 ID,项目,工具,主要模型,请求数") && lines.count == rows.count + 2)
        #expect(lines[1].hasPrefix("'=标题,"))
        for grouping in DetailGrouping.allCases {
            let lines = DetailCSV.make(content().rows[grouping]!, grouping: grouping, titles: [:]).components(separatedBy: "\r\n").dropLast()
            #expect(Set(lines.map { $0.split(separator: ",", omittingEmptySubsequences: false).count }).count == 1)
        }
    }

    @Test func 日期和路径文字() {
        #expect([0, 1, 2, 400].map { DisplayText.day(calendar.date(byAdding: .day, value: -$0, to: now)!, now: now) }
            == ["今天", "昨天", "12月29日", "2025年11月26日"])
        #expect(DisplayText.path("/h/me/a", home: "/h/me") == "~/a" && DisplayText.path("/h/me2/a", home: "/h/me") == "/h/me2/a")
    }

    @Test func 价格列表() {
        func price(_ vendor: String, _ model: String, _ input: Double) -> ModelPrice {
            ModelPrice(vendor: vendor, model: model, standard: PriceSchedule(base: PriceRates(input: input, output: 1)))
        }
        let catalog = PricingCatalog(tables: [
            PriceTable(source: .liteLLM, fetchedAt: now, models: [price("anthropic", "claude-opus-5-6", 4)]),
            PriceTable(source: .modelsDev, fetchedAt: now, models: [price("anthropic", "claude-opus-5-6", 9), price("openai", "gpt-6", 2)]),
        ])
        func summary(_ model: String, _ provider: ProviderID, unpriced: Int = 0) -> UsageSummary {
            UsageSummary(
                key: model, provider: provider, requests: 5, tokens: TokenCounts(), usd: 1, unpricedRequests: unpriced, lastUsedAt: now)
        }
        let used = PriceRow.used(
            [summary("claude-opus-5-6", .claude), summary("x", .codex, unpriced: 3), summary("claude-opus-5-6", .antigravity, unpriced: 4), summary("x", .claude, unpriced: 2)],
            catalog: catalog, vendors: [.claude: ["anthropic"], .codex: ["openai"], .antigravity: ["gemini", "anthropic"]])
        #expect(used.map(\.model) == ["claude-opus-5-6", "x"] && used[1].schedule == nil && used[1].unpricedRequests == 5)
        // 有价格的模型也可能有没计入成本的请求
        #expect(used[0].unpricedRequests == 4)
        // 显示的是实际用来计价的来源
        #expect(used[0].source == "LiteLLM" && used[0].schedule?.base.input == 4)
        #expect(PriceRow.all(catalog).map(\.source) == ["LiteLLM", "models.dev"])
        #expect(used[0].matches("OPUS 5.6") && used[0].matches("claude") && !used[0].matches("opus 5.5") && used[0].matches(""))
    }
}

@MainActor @Suite struct DetailModelTests {
    private struct Setup {
        let app: AppModel, model: DetailModel, store: UsageStore, directory: URL
    }

    private func wait(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func add(_ store: UsageStore, _ key: String, daysAgo: Int = 0) async throws {
        let event = UsageEvent(
            provider: .claude, key: key, sessionID: "s", projectPath: "/w/x", model: "m", startedAt: nil,
            endedAt: Date() - Double(daysAgo) * 86_400, tokens: TokenCounts(input: 1))
        try await store.commit(
            LogFileRecord(
                path: "/a", provider: .claude, inode: 1, size: 1, modifiedAt: 1, parserVersion: 1,
                cursor: LogCursor(offset: 0, state: Data()), fingerprint: Data()),
            events: [PricedEvent(event: event, usd: 1, priceRevision: "v")], replacing: false)
    }

    private func with(_ body: (Setup) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        let name = "tiquota-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
        let app = AppModel(defaults: defaults)
        app.providers = [ProviderDescriptor(id: .claude, displayName: "Claude")]
        try await body(Setup(app: app, model: DetailModel(app: app, page: .details), store: store, directory: directory))
    }

    @Test func 持续有新用量时仍会刷新() async throws {
        try await with { setup in
            let (app, model) = (setup.app, setup.model)
            // 从单个工具的入口打开，数据库还没准备好时不能显示成没有用量
            model.filter.provider = .claude
            let task = Task { await model.run() }
            defer { task.cancel() }
            try await Task.sleep(for: .milliseconds(50))
            #expect(model.content == nil && model.staleContent == nil && model.table == nil)
            app.store = setup.store
            try await add(setup.store, "0")
            #expect(await wait { model.content?.total.requests == 1 })
            let updates = Task {
                for index in 1...40 where !Task.isCancelled {
                    try? await add(setup.store, "\(index)")
                    app.usageVersion += 1
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { updates.cancel() }
            #expect(await wait(3.5) { model.content!.total.requests > 1 })
        }
    }

    @Test func 切换范围后旧内容不能再使用() async throws {
        try await with { setup in
            let model = setup.model
            setup.app.store = setup.store
            try await add(setup.store, "old", daysAgo: 10)
            try await add(setup.store, "new")
            func run() -> Task<Void, Never> { Task { await model.run() } }
            var task = run()
            #expect(await wait { model.content?.total.requests == 2 })
            model.range = .today
            #expect(model.content == nil && model.staleContent != nil)
            task.cancel()
            task = run()
            #expect(await wait { model.content?.total.requests == 1 })

            // 查询失败时说明原因，不显示旧范围的数据
            task.cancel()
            await task.value
            try SQLiteDatabase(path: setup.directory.appending(path: "db.sqlite").path).execute("DROP TABLE usage_event")
            model.range = .week
            task = run()
            #expect(await wait { model.error != nil })
            #expect(model.content == nil && model.staleContent == nil && model.table == nil)
            task.cancel()

            let prices = Task { await model.runPrices() }
            setup.app.prices = AppModel.PriceState(catalog: PricingCatalog(tables: []))
            #expect(await wait { model.priceError != nil } && model.usedPrices == nil)
            prices.cancel()
        }
    }

    /// 离屏渲染最小宽度的窗口。设置 `TIQUOTA_SNAPSHOT_DIR` 时保存图片，用于核对布局。
    @Test func 窗口布局() async throws {
        try await with { setup in
            let (app, model) = (setup.app, setup.model)
            app.providers = order.map { ProviderDescriptor(id: $0, displayName: $0.rawValue.capitalized) }
            for index in 0..<120 {
                let model = ["claude-opus-5-6", "gpt-6.3-astra", "gemini-4-neon", "未知模型"][index % 4]
                let event = UsageEvent(
                    provider: order[index % 3], key: "\(index)", sessionID: "s\(index % 17)",
                    projectPath: "/work/名称很长的项目-\(index % 13)/packages/frontend-application", model: model, startedAt: nil,
                    endedAt: Date() - Double(index % 30) * 86_400, tokens: TokenCounts(input: index * 9000, cacheRead: index * 900_000))
                try await setup.store.commit(
                    LogFileRecord(
                        path: "/\(index)", provider: event.provider, inode: 1, size: 1, modifiedAt: 1, parserVersion: 1,
                        cursor: LogCursor(offset: 0, state: Data()), fingerprint: Data()),
                    events: [PricedEvent(event: event, usd: index % 4 == 3 ? nil : Double(index), priceRevision: "v")], replacing: false)
            }
            app.store = setup.store
            let rates = PriceRates(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5)
            app.prices = AppModel.PriceState(catalog: PricingCatalog(tables: [PriceTable(
                source: .liteLLM, fetchedAt: Date(),
                models: [ModelPrice(vendor: "anthropic", model: "claude-opus-5-6", standard: PriceSchedule(base: rates))])]))
            let tasks = [Task { await model.run() }, Task { await model.runPrices() }]
            defer { tasks.forEach { $0.cancel() } }
            #expect(await wait { model.content != nil && model.usedPrices != nil })
            for page in DetailPage.allCases {
                model.page = page
                let view = NSHostingView(rootView: DetailRoot(model: model, window: { nil }))
                view.sizingOptions = []
                view.appearance = NSAppearance(named: .darkAqua)
                view.frame = CGRect(x: 0, y: 0, width: 800, height: 900)
                let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                try await Task.sleep(for: .milliseconds(300))
                view.layoutSubtreeIfNeeded()
                let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                #expect(bitmap.size == view.bounds.size)
                if let directory = ProcessInfo.processInfo.environment["TIQUOTA_SNAPSHOT_DIR"] {
                    try bitmap.representation(using: .png, properties: [:])?
                        .write(to: URL(filePath: directory).appending(path: "window-\(page.rawValue).png"))
                }
            }
        }
    }

    @Test func 进行中的会话使用最新标题() async throws {
        try await with { setup in
            let session = LiveSession.ID(provider: .claude, sessionID: "s")
            #expect(setup.model.title(of: session) == nil)
            setup.app.titles = [session: "新标题"]
            #expect(setup.model.title(of: session) == "新标题")
        }
    }

    @Test func 导出到文件和取消() async throws {
        try await with { setup in
            let url = setup.directory.appending(path: "a.csv")
            let rows = [DetailRow(id: "a", title: "项目", subtitle: "")]
            try await setup.model.write(rows, grouping: .project, to: url)
            #expect(try String(contentsOf: url, encoding: .utf8).contains("\r\n项目,a,"))
            await #expect(throws: (any Error).self) {
                try await setup.model.write(rows, grouping: .project, to: URL(filePath: "/不存在/a.csv"))
            }
            let cancelled = setup.directory.appending(path: "b.csv")
            let task = Task { try await setup.model.write(rows, grouping: .project, to: cancelled) }
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(!FileManager.default.fileExists(atPath: cancelled.path))
        }
    }
}
