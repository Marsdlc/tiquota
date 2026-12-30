import AppKit
import SwiftUI
import TiquotaCore

/// 弹出面板的内容。玻璃背景由 `PanelController` 提供。
struct PanelView: View {
    static let width: CGFloat = 320
    private static let columnSpacing: CGFloat = 16

    let content: PanelContent
    var onRefresh: () -> Void = {}
    var onSettings: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            quota
            sessions.padding(.top, 20)
            footer.padding(.top, 18)
        }
        .padding(.init(top: 16, leading: 18, bottom: 14, trailing: 18))
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 13))
        .monospacedDigit()
    }

    // MARK: - 额度

    private var quota: some View {
        VStack(alignment: .leading, spacing: 12) {
            if content.showsColumnTitles {
                columns { Text("5 小时") } right: { Text("每周") }
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.bottom, -4)
            }
            ForEach(content.items) { item in
                switch item {
                case .row(let row): quotaRow(row)
                case .notice(let notice): noticeRow(notice)
                }
            }
        }
    }

    private func quotaRow(_ row: PanelContent.Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            let fits = Self.badgesFitBesideTitle(row)
            ZStack {
                HStack(spacing: 6) {
                    ProviderIcon(provider: row.provider)
                    HStack(spacing: 0) {
                        if let prefix = row.prefix { Text(prefix + " · ").foregroundStyle(.secondary) }
                        Text(row.title).fontWeight(.medium)
                    }
                    if let note = row.staleNote {
                        Label(note, systemImage: "clock").labelStyle(TightLabelStyle())
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .lineLimit(1)
                // 提醒正对着需要注意的那一列
                if fits { badges(row).opacity(row.isStale ? 0.6 : 1) }
            }
            .frame(height: 18)
            if !fits { badges(row).opacity(row.isStale ? 0.6 : 1).frame(height: 18) }
            columns { cell(row.short) } right: { cell(row.long) }
                .opacity(row.isStale ? 0.6 : 1)
        }
        .help(row.help)
        .accessibilityElement(children: .combine)
    }

    private func badges(_ row: PanelContent.Row) -> some View {
        columns { badge(row.short) } right: { badge(row.long) }
    }

    /// 名称右边放不放得下提醒。放不下时提醒另起一行，不能盖住名称。
    static func badgesFitBesideTitle(_ row: PanelContent.Row) -> Bool {
        func width(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]).width
        }
        // 图标、间距和胶囊的留白，按稍大的值估计
        func badge(_ cell: PanelContent.Cell?) -> CGFloat? { cell?.badge.map { width($0, 11, .medium) + 26 } }
        var title = 20 + width((row.prefix.map { $0 + " · " } ?? "") + row.title, 13, .medium)
        if let note = row.staleNote { title += width(note, 11) + 24 }
        let content = Self.width - 36
        let column = (content - columnSpacing) / 2
        if let short = badge(row.short) { return title + short <= column }
        if let long = badge(row.long) { return title + long <= content }
        return true
    }

    @ViewBuilder private func badge(_ cell: PanelContent.Cell?) -> some View {
        HStack {
            Spacer(minLength: 0)
            if let cell, let text = cell.badge {
                Label(text, systemImage: cell.level == .critical ? "exclamationmark.circle.fill" : "exclamationmark.triangle.fill")
                    .labelStyle(TightLabelStyle())
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(cell.level.textColor)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(cell.level.barColor.opacity(0.16), in: Capsule())
                    .lineLimit(1).fixedSize()
            }
        }
    }

    @ViewBuilder private func cell(_ cell: PanelContent.Cell?) -> some View {
        if let cell {
            VStack(spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(DisplayText.percent(cell.percent))
                        .fontWeight((cell.percent ?? 0) > 0 ? .semibold : .regular)
                        .foregroundStyle(cell.level == .normal
                            ? AnyShapeStyle((cell.percent ?? 0) > 0 ? .primary : .secondary) : AnyShapeStyle(cell.level.textColor))
                    Spacer(minLength: 0)
                    Text(cell.note).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                MeterBar(fraction: (cell.percent ?? 0) / 100, color: cell.level == .normal ? nil : cell.level.barColor)
            }
            .help(cell.help)
        } else {
            Color.clear.frame(height: 1)
        }
    }

    private func noticeRow(_ notice: PanelContent.Notice) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                ProviderIcon(provider: notice.provider)
                Text(notice.title).fontWeight(.medium)
                Spacer(minLength: 0)
                if notice.opensSettings {
                    Button("指定路径", action: onSettings).buttonStyle(CapsuleButtonStyle())
                }
            }
            Text(notice.text).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func columns(
        @ViewBuilder left: () -> some View, @ViewBuilder right: () -> some View
    ) -> some View {
        HStack(alignment: .bottom, spacing: Self.columnSpacing) {
            left().frame(maxWidth: .infinity, alignment: .leading)
            right().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - 会话

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 7) {
            if content.sessions.isEmpty {
                Text("没有进行中的会话").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                Text("活跃会话").font(.system(size: 11)).foregroundStyle(.secondary)
                ForEach(content.sessions) { session in
                    HStack(spacing: 6) {
                        ProviderIcon(provider: session.id.provider)
                        Text(session.project).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(session.status).font(.system(size: 11)).foregroundStyle(.secondary)
                            .lineLimit(1).layoutPriority(1)
                        Spacer(minLength: 4)
                        if let rate = session.rate {
                            Text(rate).fontWeight(session.isDimmed ? .regular : .semibold)
                                .lineLimit(1).layoutPriority(2)
                        }
                    }
                    .foregroundStyle(session.isDimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .help(session.help)
                    .accessibilityElement(children: .combine)
                }
                if content.hiddenSessions > 0 {
                    Text("还有 \(content.hiddenSessions) 个会话").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text("今日等价成本").font(.system(size: 11)).foregroundStyle(.secondary)
                    if content.costWarning != nil {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
                            .foregroundStyle(PanelContent.Level.warning.textColor).accessibilityLabel("统计不完整")
                    }
                }
                Text(content.cost).font(.system(size: 20, weight: .semibold))
            }
            .help([content.costWarning, content.costHelp].compactMap { $0 }.joined(separator: "\n"))
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Text(content.updateNote).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                Button(action: onRefresh) { Image(systemName: "arrow.clockwise") }
                    .disabled(content.isRefreshing).help("立即更新额度").accessibilityLabel("立即更新")
                Button(action: onSettings) { Image(systemName: "gearshape") }
                    .help("设置").accessibilityLabel("设置")
            }
            .buttonStyle(RoundButtonStyle())
        }
    }
}

