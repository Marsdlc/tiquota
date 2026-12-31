import AppKit
import SwiftUI
import TiquotaCore

/// 会话状态的小光球。动画交给 Core Animation，不占用应用自己的 CPU。
struct PhaseOrb: View {
    let phase: SessionPhase
    var size: CGFloat = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        OrbLayer(phase: phase, isAnimated: phase != .idle && !reduceMotion)
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay { gloss }
            .accessibilityHidden(true)
    }

    /// 顶部的高光和一圈反光，让光球像玻璃做的
    private var gloss: some View {
        ZStack {
            Ellipse().fill(LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.6, height: size * 0.28).offset(y: -size * 0.3).blur(radius: size * 0.03)
            Circle().strokeBorder(EdgeHighlight.gradient, lineWidth: 0.8)
        }
    }
}

private struct OrbLayer: NSViewRepresentable {
    let phase: SessionPhase
    let isAnimated: Bool

    func makeNSView(context: Context) -> OrbView { OrbView() }
    func updateNSView(_ view: OrbView, context: Context) { view.update(phase: phase, isAnimated: isAnimated) }
}

private final class OrbView: NSView {
    private let base = CAGradientLayer()
    private let wave = CAGradientLayer()
    /// 第二道光，与第一道反向流动
    private let ripple = CAGradientLayer()
    private var phase: SessionPhase?
    private var isAnimated = false

    init() {
        super.init(frame: .zero)
        let root = CALayer()
        layer = root
        wantsLayer = true
        for layer in [base, ripple, wave] {
            layer.type = .radial
            layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            layer.endPoint = CGPoint(x: 1, y: 1)
            root.addSublayer(layer)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        base.frame = bounds
        wave.bounds = CGRect(x: 0, y: 0, width: bounds.width * 1.4, height: bounds.height * 0.34)
        wave.position = CGPoint(x: bounds.midX, y: bounds.midY)
        ripple.bounds = CGRect(x: 0, y: 0, width: bounds.width * 1.5, height: bounds.height * 0.62)
        ripple.position = CGPoint(x: bounds.midX, y: bounds.midY - bounds.height * 0.08)
        CATransaction.commit()
        animate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 离开窗口后动画会停止，回来时重新添加
        guard window != nil else { return }
        wave.removeAllAnimations()
        ripple.removeAllAnimations()
        animate()
    }

    func update(phase: SessionPhase, isAnimated: Bool) {
        guard phase != self.phase || isAnimated != self.isAnimated else { return }
        let isFirst = self.phase == nil
        self.phase = phase
        self.isAnimated = isAnimated
        let (inner, outer, light): (Int, Int, Int) = switch phase {
        case .generating: (0x4A2B96, 0x170A38, 0xB99BFF)
        case .runningTool: (0x14647C, 0x04202B, 0x5FE3F5)
        case .idle: (0x2E2E38, 0x1E1E26, 0x8A8A94)
        }
        let color = NSColor(hex: light)
        CATransaction.begin()
        // 状态变化时颜色渐变，第一次直接就位
        CATransaction.setDisableActions(isFirst || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.35)
        base.colors = [NSColor(hex: inner).cgColor, NSColor(hex: outer).cgColor]
        // 中间接近白色，向两端变成状态的颜色
        let core = phase == .idle ? color : color.blended(withFraction: 0.6, of: .white) ?? color
        wave.colors = [core.cgColor, color.withAlphaComponent(0.85).cgColor, color.withAlphaComponent(0).cgColor]
        wave.locations = [0, 0.32, 0.7]
        ripple.colors = [color.withAlphaComponent(0.6).cgColor, color.withAlphaComponent(0.2).cgColor, color.withAlphaComponent(0).cgColor]
        ripple.locations = [0, 0.4, 0.7]
        ripple.opacity = phase == .idle ? 0.2 : 0.8
        wave.opacity = phase == .idle ? 0.35 : 1
        CATransaction.commit()
        animate()
    }

    private static let keys = ["transform.rotation.z", "transform.scale.y"]

    private func animate() {
        if !isAnimated {
            for key in Self.keys { wave.removeAnimation(forKey: key) }
            return ripple.removeAnimation(forKey: Self.keys[0])
        }
        // 已经在播放的不重新添加，否则每次布局光波都会跳回起点
        func add(_ layer: CALayer, _ key: String, _ from: Double, _ to: Double, _ duration: Double) {
            guard layer.animation(forKey: key) == nil else { return }
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // 光球很小，低帧率就够了
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
            layer.add(animation, forKey: key)
        }
        add(wave, Self.keys[0], -0.26, 0.22, 2.6)
        add(wave, Self.keys[1], 0.65, 1.2, 1.7)
        add(ripple, Self.keys[0], 0.28, -0.28, 3.4)
    }
}

extension NSColor {
    convenience init(hex: Int) {
        self.init(
            srgbRed: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    init(hex: Int) { self.init(nsColor: NSColor(hex: hex)) }
}
