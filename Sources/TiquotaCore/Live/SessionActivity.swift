import Foundation

public enum SessionPhase: String, Sendable, Codable {
    /// 已发出请求，正在等待或接收模型输出
    case generating
    case runningTool
    case idle
}

/// 一个日志文件当前所处的状态。子任务有自己的文件，所以一个会话可能对应多个。
public struct SessionActivity: Sendable, Equatable {
    public let provider: ProviderID
    public let sessionID: String
    public let projectPath: String?
    public let model: String?
    public let phase: SessionPhase
    /// 进入当前状态的时间
    public let since: Date
    /// 最后一条日志的时间
    public let updatedAt: Date
    /// 子任务与主会话共用会话 ID
    public let isSubtask: Bool

    public init(
        provider: ProviderID, sessionID: String, projectPath: String?, model: String?,
        phase: SessionPhase, since: Date, updatedAt: Date, isSubtask: Bool = false
    ) {
        self.provider = provider
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.model = model
        self.phase = phase
        self.since = since
        self.updatedAt = updatedAt
        self.isSubtask = isSubtask
    }
}

/// 解析器用来记录状态变化，随读取位置一起保存。
public struct PhaseTracker: Sendable, Codable, Equatable {
    public private(set) var phase = SessionPhase.idle
    public private(set) var since: Date?
    public private(set) var updatedAt: Date?

    public init() {}

    /// 每一行都调用，用来判断会话是否还有动静。
    public mutating func touch(_ time: Date?) {
        guard let time else { return }
        updatedAt = max(updatedAt ?? time, time)
    }

    /// 每次请求重新计时；工具和空闲状态连续出现时，保留最初的开始时间。
    public mutating func enter(_ newPhase: SessionPhase, at time: Date?) {
        guard let time else { return }
        if newPhase != phase || newPhase == .generating || since == nil { since = time }
        phase = newPhase
    }
}
