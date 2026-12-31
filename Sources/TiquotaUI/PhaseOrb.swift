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
            .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 0.7))
            .accessibilityHidden(true)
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
    private var phase: SessionPhase?
    private var isAnimated = false

    init() {
        super.init(frame: .zero)
        let root = CALayer()
        layer = root
        wantsLayer = true
        for layer in [base, wave] {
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
        wave.bounds = CGRect(x: 0, y: 0, width: bounds.width * 1.5, height: bounds.height * 0.42)
        wave.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        animate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 离开窗口后动画会被移除，回来时重新添加
        if window != nil { animate() }
    }

    func update(phase: SessionPhase, isAnimated: Bool) {
        guard phase != self.phase || isAnimated != self.isAnimated else { return }
        self.phase = phase
        self.isAnimated = isAnimated
        let (inner, outer, light): (Int, Int, Int) = switch phase {
        case .generating: (0x4A2B96, 0x170A38, 0xB99BFF)
        case .runningTool: (0x14647C, 0x04202B, 0x5FE3F5)
        case .idle: (0x2E2E38, 0x1E1E26, 0x8A8A94)
        }
        let color = NSColor(hex: light)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        base.colors = [NSColor(hex: inner).cgColor, NSColor(hex: outer).cgColor]
        wave.colors = [color.cgColor, color.withAlphaComponent(0.75).cgColor, color.withAlphaComponent(0).cgColor]
        wave.locations = [0, 0.35, 0.7]
        wave.opacity = phase == .idle ? 0.35 : 1
        CATransaction.commit()
        animate()
    }

    private func animate() {
        wave.removeAllAnimations()
        guard isAnimated, bounds.height > 0 else { return }
        func add(_ key: String, _ from: Double, _ to: Double, _ duration: Double) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // 光球很小，低帧率就够了
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
            wave.add(animation, forKey: key)
        }
        add("transform.rotation.z", -0.2, 0.2, 2.6)
        add("transform.scale.y", 0.75, 1.2, 1.7)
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
