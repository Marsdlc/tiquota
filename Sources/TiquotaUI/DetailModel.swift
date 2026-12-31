import AppKit
import Observation
import TiquotaCore
import TiquotaProviders
import UniformTypeIdentifiers

enum DetailPage: String, CaseIterable {
    case details, prices

    var title: String { self == .details ? "用量明细" : "价格" }
}

/// 明细窗口的状态。窗口关闭后释放。
@MainActor @Observable
final class DetailModel {
    /// 决定内容的条件。变化后之前的内容立即失效，不能再显示或导出。
    struct Scope: Equatable {
        var range: DetailRange
        var providers: [ProviderID]
        var calendar: Calendar
    }

    enum Export: Equatable {
        case preparing
        /// 正在读取标题，已完成的比例
        case titles(Double)
    }

    /// 有新用量时，最多这么久刷新一次
    static let refreshInterval: Duration = .seconds(2)

    let app: AppModel
    var page: DetailPage
    var range = DetailRange.month
    var filter = DetailFilter() { didSet { if filter != oldValue { update() } } }
    var grouping = DetailGrouping.project { didSet { if grouping != oldValue { updateTable() } } }
    /// 每个表格各自记住排序和展开状态
    private var sorts: [DetailGrouping: DetailSort] = [:]
    private var expanded: Set<DetailGrouping> = []

    private var loadedScope: Scope?
    private var loadedContent: DetailContent?
    private(set) var table: DetailTable?
    private(set) var error: String?
    private var loadedTitles: [LiveSession.ID: String] = [:]
    private(set) var export: Export?
    /// nil 表示还没有读取
    private(set) var usedPrices: [PriceRow]?
    private(set) var priceError: String?

    @ObservationIgnored private var details: [UsageDetail] = []
    @ObservationIgnored private var resolver = ProjectResolver(paths: [String]())
    @ObservationIgnored private var interval = DetailRange.month.interval(now: Date())
    /// 请求标题时会话的最近使用时间。之后又有动静的要重新读取
    @ObservationIgnored private var requestedTitles: [LiveSession.ID: Date] = [:]
    @ObservationIgnored private var titleQueue: [DetailRow] = []
    @ObservationIgnored private var titleTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    /// 单独的一份，批量读取历史会话时不影响灵动岛的实时更新
    @ObservationIgnored private var titleSources: [ProviderID: any SessionTitleSource]?

    init(app: AppModel, page: DetailPage) {
        self.app = app
        self.page = page
    }

    /// 窗口关闭时调用。
    func cancel() {
        titleTask?.cancel()
        exportTask?.cancel()
    }

    // MARK: - 读取

    var scope: Scope { Scope(range: range, providers: app.enabledProviders, calendar: .local) }

    /// 与当前条件一致的内容。切换条件后、读取完成前为 nil。
    var content: DetailContent? { loadedScope == scope ? loadedContent : nil }

    /// 切换条件期间暂时变淡显示的旧内容，不能操作。
    var staleContent: DetailContent? { error == nil ? loadedContent : nil }

    /// 显示明细期间一直运行。条件变化时由界面取消并重新调用；用量变化时在这里限频刷新，
    /// 不能靠取消重来，否则持续有新用量时永远读不完。
    func run() async {
        let scope = scope
        var version: Int?
        while !Task.isCancelled {
            if version != app.usageVersion, let store = app.store {
                version = app.usageVersion
                await load(scope, from: store)
            }
            // 数据库还没准备好时多查几次
            try? await Task.sleep(for: version == nil ? .milliseconds(200) : Self.refreshInterval)
        }
    }

    private func load(_ scope: Scope, from store: UsageStore) async {
        let interval = scope.range.interval(now: Date(), calendar: scope.calendar)
        do {
            let details = try await store.details(from: interval.from, to: interval.to, providers: scope.providers)
            let known = details.isEmpty ? [] : try await store.projectPaths()
            // 归并时要读取工作树的 `.git` 文件，不占用主线程
            let resolver = await Task.detached {
                ProjectResolver(paths: details.compactMap(\.project), known: known)
            }.value
            guard !Task.isCancelled, scope == self.scope else { return }
            (self.details, self.resolver, self.interval, loadedScope, error) = (details, resolver, interval, scope, nil)
            if let provider = filter.provider, !scope.providers.contains(provider) { filter.provider = nil }
            update()
        } catch {
            guard !Task.isCancelled else { return }
            (loadedScope, loadedContent, table, details) = (nil, nil, nil, [])
            self.error = "无法读取用量：\(error)"
        }
    }

    private func update() {
        guard let loadedScope else { return }
        loadedContent = DetailContent(
            details, resolver: resolver, filter: filter, order: loadedScope.providers, interval: interval,
            calendar: loadedScope.calendar)
        updateTable()
    }

    // MARK: - 表格

    var sort: DetailSort { sorts[grouping] ?? DetailSort() }

    func sort(by column: DetailColumn) {
        sorts[grouping, default: DetailSort()].toggle(column)
        updateTable()
    }

    var isExpanded: Bool {
        get { expanded.contains(grouping) }
        set {
            if newValue { expanded.insert(grouping) } else { expanded.remove(grouping) }
            updateTable()
        }
    }

    private func updateTable() {
        guard let rows = loadedContent?.rows[grouping] else { return table = nil }
        table = DetailTable(
            sort.apply(rows), grouping: grouping, order: loadedScope?.providers ?? [], isExpanded: isExpanded)
    }

    // MARK: - 会话标题

    /// 进行中的会话直接用灵动岛的标题，它随时更新。
    func title(of session: LiveSession.ID) -> String? { app.titles[session] ?? loadedTitles[session] }

