import AppKit
import SwiftUI
import TiquotaCore

enum SettingsTab: CaseIterable {
    case general, providers, alerts, data

    var title: String {
        switch self {
        case .general: "通用"
        case .providers: "工具"
        case .alerts: "提醒"
        case .data: "数据"
        }
    }
}

@MainActor @Observable
final class SettingsState {
    var tab: SettingsTab
    init(tab: SettingsTab = .general) { self.tab = tab }
}

/// 设置窗口。高度随页面内容变化，只在打开时创建内容，关闭后释放。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private static let tabItem = NSToolbarItem.Identifier("tab")

    private let model: AppModel
    private let notifier: SystemNotifier
    private var window: NSWindow?
    private var state: SettingsState?
    /// 最近一次量到的内容高度，换到其他屏幕时重新计算窗口大小
    private var contentHeight: CGFloat = 0

    init(model: AppModel, notifier: SystemNotifier) {
        self.model = model
        self.notifier = notifier
        super.init()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateSize() }
        }
    }

    /// - Parameter tab: 不指定时保持当前页面
    func show(_ tab: SettingsTab? = nil) {
        if let state {
            if let tab { state.tab = tab }
        } else {
            let state = SettingsState(tab: tab ?? .general)
            self.state = state
            window = makeWindow(state)
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(_ state: SettingsState) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsView.width, height: 400),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Tiquota 设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.delegate = self
        let toolbar = NSToolbar(identifier: "settings")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.tabItem]
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        let hosting = NSHostingView(rootView: SettingsView(
            model: model, notifier: notifier, state: state, onHeight: { [weak self] in
                self?.contentHeight = $0
                self?.updateSize()
            })
            .environment(\.animatesEntrance, true))
        hosting.sizingOptions = []
        window.contentView = hosting
        // 先量好高度，打开时就是正确的大小
        let page = NSHostingView(rootView: SettingsPage(model: model, notifier: notifier, tab: state.tab))
        contentHeight = page.fittingSize.height
        window.setFrame(targetFrame(of: window), display: false)
        window.center()
        return window
    }

    /// 顶边不动，屏幕放不下时限制高度，内容改为滚动。
    private func targetFrame(of window: NSWindow) -> NSRect {
        let titlebar = window.frame.height - window.contentLayoutRect.height
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let height = min(contentHeight + titlebar, visible.height)
        var frame = window.frame
        frame.origin.y = max(frame.maxY - height, visible.minY)
        frame.size.height = height
        return frame
    }

    private func updateSize() {
        guard let window, contentHeight > 0 else { return }
        let target = targetFrame(of: window)
        // 只在高度变化时调整，拖动窗口经过屏幕边缘时不改变位置
        guard target.height != window.frame.height else { return }
        guard window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return window.setFrame(target, display: true)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(target, display: true)
        }
    }

    func windowDidChangeScreen(_ notification: Notification) { updateSize() }

    func windowWillClose(_ notification: Notification) {
        window?.toolbar = nil
        window?.contentView = nil
        window = nil
        state = nil
    }

    // MARK: - 工具栏

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.tabItem] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.tabItem] }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let state else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        let view = FirstMouseHostingView(rootView: TabSwitcher(state: state))
        view.sizingOptions = [.intrinsicContentSize]
        item.view = view
        item.isBordered = false
        return item
    }
}

private struct TabSwitcher: View {
    @Bindable var state: SettingsState

    var body: some View {
        SegmentedPills(options: SettingsTab.allCases, title: \.title, selection: $state.tab)
            .padding(.horizontal, 4).environment(\.colorScheme, .dark)
    }
}
