import Foundation

/// 扫描到的新内容，供实时显示使用。
public struct LiveUpdate: Sendable {
    public var events: [UsageEvent]
    /// 日志文件路径和它的状态
    public var activities: [String: SessionActivity]

    public init(events: [UsageEvent] = [], activities: [String: SessionActivity] = [:]) {
        self.events = events
        self.activities = activities
    }

    var isEmpty: Bool { events.isEmpty && activities.isEmpty }
}

/// 端到端速率，包含排队和首字等待，不是模型的解码速度。
public struct LiveRate: Sendable, Equatable {
    /// 输出 token / 秒
    public let outputPerSecond: Double
    /// 全部 token / 分钟，包含输入和缓存
    public let tokensPerMinute: Double
    /// false 表示已经过期，只作为参考，应显示为灰色
    public let isActive: Bool
}

public struct LiveSession: Sendable, Equatable, Identifiable {
    public struct ID: Hashable, Sendable {
        public let provider: ProviderID
        public let sessionID: String
    }

    public let id: ID
    public let projectPath: String?
    public let model: String?
    public let phase: SessionPhase
    /// 进入当前状态的时间，界面据此显示“生成中，已 N 秒”
    public let since: Date
    public let rate: LiveRate?
    /// 会话的日志文件，优先为主会话的。用来读取标题
    public var logPath: String?
}

public struct LiveSnapshot: Sendable, Equatable {
    /// 全部会话的合并速率：输出之和 ÷ 耗时之和
    public let rate: LiveRate?
    public let sessions: [LiveSession]

    public static let empty = LiveSnapshot(rate: nil, sessions: [])
}

/// 计算实时速率和活跃会话。
///
/// 只有数据和计算，不依赖时钟和线程，当前时间由调用方传入。
/// 速率的算法和时长参考了 token-monitor（MIT）。
struct LiveTracker {
    /// 样本在这段时间内有效
    var activeDuration: TimeInterval = 8
    /// 之后变灰保留，到这个时间清除
    static let clearDuration: TimeInterval = 3 * 60
    /// 只接受刚刚结束的响应，历史扫描得到的不算
    static let freshness: TimeInterval = 10
    /// 这么久没有新日志就视为空闲，例如进程被强行结束
    static let activityTimeout: TimeInterval = 10 * 60
    /// 耗时过短时速率没有意义
    static let minimumDuration: TimeInterval = 0.1

    /// 已停用的工具，不显示也不计入合并速率
    var excluded: Set<ProviderID> = []

    private struct Sample {
        let session: LiveSession.ID
        let projectPath: String?
        let model: String
        let output: Int
        let total: Int
        let duration: TimeInterval
        let receivedAt: Date
    }

    private struct SampleKey: Hashable {
        let provider: ProviderID
        let key: String
    }

    private var samples: [SampleKey: Sample] = [:]
    private var activities: [String: SessionActivity] = [:]
    /// 主会话最近一次停下的时间。在那之前就没有动静的子任务已经被中断，不会再写日志
    private var stoppedAt: [LiveSession.ID: Date] = [:]

    mutating func apply(_ update: LiveUpdate, now: Date) {
        for event in update.events {
            guard let startedAt = event.startedAt, event.tokens.output > 0,
                  abs(now.timeIntervalSince(event.endedAt)) <= Self.freshness else { continue }
            let duration = event.endedAt.timeIntervalSince(startedAt)
            guard duration >= Self.minimumDuration else { continue }
            // 同一响应分几次读到时，用键覆盖，不会重复计算。
            // 内容没有变化说明只是重新读了一遍文件，不能延长有效期
            let key = SampleKey(provider: event.provider, key: event.key)
            if let old = samples[key], old.output == event.tokens.output, old.total == event.tokens.total,
               old.duration == duration { continue }
            samples[key] = Sample(
                session: .init(provider: event.provider, sessionID: event.sessionID),
                projectPath: event.projectPath, model: event.model,
                output: event.tokens.output, total: event.tokens.total, duration: duration, receivedAt: now)
        }
        activities.merge(update.activities) { _, new in new }
        for activity in update.activities.values where !activity.isSubtask && activity.phase == .idle {
            stoppedAt[.init(provider: activity.provider, sessionID: activity.sessionID)] = activity.since
        }
        samples = samples.filter { now < $0.value.receivedAt + Self.clearDuration }
        activities = activities.filter { now < $0.value.updatedAt + Self.activityTimeout }
        // 超过这个时间，更早的子任务也已经过期，不再需要
        stoppedAt = stoppedAt.filter { now < $0.value + Self.activityTimeout }
    }

