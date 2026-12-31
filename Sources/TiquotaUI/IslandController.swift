import AppKit
import SwiftUI
import TiquotaCore

/// 灵动岛的状态。由控制器修改，界面只读取。
@MainActor @Observable
final class IslandState {
    let board = BoardState()
    var isExpanded = false
    /// 正在显示的额度提醒
    fileprivate(set) var alert: AlertContent?
    fileprivate(set) var geometry: NotchGeometry?
    /// 展开后内容的高度
    fileprivate(set) var boardHeight: CGFloat = 0
}

/// 刘海位置的常驻窗口：平时与刘海同高，展开后变成面板。没有刘海的屏幕上不显示。
@MainActor
final class IslandController {
    /// 窗口大小随动画结束再收紧，期间保持能容纳前后两种大小
    static let animationDuration = 0.36
    private static let hoverDelay = 0.16
    private static let leaveDelay = 0.35
    private static let alertDuration = 6.0

    let state = IslandState()
    private let model: AppModel
    private let onSettings: () -> Void
    private let onDetails: (ProviderID?) -> Void
    private var panel: IslandPanel?
    private var tracker: PointerTrackingView?
    private var targetArea = IslandArea(size: .zero)
    private var settleTask: Task<Void, Never>?
    private var pointerTask: Task<Void, Never>?
    private var clickMonitors: [Any] = []
    /// 设置里点“试一下”时显示的示例
    private var testAlert: AlertContent?
    private var alertTask: Task<Void, Never>?
    /// 锁屏和息屏分别记录，两者都结束后才算能看到屏幕
    private var isLocked = false
    private var isScreenAsleep = false
    /// 菜单栏图标所在的窗口。点击图标由图标自己处理
    var statusItemWindow: () -> NSWindow? = { nil }
    /// 灵动岛出现或消失时调用，例如接上外接屏后合盖
    var onVisibilityChange: () -> Void = {}

    var isVisible: Bool { state.geometry != nil }
    /// 灵动岛所在的屏幕
    var screen: NSScreen? { NSScreen.screens.first { $0.frame == state.geometry?.screen } }

