import Foundation
import Testing
@testable import TiquotaCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let sample = ProviderID(rawValue: "sample")

private func snapshot(resetsAt: Date? = nil) -> QuotaSnapshot {
    QuotaSnapshot(
        provider: sample,
        windows: [QuotaWindow(id: "w", label: "5 小时", usedPercent: 10, resetsAt: resetsAt, duration: 18000)],
        capturedAt: start
    )
}

@Suite struct RefreshPlannerTests {
    private func state(failures: Int = 0, resetsAt: Date? = nil) -> QuotaState {
        var state = QuotaState(provider: sample)
        state.lastAttemptAt = start
        state.snapshot = snapshot(resetsAt: resetsAt)
        state.consecutiveFailures = failures
        state.error = failures > 0 ? .network : nil
        return state
    }

    private func delay(_ state: QuotaState, _ interval: RefreshInterval, now: Date = start) -> TimeInterval? {
        RefreshPlanner.nextRefresh(for: state, interval: interval, now: now)?.timeIntervalSince(start)
    }

    @Test func 正常间隔() {
        #expect(delay(state(), .fiveMinutes) == 300)
        #expect(delay(state(), .manual) == nil)
        #expect(delay(QuotaState(provider: sample), .fiveMinutes) == 0)
    }

    @Test(arguments: [(1, 300.0), (2, 600), (3, 1200), (4, 2400), (5, 3600), (50, 3600)])
    func 连续失败时间隔翻倍(failures: Int, expected: TimeInterval) {
        #expect(delay(state(failures: failures), .fiveMinutes) == expected)
    }

    @Test func 窗口重置后提前查询() {
        #expect(delay(state(resetsAt: start + 60), .fiveMinutes) == 75)
        #expect(delay(state(resetsAt: start + 3000), .fiveMinutes) == 300)
        // 已经过去的重置时间说明 CLI 返回了旧数据，不能反复查询
        #expect(delay(state(resetsAt: start - 60), .fiveMinutes) == 300)
        // 手动模式不自动查询
        #expect(delay(state(resetsAt: start + 60), .manual) == nil)
    }

    @Test func 睡眠期间已到期的立即查询() {
        #expect(delay(state(), .fiveMinutes, now: start + 4000) == 4000)
    }

    @Test func 休眠时只在窗口重置后查询() {
        func delay(_ state: QuotaState, _ interval: RefreshInterval = .fiveMinutes, now: Date = start) -> TimeInterval? {
            RefreshPlanner.nextRefresh(for: state, interval: interval, isDormant: true, now: now)?.timeIntervalSince(start)
        }
        #expect(delay(state()) == nil)
        #expect(delay(state(resetsAt: start + 3000)) == 3015)
        #expect(delay(state(resetsAt: start + 3000), now: start + 4000) == 4000)
        #expect(delay(state(resetsAt: start + 3000), .manual) == nil)
        // 刚重置就查过，服务端可能还没更新，稍后再查一次
        #expect(delay(state(resetsAt: start - 5)) == 10)
        // 重置后查询失败，或者 CLI 返回了旧缓存，都要重试，否则收不到恢复的通知。重置得越久，间隔越长
        for failures in [0, 1] {
            #expect(delay(state(failures: failures, resetsAt: start - 60)) == 300)
            #expect(delay(state(failures: failures, resetsAt: start - 1215)) == 1200)
            #expect(delay(state(failures: failures, resetsAt: start - 86_400)) == 3600)
        }
        // 还没有重置时，失败了也不用急着重试
        #expect(delay(state(failures: 1, resetsAt: start + 3000)) == 3015)
        #expect(delay(state(failures: 1)) == nil)
        // 启动后还没有查过的仍要查一次
        #expect(delay(QuotaState(provider: sample)) == 0)
    }

    @Test func 单独覆盖间隔() throws {
        let policy = RefreshPolicy(global: .fiveMinutes, overrides: [sample: .oneMinute])
        #expect(policy.interval(for: sample) == .oneMinute)
        #expect(policy.interval(for: ProviderID(rawValue: "other")) == .fiveMinutes)
        #expect(try JSONDecoder().decode(RefreshPolicy.self, from: JSONEncoder().encode(policy)) == policy)
    }
}

