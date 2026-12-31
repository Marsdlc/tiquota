import AppKit
import SwiftUI
import TiquotaCore

extension PanelContent.Level {
    /// 圆环和进度条
    var color: Color {
        switch self {
        case .normal: Color(hex: 0x32D74B)
        case .warning: Color(hex: 0xFFB340)
        case .critical: Color(hex: 0xFF5F57)
        }
    }

    static let criticalText = Color(hex: 0xFF8A80)
}

extension ShapeStyle where Self == Color {
    /// 面板始终是深色，次要文字用固定的透明度
    static var dimmed: Color { .white.opacity(0.64) }
}

/// 剩余额度的圆环。未知时只显示底环。
struct QuotaRing: View {
    let remaining: Double?
    let level: PanelContent.Level
    var lineWidth: CGFloat = 2.2

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.15), lineWidth: lineWidth)
            if let remaining, remaining > 0 {
                Circle().trim(from: 0, to: min(max(remaining, 1), 100) / 100)
                    .stroke(level.color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .padding(lineWidth / 2)
        .accessibilityHidden(true)
    }
}

struct RoundButtonStyle: ButtonStyle {
    var isOn = false
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isOn ? .black : .white)
            .frame(width: 26, height: 26)
            .background(.white.opacity(isOn ? 0.9 : configuration.isPressed ? 0.3 : isHovering ? 0.22 : 0.13), in: Circle())
            .overlay(Circle().strokeBorder(EdgeHighlight.gradient, lineWidth: 0.7))
            .contentShape(Circle())
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { isHovering = $0 }
    }
}

struct PillButtonStyle: ButtonStyle {
    var isOn = true
    var height: CGFloat = 26
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.leading, 9).padding(.trailing, 12)
            .frame(height: height)
            .background(.white.opacity((isOn ? 0.14 : 0.08) + (configuration.isPressed ? 0.12 : isHovering ? 0.07 : 0)), in: Capsule())
            .overlay(Capsule().strokeBorder(EdgeHighlight.gradient.opacity(isOn ? 1 : 0), lineWidth: 0.7))
            .contentShape(Capsule())
            .onHover { isHovering = $0 }
    }
}

/// 上亮下暗的细边，模拟玻璃的高光。
enum EdgeHighlight {
    static let gradient = LinearGradient(
        colors: [.white.opacity(0.32), .white.opacity(0.1)], startPoint: .top, endPoint: .bottom)
}

/// 面板的背景：上方全黑，与刘海融为一体；越往下越透出后面的玻璃。
struct BoardBackground<S: InsettableShape>: View {
    let shape: S
    var isExpanded = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if isExpanded, !reduceTransparency { GlassLayer(shape: shape) }
            if isExpanded {
                shape.fill(LinearGradient(
                    stops: [
                        .init(color: .black, location: 0), .init(color: .black, location: 0.16),
                        .init(color: .black.opacity(reduceTransparency ? 1 : 0.84), location: 0.5),
                        .init(color: reduceTransparency ? Color(hex: 0x16161E) : Color(hex: 0x12121C).opacity(0.6), location: 1),
                    ], startPoint: .top, endPoint: .bottom))
                shape.strokeBorder(LinearGradient(
                    colors: [.white.opacity(0), .white.opacity(0.12), .white.opacity(0.32)],
                    startPoint: .top, endPoint: .bottom), lineWidth: 0.7)
            }
            // 始终存在，才能跟着面板一起缩小。收起时立即变黑，否则与上面的渐变交替时会发灰，
            // 透出后面的内容；展开时才淡出
            shape.fill(.black)
                .animation(isExpanded ? .smooth(duration: 0.3) : nil) { $0.opacity(isExpanded ? 0 : 1) }
        }
    }
}

private struct GlassLayer<S: InsettableShape>: View {
    let shape: S

    var body: some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            BlurView().clipShape(shape)
        }
    }

    private struct BlurView: NSViewRepresentable {
        func makeNSView(context: Context) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.material = .hudWindow
            view.blendingMode = .behindWindow
            view.state = .active
            return view
        }
        func updateNSView(_ view: NSVisualEffectView, context: Context) {}
    }
}