    init(model: AppModel, onSettings: @escaping () -> Void, onDetails: @escaping (ProviderID?) -> Void) {
        self.model = model
        self.onDetails = onDetails
        self.onSettings = onSettings
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateScreen() }
        }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidSleepNotification) { $0.isScreenAsleep = true }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.screensDidWakeNotification) { $0.isScreenAsleep = false }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.isLocked = true }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.isLocked = false }
        updateScreen()
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name, _ update: @escaping @MainActor (IslandController) -> Void
    ) {
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                update(self)
                if self.isAway { self.dismissAlert(shown: false) } else { self.showNextAlert() }
            }
        }
    }

    // MARK: - 额度提醒

    private var isAway: Bool { isLocked || isScreenAsleep }

    /// 额度或设置变化后调用。
    func alertsChanged() {
        if let alert = state.alert, !model.allowsAlert(of: alert.provider, .island) { dismissAlert(shown: false) }
        // 面板展开时点的“试一下”还没有显示
        if let alert = testAlert, !model.allowsAlert(of: alert.provider, .island) { testAlert = nil }
        showNextAlert()
    }

    /// 立即显示一条示例，替换正在显示的提醒。
    func showTest(_ alert: AlertContent) {
        dismissAlert(shown: false)
        testAlert = alert
        showNextAlert()
    }

    /// 锁屏、息屏、没有刘海或面板已展开时先不显示，条件满足后会再次调用。
    private func showNextAlert() {
        guard isVisible, !isAway, !state.isExpanded, state.alert == nil,
              let alert = testAlert ?? model.nextAlert(.island) else { return }
        pointerTask?.cancel()
        state.alert = alert
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: "\(alert.title)，\(alert.detail)", .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
        alertTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.alertDuration))
            // 鼠标停在上面时不收起
            while !Task.isCancelled, self?.isPointerInside == true { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, let self else { return }
            dismissAlert(shown: true)
            scheduleNextAlert()
        }
    }

    /// 等收起的动画结束，再显示下一条。
    private func scheduleNextAlert() {
        alertTask?.cancel()
        alertTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.animationDuration + 0.3))
            guard !Task.isCancelled else { return }
            self?.showNextAlert()
        }
    }

    /// - Parameter shown: 没有看完就锁屏或屏幕变化时为 false，之后会再次提醒
    private func dismissAlert(shown: Bool) {
        alertTask?.cancel()
        guard let alert = state.alert else { return }
        state.alert = nil
        if alert == testAlert { testAlert = nil } else { model.finishAlert(.island, shown: shown) }
    }

    /// 点击提醒，查看对应工具的用量。
    private func openAlert() {
        guard let alert = state.alert else { return }
        expand(page: .usage(alert.provider))
    }

    // MARK: - 屏幕

    private func updateScreen() {
        let geometry = NSScreen.screens.lazy.compactMap { NotchGeometry($0) }.first
        guard geometry != state.geometry else { return }
        dismissAlert(shown: false)
        close()
        state.geometry = geometry
        if geometry == nil {
            settleTask?.cancel()
            panel?.orderOut(nil)
            panel?.contentView = nil
            panel = nil
            tracker = nil
        } else {
            if panel == nil { panel = makePanel() }
            // 内容大小可能没有变化，界面不会再通知，所以这里直接算出来
            targetArea = IslandArea(size: .zero)
            let hasWings = model.displayInput(now: Date()).wings() != nil
            resize(to: state.targetArea(hasWings: hasWings, isLeftOnly: !model.settings.usesBothWings), animated: false)
            panel?.orderFrontRegardless()
        }
        onVisibilityChange()
        showNextAlert()
    }

    private func makePanel() -> IslandPanel {
        let panel = IslandPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // 要盖住菜单栏
        panel.level = NSWindow.Level(NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // 动画全部由界面负责，窗口自己不做过渡
        panel.animationBehavior = .none
        panel.allowsToolTipsWhenApplicationIsInactive = true
        panel.appearance = NSAppearance(named: .darkAqua)
        let hosting = FirstMouseHostingView(rootView: IslandRoot(
            model: model, state: state,
            onExpand: { [weak self] in self?.state.alert == nil ? self?.expand() : self?.openAlert() }, onClose: { [weak self] in self?.close() },
            onSettings: { [weak self] in
                self?.close()
                self?.onSettings()
            }, onDetails: { [weak self] in
                self?.close()
                self?.onDetails($0)
            }, onResize: { [weak self] in self?.resize(to: $0, animated: true) },
            onBoardHeight: { [weak self] in self?.boardHeightChanged($0) },
            onPin: { [weak self] in self?.pinChanged($0) }))
        hosting.sizingOptions = []
        let tracker = PointerTrackingView()
        tracker.onChange = { [weak self] in self?.pointerMoved(isInside: $0) }
        tracker.content = hosting
        panel.contentView = tracker
        self.tracker = tracker
        return panel
    }

    // MARK: - 展开和收起

    func toggle() { state.isExpanded ? close() : expand() }

    /// - Parameter page: 指定要显示的页面，不指定时按有没有会话决定
    func expand(page: BoardPage? = nil) {
        guard let geometry = state.geometry else { return }
        guard !state.isExpanded else {
            if let page { state.board.page = page }
            return
        }
        pointerTask?.cancel()
        dismissAlert(shown: true)
        model.boardOpened()
        hasPointerEntered = isPointerInside
        if let page { state.board.page = page } else if !state.board.isPinned { state.board.reset(hasSessions: model.hasSessions) }
        // 先量好高度再展开，动画才能一次到位
        let view = NSHostingView(rootView: LiveBoardView(model: model, state: state.board))
        state.boardHeight = min(view.fittingSize.height, geometry.maximumHeight)
        state.isExpanded = true
        // 全局监听收不到本应用窗口的点击，例如设置窗口，要另外监听
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        clickMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
                Task { @MainActor in self?.clickedOutside() }
            },
            NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
                MainActor.assumeIsolated {
                    if let self, let window = event.window, window !== self.panel, window !== self.statusItemWindow() {
                        self.clickedOutside()
                    }
                }
                return event
            },
        ].compactMap { $0 }
    }

    private func clickedOutside() {
        guard !state.board.isPinned, !isPointerInside else { return }
        collapse()
    }

    /// 取消固定时鼠标可能早已移开，不会再有移出的通知。
    private func pinChanged(_ isPinned: Bool) {
        if !isPinned, state.isExpanded, !isPointerInside { pointerMoved(isInside: false) }
    }

    /// 用户主动收起，同时取消固定。
    func close() {
        state.board.isPinned = false
        collapse()
    }

    private func collapse() {
        pointerTask?.cancel()
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors = []
        guard state.isExpanded else { return }
        state.isExpanded = false
        // 展开期间的提醒，等收起的动画结束后再显示
        scheduleNextAlert()
    }

    private func boardHeightChanged(_ height: CGFloat) {
        guard let geometry = state.geometry, state.isExpanded else { return }
        state.boardHeight = min(height, geometry.maximumHeight)
    }

    /// 变大时先放大窗口再播放动画，变小时等动画结束再收紧，这样内容不会被裁掉，多余的区域也不会挡住点击。
    private func resize(to area: IslandArea, animated: Bool) {
        guard let geometry = state.geometry, let panel, area != targetArea else { return }
        targetArea = area
        let target = geometry.frame(for: area)
        settleTask?.cancel()
        guard animated else { return setFrame(target) }
        setFrame(panel.frame.union(target))
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.animationDuration + 0.15))
            guard !Task.isCancelled, let self else { return }
            setFrame(target)
            // 窗口变小后鼠标可能已经在外面，这时不会再收到移出的通知
            guard self.state.isExpanded, self.hasPointerEntered else { return }
            self.pointerMoved(isInside: self.isPointerInside)
        }
    }

    /// 窗口不一定以刘海为中心，内容的位置要同时调整，才能在屏幕上保持不动。
    private func setFrame(_ frame: NSRect) {
        guard let geometry = state.geometry else { return }
        tracker?.contentCenter = geometry.notch.midX - frame.minX
        panel?.setFrame(frame, display: true)
    }

    // MARK: - 鼠标

    /// 展开后鼠标是否进来过。从菜单栏图标打开时鼠标在外面，不能立即收起
    private var hasPointerEntered = false

    private var isPointerInside: Bool {
        guard let geometry = state.geometry else { return false }
        return geometry.contains(NSEvent.mouseLocation, area: targetArea)
    }

    private func pointerMoved(isInside: Bool) {
        pointerTask?.cancel()
        if isInside { hasPointerEntered = true }
        if isInside, !state.isExpanded {
            // 显示提醒时点击才展开，避免鼠标经过就看不到提醒
            guard model.settings.expandsOnHover, state.alert == nil else { return }
            schedule(after: Self.hoverDelay) { $0.isPointerInside && $0.state.alert == nil ? $0.expand() : () }
        } else if !isInside, state.isExpanded {
            schedule(after: Self.leaveDelay) { controller in
                guard !controller.state.board.isPinned, !controller.isPointerInside else { return }
                controller.collapse()
            }
        }
    }

    private func schedule(after delay: Double, _ action: @escaping @MainActor (IslandController) -> Void) {
        pointerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }
}

