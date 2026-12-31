import AppKit
import SwiftUI
import TiquotaCore
import TiquotaProviders

/// 用量明细和价格的独立窗口。只在打开时创建内容，关闭后释放。
@MainActor
final class DetailWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private static let pageItem = NSToolbarItem.Identifier("page")

    private let app: AppModel
    private var window: NSWindow?
    private var model: DetailModel?

    init(model: AppModel) { app = model }

    /// - Parameter provider: 只看这家工具
    func show(_ page: DetailPage, provider: ProviderID? = nil) {
        if let model {
            model.page = page
            model.filter.provider = provider
        } else {
            let model = DetailModel(app: app, page: page)
            model.filter.provider = provider
            self.model = model
            window = makeWindow(model)
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    #if DEBUG
    /// 开发时直接打开指定的表格，方便截图核对。
    func select(_ grouping: DetailGrouping) { model?.grouping = grouping }
    #endif

    private func makeWindow(_ model: DetailModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Tiquota 用量明细"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 800, height: 480)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let toolbar = NSToolbar(identifier: "details")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.pageItem]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        let hosting = NSHostingView(rootView: DetailRoot(model: model, window: { [weak window] in window }))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.center()
        window.setFrameAutosaveName("details")
        return window
    }

    func windowWillClose(_ notification: Notification) {
        model?.cancel()
        window?.toolbar = nil
        window?.contentView = nil
        window = nil
        model = nil
    }

    // MARK: - 工具栏

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.pageItem] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.pageItem] }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let model else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        let view = FirstMouseHostingView(rootView: PageSwitcher(model: model))
        view.sizingOptions = [.intrinsicContentSize]
        item.view = view
        item.isBordered = false
        return item
    }
}

private struct PageSwitcher: View {
    @Bindable var model: DetailModel

    var body: some View {
        SegmentedPills(options: DetailPage.allCases, title: \.title, selection: $model.page)
            .padding(.horizontal, 4).environment(\.colorScheme, .dark)
    }
}

struct DetailRoot: View {
    let model: DetailModel
    let window: () -> NSWindow?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            switch model.page {
            case .details: DetailPageView(model: model, window: window)
            case .prices: PricePageView(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(.white)
        .background {
            ZStack {
                if reduceTransparency {
                    Color(hex: 0x16161E)
                } else {
                    FrostedGlass()
                    Color(hex: 0x14141E).opacity(0.5)
                }
            }
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - 明细

private struct DetailPageView: View {
    @Bindable var model: DetailModel
    let window: () -> NSWindow?

    var body: some View {
        VStack(spacing: 0) {
            FilterBar(model: model).padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 14)
            if let content = model.content ?? model.staleContent {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 16) {
                        summary(content).padding(.horizontal, 20)
                        if content.buckets.count > 1 {
                            DetailChart(content: content, providers: model.app.displayInput(now: Date()).enabled)
                                .padding(.horizontal, 20)
                        }
                        DetailTableView(model: model, content: content, window: window)
                    }
                    .padding(.bottom, 14)
                }
                // 切换范围后、读取完成前，旧内容变淡且不能操作
                .opacity(model.content == nil ? 0.45 : 1).disabled(model.content == nil)
            } else {
                Text(model.error ?? model.app.problem ?? "正在读取用量…").foregroundStyle(.dimmed)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.scope) { await model.run() }
    }

    private func summary(_ content: DetailContent) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Statistic(title: "等价成本", value: content.total.cost).help(content.total.costHelp)
            Statistic(title: "Token", value: DisplayText.tokens(content.total.tokens.total))
            Statistic(title: "请求", value: content.total.requests.formatted(.number.locale(Locale(identifier: "en_US"))))
            Statistic(
                title: "缓存命中率", value: content.total.cacheHitRate.map { String(format: "%.1f%%", $0) } ?? "—")
        }
    }
}

