import AppKit
import SwiftUI
import TiquotaCore

/// 会话工作时，从光球向右飞出的细小光束，放在卡片文字的后面。输出越快，飞得越快。
/// 动画交给 Core Animation，不占用应用自己的 CPU。
struct PhaseStream: View {
    let phase: SessionPhase
    /// 最近的输出速率，单位为 token / 秒
    var outputPerSecond: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !reduceMotion {
            StreamLayer(phase: phase, speed: Self.speed(outputPerSecond)).accessibilityHidden(true)
        }
    }

    /// 流速的倍数，50 token/秒时为 1。
    /// 速率相差可达几十倍，按比例换算会慢得不动或快得看不清，所以压缩差距并限制范围。
    static func speed(_ outputPerSecond: Double?) -> Double {
        // 还没有速率时用偏慢的速度
        guard let outputPerSecond, outputPerSecond > 0 else { return 0.7 }
        return min(max(pow(outputPerSecond / 50, 0.55), 0.4), 2.4)
    }
}

private struct StreamLayer: NSViewRepresentable {
    let phase: SessionPhase
    let speed: Double

    func makeNSView(context: Context) -> StreamView { StreamView() }
    func updateNSView(_ view: StreamView, context: Context) { view.update(phase: phase, speed: speed) }
}

final class StreamView: NSView {
    /// 所有光束的容器。只改它的时间快慢，就能让全部光束一起变速，位置不会跳
    let flow = CALayer()
    /// 在光球处淡入，越往右越淡，不影响看清右侧的数字
    private let fade = CAGradientLayer()
    private var phase = SessionPhase.idle
    private var animatedWidth: CGFloat = 0

    /// 光束从光球中心附近出现，离开光球后完全显示
    private static let start: CGFloat = 24
    private static let visible: CGFloat = 58
    private static let key = "position.x"

    /// 每条光束的样子，所有卡片相同
    private struct Beam {
        let isLong: Bool
        /// 流速为 1 时，每秒移动的距离
        let velocity: CGFloat
        /// 纵向位置，0 到 1
        let y: CGFloat
        let opacity: Float
        let scale: CGFloat
        /// 起始位置，占整个行程的比例
        let offset: Double
    }

    /// 长的快而少，短的慢而多，有远近的层次。
    /// 用黄金分割依次取值，分布均匀又看不出规律；每条的周期都不同，不会同时重复
    private static let beams: [Beam] = (0..<34).map { index in
        func spread(_ ratio: Double) -> Double { (Double(index + 1) * ratio).truncatingRemainder(dividingBy: 1) }
        let isLong = index % 5 < 2
        return Beam(
            isLong: isLong, velocity: isLong ? 140 + 95 * spread(0.7549) : 80 + 75 * spread(0.7549),
            y: spread(0.618), opacity: 0.6 + 0.4 * Float(spread(0.4142)), scale: 0.75 + 0.35 * spread(0.3028),
            offset: spread(0.5698))
    }

    init() {
        super.init(frame: .zero)
        let root = CALayer()
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        for beam in Self.beams {
            let layer = CALayer()
            layer.anchorPoint = CGPoint(x: 1, y: 0.5)
            layer.opacity = beam.opacity
            layer.setAffineTransform(CGAffineTransform(scaleX: beam.scale, y: beam.scale))
            flow.addSublayer(layer)
        }
        flow.opacity = 0
        // 从很久以前就开始，打开面板时直接是铺开的样子，不用等它们慢慢飞出来。
        // 每张卡片错开，速率相同时图案也不一样
        flow.beginTime = CACurrentMediaTime()
        flow.timeOffset = .random(in: 1000...1100)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [0, 0, 1, 0.65, 0.2, 0].map { NSColor.black.withAlphaComponent($0).cgColor }
        root.addSublayer(flow)
        root.mask = fade
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flow.frame = bounds
        fade.frame = bounds
        fade.locations = [0, Self.start / bounds.width, Self.visible / bounds.width, 0.5, 0.78, 1].map { NSNumber(value: Double($0)) }
        for (layer, beam) in zip(flow.sublayers ?? [], Self.beams) {
            layer.position = CGPoint(x: Self.start, y: 7 + (bounds.height - 14) * beam.y)
        }
        CATransaction.commit()
        animate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 离开窗口后动画会停止，回来时重新添加
        guard window != nil else { return }
        stop()
        animate()
    }