    func snapshot(now: Date) -> LiveSnapshot {
        let live = samples.values.filter {
            now < $0.receivedAt + Self.clearDuration && !excluded.contains($0.session.provider)
        }
        let samplesBySession = Dictionary(grouping: live, by: \.session)
        let current = activities.filter { _, activity in
            guard now < activity.updatedAt + Self.activityTimeout, !excluded.contains(activity.provider) else { return false }
            guard activity.isSubtask,
                  let stopped = stoppedAt[.init(provider: activity.provider, sessionID: activity.sessionID)]
            else { return true }
            return activity.updatedAt > stopped
        }
        let activitiesBySession = Dictionary(grouping: current) {
            LiveSession.ID(provider: $0.value.provider, sessionID: $0.value.sessionID)
        }
        let sessions = Set(samplesBySession.keys).union(activitiesBySession.keys).compactMap { id -> LiveSession? in
            let samples = samplesBySession[id] ?? []
            let logs = activitiesBySession[id] ?? []
            let activity = Self.representative(of: logs.map(\.value))
            // 主会话的排在前面，再按路径排序，保证每次结果相同
            let log = logs.min { ($0.value.isSubtask ? 1 : 0, $0.key) < ($1.value.isSubtask ? 1 : 0, $1.key) }
            let phase = activity?.phase ?? .idle
            guard phase != .idle || !samples.isEmpty else { return nil }
            let latest = samples.max { $0.receivedAt < $1.receivedAt }
            return LiveSession(
                id: id, projectPath: activity?.projectPath ?? latest?.projectPath,
                model: activity?.model ?? latest?.model, phase: phase,
                since: activity?.since ?? latest?.receivedAt ?? now, rate: rate(of: samples, now: now), logPath: log?.key)
        }
        return LiveSnapshot(rate: rate(of: live, now: now), sessions: sessions.sorted {
            // 活跃的在前；其余按固定顺序，避免列表跳动
            ($0.phase == .idle ? 1 : 0, $0.id.provider.rawValue, $0.id.sessionID)
                < ($1.phase == .idle ? 1 : 0, $1.id.provider.rawValue, $1.id.sessionID)
        })
    }

    /// 没有新数据时，显示内容下一次变化的时间。界面据此安排刷新，不需要轮询。
    func nextChange(after now: Date) -> Date? {
        let sampleTimes = samples.values.flatMap {
            [$0.receivedAt + activeDuration, $0.receivedAt + Self.clearDuration]
        }
        // 空闲的会话只有在因速率而显示时，信息过期才会改变显示内容
        let visible = Set(samples.values.map(\.session))
        let activityTimes = activities.values.filter {
            $0.phase != .idle || visible.contains(.init(provider: $0.provider, sessionID: $0.sessionID))
        }.map { $0.updatedAt + Self.activityTimeout }
        return (sampleTimes + activityTimes).filter { $0 > now }.min()
    }

    /// 主会话和子任务同时活动时，选出最能代表整个会话的一个。
    ///
    /// 依次为生成中、执行工具、空闲，相同时取最近有动静的。不能只看谁最近有动静：
    /// 几个子任务并行时，其中一个先结束，整个会话并没有空闲。
    private static func representative(of activities: [SessionActivity]) -> SessionActivity? {
        activities.max { (rank($0.phase), $0.updatedAt) < (rank($1.phase), $1.updatedAt) }
    }

    private static func rank(_ phase: SessionPhase) -> Int {
        switch phase {
        case .generating: 2
        case .runningTool: 1
        case .idle: 0
        }
    }

    private func rate(of samples: [Sample], now: Date) -> LiveRate? {
        guard let latest = samples.map(\.receivedAt).max() else { return nil }
        let active = samples.filter { now < $0.receivedAt + activeDuration }
        // 全部过期后，继续显示最后一刻的数值
        let chosen = active.isEmpty ? samples.filter { $0.receivedAt == latest } : active
        let duration = chosen.reduce(0) { $0 + $1.duration }
        return LiveRate(
            outputPerSecond: Double(chosen.reduce(0) { $0 + $1.output }) / duration,
            tokensPerMinute: Double(chosen.reduce(0) { $0 + $1.total }) / duration * 60,
            isActive: !active.isEmpty)
    }
}
