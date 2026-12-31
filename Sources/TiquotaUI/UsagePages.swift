import SwiftUI
import TiquotaCore
import TiquotaProviders

/// 用量页：总览和每家工具各一页。
struct UsagePage: View {
    let content: PanelContent
    let providers: [ProviderInfo]
    let report: UsageReport?
    let state: BoardState
    let onSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            tabs.padding(.bottom, 14)
            if let provider = selected {
                ProviderPage(content: content, provider: provider, report: report, onSettings: onSettings)
                    .id(provider.id)
            } else {
                OverviewPage(content: content, providers: providers, report: report, onSettings: onSettings)
            }
        }
    }

    private var selected: ProviderInfo? {
        guard case .usage(let id?) = state.page else { return nil }
        // 正在查看的工具可能刚被停用
        return providers.first { $0.id == id }
    }

    private var tabs: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                tab("总览", nil) { Image(systemName: "line.3.horizontal").font(.system(size: 11, weight: .semibold)) }
                ForEach(providers) { provider in
                    tab(provider.name, provider.id) {
                        ProviderIcon(provider: provider.id, size: 15).foregroundStyle(ProviderIcon.tint(provider.id))
                    }
                }
            }
        }
        .scrollIndicators(.never).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func tab(_ title: String, _ id: ProviderID?, @ViewBuilder icon: () -> some View) -> some View {
        let isSelected = selected?.id == id
        return Button { state.page = .usage(id) } label: {
            HStack(spacing: 7) {
                icon().frame(width: 15, height: 15)
                Text(title).foregroundStyle(.white.opacity(isSelected ? 1 : 0.78))
            }
        }
        .buttonStyle(PillButtonStyle(isOn: isSelected, height: 28))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - 总览

private struct OverviewPage: View {
    let content: PanelContent
    let providers: [ProviderInfo]
    let report: UsageReport?
    let onSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(providers) { QuotaTile(content: content, provider: $0, onSettings: onSettings) }
            }
            .entrance()
            if let report {
                TitledSection("Token 与等价成本") {
                    HStack(spacing: 8) {
                        ForEach([("今天", UsagePeriod.day), ("近 7 天", .week), ("近 30 天", .month), ("近 1 年", .year)], id: \.0) {
                            let total = report.total($0.1)
                            Statistic(title: $0.0, value: DisplayText.tokens(total.tokens.total), detail: total.cost)
                                .help(total.costHelp)
                        }
                    }
                }
                .entrance(1)
                ShareSection(report: report, providers: providers).entrance(2)
                ActivitySection(report: report, provider: nil).entrance(3)
            } else {
                UsageUnavailable(content: content)
            }
        }
    }
}

