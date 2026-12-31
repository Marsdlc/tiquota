import SwiftUI

/// 界面动画的公共部分。都只在切换页面或数据变化时播放一次，开启“减少动态效果”时全部关闭。
enum Motion {
    /// 悬停、按下
    static let quick = Animation.easeOut(duration: 0.14)
    /// 选中项滑动、数值变化
    static let change = Animation.smooth(duration: 0.28)
    /// 圆环和柱子从零长出来
    static let grow = Animation.smooth(duration: 0.45)
}

extension EnvironmentValues {
    /// 内容出现时是否播放动画。只在真实窗口里打开：离屏渲染和测量高度时要直接得到最终的样子
    var animatesEntrance: Bool {
        get { self[AnimatesEntranceKey.self] }
        set { self[AnimatesEntranceKey.self] = newValue }
    }
}

// Command Line Tools 没有 `@Entry` 的宏插件，只能手写
private struct AnimatesEntranceKey: EnvironmentKey { static let defaultValue = false }

extension View {
    /// 值变化时播放动画。
    func motion(_ animation: Animation = Motion.change, value: some Equatable) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }

    /// 首次出现时轻轻上移并淡入。
    /// - Parameter order: 同一页里的顺序，后面的稍晚出现
    func entrance(_ order: Int = 0) -> some View { modifier(EntranceModifier(order: order)) }

    /// 数字变化时逐位滚动。每一帧都要重画文字，只用在少数几个百分比上，明细里的大数字不用。
    func rollingNumber(_ value: String) -> some View { contentTransition(.numericText()).motion(value: value) }
}

private struct MotionModifier<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View { content.animation(reduceMotion ? nil : animation, value: value) }
}

private struct EntranceModifier: ViewModifier {
    let order: Int
    @State private var hasAppeared = false
    @Environment(\.animatesEntrance) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let isShown = hasAppeared || !isEnabled || reduceMotion
        content.opacity(isShown ? 1 : 0).offset(y: isShown ? 0 : 7)
            .onAppear { withAnimation(.smooth(duration: 0.26).delay(Double(min(order, 5)) * 0.03)) { hasAppeared = true } }
    }
}

/// 首次出现时，进度从 0 变到 1。
struct Growing<Content: View>: View {
    @ViewBuilder let content: (CGFloat) -> Content
    @State private var hasAppeared = false
    @Environment(\.animatesEntrance) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content(hasAppeared || !isEnabled || reduceMotion ? 1 : 0)
            .onAppear { withAnimation(Motion.grow.delay(0.06)) { hasAppeared = true } }
    }
}
