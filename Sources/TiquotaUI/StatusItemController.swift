import AppKit
import Observation

/// 菜单栏项：图标、最紧张的额度和当前速率。
@MainActor
final class StatusItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: AppModel
    private let onClick: () -> Void
    private var shown: MenuBarContent?
    private var pending: Task<Void, Never>?
    private var lastUpdate = ContinuousClock.now - .seconds(1)
    private var resetTimer: Task<Void, Never>?
    private var countTimer: Task<Void, Never>?

    var button: NSStatusBarButton? { item.button }

    init(model: AppModel, onClick: @escaping () -> Void) {
        self.model = model
        self.onClick = onClick
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        item.button?.imagePosition = .imageLeading
        update()
    }

    @objc private func clicked() { onClick() }

    private func update() {
        lastUpdate = .now
        let input = withObservationTracking {
            model.displayInput(now: Date())
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleUpdate() }
        }
        scheduleReset(at: input.nextReset)
        let content = input.menuBar()
        countTimer?.cancel()
        countTimer = content.isCounting ? Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.scheduleUpdate()
        } : nil
        guard content != shown else { return }
        shown = content
        guard let button = item.button else { return }
        button.image = Self.icon(content.bars)
        button.attributedTitle = Self.title(content)
        button.setAccessibilityLabel(["Tiquota", content.percent.map { "额度已用 \($0)" }, content.rate]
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
            title.append(NSAttributedString(string: " " + percent, attributes: [.font: font]))
        }
        if let rate = content.rate {
            var attributes: [NSAttributedString.Key: Any] = [.font: font]
            // 过期的速率变灰
            if !content.isRateActive { attributes[.foregroundColor] = NSColor.secondaryLabelColor }
            title.append(NSAttributedString(string: "  " + rate, attributes: attributes))
        }
        return title
    }

    /// 两条横向进度，对应最紧张那一家的 5 小时和每周额度。
    static func icon(_ bars: [Double]) -> NSImage {
        let size = NSSize(width: 16, height: 12)
        let image = NSImage(size: size, flipped: true) { _ in
            for (index, value) in bars.prefix(2).enumerated() {
                let track = NSRect(x: 0.5, y: index == 0 ? 1 : 7.5, width: 15, height: 3.5)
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