/// 一家工具的额度圆环。
struct QuotaTile: View {
    let content: PanelContent
    let provider: ProviderInfo
    let onSettings: () -> Void
    private static let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)

    var body: some View {
        let rows = Self.displayed(content.rows(of: provider.id))
        VStack(spacing: 8) {
            HStack(spacing: 4) {
                Text(provider.name).font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 0)
                if let note = content.rows(of: provider.id).first?.staleNote {
                    Label(note, systemImage: "clock").labelStyle(TightLabelStyle())
                        .font(.system(size: 10.5)).foregroundStyle(.dimmed)
                }
            }
            if rows.isEmpty {
                notice
            } else {
                HStack(spacing: 0) {
                    ForEach(rows) { row in
                        VStack(spacing: 6) {
                            rings(row, diameter: rows.count > 1 ? 58 : 66)
                            if rows.count > 1 { Text(row.title) } else { legend(row) }
                        }
                        .frame(maxWidth: .infinity)
                        .help(([row.title] + row.cells.map(\.help) + [row.help]).filter { !$0.isEmpty }.joined(separator: "\n"))
                    }
                }
            }
        }
        .font(.system(size: 11)).foregroundStyle(.white).lineLimit(1)
        .padding(.horizontal, 12).padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .top)
        .overlay(Self.shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.7))
        .accessibilityElement(children: .combine)
    }

    /// 放得下两组：第一组，以及其余当中最紧张的一组。
    static func displayed(_ rows: [PanelContent.Row]) -> [PanelContent.Row] {
        guard rows.count > 2 else { return rows }
        let second = rows.dropFirst().max { ($0.tightest?.percent ?? -1) < ($1.tightest?.percent ?? -1) }
        return [rows[0], second!]
    }

    private func rings(_ row: PanelContent.Row, diameter: CGFloat) -> some View {
        ZStack {
            ForEach(Array(row.cells.enumerated()), id: \.offset) { index, cell in
                QuotaRing(remaining: cell.remaining, level: cell.level, lineWidth: 5, gradient: cell.gradient)
                    .padding(CGFloat(index) * 7.5)
            }
            // 过时的数据只把图形变淡，文字改用次要文字的颜色，否则浅色背景下看不清
            .opacity(row.isStale ? 0.6 : 1)
            Text(DisplayText.percent(row.tightest?.remaining)).foregroundStyle(row.isStale ? .dimmed : .white)
                .rollingNumber(DisplayText.percent(row.tightest?.remaining))
                .font(.system(size: diameter > 60 ? 12.5 : 10.5, weight: .semibold))
        }
        .frame(width: diameter, height: diameter)
    }

    /// 外环用空心点，内环用实心点。
    private func legend(_ row: PanelContent.Row) -> some View {
        HStack(spacing: 9) {
            ForEach(Array(row.cells.enumerated()), id: \.offset) { index, cell in
                HStack(spacing: 4) {
                    Circle().strokeBorder(cell.color, lineWidth: index == 0 && row.cells.count > 1 ? 1.8 : 4)
                        .frame(width: 7, height: 7)
                    Text(cell.name).foregroundStyle(.dimmed)
                }
            }
        }
    }

    @ViewBuilder private var notice: some View {
        let notice = content.notice(of: provider.id)
        VStack(spacing: 8) {
            Text(notice?.text ?? "尚未查询").foregroundStyle(.dimmed)
                .multilineTextAlignment(.center).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            if notice?.opensSettings == true {
                Button("指定路径", action: onSettings).buttonStyle(PillButtonStyle(height: 22))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ShareSection: View {
    let report: UsageReport
    let providers: [ProviderInfo]
    @State private var period = UsagePeriod.day

    var body: some View {
        let shares = report.shares(period, order: providers.map(\.id))
        TitledSection("来源占比") {
            SegmentedPills(options: UsagePeriod.allCases, title: \.title, selection: $period)
        } content: {
            if shares.isEmpty {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.07))
                    .overlay(Text("这段时间没有用量").font(.system(size: 11.5)).foregroundStyle(.dimmed))
                    .frame(height: 36)
            } else {
                GeometryReader { geometry in
                    let widths = Self.widths(shares.map(\.fraction), total: geometry.size.width, spacing: 4)
                    HStack(spacing: 4) {
                        ForEach(Array(shares.enumerated()), id: \.element.id) { index, share in
                            segment(share, width: widths[index], isFirst: index == 0, isLast: index == shares.count - 1)
                        }
                    }
                    .motion(value: shares.map(\.fraction))
                }
                .frame(height: 36)
                HStack(spacing: 14) {
                    ForEach(shares) { share in
                        HStack(spacing: 5) {
                            Circle().fill(ProviderIcon.seriesColor(share.id)).frame(width: 7, height: 7)
                            Text("\(name(share.id))  \(Text(DisplayText.tokens(share.tokens)).foregroundStyle(.dimmed))")
                        }
                    }
                }
                .font(.system(size: 11.5)).padding(.top, 9)
            }
        }
    }

    private func name(_ id: ProviderID) -> String { providers.first { $0.id == id }?.name ?? id.rawValue }

    private func segment(_ share: UsageReport.Share, width: CGFloat, isFirst: Bool, isLast: Bool) -> some View {
        let percent = DisplayText.percent(share.fraction * 100, rounded: true)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: isFirst ? 12 : 4, bottomLeadingRadius: isFirst ? 12 : 4,
            bottomTrailingRadius: isLast ? 12 : 4, topTrailingRadius: isLast ? 12 : 4, style: .continuous)
        let color = ProviderIcon.seriesColor(share.id)
        // 边缘比中间亮一点，像有厚度的玻璃
        return shape.fill(color.opacity(0.72).shadow(.inner(color: color, radius: 6)))
            .overlay(shape.strokeBorder(EdgeHighlight.gradient, lineWidth: 0.7))
            .overlay {
                // 太窄时只留百分比，再窄就不写，图例里仍有完整内容
                if width > 90 {
                    Text(name(share.id) + " " + percent).rollingNumber(percent)
                } else if width > 30 {
                    Text(percent).rollingNumber(percent)
                }
            }
            .font(.system(size: 12, weight: .semibold)).lineLimit(1)
            .frame(width: width)
            .help("\(name(share.id)) \(percent)，\(DisplayText.tokens(share.tokens)) tok")
    }

    /// 很小的占比也留出看得见的宽度，多占的部分从其他段里按比例扣除。
    static func widths(_ fractions: [Double], total: CGFloat, spacing: CGFloat) -> [CGFloat] {
        let minimum: CGFloat = 14
        let available = max(0, total - spacing * CGFloat(max(fractions.count - 1, 0)))
        let small = fractions.map { $0 * available < minimum }
        let rest = available - minimum * CGFloat(small.filter { $0 }.count)
        let sum = zip(fractions, small).reduce(0) { $1.1 ? $0 : $0 + $1.0 }
        return zip(fractions, small).map { $1 ? minimum : sum > 0 ? max(minimum, rest * $0 / sum) : 0 }
    }
}