extension IslandState {
    func targetArea(hasWings: Bool, isLeftOnly: Bool) -> IslandArea {
        guard let geometry else { return IslandArea(size: .zero) }
        if !isExpanded, alert != nil {
            return IslandArea(size: CGSize(
                width: max(AlertBanner.width, geometry.notch.width), height: geometry.notch.height + AlertBanner.height))
        }
        return isExpanded
            ? IslandArea(size: CGSize(width: NotchGeometry.expandedWidth, height: boardHeight))
            : geometry.collapsedArea(hasWings: hasWings, isLeftOnly: isLeftOnly)
    }
}

private final class IslandPanel: NSPanel {
    // 不抢走正在输入的窗口的焦点
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // 系统默认会把窗口移到菜单栏下方
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// 窗口不在前台时，第一次点击也能直接操作按钮。
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 放在工具栏里时固定大小。否则里面播放动画时，系统每一帧都会重排整个工具栏，切换页面会卡顿。
    func fixSize() {
        let size = fittingSize
        sizingOptions = []
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size.width), heightAnchor.constraint(equalToConstant: size.height),
        ])
    }
}

private final class PointerTrackingView: NSView {
    var onChange: (Bool) -> Void = { _ in }
    /// 宽度固定，以刘海为中心摆放，不随窗口宽度变化
    var content: NSView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let content { addSubview(content) }
            placeContent()
        }
    }
    /// 刘海中心在窗口里的横坐标
    var contentCenter: CGFloat = 0 { didSet { placeContent() } }

    override func resizeSubviews(withOldSize oldSize: NSSize) { placeContent() }

    private func placeContent() {
        let width = NotchGeometry.expandedWidth
        content?.frame = NSRect(x: contentCenter - width / 2, y: 0, width: width, height: bounds.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onChange(true) }
    override func mouseExited(with event: NSEvent) { onChange(false) }
}

// MARK: - 界面

