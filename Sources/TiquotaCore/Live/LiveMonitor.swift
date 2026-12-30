import Foundation

/// 保存实时状态，并在内容变化时通知订阅者。没有变化时不会唤醒。
public actor LiveMonitor {
    private var tracker: LiveTracker
    private var current = LiveSnapshot.empty
    private var timer: Task<Void, Never>?
    private var subscribers: [UUID: AsyncStream<LiveSnapshot>.Continuation] = [:]

    public init() { self.init(tracker: LiveTracker()) }
    init(tracker: LiveTracker) { self.tracker = tracker }

    public func apply(_ update: LiveUpdate) {
        tracker.apply(update, now: Date())
        refresh()
    }

    /// 订阅后立即收到当前状态。处理不及时时，只保留最新的一份。
    public func updates() -> AsyncStream<LiveSnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: LiveSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(current)
        return stream
    }

    private func refresh() {
        let now = Date()
        let snapshot = tracker.snapshot(now: now)
        if snapshot != current {
            current = snapshot
            for continuation in subscribers.values { continuation.yield(snapshot) }
        }
        timer?.cancel()
        timer = tracker.nextChange(after: now).map { time in
            Task { [weak self] in
                // 稍晚一点醒来，确保已经过了变化的时间点
                try? await Task.sleep(for: .seconds(time.timeIntervalSince(now) + 0.01))
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        }
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }
}
