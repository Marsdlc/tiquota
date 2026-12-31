import AppKit
import Observation

/// 菜单栏项。有灵动岛时只显示图标，否则加上最紧张的剩余额度和当前速率。
@MainActor
final class StatusItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: AppModel
    private let onClick: () -> Void
    private var shown: (content: MenuBarContent, isIconOnly: Bool)?
    private var pending: Task<Void, Never>?
    private var lastUpdate = ContinuousClock.now - .seconds(1)
    private var resetTimer: Task<Void, Never>?
    private var countTimer: Task<Void, Never>?

    var button: NSStatusBarButton? { item.button }
    var isIconOnly = false { didSet { if isIconOnly != oldValue { update() } } }

    init(model: AppModel, onClick: @escaping () -> Void) {
        self.model = model
        self.onClick = onClick
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        update()
    }

    @objc private func clicked() { onClick() }

    /// 在图标下方打开菜单，关闭后返回。位置由系统决定：自己指定时会贴到屏幕上沿，
    /// 第一项被卷起来，鼠标移进去后整个菜单再往下跳。
    func show(_ menu: NSMenu) {
        item.menu = menu
        item.button?.performClick(nil)
        // 一直设置着的话，左键也会打开菜单
        item.menu = nil
    }

    private func update() {
        lastUpdate = .now
        let input = withObservationTracking {
            model.displayInput(now: Date())
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleUpdate() }
        }
        scheduleReset(at: input.nextReset)
        var content = input.menuBar()
        if isIconOnly { (content.rate, content.isCounting) = (nil, false) }
        countTimer?.cancel()
        countTimer = content.isCounting ? Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.scheduleUpdate()
        } : nil
        guard content != shown?.content || isIconOnly != shown?.isIconOnly else { return }
        shown = (content, isIconOnly)
        guard let button = item.button else { return }
        button.image = Self.icon(content.bars, isDormant: content.isDormant)
        button.attributedTitle = isIconOnly ? NSAttributedString() : Self.title(content)
        button.imagePosition = isIconOnly ? .imageOnly : .imageLeading
        // 只有图标时也能看出数据是否可靠。休眠时 zzz 已经说明不是最新的，再变淡就看不清了
        button.appearsDisabled = isIconOnly && content.isStale && !content.isDormant
        button.toolTip = content.isDormant ? "长时间没有会话，已暂停自动刷新额度" : nil
        button.setAccessibilityLabel([
            "Tiquota", content.percent.map { "额度剩余 \($0)" + (content.isStale ? "，数据已过时" : "") }, content.rate,
            content.isDormant ? "休眠中" : nil,
        ]
            .compactMap { $0 }.joined(separator: "，"))
    }

    /// 每秒最多更新一次，避免数字闪烁。距离上次更新已超过一秒时立即更新。
    private func scheduleUpdate() {
        guard pending == nil else { return }
        let next = lastUpdate + .seconds(1)
        if next <= .now { return update() }
        pending = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            self?.pending = nil
            self?.update()
        }
    }

    /// 额度重置后原来的百分比失效，到时重新计算。
    private func scheduleReset(at time: Date?) {
        resetTimer?.cancel()
        resetTimer = time.map { time in
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(time.timeIntervalSinceNow, 0) + 0.5))
                guard !Task.isCancelled else { return }
                self?.scheduleUpdate()
            }
        }
    }

    static func title(_ content: MenuBarContent) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let title = NSMutableAttributedString()
        if let percent = content.percent {
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            if content.isStale { attributes[.foregroundColor] = NSColor.secondaryLabelColor }
            title.append(NSAttributedString(string: " " + percent, attributes: attributes))
        }
        if let rate = content.rate {
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            // 过期的速率变灰
            if !content.isRateActive { attributes[.foregroundColor] = NSColor.secondaryLabelColor }
            title.append(NSAttributedString(string: "  " + rate, attributes: attributes))
        }
        return title
    }

    /// 两条横向进度，对应最紧张那一家 5 小时和每周的剩余额度。休眠时右上角加上小小的 zzz，不遮住进度。
    static func icon(_ bars: [Double], isDormant: Bool = false) -> NSImage {
        let size = isDormant ? NSSize(width: 19, height: 19) : NSSize(width: 16, height: 12)
        // 加高后进度仍在原来的位置
        let top = (size.height - 12) / 2
        let image = NSImage(size: size, flipped: true) { _ in
            if isDormant {
                NSColor.black.setStroke()
                for (x, y, side) in [(9.6, 1.6, 1.9), (12.6, 1.1, 2.2), (16.0, 0.5, 2.5)] {
                    let letter = NSBezierPath()
                    letter.move(to: NSPoint(x: x, y: y))
                    letter.line(to: NSPoint(x: x + side, y: y))
                    letter.line(to: NSPoint(x: x, y: y + side))
                    letter.line(to: NSPoint(x: x + side, y: y + side))
                    letter.lineWidth = 0.8
                    letter.lineCapStyle = .round
                    letter.lineJoinStyle = .round
                    letter.stroke()
                }
            }
            for (index, value) in bars.prefix(2).enumerated() {
                let track = NSRect(x: 0.5, y: top + (index == 0 ? 1 : 7.5), width: 15, height: 3.5)
                NSColor.black.withAlphaComponent(0.3).setFill()
                NSBezierPath(roundedRect: track, xRadius: 1.75, yRadius: 1.75).fill()
                guard value > 0 else { continue }
                var fill = track
                fill.size.width = max(3.5, track.width * min(value, 1))
                NSColor.black.setFill()
                NSBezierPath(roundedRect: fill, xRadius: 1.75, yRadius: 1.75).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