// MARK: - 单个工具

struct ProviderPage: View {
    let content: PanelContent
    let provider: ProviderInfo
    let report: UsageReport?
    let onSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            quota.entrance()
            if !provider.hasUsage {
                Text("\(provider.name) 暂不支持本地用量统计").font(.system(size: 12)).foregroundStyle(.dimmed)
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            } else if let report {
                statistics(report).padding(.horizontal, 8).entrance(1)
                CostSection(report: report, provider: provider.id).entrance(2)
                ActivitySection(report: report, provider: provider.id).entrance(3)
            } else {
                UsageUnavailable(content: content)
            }
        }
    }

    @ViewBuilder private var quota: some View {
        let rows = content.rows(of: provider.id)
        if let notice = content.notice(of: provider.id) {
            HStack {
                Text(notice.text).font(.system(size: 12)).foregroundStyle(.dimmed)
                Spacer(minLength: 8)
                if notice.opensSettings { Button("指定路径", action: onSettings).buttonStyle(PillButtonStyle(height: 24)) }
            }
            .padding(.horizontal, 8)
        }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                if let note = rows[0].staleNote {
                    Label("数据采集于 \(note)", systemImage: "clock").labelStyle(TightLabelStyle())
                        .font(.system(size: 11.5)).foregroundStyle(.dimmed)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28), count: 2), spacing: 16) {
                    ForEach(Self.bars(rows), id: \.title) { QuotaBar(title: $0.title, cell: $0.cell, isStale: rows[0].isStale) }
                }
            }
            .help(rows[0].help)
            .padding(.horizontal, 8)
        }
    }

    /// 全部窗口平铺成一列，附加窗口带上名称，例如“Sonnet · 每周”。
    static func bars(_ rows: [PanelContent.Row]) -> [(title: String, cell: PanelContent.Cell)] {
        rows.flatMap { row in
            row.cells.map { (row.prefix == nil ? $0.name : "\(row.title) · \($0.name)", $0) }
        }
    }

    private func statistics(_ report: UsageReport) -> some View {
        let all = report.total(nil, provider: provider.id)
        return HStack(spacing: 8) {
            Statistic(title: "今天", value: tokens(report, .day))
            Statistic(title: "近 30 天", value: tokens(report, .month))
            Statistic(title: "累计", value: DisplayText.tokens(all.tokens.total))
            Statistic(
                title: "近 30 天缓存命中率",
                value: report.total(.month, provider: provider.id).cacheHitRate.map { String(format: "%.1f%%", $0) } ?? "—")
        }
    }

    private func tokens(_ report: UsageReport, _ period: UsagePeriod) -> String {
        DisplayText.tokens(report.total(period, provider: provider.id).tokens.total)
    }
}