// MARK: - 组件

private struct MeterBar: View {
    let fraction: Double
    let color: Color?

    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(.primary.opacity(0.13))
            if fraction > 0 {
                // 很小的用量也要看得见
                Capsule().fill(color ?? .primary.opacity(0.75))
                    .frame(width: max(4, geometry.size.width * min(fraction, 1)))
            }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

private struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

private struct RoundButtonStyle: ButtonStyle {
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .frame(width: 28, height: 28)
            .background(.primary.opacity(configuration.isPressed ? 0.2 : isHovering ? 0.14 : 0.08), in: Circle())
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { isHovering = $0 }
    }
}

private struct CapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 9).padding(.vertical, 2)
            .background(.primary.opacity(configuration.isPressed ? 0.2 : 0.1), in: Capsule())
            .contentShape(Capsule())
    }
}

extension PanelContent.Level {
    var textColor: Color {
        switch self {
        case .normal: .primary
        case .warning: Color(light: 0xA34E00, dark: 0xFFC06A)
        case .critical: Color(light: 0xB3261E, dark: 0xFF9A92)
        }
    }

    var barColor: Color {
        switch self {
        case .normal: .primary
        case .warning: Color(light: 0xEE8A00, dark: 0xFFA62B)
        case .critical: Color(light: 0xDC3C3D, dark: 0xF0605A)
        }
    }
}

extension Color {
    fileprivate init(light: Int, dark: Int) {
        func color(_ hex: Int) -> NSColor {
            NSColor(
                srgbRed: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255, alpha: 1)
        }
        self.init(nsColor: NSColor(name: nil) {
            color($0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light)
        })
    }
}