private struct FilterBar: View {
    @Bindable var model: DetailModel
    @State private var isPickingDates = false
    @State private var from = Date()
    @State private var to = Date()

    private enum Preset: CaseIterable {
        case today, week, month, custom
        var title: String {
            switch self {
            case .today: "今天"
            case .week: "7 天"
            case .month: "30 天"
            case .custom: "自定义"
            }
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            SegmentedPills(options: Preset.allCases, title: title, selection: preset)
                .popover(isPresented: $isPickingDates, arrowEdge: .bottom) { datePicker }
            Spacer(minLength: 8)
            let providers = model.app.displayInput(now: Date()).enabled
            FilterMenu(
                title: "工具", options: providers.map { ($0.id, $0.name, "") }, selection: $model.filter.provider)
            FilterMenu(
                title: "项目", options: ((model.content ?? model.staleContent)?.projects ?? []).map { ($0, $0.name, DisplayText.path($0.id)) },
                selection: $model.filter.project)
            FilterMenu(
                title: "模型", options: ((model.content ?? model.staleContent)?.models ?? []).map { ($0, DisplayText.modelName($0), $0) },
                selection: $model.filter.model)
        }
    }

    private var preset: Binding<Preset> {
        Binding(get: {
            switch model.range {
            case .today: .today
            case .week: .week
            case .month: .month
            case .custom: .custom
            }
        }, set: { value in
            switch value {
            case .today: model.range = .today
            case .week: model.range = .week
            case .month: model.range = .month
            case .custom:
                let current = model.range.interval(now: Date())
                (from, to) = (current.from, current.to.addingTimeInterval(-1))
                isPickingDates = true
            }
        })
    }

    private func title(_ preset: Preset) -> String {
        guard preset == .custom, case .custom(let a, let b) = model.range else { return preset.title }
        let days = [min(a, b), max(a, b)].map { DisplayText.day($0.start(in: .local), now: Date()) }
        return days[0] == days[1] ? days[0] : days.joined(separator: " – ")
    }

    private var datePicker: some View {
        VStack(alignment: .trailing, spacing: 12) {
            DatePicker("从", selection: $from, in: ...Date(), displayedComponents: .date)
            DatePicker("到", selection: $to, in: ...Date(), displayedComponents: .date)
            Button("查看") {
                model.range = .custom(CalendarDay(from), CalendarDay(to))
                isPickingDates = false
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(16)
        .environment(\.locale, Locale(identifier: "zh_CN"))
        .environment(\.calendar, .local)
    }
}

private struct FilterMenu<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, name: String, detail: String)]
    @Binding var selection: Value?

    var body: some View {
        let names = FilterOptions.names(options.map { ($0.name, $0.detail) })
        Menu {
            Picker(title, selection: $selection) {
                Text("全部\(title)").tag(Value?.none)
                Divider()
                ForEach(Array(options.enumerated()), id: \.element.value) { index, option in
                    Text(names[index]).tag(Value?.some(option.value))
                }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 130)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11.5, weight: .medium)).fixedSize()
            .padding(.leading, 12).padding(.trailing, 10).frame(height: 24)
            .background(.white.opacity(selection == nil ? 0.1 : 0.27), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(options.first { $0.value == selection }?.detail ?? "")
        .accessibilityLabel("筛选\(title)，当前为\(name)")
    }

    private var name: String {
        guard let selection else { return "全部\(title)" }
        return options.first { $0.value == selection }?.name ?? (selection as? ProjectIdentity)?.name ?? "\(selection)"
    }
}