private struct QuotaBar: View {
    let title: String
    let cell: PanelContent.Cell
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 4)
                if !cell.note.isEmpty {
                    Text(cell.percent == nil ? cell.note : cell.note + "后重置").foregroundStyle(.dimmed)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(DisplayText.percent(cell.remaining)).font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(cell.level == .critical ? PanelContent.Level.criticalText : isStale ? .dimmed : .white)
                    .rollingNumber(DisplayText.percent(cell.remaining))
                Text("剩余").foregroundStyle(.dimmed)
                Spacer(minLength: 0)
                if let used = DisplayText.used(remaining: cell.remaining) { Text("已用 " + used).foregroundStyle(.dimmed) }
            }
            GeometryReader { geometry in
                Capsule().fill(.white.opacity(0.18))
                if let remaining = cell.remaining, remaining > 0 {
                    Growing { progress in
                        Capsule().fill(LinearGradient(colors: cell.gradient, startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(6, geometry.size.width * remaining / 100 * progress))
                    }
                    .motion(Motion.grow, value: remaining)
                }
            }
            .frame(height: 6).opacity(isStale ? 0.6 : 1)
        }
        .font(.system(size: 11.5)).lineLimit(1)
        .help(cell.help)
        .accessibilityElement(children: .combine)
    }
}

private struct CostSection: View {
    let report: UsageReport
    let provider: ProviderID
    @State private var hovered: Int?

    var body: some View {
        let days = report.recent(30, provider: provider)
        let maximum = days.map(\.total.usd).max() ?? 0
        let month = report.total(.month, provider: provider), today = report.total(.day, provider: provider)
        // 悬停时，右侧改为显示那一天
        let day = hovered.map { days[$0] }
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text("等价成本").font(.system(size: 13, weight: .semibold))
                Text(month.cost).font(.system(size: 18, weight: .semibold)).rollingNumber(month.cost)
                Text("近 30 天").foregroundStyle(.dimmed)
            }
            .frame(width: 96, alignment: .leading)
            HoverColumns(count: days.count, hovered: $hovered) {
                Canvas { context, size in
                    let step = (size.width + 3) / CGFloat(days.count)
                    for (index, day) in days.enumerated() {
                        let ratio = maximum > 0 ? day.total.usd / maximum : 0
                        let height = max(2, size.height * ratio)
                        let rect = CGRect(x: CGFloat(index) * step, y: size.height - height, width: step - 3, height: height)
                        let top = hovered == index ? 1 : ratio > 0 ? 0.8 : 0.16
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: min(2.5, height / 2)),
                            with: .linearGradient(
                                Gradient(colors: [.white.opacity(top), .white.opacity(ratio > 0 ? top * 0.6 : top)]),
                                startPoint: CGPoint(x: 0, y: rect.minY), endPoint: CGPoint(x: 0, y: size.height)))
                    }
                }
                .growsUp()
            }
            .frame(height: 58)
            VStack(alignment: .trailing, spacing: 2) {
                Text(day.map { DisplayText.date($0.date) } ?? "今天").foregroundStyle(.dimmed)
                Text((day?.total ?? today).cost).font(.system(size: 18, weight: .semibold))
                    .minimumScaleFactor(0.7)
                Text(day.map { DisplayText.tokens($0.total.tokens.total) + " tok" } ?? "非账单").foregroundStyle(.dimmed)
            }
            .frame(width: 80, alignment: .trailing)
        }
        .font(.system(size: 11.5)).lineLimit(1)
        .padding(.horizontal, 8)
        .help(month.costHelp)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 活动图

private struct ActivitySection: View {
    enum Mode: CaseIterable {
        case daily, weekly, cumulative
        var title: String {
            switch self {
            case .daily: "每天"
            case .weekly: "每周"
            case .cumulative: "累计"
            }
        }
    }

    struct Cell: Equatable {
        let column: Int
        let row: Int
    }

    let report: UsageReport
    let provider: ProviderID?
    @State private var mode = Mode.daily
    @State private var hovered: Cell?

    static let weekCount = 38
    private static let labelHeight: CGFloat = 16
    private static let opacities = [0.09, 0.28, 0.46, 0.7, 0.96]