private struct IslandRoot: View {
    let model: AppModel
    let state: IslandState
    let onExpand: () -> Void
    let onClose: () -> Void
    let onSettings: () -> Void
    let onDetails: (ProviderID?) -> Void
    let onResize: (IslandArea) -> Void
    let onBoardHeight: (CGFloat) -> Void
    let onPin: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let input = model.displayInput(now: Date())
        let wings = input.wings()
        let isCounting = state.isExpanded
            ? model.live.sessions.contains { $0.phase != .idle } : wings?.isCounting == true && state.alert == nil
        // 需要计时的时候才每秒更新。只剩刘海时没有内容会随时间变化，等数据更新即可
        let interval: Double = isCounting ? 1 : state.isExpanded || wings != nil ? 15 : 3600
        TimelineView(.periodic(from: .now, by: interval)) { context in
            island(model.displayInput(now: max(context.date, Date())))
        }
        .pinnedToTop()
    }

    private func island(_ input: DisplayInput) -> some View {
        let wings = input.wings()
        let isLeftOnly = !input.settings.usesBothWings
        let area = state.targetArea(hasWings: wings != nil, isLeftOnly: isLeftOnly), size = area.size
        let radius = state.isExpanded ? NotchGeometry.expandedRadius
            : state.alert != nil ? AlertBanner.radius : NotchGeometry.collapsedRadius
        let shape = UnevenRoundedRectangle(
            bottomLeadingRadius: radius, bottomTrailingRadius: radius, style: .continuous)
        return ZStack(alignment: .top) {
            if state.isExpanded {
                ScrollView(.vertical) {
                    LiveBoardView(
                        model: model, state: state.board, now: input.now, onSettings: onSettings, onDetails: onDetails,
                        onClose: onClose)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onBoardHeight($0) }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: NotchGeometry.expandedWidth, height: size.height)
                // 收起时先淡出面板，再淡入两侧的文字，避免叠在一起
                .transition(reduceMotion ? .identity : .asymmetric(
                    insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.14))))
            } else if let alert = state.alert, let notch = state.geometry?.notch {
                AlertBanner(content: alert).padding(.top, notch.height)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.14))))
            } else if let wings, let notch = state.geometry?.notch {
                WingsView(content: wings, notchWidth: notch.width, isLeftOnly: isLeftOnly)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .opacity.animation(.easeIn(duration: 0.16).delay(0.16)),
                        removal: .opacity.animation(.easeOut(duration: 0.08))))
            }
        }
        .environment(\.animatesEntrance, true)
        .frame(width: size.width, height: size.height, alignment: .top)
        .background(BoardBackground(shape: shape, isExpanded: state.isExpanded || state.alert != nil))
        .clipShape(shape)
        .contentShape(shape)
        .onTapGesture { if !state.isExpanded { onExpand() } }
        .offset(x: area.offset)
        .animation(reduceMotion ? nil : .smooth(duration: IslandController.animationDuration), value: area)
        .onChange(of: area, initial: true) { onResize(area) }
        .onChange(of: state.board.isPinned) { onPin(state.board.isPinned) }
    }
}

extension View {
    /// 始终贴着窗口顶边，内容比窗口高时也一样。
    ///
    /// 切换页面时内容先变高，窗口随后才放大。最小尺寸必须写成 0：
    /// 不写时外框会跟着内容一起变大，然后被居中摆放，整个面板就会往下掉一截再弹回来。
    func pinnedToTop() -> some View {
        frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
    }
}

/// 收起时刘海左侧或两侧的内容。
struct WingsView: View {
    let content: WingContent
    let notchWidth: CGFloat
    var isLeftOnly = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                symbol.opacity(isQuotaSymbol && content.isStale ? 0.6 : 1)
                Text(isLeftOnly ? content.single : content.left).foregroundStyle(content.isLeftCritical ? PanelContent.Level.criticalText : .white)
                    // 再淡的话，红色的警示文字会看不清
                    .opacity(content.isStale ? 0.75 : 1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 10).padding(.trailing, 2)
            .frame(width: isLeftOnly ? NotchGeometry.singleWingWidth : NotchGeometry.wingWidth)
            Color.clear.frame(width: notchWidth)
            if !isLeftOnly {
                Text(content.right).foregroundStyle(content.isRightCritical ? PanelContent.Level.criticalText : .white)
                    // 右侧只有在显示重置倒计时的时候才属于额度，速率不受影响
                    .opacity(content.isRightCritical && content.isStale ? 0.75 : 1)
                    .padding(.leading, 4).padding(.trailing, 11)
                    .frame(width: NotchGeometry.wingWidth, alignment: .trailing)
            }
        }
        .font(.system(size: 12, weight: .medium)).monospacedDigit()
        .lineLimit(1).minimumScaleFactor(0.75)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Tiquota，\(content.left)，\(content.right)" + (content.isStale ? "，额度数据已过时" : ""))
        .accessibilityAddTraits(.isButton)
    }

    private var isQuotaSymbol: Bool { if case .quota = content.symbol { true } else { false } }

    @ViewBuilder private var symbol: some View {
        switch content.symbol {
        case .phase(let phase): PhaseOrb(phase: phase, size: 18)
        case .quota(let value):
            QuotaRing(remaining: value * 100, level: .critical).frame(width: 13, height: 13)
        }
    }
}