    func update(phase: SessionPhase, speed: Double) {
        setSpeed(Float(speed))
        guard phase != self.phase else { return }
        self.phase = phase
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.5)
        if phase == .idle {
            // 淡出后停止动画，空闲时不占用资源
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated { if self?.phase == .idle { self?.stop() } }
            }
            flow.opacity = 0
        } else {
            for (layer, beam) in zip(flow.sublayers ?? [], Self.beams) {
                guard let image = Self.image(phase, isLong: beam.isLong) else { continue }
                layer.contents = image
                layer.bounds.size = CGSize(width: CGFloat(image.width) / Self.scale, height: CGFloat(image.height) / Self.scale)
            }
            flow.opacity = 1
        }
        CATransaction.commit()
        animate()
    }

    private func setSpeed(_ speed: Float) {
        guard speed != flow.speed else { return }
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 从当前位置接着走，只改变快慢
        flow.timeOffset = flow.convertTime(now, from: nil)
        flow.beginTime = now
        flow.speed = speed
        CATransaction.commit()
    }

    private func stop() {
        animatedWidth = 0
        flow.sublayers?.forEach { $0.removeAnimation(forKey: Self.key) }
    }

    private func animate() {
        guard phase != .idle, window != nil, bounds.width > 0, bounds.width != animatedWidth else { return }
        animatedWidth = bounds.width
        for (layer, beam) in zip(flow.sublayers ?? [], Self.beams) {
            let animation = CABasicAnimation(keyPath: Self.key)
            animation.fromValue = Self.start
            animation.toValue = bounds.width
            animation.duration = (bounds.width - Self.start) / beam.velocity
            // 位置只取决于 `flow` 的时间，重新添加后也会接着原来的位置
            animation.beginTime = 1
            animation.timeOffset = beam.offset * animation.duration
            animation.repeatCount = .infinity
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            layer.add(animation, forKey: Self.key)
        }
    }

    // MARK: - 图像

    private static let scale: CGFloat = 2
    private static var images: [String: CGImage] = [:]

    private static func image(_ phase: SessionPhase, isLong: Bool) -> CGImage? {
        let key = "\(phase) \(isLong)"
        if let cached = images[key] { return cached }
        let image = draw(NSColor(hex: phase.light), length: isLong ? 46 : 24, thickness: isLong ? 1.4 : 1.1)
        images[key] = image
        return image
    }

    /// 一条光束：右端是发亮的小圆点，向左拖出渐隐的尾巴。
    private static func draw(_ color: NSColor, length: CGFloat, thickness: CGFloat) -> CGImage? {
        let glow: CGFloat = 3
        let size = CGSize(width: length + glow, height: glow * 2)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let tail = CGGradient(
                colorsSpace: space, colors: [color.withAlphaComponent(0).cgColor, color.withAlphaComponent(0.62).cgColor] as CFArray,
                locations: [0, 1]),
              let halo = CGGradient(
                colorsSpace: space, colors: [
                    (color.blended(withFraction: 0.6, of: .white) ?? color).cgColor,
                    color.withAlphaComponent(0.5).cgColor, color.withAlphaComponent(0).cgColor,
                ] as CFArray, locations: [0, 0.32, 1]) else { return nil }
        context.scaleBy(x: scale, y: scale)
        let head = CGPoint(x: length, y: glow)
        context.saveGState()
        context.addPath(CGPath(
            roundedRect: CGRect(x: 0, y: glow - thickness / 2, width: length, height: thickness),
            cornerWidth: thickness / 2, cornerHeight: thickness / 2, transform: nil))
        context.clip()
        context.drawLinearGradient(tail, start: CGPoint(x: 0, y: glow), end: head, options: [])
        context.restoreGState()
        context.drawRadialGradient(halo, startCenter: head, startRadius: 0, endCenter: head, endRadius: glow, options: [])
        return context.makeImage()
    }
}