    var body: some View {
        let weeks = report.weeks(Self.weekCount, provider: provider)
        TitledSection("Token 活动", detail: hovered.map { detail($0, weeks) }) {
            SegmentedPills(options: Mode.allCases, title: \.title, selection: $mode)
        } content: {
            GeometryReader { geometry in
                chart(weeks)
                    .id(mode).transition(.opacity).motion(value: mode)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let point) = phase else { return hovered = nil }
                        let next = cell(at: point, width: geometry.size.width, weeks: weeks)
                        if next != hovered { hovered = next }
                    }
            }
            .aspectRatio(CGFloat(Self.weekCount) / 7, contentMode: .fit)
            .padding(.bottom, Self.labelHeight)
            .overlay(alignment: .bottom) { months(weeks) }
            .accessibilityElement()
            .accessibilityLabel("Token 活动图，近 30 天共 \(DisplayText.tokens(report.total(.month, provider: provider).tokens.total))")
        }
        .onChange(of: mode) { hovered = nil }
    }

    private func chart(_ weeks: [[UsageReport.Day]]) -> some View {
        let sums = weeks.map { $0.reduce(0) { $0 + $1.total.tokens.total } }
        let bars = mode == .cumulative ? report.cumulative(weeks: weeks.count, provider: provider) : sums
        let levels = HeatLevel.levels(weeks.flatMap { $0.map(\.total.tokens.total) })
        return Canvas { context, size in
            let grid = HeatGrid(columns: weeks.count, width: size.width), step = grid.step, side = grid.side
            if mode == .daily {
                for (column, week) in weeks.enumerated() {
                    for row in week.indices {
                        let rect = CGRect(x: CGFloat(column) * step, y: CGFloat(row) * step, width: side, height: side)
                        let path = Path(roundedRect: rect, cornerRadius: 2.5)
                        context.fill(path, with: .color(.white.opacity(Self.opacities[levels[column * 7 + row]])))
                        if hovered == Cell(column: column, row: row) {
                            context.stroke(path, with: .color(.white), lineWidth: 1.2)
                        }
                    }
                }
            } else {
                let maximum = Double(max(bars.max() ?? 0, 1))
                for (column, value) in bars.enumerated() {
                    let height = max(2, size.height * Double(value) / maximum)
                    let rect = CGRect(x: CGFloat(column) * step, y: size.height - height, width: side, height: height)
                    let opacity = hovered?.column == column ? 1 : value > 0 ? 0.68 : 0.12
                    context.fill(Path(roundedRect: rect, cornerRadius: min(2.5, height / 2)), with: .color(.white.opacity(opacity)))
                }
            }
        }
    }

    /// 每个月第一次出现的那一周标出月份。
    private func months(_ weeks: [[UsageReport.Day]]) -> some View {
        Canvas { context, size in
            let step = HeatGrid(columns: weeks.count, width: size.width).step
            var last = -1, lastColumn = -3
            for (column, week) in weeks.enumerated() {
                guard let first = week.first else { continue }
                let month = Calendar.local.component(.month, from: first.date)
                defer { last = month }
                // 离得太近，或者靠近右边缘时放不下
                guard month != last, column - lastColumn >= 3, column < weeks.count - 1 else { continue }
                lastColumn = column
                context.draw(
                    Text("\(month)月").font(.system(size: 9.5)).foregroundStyle(.dimmed),
                    at: CGPoint(x: CGFloat(column) * step, y: size.height / 2 + 2), anchor: .leading)
            }
        }
        .frame(height: Self.labelHeight)
        .accessibilityHidden(true)
    }

    private func cell(at point: CGPoint, width: CGFloat, weeks: [[UsageReport.Day]]) -> Cell? {
        guard let hit = HeatGrid(columns: weeks.count, width: width).cell(at: point, rows: 7) else { return nil }
        // 每周和累计只看列；本周还没到的日子没有格子
        let row = mode == .daily ? hit.row : 0
        return weeks[hit.column].indices.contains(row) ? Cell(column: hit.column, row: row) : nil
    }

    private func detail(_ cell: Cell, _ weeks: [[UsageReport.Day]]) -> String {
        guard weeks.indices.contains(cell.column), let first = weeks[cell.column].first else { return "" }
        switch mode {
        case .daily:
            guard weeks[cell.column].indices.contains(cell.row) else { return "" }
            let day = weeks[cell.column][cell.row]
            return "\(DisplayText.date(day.date)) · \(DisplayText.tokens(day.total.tokens.total)) · \(day.total.cost)"
        case .weekly:
            var total = UsageTotal()
            weeks[cell.column].forEach { total.merge($0.total) }
            return "\(DisplayText.date(first.date)) 起一周 · \(DisplayText.tokens(total.tokens.total)) · \(total.cost)"
        case .cumulative:
            let last = weeks[cell.column].last ?? first
            return "截至 \(DisplayText.date(last.date)) · \(DisplayText.tokens(report.cumulative(weeks: weeks.count, provider: provider)[cell.column]))"
        }
    }
}

