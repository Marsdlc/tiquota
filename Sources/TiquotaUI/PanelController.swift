import AppKit
import SwiftUI

/// 弹出面板：一整块系统玻璃。只在打开时创建内容，关闭后释放，平时不占用资源。
@MainActor
final class PanelController {
    private static let cornerRadius: CGFloat = 20
    private static let gap: CGFloat = 6

    private let model: AppModel
    private let onSettings: () -> Void
    private var panel: NSPanel?
    private var monitors: [Any] = []
    /// 面板右上角附近的定位点，内容高度变化时保持顶部不动
    private var anchor = NSPoint.zero
    private var visibleFrame = NSRect.zero
    var onClose: () -> Void = {}

    var isOpen: Bool { panel != nil }

    init(model: AppModel, onSettings: @escaping () -> Void) {
        self.model = model
        self.onSettings = onSettings
    }

    func open(below button: NSStatusBarButton) {
        guard panel == nil, let window = button.window, let screen = window.screen ?? NSScreen.main else { return }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        anchor = NSPoint(x: frame.midX, y: frame.minY - Self.gap)
        visibleFrame = screen.visibleFrame

        let panel = GlassPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.onCancel = { [weak self] in self?.close() }
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        self.panel = panel

        let root = PanelRoot(model: model, onSettings: { [weak self] in
            self?.close()
            self?.onSettings()
        }, onResize: { [weak self] in self?.resize(to: $0) })
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        panel.contentView = Self.glass(containing: hosting)
        resize(to: NSHostingView(rootView: PanelView(content: model.displayInput(now: Date()).panel())).fittingSize)
        panel.makeKeyAndOrderFront(nil)

        // 点击其他地方时关闭：全局监听收不到本应用窗口的点击，例如设置窗口，要另外监听。
        // 点击菜单栏项自身由按钮处理
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
                Task { @MainActor in self?.close() }
            },
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self, weak button] event in
                MainActor.assumeIsolated {
                    if let self, let clicked = event.window, clicked !== self.panel, clicked !== button?.window {
                        self.close()
                    }
                }
                return event
            },
        ].compactMap { $0 }
    }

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
        let width = PanelView.width
        let x = min(max(anchor.x - width / 2, visibleFrame.minX + 8), visibleFrame.maxX - width - 8)
        // 小屏幕放不下时限制高度，内容改为滚动
        let height = min(size.height, anchor.y - visibleFrame.minY - 8)
        let frame = NSRect(x: x, y: anchor.y - height, width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    /// macOS 26 起使用 Liquid Glass，旧系统使用传统毛玻璃。
    /// 用户开启“降低透明度”时，系统会自动换成不透明背景。
    static func glass(containing content: NSView) -> NSView {
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = cornerRadius
            glass.contentView = content
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        // 用遮罩裁出圆角，阴影才会跟随圆角
        let side = cornerRadius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        mask.resizingMode = .stretch
        effect.maskImage = mask
        content.frame = effect.bounds
        effect.addSubview(content)
        return effect
    }
}

private final class GlassPanel: NSPanel {
    var onCancel: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel() }
}

/// 把应用状态转换成面板内容，并负责计时。
private struct PanelRoot: View {
    let model: AppModel
    let onSettings: () -> Void
    let onResize: (CGSize) -> Void

    var body: some View {
        // 有会话在活动时每秒更新计时，否则只需要更新倒计时
        let isActive = model.live.sessions.contains { $0.phase != .idle }
        TimelineView(.periodic(from: .now, by: isActive ? 1 : 15)) { context in
            ScrollView(.vertical) {
                PanelView(
                    content: model.displayInput(now: max(context.date, Date())).panel(),
                    onRefresh: model.refresh, onSettings: onSettings)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { onResize($0) }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