/// 可以控制何时返回、返回什么的额度来源。
private actor FakeSource: QuotaSource {
    private var results: [Result<QuotaSnapshot, QuotaError>]
    private(set) var calls = 0
    private var gate: CheckedContinuation<Void, Never>?
    /// 第几次调用需要等待 `open()`，其余调用立即返回
    private let blockedCall: Int?

    init(_ results: [Result<QuotaSnapshot, QuotaError>], blockedCall: Int? = nil) {
        self.results = results
        self.blockedCall = blockedCall
    }

    func fetch() async throws(QuotaError) -> QuotaSnapshot {
        calls += 1
        if calls == blockedCall { await withCheckedContinuation { gate = $0 } }
        return try (results.count > 1 ? results.removeFirst() : results[0]).get()
    }

    func open() { gate?.resume(); gate = nil }
}

/// 手动推进的时钟：记录每次等待的时长，由测试决定何时到点。
private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = start
    private var waiters: [(UUID, Date, CheckedContinuation<Void, any Error>)] = []

    var now: Date { lock.withLock { current } }
    var pendingDelays: [TimeInterval] {
        lock.withLock { waiters.map { $0.1.timeIntervalSince(current) }.sorted() }
    }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.withLock {
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    waiters.append((id, current + seconds, continuation))
                }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return nil }
                return waiters.remove(at: index).2
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func advance(_ seconds: TimeInterval) {
        let due = lock.withLock {
            current += seconds
            let due = waiters.filter { $0.1 <= current }
            waiters.removeAll { $0.1 <= current }
            return due
        }
        for waiter in due { waiter.2.resume() }
    }
}

private func eventually(_ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<400 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("等待超时", sourceLocation: sourceLocation)
}