/// 按工具堆叠的柱状图。
private struct DetailChart: View {
    enum Metric: CaseIterable {
        case cost, tokens
        var title: String { self == .cost ? "成本" : "Token" }
        func value(_ total: UsageTotal) -> Double { self == .cost ? total.usd : Double(total.tokens.total) }
        func text(_ total: UsageTotal) -> String { self == .cost ? total.cost : DisplayText.tokens(total.tokens.total) }
        func scale(_ value: Double) -> AxisScale { AxisScale(value, isInteger: self == .tokens) }
        func tick(_ value: Double, _ scale: AxisScale) -> String {
            self == .cost
                ? "$" + value.formatted(.number.locale(Locale(identifier: "en_US")).precision(.fractionLength(scale.fractionDigits)))
                : DisplayText.tokens(Int(value)).replacing(".0", with: "")
        }
    }

    let content: DetailContent
    let providers: [ProviderInfo]
    @State private var metric = Metric.cost
    @State private var hovered: Int?
    private static let axisWidth: CGFloat = 46
    private static let height: CGFloat = 132

    var body: some View {
        let buckets = content.buckets
        let shown = providers.filter { provider in buckets.contains { $0.totals[provider.id] != nil } }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Text("趋势").font(.system(size: 13, weight: .semibold))
                ForEach(shown) { provider in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2.5).fill(ProviderIcon.seriesColor(provider.id)).frame(width: 8, height: 8)
                        Text(provider.name).foregroundStyle(.white.opacity(0.8))
                    }
                }
                Spacer(minLength: 8)
                SegmentedPills(options: Metric.allCases, title: \.title, selection: $metric)
            }
            .font(.system(size: 11.5))
            GeometryReader { geometry in
                let width = geometry.size.width - Self.axisWidth
                chart(buckets, shown)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let point) = phase, width > 0, point.x < width else { return hovered = nil }
                        let index = min(max(Int(point.x / width * CGFloat(buckets.count)), 0), buckets.count - 1)
                        if index != hovered { hovered = index }
                    }
                    .overlay(alignment: .topLeading) {
                        if let hovered, buckets.indices.contains(hovered) {
                            tooltip(buckets[hovered], shown)
                                .fixedSize()
                                .alignmentGuide(.leading) { size in
                                    let x = width * (CGFloat(hovered) + 0.5) / CGFloat(buckets.count)
                                    // 靠右时显示在左边，不超出窗口
                                    return x + 12 + size.width > geometry.size.width ? size.width + 12 - x : -(x + 12)
                                }
                                .allowsHitTesting(false)
                        }
                    }
            }
            .frame(height: Self.height + 18)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("趋势图，合计 \(metric.text(content.total))")
            .accessibilityChildren {
                HStack(spacing: 0) {
                    ForEach(buckets, id: \.start) { bucket in
                        Rectangle().accessibilityLabel(bucket.label).accessibilityValue(description(bucket, shown))
                    }
                }
            }
        }
        .onChange(of: content) { hovered = nil }
    }

    private func chart(_ buckets: [DetailBucket], _ shown: [ProviderInfo]) -> some View {
        let sums = buckets.map { bucket in shown.reduce(0) { $0 + metric.value(bucket.totals[$1.id] ?? UsageTotal()) } }
        let scale = metric.scale(sums.max() ?? 0)
        return Canvas { context, size in
            let width = size.width - Self.axisWidth, top: CGFloat = 6, height = Self.height - top
            func label(_ text: String, _ point: CGPoint, _ anchor: UnitPoint) {
                context.draw(
                    Text(text).font(.system(size: 9.5)).foregroundStyle(.white.opacity(0.7)), at: point, anchor: anchor)
            }
            if sums.contains(where: { $0 > 0 }) {
                for tick in scale.ticks {
                    let y = top + height * (1 - tick / scale.maximum)
                    context.fill(Path(CGRect(x: 0, y: y, width: width, height: 0.7)), with: .color(.white.opacity(0.13)))
                    label(metric.tick(tick, scale), CGPoint(x: width + 6, y: y), .leading)
                }
            }
            let step = width / CGFloat(buckets.count), gap = min(6, step * 0.25)
            if let hovered {
                context.fill(
                    Path(CGRect(x: CGFloat(hovered) * step, y: 0, width: step, height: Self.height)),
                    with: .color(.white.opacity(0.09)))
            }
            for (index, bucket) in buckets.enumerated() {
                var y = Self.height
                let parts = shown.compactMap { provider in
                    bucket.totals[provider.id].map { (provider.id, height * metric.value($0) / scale.maximum) }
                }.filter { $0.1 >= 0.5 }
                for (position, part) in parts.enumerated() {
                    let isTop = position == parts.count - 1
                    y -= part.1
                    // 各段之间留一点空隙，不只靠颜色区分
                    let space: CGFloat = isTop ? 0 : min(2, part.1 / 2)
                    let rect = CGRect(
                        x: CGFloat(index) * step + gap / 2, y: y + space, width: max(step - gap, 1), height: part.1 - space)
                    let radius = isTop ? min(4, rect.height / 2, rect.width / 2) : 0
                    context.fill(
                        UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius).path(in: rect),
                        with: .color(ProviderIcon.seriesColor(part.0)))
                }
            }
            // 标签之间至少留出 56 点
            let every = max(1, Int((56 / step).rounded(.up)))
            let labels = Array(stride(from: buckets.count - 1, through: 0, by: -every))
            for index in labels {
                let parts = Calendar.local.dateComponents([.year, .month, .day], from: buckets[index].start)
                let text = buckets[index].label.contains("年") ? "\(parts.year!)/\(parts.month!)" : "\(parts.month!)/\(parts.day!)"
                label(text, CGPoint(x: (CGFloat(index) + 0.5) * step, y: Self.height + 11), .center)
            }
        }
    }

    private func description(_ bucket: DetailBucket, _ shown: [ProviderInfo]) -> String {
        let parts = shown.compactMap { provider in bucket.totals[provider.id].map { provider.name + " " + metric.text($0) } }
        return parts.isEmpty ? "没有用量" : parts.joined(separator: "，")
    }

    private func tooltip(_ bucket: DetailBucket, _ shown: [ProviderInfo]) -> some View {
        var total = UsageTotal()
        bucket.totals.values.forEach { total.merge($0) }
        return VStack(alignment: .leading, spacing: 3) {
            Text(bucket.label).foregroundStyle(.dimmed)
            Text(total.requests > 0 ? metric.text(total) : "没有用量").fontWeight(.semibold)
            ForEach(shown) { provider in
                if let value = bucket.totals[provider.id] { Text(provider.name + " " + metric.text(value)) }
            }
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color(hex: 0x0C0C12).opacity(0.94), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.22), lineWidth: 0.7))
    }
}

