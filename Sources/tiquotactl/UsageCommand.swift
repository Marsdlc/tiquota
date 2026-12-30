import Foundation
import TiquotaCore
import TiquotaProviders

/// 数据目录。可以用环境变量指定，方便测试时不影响正式数据。
enum DataDirectory {
    static var url: URL {
        ProcessInfo.processInfo.environment["TIQUOTA_DATA_DIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: "Tiquota", directoryHint: .isDirectory)
    }

    static func openStore() throws -> UsageStore { try UsageStore(url: url.appending(path: "tiquota.sqlite")) }
    static func pricing() -> PricingUpdater { PricingUpdater(directory: url) }
}

enum UsageCommand {
    /// 扫描日志并返回数据库。提示信息写到标准错误，不影响统计结果的输出。
    static func ingest(providers: [ProviderDescriptor]) async throws -> UsageStore {
        let updater = DataDirectory.pricing()
        for outcome in await updater.refresh() {
            if case .failed(let reason) = outcome.result { note("价格表 \(outcome.source.rawValue) 更新失败：\(reason)") }
        }
        let store = try DataDirectory.openStore()
        let ingestor = LogIngestor(sources: providers.compactMap(\.logs), store: store, catalog: await updater.catalog)
        let start = ContinuousClock.now
        let report = try await ingestor.scan()
        try await ingestor.setCatalog(await updater.catalog)
        let seconds = (ContinuousClock.now - start) / .seconds(1)
        note("扫描 \(report.files) 个文件，更新 \(report.parsedFiles) 个，读到 \(report.events) 次响应，"
            + String(format: "用时 %.1f 秒", seconds))
        if report.skippedLines > 0 { note("有 \(report.skippedLines) 行用量无法解析，日志格式可能已变化") }
        for path in report.failedFiles { note("无法读取：\(path)") }
        return store
    }

    static func run(providers: [ProviderDescriptor], grouping: UsageGrouping, days: Int) async throws {
        let store = try await ingest(providers: providers)
        let today = Calendar.current.startOfDay(for: Date())
        let from = days > 0 ? Calendar.current.date(byAdding: .day, value: 1 - days, to: today) : nil
        let rows = try await store.summarize(by: grouping, from: from, providers: providers.map(\.id))
        guard !rows.isEmpty else { return print("这段时间没有用量") }

        print(line("", "请求", "输入", "缓存读", "缓存写", "输出", "API 等价成本"))
        for row in rows { print(line(row, name: row.key.isEmpty ? "（未知）" : row.key)) }
        if rows.count > 1, let total = UsageSummary.total(of: rows, key: "合计") { print(line(total, name: total.key)) }
    }

    private static func line(_ row: UsageSummary, name: String) -> String {
        let cost = row.unpricedRequests == row.requests
            ? "未定价"
            : String(format: "$%.2f", row.usd) + (row.unpricedRequests > 0 ? "（\(row.unpricedRequests) 次未定价）" : "")
        return line(
            name, "\(row.requests)", count(row.tokens.input), count(row.tokens.cacheRead),
            count(row.tokens.cacheWrite + row.tokens.cacheWrite1h), count(row.tokens.output), cost)
    }

    private static func line(_ name: String, _ columns: String...) -> String {
        name.count > 44 ? "…" + name.suffix(43) + pad(columns) : name + spaces(44 - width(name)) + pad(columns)
    }

    private static func pad(_ columns: [String]) -> String {
        columns.map { spaces(10 - width($0)) + $0 }.joined()
    }

    private static func spaces(_ count: Int) -> String { String(repeating: " ", count: max(count, 1)) }
    /// 汉字在终端里占两格
    private static func width(_ text: String) -> Int { text.unicodeScalars.map { $0.value > 0x2E80 ? 2 : 1 }.reduce(0, +) }

    private static func count(_ value: Int) -> String {
        switch value {
        case ..<10_000: "\(value)"
        case ..<10_000_000: String(format: "%.1fK", Double(value) / 1e3)
        default: String(format: "%.1fM", Double(value) / 1e6)
        }
    }

    static func note(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
}

enum PricesCommand {
    static func run(names: [String], update: Bool, fallbackPath: String?) async throws {
        let updater = DataDirectory.pricing()
        for outcome in await updater.refresh(force: update) {
            let text = switch outcome.result {
            case .updated: "已更新"
            case .unchanged: "没有变化"
            case .failed(let reason): "更新失败：\(reason)"
            }
            UsageCommand.note("\(outcome.source.rawValue)：\(text)")
        }
        let catalog = await updater.catalog
        if let fallbackPath {
            guard let table = catalog.tables.first(where: { $0.source == .liteLLM }) else { fail("没有可用的价格表") }
            try JSONEncoder.pricing.encode(PriceTable(source: .bundled, fetchedAt: table.fetchedAt, models: table.models))
                .write(to: URL(filePath: fallbackPath), options: .atomic)
            return
        }
        if names.isEmpty {
            for table in catalog.tables {
                print("\(table.source.rawValue)：\(table.models.count) 个模型，更新于 \(table.fetchedAt.formatted(.iso8601))")
            }
            return
        }
        for name in names {
            guard let match = catalog.match(model: name, vendors: ["anthropic", "openai", "gemini"]) else {
                print("\(name)：未定价")
                continue
            }
            print("\(name)（\(match.revision)，美元/百万 token）")
            show("标准", match.price.standard)
            for (tag, schedule) in match.price.variants.sorted(by: { $0.key < $1.key }) { show(tag, schedule) }
            for (tag, factor) in match.price.multipliers.sorted(by: { $0.key < $1.key }) { print("  \(tag)：×\(factor)") }
        }
    }

    private static func show(_ name: String, _ schedule: PriceSchedule) {
        func text(_ rates: PriceRates) -> String {
            func money(_ value: Double?) -> String { value.map { $0.formatted(.number.precision(.fractionLength(0...4))) } ?? "—" }
            return "输入 \(money(rates.input))，输出 \(money(rates.output))，缓存读 \(money(rates.cacheRead))，"
                + "缓存写 \(money(rates.cacheWrite))，1 小时缓存写 \(money(rates.cacheWrite1h))"
        }
        print("  \(name)：\(text(schedule.base))")
        for tier in schedule.tiers { print("  \(name) >\(tier.above / 1000)K：\(text(tier.rates))") }
    }
}
