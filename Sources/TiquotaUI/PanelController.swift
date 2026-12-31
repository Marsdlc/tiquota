import AppKit
import SwiftUI
import TiquotaCore

/// 菜单栏图标下方的面板，在没有刘海的屏幕上使用。内容与灵动岛相同。
/// 只在打开时创建内容，关闭后释放，平时不占用资源。
@MainActor
final class PanelController {
    private static let gap: CGFloat = 6

    private let model: AppModel
    private let onSettings: () -> Void
    private let onDetails: (ProviderID?) -> Void
    private let board = BoardState()
    private var panel: NSPanel?
    private var monitors: [Any] = []
    /// 图标下方的定位点，内容高度变化时保持顶部不动
    private var anchor = NSPoint.zero
    private var visibleFrame = NSRect.zero
    var onClose: () -> Void = {}

    var isOpen: Bool { panel != nil }

    init(model: AppModel, onSettings: @escaping () -> Void, onDetails: @escaping (ProviderID?) -> Void) {
        self.model = model
        self.onDetails = onDetails
        self.onSettings = onSettings
        // 屏幕变化后，定位点和可用范围都不再有效
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func open(below button: NSStatusBarButton, page: BoardPage? = nil) {
        guard panel == nil, let window = button.window, let screen = window.screen ?? NSScreen.main else { return }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        anchor = NSPoint(x: frame.midX, y: frame.minY - Self.gap)
        visibleFrame = screen.visibleFrame
        if let page { board.page = page } else { board.reset(hasSessions: model.hasSessions) }
        model.boardOpened()
        board.isPinned = false

        let panel = KeyPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.onCancel = { [weak self] in self?.close() }
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        // 固定后切换到其他应用时仍要显示
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)
        self.panel = panel

        let hosting = FirstMouseHostingView(rootView: PanelRoot(
            model: model, board: board, onSettings: { [weak self] in
                self?.close()
                self?.onSettings()
            }, onDetails: { [weak self] in
                self?.close()
                self?.onDetails($0)
            }, onClose: { [weak self] in self?.close() }, onResize: { [weak self] in self?.resize(to: $0) }))
        hosting.sizingOptions = []
        panel.contentView = hosting
        resize(to: NSHostingView(
            rootView: LiveBoardView(model: model, state: board).padding(.top, PanelRoot.topPadding)).fittingSize)
        panel.makeKeyAndOrderFront(nil)

        // 点击其他地方时关闭：全局监听收不到本应用窗口的点击，例如设置窗口，要另外监听。
        // 点击菜单栏项自身由按钮处理
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
                Task { @MainActor in self?.clickedOutside() }
            },
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self, weak button] event in
                MainActor.assumeIsolated {
                    if let self, let clicked = event.window, clicked !== self.panel, clicked !== button?.window {
                        self.clickedOutside()
                    }
                }
                return event
            },
        ].compactMap { $0 }
    }

    private func clickedOutside() { if !board.isPinned { close() } }

    func close() {
        guard let panel else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        self.panel = nil
        panel.orderOut(nil)
        panel.contentView = nil
        onClose()
    }

    private func resize(to size: CGSize) {
        guard let panel, size.height > 0 else { return }
        let width = BoardView.width
        let x = min(max(anchor.x - width / 2, visibleFrame.minX + 8), visibleFrame.maxX - width - 8)
        // 小屏幕放不下时限制高度，内容改为滚动
        let height = min(size.height, anchor.y - visibleFrame.minY - 8)
        let frame = NSRect(x: x, y: anchor.y - height, width: width, height: height)
        guard panel.frame != frame else { return }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }
}

private final class KeyPanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

/// 把应用状态转换成面板内容，并负责计时。
private struct PanelRoot: View {
    /// 没有刘海时，顶部留白与两侧一致
    static let topPadding: CGFloat = 8

    let model: AppModel
    let board: BoardState
    let onSettings: () -> Void
    let onDetails: (ProviderID?) -> Void
    let onClose: () -> Void
    let onResize: (CGSize) -> Void

    var body: some View {
        // 有会话在活动时每秒更新计时，否则只需要更新倒计时
        let isActive = model.live.sessions.contains { $0.phase != .idle }
        let shape = RoundedRectangle(cornerRadius: NotchGeometry.expandedRadius, style: .continuous)
        TimelineView(.periodic(from: .now, by: isActive ? 1 : 15)) { context in
            ScrollView(.vertical) {
                LiveBoardView(
                    model: model, state: board, now: max(context.date, Date()), onSettings: onSettings,
                    onDetails: onDetails, onClose: onClose)
                    .padding(.top, Self.topPadding)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { onResize($0) }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .background(BoardBackground(shape: shape, blendsWithNotch: false))
        .clipShape(shape)
        .environment(\.animatesEntrance, true)
    }
}