private struct DetailTableView: View {
    @Bindable var model: DetailModel
    let content: DetailContent
    let window: () -> NSWindow?

    var body: some View {
        let columns = model.grouping.columns
        VStack(spacing: 0) {
            Separator(opacity: 0.14)
            HStack {
                SegmentedPills(
                    options: DetailGrouping.allCases, title: { "\($0.title) \(content.rows[$0]?.count ?? 0)" },
                    selection: $model.grouping)
                Spacer()
                Button { model.startExport(in: window()) } label: {
                    Label(exportTitle, systemImage: "square.and.arrow.down").labelStyle(TightLabelStyle())
                }
                .buttonStyle(PillButtonStyle(height: 24)).font(.system(size: 11.5, weight: .medium))
                .disabled(model.export != nil || content.rows[model.grouping]?.isEmpty != false)
            }
            .padding(.horizontal, 20).padding(.vertical, 11)
            header(columns)
            if let table = model.table, !table.rows.isEmpty {
                // 不算“其他”，它是很多行的合计，算进去后各行的长短就看不出来了
                let maximum = table.rows.map(\.total.usd).max() ?? 0
                LazyVStack(spacing: 0) {
                    ForEach(table.rows) { row in
                        DetailRowView(
                            row: row, title: row.session.map { model.title(of: $0) ?? row.subtitle } ?? row.title,
                            columns: columns, maximumCost: maximum)
                            .onChange(of: row.lastUsedAt, initial: true) { model.requestTitle(row) }
                    }
                    if let others = table.others {
                        Button { model.isExpanded = true } label: {
                            DetailRowView(row: others, title: others.title, columns: columns, maximumCost: maximum)
                        }
                        .buttonStyle(.plain)
                    } else if model.isExpanded {
                        Button { model.isExpanded = false } label: {
                            Text("收起").foregroundStyle(.dimmed).frame(maxWidth: .infinity).frame(height: 32).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Separator(opacity: 0.28)
                footer(columns)
            } else {
                Text("这段时间没有用量").foregroundStyle(.dimmed).frame(maxWidth: .infinity).padding(.vertical, 30)
            }
        }
    }

    private var exportTitle: String {
        switch model.export {
        case nil: "导出 CSV"
        case .preparing: "正在导出…"
        case .titles(let progress): "正在读取标题 \(Int(progress * 100))%"
        }
    }

    private func header(_ columns: [DetailColumn]) -> some View {
        HStack(spacing: 0) {
            Text(model.grouping.title).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns, id: \.self) { column in
                Group {
                    if column.isSortable {
                        Button { model.sort(by: column) } label: {
                            HStack(spacing: 3) {
                                Text(column.title)
                                if model.sort.column == column {
                                    Image(systemName: model.sort.isDescending ? "arrow.down" : "arrow.up").font(.system(size: 8, weight: .bold))
                                }
                            }
                            .foregroundStyle(.white.opacity(model.sort.column == column ? 1 : 0.74))
                            .frame(maxWidth: .infinity, alignment: .trailing).frame(height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("按\(column.title)排序")
                        .accessibilityValue(
                            model.sort.column != column ? "" : model.sort.isDescending ? "从高到低" : "从低到高")
                    } else {
                        Text(column.title).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(width: column.width)
            }
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(.dimmed)
        .padding(.horizontal, 20)
    }

    private func footer(_ columns: [DetailColumn]) -> some View {
        var row = DetailRow(id: "total", title: "合计", subtitle: "")
        row.total = content.total
        row.sessions = content.sessions
        return HStack(spacing: 0) {
            Text(row.title).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns, id: \.self) { column in
                Group {
                    if column.isSortable, column != .lastUsed { Text(column.text(row)) } else { Color.clear.frame(height: 1) }
                }
                .frame(width: column.width, alignment: .trailing)
            }
        }
        .fontWeight(.semibold).lineLimit(1)
        .padding(.horizontal, 20).frame(height: 38)
        .help(columns.contains(.sessions) ? "同一个会话可能涉及多个项目，合计里只算一次" : "")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("合计，" + columns.filter { $0.isSortable && $0 != .lastUsed }
            .map { $0.title + " " + $0.text(row) }.joined(separator: "，"))
    }
}

extension DetailColumn {
    var width: CGFloat {
        switch self {
        case .name: 0
        case .tools: 74
        case .mainModel: 118
        case .sessions: 60
        case .requests: 76
        case .tokens, .input, .cacheRead, .cacheWrite, .output: 82
        case .cost: 112
        case .lastUsed: 104
        }
    }

    func text(_ row: DetailRow) -> String {
        switch self {
        case .name, .tools: ""
        case .mainModel: row.mainModel ?? ""
        case .sessions, .requests: Int(row.value(self)).formatted(.number.locale(Locale(identifier: "en_US")))
        case .tokens, .input, .cacheRead, .cacheWrite, .output:
            row.value(self) > 0 ? DisplayText.tokens(Int(row.value(self))) : "—"
        case .cost: row.total.cost
        case .lastUsed: DisplayText.day(row.lastUsedAt, now: Date())
        }
    }
}

private struct DetailRowView: View {
    let row: DetailRow
    let title: String
    let columns: [DetailColumn]
    let maximumCost: Double
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.semibold).truncationMode(.tail)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle).font(.system(size: 10.5)).foregroundStyle(.dimmed).truncationMode(.middle)
                }
            }
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(columns, id: \.self) { cell($0).frame(width: $0.width, alignment: $0.isSortable ? .trailing : .leading) }
        }
        .lineLimit(1)
        .padding(.horizontal, 20).frame(height: 44)
        .background(.white.opacity(isHovering ? 0.05 : 0))
        .overlay(alignment: .top) { Separator(opacity: 0.08) }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
    }

