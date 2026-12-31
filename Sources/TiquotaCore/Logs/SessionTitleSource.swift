import Foundation

/// 读取会话标题。标题可能来自提示词，只在内存里使用，不写入数据库。
public protocol SessionTitleSource: Sendable {
    /// - Parameter log: 会话的日志文件，可能是子任务的
    func title(of sessionID: String, log: URL?) async -> String?
}
