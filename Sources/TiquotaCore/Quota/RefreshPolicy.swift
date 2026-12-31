import Foundation

/// 刷新间隔。`manual` 表示只在用户点击时刷新。
public enum RefreshInterval: Int, Sendable, Codable, CaseIterable {
    case manual = 0
    case oneMinute = 1
    case twoMinutes = 2
    case fiveMinutes = 5
    case fifteenMinutes = 15
    case thirtyMinutes = 30

    public var seconds: TimeInterval? {
        self == .manual ? nil : TimeInterval(rawValue * 60)
    }
}

/// 一个全局间隔，每家工具可以单独覆盖。
public struct RefreshPolicy: Sendable, Codable, Equatable {
    public var global: RefreshInterval
    public var overrides: [ProviderID: RefreshInterval]

    public init(global: RefreshInterval = .fiveMinutes, overrides: [ProviderID: RefreshInterval] = [:]) {
        self.global = global
        self.overrides = overrides
    }

    public func interval(for provider: ProviderID) -> RefreshInterval {
        overrides[provider] ?? global
    }
}

/// 一家工具的额度状态，供界面直接使用。
public struct QuotaState: Sendable, Equatable {
    public let provider: ProviderID
    /// 最近一次成功的数据。查询失败时保留，不清空。
    public var snapshot: QuotaSnapshot?
    /// 最近一次查询的错误，成功后清除。
    public var error: QuotaError?
    public var isRefreshing = false
    /// 最近一次查询的开始和完成时间
    public var lastStartedAt: Date?
    public var lastAttemptAt: Date?
    public var nextRefreshAt: Date?
    public var consecutiveFailures = 0

    public init(provider: ProviderID) {
        self.provider = provider
    }

    /// 正在显示旧数据
    public var isStale: Bool { snapshot != nil && error != nil }
}

enum RefreshPlanner {
    static let maximumBackoff: TimeInterval = 60 * 60
    /// 窗口重置后稍等一会儿再查，避免服务端还没更新
    static let resetGrace: TimeInterval = 15

    /// 计算下次自动刷新的时间。返回 nil 表示不自动刷新。
    /// - Parameter isDormant: 休眠时不按间隔查询，只在窗口重置后查到新额度为止，否则等额度恢复的人收不到通知
    static func nextRefresh(
        for state: QuotaState, interval: RefreshInterval, isDormant: Bool = false, now: Date
    ) -> Date? {
        guard let base = interval.seconds else { return nil }
        guard let lastAttempt = state.lastAttemptAt else { return now }

        if isDormant {
            guard let reset = state.snapshot?.windows.compactMap(\.resetsAt).min().map({ $0 + resetGrace }) else { return nil }
            if reset > lastAttempt { return max(reset, now) }
            // 重置后查过，但手上仍是旧数据：查询失败，或者 CLI 返回了缓存。重置得越久，重试的间隔越长
            let delay = min(max(lastAttempt.timeIntervalSince(reset), base), max(base, maximumBackoff))
            return max(lastAttempt + delay, now)
        }

        // 第一次失败按正常间隔重试，之后每次翻倍
        let exponent = min(max(state.consecutiveFailures - 1, 0), 10)
        let delay = min(base * pow(2, Double(exponent)), max(base, maximumBackoff))
        var next = lastAttempt + delay

        if state.error == nil, let windows = state.snapshot?.windows {
            // 只考虑上次查询之后的重置时间，否则 CLI 返回旧数据时会不停地查
            let resets = windows.compactMap(\.resetsAt).map { $0 + resetGrace }.filter { $0 > lastAttempt + resetGrace }
            if let earliest = resets.min() { next = min(next, earliest) }
        }
        return max(next, now)
    }
}