    /// 逐列念出名称和数值，图标换成工具名。
    private var description: String {
        ([title, row.subtitle] + columns.map { column in
            column.title + " " + (column == .tools ? row.providers.map(\.rawValue).joined(separator: "、") : column.text(row))
        }).filter { !$0.isEmpty }.joined(separator: "，")
    }

    private var help: String {
        row.id == "others" ? "" : [title, row.subtitle == title ? "" : row.subtitle].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    @ViewBuilder private func cell(_ column: DetailColumn) -> some View {
        switch column {
        case .tools:
            HStack(spacing: 5) {
                ForEach(row.providers, id: \.self) {
                    ProviderIcon(provider: $0, size: 14).foregroundStyle(ProviderIcon.tint($0))
                }
            }
        case .cost:
            VStack(alignment: .trailing, spacing: 3) {
                Text(column.text(row)).fontWeight(.semibold)
                if row.id != "others" {
                    Capsule().fill(.white.opacity(0.42))
                        .frame(width: maximumCost > 0 ? max(1, 80 * row.total.usd / maximumCost) : 0, height: 2.5)
                }
            }
        case .mainModel, .lastUsed: Text(column.text(row)).foregroundStyle(.dimmed)
        default: Text(column.text(row))
        }
    }
}

struct Separator: View {
    let opacity: Double
    var body: some View { Rectangle().fill(.white.opacity(opacity)).frame(height: 0.7) }
}

// MARK: - 价格

private struct PricePageView: View {
    enum Scope: CaseIterable { case used, all }

