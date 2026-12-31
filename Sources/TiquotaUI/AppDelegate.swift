import AppKit
import SwiftUI
import TiquotaCore

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model: AppModel
    private var statusItem: StatusItemController?
    private var panel: PanelController?
    private var island: IslandController?
    private let notifier = SystemNotifier()
    private var isNotifying = false
    private lazy var details = DetailWindowController(model: model)
    private lazy var settings = SettingsWindowController(model: model, notifier: notifier)

    public override init() {
        // 直接运行编译出的程序时没有标识，不读取正式版的设置
        if Bundle.main.bundleIdentifier != nil { AppSettings.migrate(to: .standard) }
        model = AppModel()
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 只保留一个实例，否则菜单栏会出现两个图标
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0 != .current }) {
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.mainMenu()
        let showDetails: (ProviderID?) -> Void = { [weak self] in self?.details.show(.details, provider: $0) }
        panel = PanelController(model: model, onSettings: { [weak self] in self?.showSettings() }, onDetails: showDetails)
        statusItem = StatusItemController(model: model, onClick: { [weak self] in self?.statusItemClicked() })
        island = IslandController(model: model, onSettings: { [weak self] in self?.showSettings() }, onDetails: showDetails)
        island?.onVisibilityChange = { [weak self] in self?.updateStatusItem() }
        notifier.onOpen = { [weak self] in self?.showUsage(of: $0) }
        notifier.start()
        model.onAlertsChanged = { [weak self] in self?.alertsChanged() }
        model.onTestAlert = { [weak self] in self?.showTestAlert() }
        island?.statusItemWindow = { [weak self] in self?.statusItem?.button?.window }
        updateStatusItem()
        panel?.onClose = { [weak self] in self?.statusItem?.button?.highlight(false) }
        model.updates.didLaunch()
        Task {
            #if DEBUG
            if let path = ProcessInfo.processInfo.environment["TIQUOTA_BACKDROP"] { showBackdrop(path) }
            model.dormancyOverride = ProcessInfo.processInfo.environment["TIQUOTA_DORMANCY_SECONDS"].flatMap(Int.init).map { .seconds($0) }
            #endif
            await model.start()
            #if DEBUG
            // 开发时自动打开面板并固定，方便截图核对：panel 为菜单栏面板，其他值为灵动岛
            switch ProcessInfo.processInfo.environment["TIQUOTA_OPEN_PANEL"] {
            case nil: break
            case "details": details.show(.details)
            case "details-model", "details-session":
                details.show(.details)
                details.select(ProcessInfo.processInfo.environment["TIQUOTA_OPEN_PANEL"] == "details-model" ? .model : .session)
            case "prices": details.show(.prices)
            case "alert": showTestAlert()
            case "menu": showMenu()
            case "update":
                await model.updates.check()
                if let release = model.updates.available { await model.updates.install(release) }
            case let page? where page.hasPrefix("settings"):
                // 例如 settings,data,alerts，依次切换页面
                showSettings()
                for name in page.split(separator: ",").dropFirst() {
                    try? await Task.sleep(for: .seconds(2))
                    showSettings(SettingsTab.allCases.first { "\($0)" == name })
                }
            case "panel": if let button = statusItem?.button { panel?.open(below: button) }
            case let page?:
                island?.state.board.isPinned = true
                island?.expand()
                // 用逗号分隔多个页面时依次切换，用来检查动画。“close”表示收起，“open”表示重新展开
                for (index, name) in page.split(separator: ",").enumerated() {
                    if index > 0 { try? await Task.sleep(for: .seconds(2)) }
                    FileHandle.standardError.write(Data("TIQUOTA_PAGE \(index) \(name)\n".utf8))
                    switch name {
                    case "close": island?.close()
                    case "open": island?.expand()
                    case "sessions": island?.state.board.page = .sessions
                    default: island?.state.board.page = .usage(model.providers.first { $0.id.rawValue == name }?.id)
                    }
                }
            }
            #endif
        }
    }

    public func applicationWillTerminate(_ notification: Notification) { model.updates.confirmLaunch() }

    #if DEBUG
    private var backdrop: NSWindow?

    /// 开发时在灵动岛后面垫一张图，核对液态玻璃效果时就不会截到其他窗口。
    private func showBackdrop(_ path: String) {
        guard let screen = NSScreen.screens.first, let image = NSImage(contentsOfFile: path) else { return }
        let frame = NSRect(x: screen.frame.midX - 360, y: screen.frame.maxY - 720, width: 720, height: 720)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let view = NSImageView(image: image)
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        window.level = NSWindow.Level(NSWindow.Level.mainMenu.rawValue + 2)
        window.isReleasedWhenClosed = false
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        backdrop = window
    }
    #endif

    /// 应用已在运行时再次双击，直接打开设置。
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings()
        return false
    }

    private func updateStatusItem() {
        statusItem?.isIconOnly = island?.isVisible == true
        model.hasIsland = island?.isVisible == true
    }

    private func alertsChanged() {
        island?.alertsChanged()
        guard model.settings.alertsInSystem, !isNotifying else { return }
        isNotifying = true
        Task {
            defer { isNotifying = false }
            // 先查权限再取提醒：等待期间额度或设置可能变化，取出后必须立即发送
            guard await notifier.permission() == .allowed else { return }
            // 系统没有接受时不算提醒过，下次额度更新或获得权限后再发
            while let alert = model.nextAlert(.system) {
                let sent = await notifier.send(alert)
                model.finishAlert(.system, shown: sent)
                if !sent { break }
            }
        }
    }

    private func showTestAlert() {
        guard let alert = model.sampleAlert else { return }
        if model.settings.alertsInIsland { island?.showTest(alert) }
        if model.settings.alertsInSystem { Task { _ = await notifier.send(alert) } }
    }

    /// 点击系统通知后，显示对应工具的用量。
    private func showUsage(of provider: ProviderID) {
        if let island, island.isVisible { return island.expand(page: .usage(provider)) }
        guard let button = statusItem?.button, let panel else { return }
        panel.close()
        panel.open(below: button, page: .usage(provider))
    }

    private func statusItemClicked() {
        guard let button = statusItem?.button, let panel else { return }
        // 图标和刘海在同一块屏幕上时，直接展开灵动岛
        if NSApp.currentEvent?.type != .rightMouseDown, let island, let screen = island.screen,
           button.window?.screen == screen {
            panel.close()
            return island.toggle()
        }
        let wasOpen = panel.isOpen
        panel.close()
        if NSApp.currentEvent?.type == .rightMouseDown { return showMenu() }
        if wasOpen { return }
        panel.open(below: button)
        // 系统会在点击结束时取消高亮，稍后再设置
        DispatchQueue.main.async { button.highlight(panel.isOpen) }
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "立即更新", action: #selector(refresh), keyEquivalent: "").target = self
        menu.addItem(withTitle: "用量明细…", action: #selector(openDetails), keyEquivalent: "").target = self
        menu.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: "").target = self
        if let release = model.updates.available {
            let item = menu.addItem(withTitle: "更新到 \(release.version)", action: #selector(installUpdate), keyEquivalent: "")
            item.target = self
            item.representedObject = release
        } else if model.updates.current != nil {
            menu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 Tiquota", action: #selector(NSApplication.terminate), keyEquivalent: "")
        statusItem?.show(menu)
    }

    @objc private func refresh() { model.refresh() }
    @objc private func openSettings() { showSettings() }
    /// 检查和安装的进度、结果都显示在设置里
    @objc private func checkForUpdates() {
        showSettings(.general)
        Task { await model.updates.check() }
    }
    @objc private func installUpdate(_ item: NSMenuItem) {
        guard let release = item.representedObject as? AppRelease else { return }
        showSettings(.general)
        Task { await model.updates.install(release) }
    }
    @objc private func openDetails() { details.show(.details) }

    private func showSettings(_ tab: SettingsTab? = nil) { settings.show(tab) }

    /// 没有菜单栏菜单的应用也需要它，否则设置窗口里 ⌘W、⌘C、⌘V 不起作用。
    private static func mainMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let submenu = NSMenu(title: title)
            for (title, action, key) in items { submenu.addItem(withTitle: title, action: action, keyEquivalent: key) }
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
        }
        add("Tiquota", [("退出 Tiquota", #selector(NSApplication.terminate), "q")])
        add("编辑", [
            ("剪切", #selector(NSText.cut), "x"), ("拷贝", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste), "v"), ("全选", #selector(NSText.selectAll), "a"),
        ])
        add("窗口", [("关闭", #selector(NSWindow.performClose), "w")])
        return menu
    }
}
