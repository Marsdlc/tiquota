import Foundation

/// 按设定的频率查询各家额度，并向订阅者广播状态。
public actor QuotaScheduler {
    private let sources: [ProviderID: any QuotaSource]
    private let order: [ProviderID]
    private let stagger: TimeInterval
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    private var policy: RefreshPolicy
    private var states: [ProviderID: QuotaState]
    private var timers: [ProviderID: Task<Void, Never>] = [:]
    private var inFlight: [ProviderID: Task<QuotaState, Never>] = [:]
    private var subscribers: [UUID: AsyncStream<QuotaState>.Continuation] = [:]
    private var isRunning = false
    /// 长时间没有会话，不再按间隔查询
    private var isDormant = false
    private var disabled: Set<ProviderID> = []
    /// 配置已经变化，进行中的查询结果作废
    private var outdated: Set<ProviderID> = []

    /// - Parameter stagger: 启动和唤醒时，相邻两家之间错开的秒数
    public init(
        providers: [ProviderDescriptor],
        policy: RefreshPolicy = RefreshPolicy(),
        stagger: TimeInterval = 2
    ) {
        self.init(
            providers: providers, policy: policy, stagger: stagger,
            now: { Date() },
            sleep: { try await Task.sleep(for: .seconds($0)) }
        )
    }

    init(
        providers: [ProviderDescriptor],
        policy: RefreshPolicy,
        stagger: TimeInterval,
        now: @escaping @Sendable () -> Date,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void
    ) {
        let available = providers.compactMap { provider in provider.quota.map { (provider.id, $0) } }
        self.order = available.map(\.0)
        self.sources = Dictionary(uniqueKeysWithValues: available)
        self.states = Dictionary(uniqueKeysWithValues: available.map { ($0.0, QuotaState(provider: $0.0)) })
        self.policy = policy
        self.stagger = stagger
        self.now = now
        self.sleep = sleep
    }

    /// 当前全部状态，按注册顺序排列。
    public var allStates: [QuotaState] { order.compactMap { states[$0] } }

    /// 订阅状态变化。订阅后立即收到一次当前状态。
    public func updates() -> AsyncStream<QuotaState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: QuotaState.self)
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        for state in allStates { continuation.yield(state) }
        return stream
    }

    // MARK: - 自动刷新

    /// 开始自动刷新。系统唤醒后再次调用，会补查已经到期的工具。
    public func start() {
        isRunning = true
        for (index, id) in order.enumerated() { schedule(id, extraDelay: Double(index) * stagger) }
    }

    /// 停止自动刷新，例如系统睡眠时。进行中的查询会继续完成，手动刷新仍然可用。
    public func stop() {
        isRunning = false
        for id in order { schedule(id) }
    }

    /// 休眠时只在窗口重置后查询，手动刷新仍然可用。醒来后立即补查已经到期的工具。
    public func setDormant(_ dormant: Bool) {
        guard isDormant != dormant else { return }
        isDormant = dormant
        for (index, id) in order.enumerated() where inFlight[id] == nil {
            schedule(id, extraDelay: Double(index) * stagger)
        }
    }

    /// 休眠时用户查看额度，补查按正常间隔已经到期的工具，之后继续休眠。
    /// 唤醒后还在等网络时也查询，失败的会在联网后重试。
    public func refreshOverdue() {
        guard isDormant else { return }
        let current = now()
        for id in order where !disabled.contains(id) && inFlight[id] == nil {
            guard let state = states[id],
                  let next = RefreshPlanner.nextRefresh(for: state, interval: policy.interval(for: id), now: current),
                  next <= current else { continue }
            Task { await self.query(id, resetBackoff: false) }
        }
    }

    public func setPolicy(_ newPolicy: RefreshPolicy) {
        policy = newPolicy
        for id in order where inFlight[id] == nil { schedule(id) }
    }

    /// 停用的工具不再查询，已有的数据保留。
    public func setDisabled(_ providers: Set<ProviderID>) {
        let enabled = disabled.subtracting(providers)
        disabled = providers
        for id in order where inFlight[id] == nil { schedule(id) }
        // 重新启用后立即查询。手动模式没有定时安排，不主动查会一直没有数据
        for id in order where enabled.contains(id) && isRunning {
            Task { await self.refresh(id) }
        }
    }

    private func schedule(_ id: ProviderID, extraDelay: TimeInterval = 0) {
        timers.removeValue(forKey: id)?.cancel()
        guard var state = states[id] else { return }
        let current = now()
        let next = isRunning && !disabled.contains(id)
            ? RefreshPlanner.nextRefresh(for: state, interval: policy.interval(for: id), isDormant: isDormant, now: current)
            : nil
        if state.nextRefreshAt != next {
            state.nextRefreshAt = next
            publish(state)
        }
        guard let next else { return }
        // 已经到期的才需要错开；还没到期的本来就不会同时触发
        let delay = next > current ? next.timeIntervalSince(current) : extraDelay
        timers[id] = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.timerFired(id)
        }
    }

    private func timerFired(_ id: ProviderID) async {
        timers[id] = nil
        guard isRunning else { return }
        await query(id, resetBackoff: false)
    }

    // MARK: - 查询

    /// 手动刷新。已有查询在进行时，等待它的结果，不重复启动。
    @discardableResult
    public func refresh(_ id: ProviderID) async -> QuotaState? {
        await query(id, resetBackoff: true)
    }

    /// 配置变化后重新查询，例如换了可执行文件。进行中的查询用的是旧配置，不采用它的结果。
    @discardableResult
    public func refreshAfterChange(_ id: ProviderID) async -> QuotaState? {
        while let running = inFlight[id] {
            outdated.insert(id)
            _ = await running.value
        }
        return await query(id, resetBackoff: true)
    }

    public func refreshAll() async {
        await withTaskGroup(of: Void.self) { group in
            for id in order where !disabled.contains(id) {
                group.addTask { await self.refresh(id) }
            }
        }
    }

    @discardableResult
    private func query(_ id: ProviderID, resetBackoff: Bool) async -> QuotaState? {
        guard let source = sources[id], var state = states[id] else { return nil }
        // 所有查询都经过这里，排队中的定时任务也不会绕过停用状态
        guard !disabled.contains(id) else { return state }
        if let running = inFlight[id] {
            // 合并到进行中的查询时，手动刷新同样要重置退避
            if resetBackoff { states[id]?.consecutiveFailures = 0 }
            return await running.value
        }

        timers.removeValue(forKey: id)?.cancel()
        if resetBackoff { state.consecutiveFailures = 0 }
        state.isRefreshing = true
        state.lastStartedAt = now()
        state.nextRefreshAt = nil
        publish(state)

        // 独立任务：某个调用方取消时，不影响其他正在等待的调用方
        let task = Task {
            let result: Result<QuotaSnapshot, QuotaError>
            do throws(QuotaError) {
                result = .success(try await source.fetch())
            } catch {
                result = .failure(error)
            }
            return self.complete(id, with: result)
        }
        inFlight[id] = task
        return await task.value
    }

    private func complete(_ id: ProviderID, with result: Result<QuotaSnapshot, QuotaError>) -> QuotaState {
        var state = states[id] ?? QuotaState(provider: id)
        inFlight[id] = nil
        state.isRefreshing = false
        if outdated.remove(id) != nil {
            publish(state)
            return state
        }
        state.lastAttemptAt = now()
        switch result {
        case .success(let snapshot):
            state.snapshot = snapshot
            state.error = nil
            state.consecutiveFailures = 0
        case .failure(let error):
            state.error = error
            state.consecutiveFailures += 1
        }
        publish(state)
        schedule(id)
        return states[id] ?? state
    }

    private func publish(_ state: QuotaState) {
        states[state.provider] = state
        for continuation in subscribers.values { continuation.yield(state) }
    }

    private func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
    }
}