    /// 行出现在屏幕上，或者会话有新动静时调用。日志可能很大，不能一次读完全部会话。
    func requestTitle(_ row: DetailRow) {
        guard let session = row.session, requestedTitles[session] != row.lastUsedAt else { return }
        requestedTitles[session] = row.lastUsedAt
        titleQueue.append(row)
        guard titleTask == nil else { return }
        titleTask = Task { [weak self] in
            while !Task.isCancelled, let self, !self.titleQueue.isEmpty {
                await self.loadTitle(self.titleQueue.removeFirst())
            }
            self?.titleTask = nil
        }
    }

    private func loadTitle(_ row: DetailRow) async {
        guard let session = row.session else { return }
        if titleSources == nil {
            titleSources = Dictionary(uniqueKeysWithValues: await ProviderRegistry.all().compactMap { item in
                item.titles.map { (item.id, $0) }
            })
        }
        let title = await titleSources?[session.provider]?.title(
            of: session.sessionID, log: row.logPath.map { URL(filePath: $0) })
        if let title, title != loadedTitles[session] { loadedTitles[session] = title }
    }

    // MARK: - 导出

    /// 导出当前表格的全部行，包括收起的部分。关闭窗口时取消。
    func startExport(in window: NSWindow?) {
        guard export == nil, let content else { return }
        let grouping = grouping, rows = sort.apply(content.rows[grouping] ?? [])
        export = .preparing
        exportTask = Task { [weak self] in
            await self?.runExport(rows, grouping: grouping, window: window)
            self?.export = nil
        }
    }

    private func runExport(_ rows: [DetailRow], grouping: DetailGrouping, window: NSWindow?) async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        let day = CalendarDay(Date())
        panel.nameFieldStringValue = String(
            format: "用量明细-\(grouping.title)-%04d%02d%02d.csv", day.year, day.month, day.day)
        let response = if let window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
        guard response == .OK, let url = panel.url else { return }
        do {
            try await write(rows, grouping: grouping, to: url)
        } catch is CancellationError {
        } catch {
            guard let window, window.isVisible else { return }
            await NSAlert(error: error).beginSheetModal(for: window)
        }
    }

    func write(_ rows: [DetailRow], grouping: DetailGrouping, to url: URL) async throws {
        var titles: [LiveSession.ID: String] = [:]
        if grouping == .session {
            for (index, row) in rows.enumerated() {
                try Task.checkCancellation()
                if let session = row.session {
                    if title(of: session) == nil { await loadTitle(row) }
                    titles[session] = title(of: session)
                }
                export = .titles(Double(index + 1) / Double(rows.count))
            }
        }
        try Task.checkCancellation()
        let result = titles
        try await Task.detached {
            try Data(DetailCSV.make(rows, grouping: grouping, titles: result).utf8).write(to: url, options: .atomic)
        }.value
    }

    // MARK: - 价格

    /// 显示价格页期间一直运行。启用的工具或价格表变化时由界面重新调用。
    func runPrices() async {
        var version: Int?
        while !Task.isCancelled {
            if version != app.usageVersion, let store = app.store, let catalog = app.prices?.catalog {
                version = app.usageVersion
                await loadPrices(store, catalog)
            }
            try? await Task.sleep(for: version == nil ? .milliseconds(200) : Self.refreshInterval)
        }
    }

    private func loadPrices(_ store: UsageStore, _ catalog: PricingCatalog) async {
        let providers = app.enabledProviders
        // 数据库里“没有指定工具”表示全部，不能用来查询
        guard !providers.isEmpty else { return usedPrices = [] }
        let vendors = Dictionary(uniqueKeysWithValues: app.providers.map { ($0.id, $0.logs?.priceVendors ?? []) })
        do {
            let summaries = try await store.summarize(by: .model, providers: providers)
            guard !Task.isCancelled else { return }
            (usedPrices, priceError) = (PriceRow.used(summaries, catalog: catalog, vendors: vendors), nil)
        } catch {
            guard !Task.isCancelled else { return }
            (usedPrices, priceError) = (nil, "无法读取用量：\(error)")
        }
    }
}

/// 价格页的一行。
struct PriceRow: Equatable, Identifiable {
    let id: String
    let model: String
    /// nil 表示没有价格
    var schedule: PriceSchedule?
    var source = ""
    /// 没有计入成本的请求。有价格时也可能有，例如用了无法识别的服务等级
    var unpricedRequests = 0

    /// 用过的模型，按成本从高到低。
    static func used(
        _ summaries: [UsageSummary], catalog: PricingCatalog, vendors: [ProviderID: [String]]
    ) -> [PriceRow] {
        var rows: [PriceRow] = []
        for summary in summaries {
            let match = summary.provider.flatMap { catalog.match(model: summary.key, vendors: vendors[$0] ?? []) }
            var new = match.map(row) ?? PriceRow(id: "unknown/" + summary.key, model: summary.key)
            new.unpricedRequests = summary.unpricedRequests
            // 不同工具用同一个模型时只列一次
            if let index = rows.firstIndex(where: { $0.id == new.id }) {
                rows[index].unpricedRequests += new.unpricedRequests
            } else {
                rows.append(new)
            }
        }
        return rows
    }

    static func all(_ catalog: PricingCatalog) -> [PriceRow] { catalog.prices.map(row) }

    private static func row(_ match: PricingCatalog.Match) -> PriceRow {
        PriceRow(
            id: match.price.vendor + "/" + match.price.model, model: match.price.model, schedule: match.price.standard,
            source: match.source == .liteLLM ? "LiteLLM" : match.source.rawValue)
    }

    /// 名称里包含全部关键词，不区分大小写。
    func matches(_ search: String) -> Bool {
        let name = (model + " " + DisplayText.modelName(model)).lowercased()
        return search.lowercased().split(separator: " ").allSatisfy { name.contains($0) }
    }
}