// MARK: - 组件

/// 小标题加内容。标题右侧可以放说明和切换按钮。
private struct TitledSection<Accessory: View, Content: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let content: Content

    init(
        _ title: String, detail: String? = nil,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() }, @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.detail = detail
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 13, weight: .semibold))
                if let detail { Text(detail).font(.system(size: 11.5)).foregroundStyle(.dimmed).lineLimit(1) }
                Spacer(minLength: 0)
                accessory
            }
            .frame(minHeight: 22)
            .padding(.bottom, 8)
            content
        }
        .padding(.horizontal, 8)
    }
}

struct Statistic: View {
    let title: String
    let value: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.dimmed)
            Text(value).font(.system(size: 18, weight: .semibold)).rollingNumber(value)
            if let detail { Text(detail).font(.system(size: 11.5)).foregroundStyle(.dimmed).rollingNumber(detail) }
        }
        .lineLimit(1).minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct SegmentedPills<Option: Hashable>: View {
    let options: [Option]
    let title: (Option) -> String
    @Binding var selection: Option
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 5) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                Button(title(option)) { selection = option }
                    .buttonStyle(SegmentButtonStyle(isSelected: isSelected, drawsSelection: false))
                    // 选中的底色在按钮之间滑动
                    .background { if isSelected { SegmentThumb().matchedGeometryEffect(id: "thumb", in: namespace) } }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .motion(value: selection)
    }
}

/// 选中项的底色。再亮的话，白色背景下文字的对比度就不够了，所以主要靠描边区分。
private struct SegmentThumb: View {
    var body: some View {
        Capsule().fill(.white.opacity(0.11))
            .overlay(Capsule().strokeBorder(EdgeHighlight.gradient.opacity(1.4), lineWidth: 0.8))
    }
}

/// 留白必须写在样式里才属于按钮。写在按钮外面时，只有文字能点。
struct SegmentButtonStyle: ButtonStyle {
    let isSelected: Bool
    /// 选中的底色由外面绘制时为 false
    var drawsSelection = true
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(isSelected || isHovering ? 1 : 0.85))
            .padding(.horizontal, 10).frame(height: 21)
            .background { if !isSelected { Capsule().fill(.white.opacity(configuration.isPressed ? 0.16 : isHovering ? 0.09 : 0.03)) } }
            .background { if isSelected, drawsSelection { SegmentThumb() } }
            .contentShape(Capsule())
            .pressEffect(configuration.isPressed, isHovering: isHovering)
            .onHover { isHovering = $0 }
    }
}

extension View {
    /// 柱状图首次出现时从底边长出来。
    func growsUp() -> some View { modifier(GrowsUp()) }
}

private struct GrowsUp: ViewModifier {
    func body(content: Content) -> some View {
        Growing { progress in content.scaleEffect(y: max(progress, 0.01), anchor: .bottom) }
    }
}

/// 等宽的列，整列都能悬停，不用对准细小的柱子。
private struct HoverColumns<Content: View>: View {
    let count: Int
    @Binding var hovered: Int?
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { geometry in
            content
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard case .active(let point) = phase, geometry.size.width > 0 else { return hovered = nil }
                    let index = min(max(Int(point.x / geometry.size.width * CGFloat(count)), 0), count - 1)
                    if index != hovered { hovered = index }
                }
        }
    }
}

/// 数据库无法使用，或者还没读完。
private struct UsageUnavailable: View {
    let content: PanelContent

    var body: some View {
        Text(content.usageProblem ?? "正在读取用量…").font(.system(size: 12)).foregroundStyle(.dimmed)
            .frame(maxWidth: .infinity).padding(.vertical, 30)
    }
}
