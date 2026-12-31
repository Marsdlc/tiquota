import Foundation

/// 一条需要告诉用户的额度变化。
public struct QuotaAlert: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// 剩余额度降到这个百分比或更低
        case low(threshold: Int)
        /// 提醒过的额度已经恢复
        case recovered
    }

    public let provider: ProviderID
    public let window: QuotaWindow
    public let kind: Kind
}

/// 判断什么时候需要提醒。同一个周期里，每个阈值只提醒一次。
///
/// 记录要保存下来，否则每次启动都会重复提醒。
public struct QuotaAlertTracker: Sendable, Equatable, Codable {
    /// 剩余额度回升超过阈值这么多才重新开始判断，避免在阈值附近来回变化时重复提醒
    static let margin: Double = 5
    /// 周期中途回升到这个百分比，说明服务端提前重置了
    static let resetRemaining: Double = 90

    private struct Record: Equatable, Codable {
        /// 已经提醒过的最低阈值，没有提醒过时为 nil
        var threshold: Int?
        var resetsAt: Date?
        /// 最近一次数据的采集时间
        var capturedAt: Date?
    }

    private var records: [String: Record] = [:]

    public init() {}

    /// 用一个窗口的最新数据更新记录，需要提醒时返回内容。同一份数据可以重复传入。
    /// - Parameter thresholds: 剩余百分比，例如 25、10；0 表示用完
    public mutating func update(
        provider: ProviderID, window: QuotaWindow, capturedAt: Date?, thresholds: Set<Int>, now: Date
    ) -> QuotaAlert? {
        // 已经过了重置时间的数据属于上一个周期
        guard let used = window.usedPercent, window.resetsAt.map({ $0 > now }) ?? true else { return nil }
        let key = "\(provider.rawValue)/\(window.id)"
        let remaining = 100 - used
        let old = records[key] ?? Record()
        // CLI 可能返回更早的缓存
        if let capturedAt, let last = old.capturedAt, capturedAt < last { return nil }

        let isNewPeriod = Self.isNewPeriod(window, capturedAt: capturedAt, since: old.resetsAt, now: now)
        var record = Record(
            threshold: old.threshold, resetsAt: window.resetsAt ?? (isNewPeriod ? nil : old.resetsAt),
            capturedAt: capturedAt ?? old.capturedAt)
        defer { records[key] = record }
        func alert(_ kind: QuotaAlert.Kind) -> QuotaAlert { QuotaAlert(provider: provider, window: window, kind: kind) }

        if isNewPeriod { record.threshold = nil }
        if let reached = thresholds.filter({ remaining <= Double($0) }).min() {
            // 新周期里又用到了阈值时，直接提醒新的情况
            guard reached < record.threshold ?? .max else { return nil }
            record.threshold = reached
            return alert(.low(threshold: reached))
        }
        guard let threshold = old.threshold else { return nil }
        if isNewPeriod { return alert(.recovered) }
        // 采集时间未知时可能是旧缓存，不能判断额度回升
        guard capturedAt != nil, remaining > Double(threshold) + Self.margin else { return nil }
        record.threshold = nil
        // 只回升了一部分，或者只是修改了阈值，不能说成已经恢复
        return remaining >= Self.resetRemaining ? alert(.recovered) : nil
    }

    private static func isNewPeriod(_ window: QuotaWindow, capturedAt: Date?, since old: Date?, now: Date) -> Bool {
        guard let old, now >= old else { return false }
        // 没有重置时间时，只能看数据是不是在重置之后采集的
        guard let resetsAt = window.resetsAt else { return capturedAt.map { $0 >= old } ?? false }
        // 重置时间会有一两分钟的误差，推后半个周期以上才算新的周期
        return resetsAt.timeIntervalSince(old) > (window.duration ?? 3600) / 2
    }
}
