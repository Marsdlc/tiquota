import Observation
import TiquotaCore

enum BoardPage: Equatable {
    case sessions
    /// nil 表示总览
    case usage(ProviderID?)
}

/// 面板当前显示的页面。灵动岛和菜单栏面板各有一份。
@MainActor @Observable
final class BoardState {
    var page = BoardPage.sessions
    /// 固定后，鼠标移开或点击其他地方都不会收起
    var isPinned = false
}
