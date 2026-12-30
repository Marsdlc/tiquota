import Foundation

/// 保存实时状态，并在内容变化时通知订阅者。没有变化时不会唤醒。
public actor LiveMonitor {
    private var tracker: LiveTracker
    private var current = LiveSnapshot.empty
    private var timer: (any DispatchSourceTimer)?
    private var subscribers: [UUID: AsyncStream<LiveSnapshot>.Continuation] = [:]

    public init() { self.init(tracker: LiveTracker()) }

    init(tracker: LiveTracker) { self.tracker = tracker }

    deinit { timer?.cancel() }

    public func apply(_ update: LiveUpdate) {
        tracker.apply(update, now: Date())
        refresh()
    }

    /// 不显示这些工具，也不计入合并速率。日志仍会读取，重新启用后统计是完整的。
    public func setExcluded(_ providers: Set<ProviderID>) {
        tracker.excluded = providers
        refresh()
    }

    /// 订阅后立即收到当前状态。处理不及时时，只保留最新的一份。
    public func updates() -> AsyncStream<LiveSnapshot> {
        refresh()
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
        stopTimer()
        if let next = tracker.nextChange(after: now) { startTimer(at: next) }
    }

    /// 过期时间按系统时间计算，所以用系统时间定时：睡眠唤醒或调整时间后仍能及时触发。
    private func startTimer(at time: Date) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        // 稍晚一点触发，确保已经过了变化的时间点
        let seconds = time.timeIntervalSince1970 + 0.01
        let whole = seconds.rounded(.down)
        let spec = timespec(tv_sec: Int(whole), tv_nsec: Int((seconds - whole) * 1e9))
        timer.schedule(wallDeadline: DispatchWallTime(timespec: spec), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            Task { await self?.refresh() }
        }
        timer.resume()
        self.timer = timer
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }
}
