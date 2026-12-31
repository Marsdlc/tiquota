import AppKit

/// 刘海和灵动岛的位置，使用屏幕坐标（原点在左下角）。
struct NotchGeometry: Equatable {
    static let wingWidth: CGFloat = 78
    static let expandedWidth: CGFloat = 560
    static let collapsedRadius: CGFloat = 11
    static let expandedRadius: CGFloat = 26

    let screen: CGRect
    let notch: CGRect

    /// 没有刘海时返回 nil。
    init?(screen: CGRect, topInset: CGFloat, left: CGRect?, right: CGRect?) {
        guard topInset > 0, let left, let right, right.minX > left.maxX else { return nil }
        self.screen = screen
        notch = CGRect(x: left.maxX, y: screen.maxY - topInset, width: right.minX - left.maxX, height: topInset)
    }

    @MainActor init?(_ screen: NSScreen) {
        self.init(
            screen: screen.frame, topInset: screen.safeAreaInsets.top,
            left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea)
    }

    func collapsedSize(hasWings: Bool) -> CGSize {
        CGSize(width: notch.width + (hasWings ? Self.wingWidth * 2 : 0), height: notch.height)
    }

    /// 展开后的最大高度，超出时内容改为滚动。
    var maximumHeight: CGFloat { screen.height - 80 }

    /// 鼠标是否在灵动岛里。贴着屏幕顶边时，坐标正好等于上边界，所以只向上放宽；
    /// 其他三边必须与窗口一致，否则停在边缘外侧时会漏掉移出。
    func contains(_ point: CGPoint, size: CGSize) -> Bool {
        var area = frame(for: size)
        area.size.height += 2
        return area.contains(point)
    }

    /// 顶边贴着屏幕上沿，水平方向以刘海为中心。
    func frame(for size: CGSize) -> CGRect {
        CGRect(x: notch.midX - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height)
    }
}