    /// 需要重新读取的条件
    private struct Query: Equatable {
        let providers: [ProviderID]
        let checkedAt: Date?
        let isReady: Bool
    }

    let model: DetailModel
    private var app: AppModel { model.app }
    @State private var scope = Scope.used
    @State private var search = ""

    private static let columns: [(title: String, width: CGFloat, value: @Sendable (PriceRates) -> Double?)] = [
        ("输入", 72, { $0.input }), ("输出", 72, { $0.output }), ("缓存读取", 88, { $0.cacheRead }),
        ("写入 5 分钟", 96, { $0.cacheWrite }), ("写入 1 小时", 96, { $0.cacheWrite1h }),
    ]

    var body: some View {
        let all = app.prices.map { PriceRow.all($0.catalog) } ?? []
        let used = model.usedPrices ?? []
        let rows = (scope == .used ? used : all).filter { $0.matches(search) }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.dimmed)
                    TextField("搜索模型", text: $search).textFieldStyle(.plain)
                }
                .padding(.horizontal, 10).frame(width: 200, height: 24)
                .background(.white.opacity(0.1), in: Capsule())
                SegmentedPills(
                    options: Scope.allCases, title: { $0 == .used ? "用过的 \(used.count)" : "全部 \(all.count)" }, selection: $scope)
                Spacer(minLength: 8)
                if let error = app.prices?.error {
                    Label("更新失败", systemImage: "exclamationmark.triangle.fill").labelStyle(TightLabelStyle())
                        .foregroundStyle(PanelContent.Level.warning.color).help(error + "\n继续使用上次的价格")
                } else {
                    Text(updateNote).foregroundStyle(.dimmed)
                }
                Button { Task { await app.updatePrices(force: true) } } label: {
                    Label(app.prices?.isUpdating == true ? "正在更新…" : "立即更新", systemImage: "arrow.clockwise").labelStyle(TightLabelStyle())
                }
                .buttonStyle(PillButtonStyle(height: 24)).disabled(app.prices?.isUpdating != false)
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 12)
            header
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { PriceRowView(row: $0, columns: Self.columns) }
                    if rows.isEmpty {
                        Text(emptyNote).foregroundStyle(.dimmed).padding(.vertical, 30)
                    }
                }
            }
            Separator(opacity: 0.14)
            Text("单位：美元 / 百万 token。价格每天自动更新，只用于之后的请求，不改变已经算好的成本。")
                .font(.system(size: 11)).foregroundStyle(.dimmed)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 9)
        }
        .task(id: Query(providers: app.enabledProviders, checkedAt: app.prices?.checkedAt, isReady: app.prices != nil)) {
            await model.runPrices()
        }
    }

    private var emptyNote: String {
        if scope == .used, let error = model.priceError ?? app.problem { return error }
        if scope == .used ? model.usedPrices == nil : app.prices == nil { return "正在读取…" }
        return search.isEmpty ? "还没有用量" : "没有找到匹配的模型"
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("模型").frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Self.columns, id: \.title) { Text($0.title).frame(width: $0.width, alignment: .trailing) }
            Text("来源").padding(.leading, 24).frame(width: 176, alignment: .leading)
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(.dimmed)
        .padding(.horizontal, 20).padding(.bottom, 6)
    }

    private var updateNote: String {
        guard let checked = app.prices?.checkedAt else { return "正在使用内置价格" }
        return DisplayText.day(checked, now: Date()) + checked.formatted(
            Date.FormatStyle(locale: Locale(identifier: "zh_CN")).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) + " 更新"
    }
}

