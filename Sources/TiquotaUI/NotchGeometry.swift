import AppKit

/// 灵动岛的大小，以及水平方向相对刘海中心的偏移。只在左侧显示内容时，中心会偏左。
struct IslandArea: Equatable {
    var size: CGSize
    var offset: CGFloat = 0
}

/// 刘海和灵动岛的位置，使用屏幕坐标（原点在左下角）。
struct NotchGeometry: Equatable {
    static let wingWidth: CGFloat = 78
    /// 只在左侧显示时，要放下图标和速率
    static let singleWingWidth: CGFloat = 94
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

    func collapsedArea(hasWings: Bool, isLeftOnly: Bool) -> IslandArea {
        guard hasWings else { return IslandArea(size: notch.size) }
        return isLeftOnly
            ? IslandArea(size: CGSize(width: notch.width + Self.singleWingWidth, height: notch.height), offset: -Self.singleWingWidth / 2)
            : IslandArea(size: CGSize(width: notch.width + Self.wingWidth * 2, height: notch.height))
    }

    /// 展开后的最大高度，超出时内容改为滚动。
    var maximumHeight: CGFloat { screen.height - 80 }

    /// 鼠标是否在灵动岛里。贴着屏幕顶边时，坐标正好等于上边界，所以只向上放宽；
    /// 其他三边必须与窗口一致，否则停在边缘外侧时会漏掉移出。
    func contains(_ point: CGPoint, area: IslandArea) -> Bool {
        var frame = frame(for: area)
        frame.size.height += 2
        return frame.contains(point)
    }

    /// 顶边贴着屏幕上沿，水平方向以刘海为基准。
    func frame(for area: IslandArea) -> CGRect {
        let size = area.size
        return CGRect(
            x: notch.midX + area.offset - size.width / 2, y: screen.maxY - size.height, width: size.width, height: size.height)
    }
}