@Suite(.timeLimit(.minutes(1))) struct QuotaSchedulerTests {
    private func make(
        _ sources: [FakeSource], clock: FakeClock, interval: RefreshInterval = .fiveMinutes
    ) -> QuotaScheduler {
        let providers = sources.enumerated().map { index, source in
            let id = index == 0 ? sample : ProviderID(rawValue: "sample\(index)")
            return ProviderDescriptor(id: id, displayName: id.rawValue, quota: source)
        }
        return QuotaScheduler(
            providers: providers, policy: RefreshPolicy(global: interval), stagger: 2,
            now: { clock.now }, sleep: { try await clock.sleep($0) }
        )
    }

    @Test func 按间隔持续查询并错开启动() async {
        let clock = FakeClock()
        let sources = [FakeSource([.success(snapshot())]), FakeSource([.success(snapshot())])]
        let scheduler = make(sources, clock: clock)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0, 2] }
        clock.advance(0)
        await eventually { await sources[0].calls == 1 && clock.pendingDelays == [2, 300] }
        #expect(await sources[1].calls == 0)
        clock.advance(2)
        await eventually { await sources[1].calls == 1 && clock.pendingDelays == [298, 300] }
        clock.advance(298)
        await eventually { await sources[0].calls == 2 }
    }

    @Test func 手动刷新合并到自动查询并重置退避() async {
        let clock = FakeClock()
        let source = FakeSource([.failure(.network)], blockedCall: 2)
        let scheduler = make([source], clock: clock)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { clock.pendingDelays == [300] }
        clock.advance(300)
        await eventually { await source.calls == 2 }
        #expect(await scheduler.allStates[0].consecutiveFailures == 1)

        // 自动查询进行中时手动刷新。失败次数归零，说明手动刷新已经合并进来
        async let manual = scheduler.refresh(sample)
        await eventually { await scheduler.allStates[0].consecutiveFailures == 0 }
        await source.open()
        #expect(await manual?.consecutiveFailures == 1)
        #expect(await source.calls == 2)
        await eventually { clock.pendingDelays == [300] }
    }

    @Test func 失败时保留旧数据并在成功后恢复() async {
        let clock = FakeClock()
        let source = FakeSource([
            .success(snapshot()), .failure(.network), .failure(.timedOut), .success(snapshot()),
        ])
        let scheduler = make([source], clock: clock)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { clock.pendingDelays == [300] }
        clock.advance(300)
        await eventually { await source.calls == 2 && clock.pendingDelays == [300] }
        let failed = await scheduler.allStates[0]
        #expect(failed.isStale && failed.error == .network && failed.snapshot != nil)
        clock.advance(300)
        await eventually { await source.calls == 3 && clock.pendingDelays == [600] }
        clock.advance(600)
        await eventually { await source.calls == 4 && clock.pendingDelays == [300] }
        let recovered = await scheduler.allStates[0]
        #expect(recovered.error == nil && recovered.consecutiveFailures == 0)
    }

    @Test func 停止后不再查询且重新开始时补查() async {
        let clock = FakeClock()
        let source = FakeSource([.success(snapshot())])
        let scheduler = make([source], clock: clock)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { clock.pendingDelays == [300] }
        await scheduler.stop()
        await eventually { clock.pendingDelays.isEmpty }
        clock.advance(4000)
        #expect(await source.calls == 1)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { await source.calls == 2 }
    }

    @Test func 休眠时停止定时查询且醒来后补查() async {
        let clock = FakeClock()
        let source = FakeSource([.success(snapshot())])
        let scheduler = make([source], clock: clock)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { clock.pendingDelays == [300] }
        await scheduler.setDormant(true)
        await eventually { clock.pendingDelays.isEmpty }
        // 还没到期时查看额度不查询
        await scheduler.refreshOverdue()
        clock.advance(4000)
        #expect(await source.calls == 1)
        // 到期后查看时补查一次，之后继续休眠
        await scheduler.refreshOverdue()
        await eventually { await source.calls == 2 }
        await eventually { await scheduler.allStates[0].isRefreshing == false }
        #expect(clock.pendingDelays.isEmpty)
        // 系统唤醒后还在等网络时，打开面板也要补查
        await scheduler.stop()
        clock.advance(4000)
        await scheduler.refreshOverdue()
        await eventually { await source.calls == 3 }
        await eventually { await scheduler.allStates[0].isRefreshing == false }
        // 系统唤醒时仍在休眠，不补查
        clock.advance(4000)
        await scheduler.start()
        #expect(await scheduler.allStates[0].nextRefreshAt == nil)
        await scheduler.setDormant(false)
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { await source.calls == 4 && clock.pendingDelays == [300] }
    }

    @Test func 停用的工具不能单独刷新且手动模式重新启用会查询() async {
        let source = FakeSource([.success(snapshot())])
        let scheduler = make([source], clock: FakeClock(), interval: .manual)
        await scheduler.start()
        await scheduler.setDisabled([sample])
        #expect(await scheduler.refresh(sample)?.lastAttemptAt == nil)
        #expect(await source.calls == 0)
        await scheduler.setDisabled([])
        await eventually { await source.calls == 1 }
    }

    @Test func 配置变化时不采用旧查询的结果() async {
        let source = FakeSource([.failure(.network), .success(snapshot())], blockedCall: 1)
        let scheduler = make([source], clock: FakeClock(), interval: .manual)
        async let old = scheduler.refresh(sample)
        await eventually { await source.calls == 1 }
        async let new = scheduler.refreshAfterChange(sample)
        try? await Task.sleep(for: .milliseconds(20))
        await source.open()
        #expect(await new?.snapshot != nil)
        _ = await old
        let state = await scheduler.allStates[0]
        #expect(await source.calls == 2)
        #expect(state.error == nil && state.consecutiveFailures == 0 && !state.isRefreshing)
    }

    @Test func 停用后不再查询且重新启用时补查() async {
        let clock = FakeClock()
        let sources = [FakeSource([.success(snapshot())]), FakeSource([.success(snapshot())])]
        let scheduler = make(sources, clock: clock)
        await scheduler.setDisabled([sample])
        await scheduler.start()
        await eventually { clock.pendingDelays == [2] }
        await scheduler.refreshAll()
        #expect(await sources[0].calls == 0)
        #expect(await sources[1].calls == 1)
        await scheduler.setDisabled([])
        // 立即查询，不等定时安排
        await eventually { await sources[0].calls == 1 && clock.pendingDelays == [300, 300] }
    }

    @Test func 修改频率立即生效() async {
        let clock = FakeClock()
        let source = FakeSource([.success(snapshot())])
        let scheduler = make([source], clock: clock)
        await scheduler.start()
        await eventually { clock.pendingDelays == [0] }
        clock.advance(0)
        await eventually { clock.pendingDelays == [300] }
        await scheduler.setPolicy(RefreshPolicy(global: .oneMinute))
        await eventually { clock.pendingDelays == [60] }
        await scheduler.setPolicy(RefreshPolicy(global: .manual))
        await eventually { clock.pendingDelays.isEmpty }
        #expect(await scheduler.allStates[0].nextRefreshAt == nil)
    }

    @Test func 订阅后立即收到当前状态() async {
        let source = FakeSource([.success(snapshot())])
        let scheduler = make([source], clock: FakeClock(), interval: .manual)
        var updates = await scheduler.updates().makeAsyncIterator()
        #expect(await updates.next()?.lastAttemptAt == nil)
        await scheduler.refresh(sample)
        #expect(await updates.next()?.isRefreshing == true)
        #expect(await updates.next()?.snapshot != nil)
    }
}