private struct PriceRowView: View {
    let row: PriceRow
    let columns: [(title: String, width: CGFloat, value: @Sendable (PriceRates) -> Double?)]
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(DisplayText.modelName(row.model)).fontWeight(.semibold)
                Text(row.model).font(.system(size: 10.5)).foregroundStyle(.dimmed).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let schedule = row.schedule {
                ForEach(columns, id: \.title) { column in
                    Text(column.value(schedule.base).map(Self.price) ?? "—").frame(width: column.width, alignment: .trailing)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.source)
                    if row.unpricedRequests > 0 {
                        Text("\(row.unpricedRequests) 次请求没有计入成本").font(.system(size: 10.5))
                            .foregroundStyle(PanelContent.Level.warning.color)
                    } else if let tier = schedule.tiers.first {
                        Text("超过 \(tier.above / 1000)K 上下文另计").font(.system(size: 10.5))
                    }
                }
                .foregroundStyle(.dimmed).padding(.leading, 24).frame(width: 176, alignment: .leading)
            } else {
                Text(row.unpricedRequests > 0 ? "没有价格，\(row.unpricedRequests) 次请求没有计入成本" : "目前没有价格")
                    .foregroundStyle(.dimmed)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 20).frame(height: 44)
        .background(row.schedule == nil ? PanelContent.Level.warning.color.opacity(0.07) : .white.opacity(isHovering ? 0.05 : 0))
        .overlay(alignment: .top) { Separator(opacity: 0.08) }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private static func price(_ value: Double) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")).precision(.significantDigits(1...6)))
    }

    /// 各档的完整价格
    private var help: String {
        let note = row.unpricedRequests > 0 && row.schedule != nil ? ["使用了无法识别的服务等级，单价未知"] : []
        return ([row.model] + note + (row.schedule?.tiers ?? []).map { tier in
            "上下文超过 \(tier.above.formatted(.number.locale(Locale(identifier: "en_US")))) 时，整个请求按此计价：\n"
                + columns.compactMap { column in column.value(tier.rates).map { "\(column.title) \(Self.price($0))" } }.joined(separator: "，")
        }).joined(separator: "\n")
    }
}
