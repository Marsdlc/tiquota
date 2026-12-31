import SwiftUI
import TiquotaCore

/// 用应用状态填充的面板。
struct LiveBoardView: View {
    let model: AppModel
    let state: BoardState
    var now = Date()
    var onSettings: () -> Void = {}
    var onDetails: (ProviderID?) -> Void = { _ in }
    var onClose: () -> Void = {}

    var body: some View {
        let input = model.displayInput(now: now)
        BoardView(
            content: input.panel(), state: state, providers: input.enabled, report: model.report(now: now),
            onRefresh: model.refresh, onSettings: onSettings, onDetails: onDetails, onClose: onClose,
            newVersion: model.updates.available?.version.description, observeUsage: model.observeUsage)
            // Codex 改名时不会写会话日志，打开面板时补查一次
            .onAppear { model.updateTitles() }
    }
}

extension BoardState {
    /// 打开面板时的初始页面。没有会话时直接显示用量，不让用户看到空页面。
    func reset(hasSessions: Bool) {
        page = hasSessions ? .sessions : .usage(nil)
    }
}

/// 展开后的面板内容，灵动岛和菜单栏面板共用。背景由外层提供。
struct BoardView: View {
    static let width = NotchGeometry.expandedWidth

    let content: PanelContent
    let state: BoardState
    var providers: [ProviderInfo] = []
    var report: UsageReport?
    var onRefresh: () -> Void = {}
    var onSettings: () -> Void = {}
    /// 打开明细窗口，参数为正在查看的工具
    var onDetails: (ProviderID?) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// 可以安装的新版本，有时在设置按钮上显示圆点
    var newVersion: String?
    /// 用量页显示期间一直运行，消失时取消
    var observeUsage: () async -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.bottom, 14)
            switch state.page {
            case .sessions: SessionsPage(content: content)
            case .usage:
                UsagePage(content: content, providers: providers, report: report, state: state, onSettings: onSettings)
                    .task { await observeUsage() }
            }
            footer.padding(.top, 12)
        }
        .padding(.init(top: 4, leading: 14, bottom: 12, trailing: 14))
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 13))
        .monospacedDigit()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    // MARK: - 顶部

    /// 中间是刘海，内容只能放在两侧。
    private var header: some View {
        HStack(spacing: 8) {
            if state.page == .sessions {
                Button { state.page = .usage(nil) } label: { quotaSummary }
                    .help(content.tightest?.help ?? "查看用量").accessibilityLabel("用量总览")
            } else {
                Button { state.page = .sessions } label: {
                    Label("返回会话", systemImage: "chevron.left").labelStyle(TightLabelStyle())
                }
            }
            Spacer(minLength: 0)
            Button { state.isPinned.toggle() } label: { Image(systemName: state.isPinned ? "pin.fill" : "pin") }
                .buttonStyle(RoundButtonStyle(isOn: state.isPinned))
                .help(state.isPinned ? "取消固定" : "固定，不自动收起").accessibilityLabel("固定")
            Button(action: onClose) { Image(systemName: "chevron.up") }
                .buttonStyle(RoundButtonStyle()).help("收起").accessibilityLabel("收起")
        }
        .buttonStyle(PillButtonStyle())
        .font(.system(size: 12, weight: .medium))
        .frame(height: 28)
    }

    @ViewBuilder private var quotaSummary: some View {
        HStack(spacing: 6) {
            QuotaRing(remaining: content.tightest?.remaining, level: content.tightest?.level ?? .normal, color: content.tightest?.color)
                .frame(width: 13, height: 13)
            if let cell = content.tightest {
                Text([DisplayText.percent(cell.remaining), cell.note].filter { !$0.isEmpty }.joined(separator: " · "))
                    .opacity(cell.isStale ? 0.6 : 1)
            } else {
                Text("用量")
            }
        }
        .lineLimit(1)
        // 刘海左侧的宽度有限
        .frame(maxWidth: 145, alignment: .leading).fixedSize()
    }

    // MARK: - 底部

    private var settingsLabel: String { "设置" + (newVersion.map { "，新版本 \($0) 可以安装" } ?? "") }

    private var footer: some View {
        HStack(spacing: 8) {
            if state.page == .sessions {
                HStack(spacing: 4) {
                    Text(content.sessionCount + " · 今日 " + content.cost)
                    if content.costWarning != nil {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
                            .foregroundStyle(PanelContent.Level.warning.color).accessibilityLabel("统计不完整")
                    }
                }
                .help([content.costWarning, content.costHelp].compactMap { $0 }.joined(separator: "\n"))
            } else {
                Text(content.updateNote)
                if let warning = content.costWarning {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
                        .foregroundStyle(PanelContent.Level.warning.color).help(warning).accessibilityLabel(warning)
                }
            }
            Spacer(minLength: 0)
            if case .usage(let provider) = state.page {
                Button { onDetails(provider) } label: { Image(systemName: "tablecells") }
                    .help("用量明细").accessibilityLabel("用量明细")
            } else {
                Text(content.sessionStates)
            }
            Button(action: onRefresh) { Image(systemName: "arrow.clockwise") }
                .disabled(content.isRefreshing).help("立即更新额度，\(content.updateNote)").accessibilityLabel("立即更新")
            Button(action: onSettings) { Image(systemName: "gearshape") }
                .overlay(alignment: .topTrailing) {
                    if newVersion != nil { Circle().fill(Color(hex: 0x4DB8FF)).frame(width: 7, height: 7) }
                }
                .help(settingsLabel).accessibilityLabel(settingsLabel)
        }
        .buttonStyle(RoundButtonStyle())
        .font(.system(size: 12, weight: .medium))
        .lineLimit(1)
        .padding(.leading, 6)
    }
}

struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

// MARK: - 会话页

private struct SessionsPage: View {
    let content: PanelContent

    var body: some View {
        VStack(spacing: 8) {
            ForEach(content.sessions) { SessionCard(session: $0) }
            if content.sessions.isEmpty {
                Text("开始使用 Claude 或 Codex 后，会话会显示在这里")
                    .font(.system(size: 12)).foregroundStyle(.dimmed)
                    .frame(maxWidth: .infinity).padding(.vertical, 22)
            }
            if content.hiddenSessions > 0 {
                Text("还有 \(content.hiddenSessions) 个会话").font(.system(size: 11)).foregroundStyle(.dimmed)
            }
        }
    }
}

private struct SessionCard: View {
    let session: PanelContent.Session
    private static let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)

    var body: some View {
        HStack(spacing: 12) {
            PhaseOrb(phase: session.phase)
            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    Text(session.title).font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(isIdle ? 0.72 : 1))
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    details([session.model, session.elapsed])
                    ProviderIcon(provider: session.id.provider, size: 16)
                        .foregroundStyle(ProviderIcon.tint(session.id.provider))
                }
                HStack(spacing: 8) {
                    Text(session.status).fontWeight(.semibold).foregroundStyle(.white.opacity(isIdle ? 0.72 : 1))
                    if let project = session.project {
                        Text(project).foregroundStyle(.dimmed).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 7) {
                        if let rate = session.rate {
                            // 过期的速率变灰
                            Text(rate).fontWeight(session.isRateActive ? .semibold : .regular)
                                .foregroundStyle(session.isRateActive ? .white : .dimmed)
                            if session.tokens != nil { separator }
                        }
                        if let tokens = session.tokens { Text(tokens).foregroundStyle(.dimmed) }
                    }
                    .font(.system(size: 11.5)).layoutPriority(1)
                }
                .font(.system(size: 12))
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(background, in: Self.shape)
        .overlay(Self.shape.strokeBorder(EdgeHighlight.gradient.opacity(0.75), lineWidth: 0.7))
        .contentShape(Self.shape)
        .help(session.help)
        .accessibilityElement(children: .combine)
    }

    private var isIdle: Bool { session.phase == .idle }

    private var background: LinearGradient {
        let tint = switch session.phase {
        case .generating: Color(hex: 0x845CFF)
        case .runningTool: Color(hex: 0x2EAACD)
        case .idle: Color.white
        }
        return LinearGradient(
            stops: [
                .init(color: tint.opacity(isIdle ? 0.06 : 0.3), location: 0),
                .init(color: tint.opacity(isIdle ? 0.06 : 0.07), location: 0.6),
            ], startPoint: .leading, endPoint: .trailing)
    }

    private var separator: some View {
        Rectangle().fill(.white.opacity(0.28)).frame(width: 1, height: 9)
    }

    private func details(_ parts: [String?]) -> some View {
        let parts = parts.compactMap { $0 }
        return HStack(spacing: 7) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 { separator }
                Text(part)
            }
        }
        .font(.system(size: 11.5)).foregroundStyle(.dimmed).fixedSize()
    }
}
