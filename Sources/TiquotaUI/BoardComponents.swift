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

    /// 圆环和进度条的渐变，由亮到深
    var gradient: [Color] {
        switch self {
        case .normal: [Color(hex: 0x7DEB97), color]
        case .warning: [Color(hex: 0xFFD486), color]
        case .critical: [Color(hex: 0xFF9D94), color]
        }
    }

    static let criticalText = Color(hex: 0xFF8A80)
}

extension PanelContent.Cell {
    /// 额度充足时，5 小时为绿色，每周为蓝色；不足时都用黄色和红色，保留警示作用
    var color: Color { level == .normal && isLong ? Color(hex: 0x4DB8FF) : level.color }
    var gradient: [Color] { level == .normal && isLong ? [Color(hex: 0x9BDBFF), color] : level.gradient }
}

extension ShapeStyle where Self == Color {
    /// 面板始终是深色，次要文字用固定的透明度
    static var dimmed: Color { .white.opacity(0.78) }
}

/// 剩余额度的圆环。未知时只显示底环。
struct QuotaRing: View {
    let remaining: Double?
    let level: PanelContent.Level
    var lineWidth: CGFloat = 2.2
    /// 不指定时按剩余多少决定
    var gradient: [Color]?

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.15), lineWidth: lineWidth)
            if let remaining, remaining > 0 {
                Growing { progress in
                    Circle().trim(from: 0, to: min(max(remaining, 1), 100) / 100 * progress)
                        .stroke(
                            LinearGradient(colors: gradient ?? level.gradient, startPoint: .topTrailing, endPoint: .bottomLeading),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                }
                .rotationEffect(.degrees(-90))
                .motion(Motion.grow, value: remaining)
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
            .pressEffect(configuration.isPressed, isHovering: isHovering)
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
            .pressEffect(configuration.isPressed, isHovering: isHovering)
            .motion(value: isOn)
            .onHover { isHovering = $0 }
    }
}

extension View {
    /// 按钮按下时略微缩小，悬停时底色渐变。
    func pressEffect(_ isPressed: Bool, isHovering: Bool) -> some View { modifier(PressEffect(isPressed: isPressed, isHovering: isHovering)) }
}

private struct PressEffect: ViewModifier {
    let isPressed: Bool
    let isHovering: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.scaleEffect(isPressed && !reduceMotion ? 0.95 : 1)
            .motion(Motion.quick, value: isPressed).motion(Motion.quick, value: isHovering)
    }
}

/// 玻璃边缘的高光：光从左上方来，左上最亮，右下有一点反光，中间几乎看不见。
enum EdgeHighlight {
    static let gradient = gradient(.white)

    static func gradient(_ color: Color) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: color.opacity(0.44), location: 0), .init(color: color.opacity(0.1), location: 0.4),
            .init(color: color.opacity(0.07), location: 0.65), .init(color: color.opacity(0.26), location: 1),
        ], startPoint: UnitPoint(x: 0.25, y: 0), endPoint: UnitPoint(x: 0.75, y: 1))
    }
}

/// 面板的背景：整块深色液态玻璃。
struct BoardBackground<S: InsettableShape>: View {
    let shape: S
    var isExpanded = true
    /// 顶部留一段黑色，与刘海融为一体。菜单栏面板不需要
    var blendsWithNotch = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 展开时黑色如何消失。玻璃的模糊约 0.2 秒后才完全生效，稍等再淡出，
    /// 否则后面的文字会清楚地透出来一下
    private var reveal: Animation? {
        if reduceTransparency { return reduceMotion ? nil : .smooth(duration: 0.3) }
        return reduceMotion ? .linear(duration: 0.01).delay(0.25) : .smooth(duration: 0.3).delay(0.16)
    }

    var body: some View {
        ZStack(alignment: .top) {
            if isExpanded {
                ZStack(alignment: .top) {
                    if reduceTransparency {
                        shape.fill(Color(hex: 0x16161E))
                    } else {
                        DarkGlass(shape: shape)
                    }
                    if blendsWithNotch {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0), .init(color: .black, location: 0.34),
                                .init(color: .black.opacity(0.45), location: 0.64), .init(color: .black.opacity(0), location: 1),
                            ], startPoint: .top, endPoint: .bottom)
                            .frame(height: 100)
                    }
                    shape.strokeBorder(LinearGradient(
                        colors: [.white.opacity(blendsWithNotch ? 0 : 0.3), .white.opacity(0.16), .white.opacity(0.34)],
                        startPoint: .top, endPoint: .bottom), lineWidth: 0.7)
                }
                // 直接就位，由下面的黑色负责过渡
                .transition(.identity)
            }
            // 始终存在，才能跟着面板一起缩小。收起时立即变黑，否则与上面的渐变交替时会发灰，
            // 透出后面的内容；展开时才淡出
            shape.fill(.black)
                .animation(isExpanded ? reveal : nil) { $0.opacity(isExpanded ? 0 : 1) }
        }
    }
}

/// 深色的液态玻璃，面板和独立窗口共用。
///
/// 不能用更透的 `.clear`：窗口在前台时它完全不模糊，后面的文字会清楚地透出来。
/// 中间压暗，保证后面是纯白窗口时文字仍然清楚；最外面一圈压得少，留出玻璃边缘的折射和亮光。
/// 压暗的程度是实测出来的，修改时要在白色背景上重新量对比度，并且前台和后台的窗口都要看，见 docs/DEVELOPMENT.md 10.1。
struct DarkGlass<S: InsettableShape>: View {
    let shape: S
    private static var tint: Color { Color(hex: 0x0A0A12) }

    var body: some View {
        ZStack {
            Color.clear.glassEffect(.regular, in: shape).glassEffectTransition(.identity)
            shape.fill(Self.tint.opacity(0.25))
            shape.inset(by: 3).fill(Self.tint.opacity(0.43)).blur(radius: 0.8)
        }
        .environment(\.colorScheme, .dark)
    }
}
