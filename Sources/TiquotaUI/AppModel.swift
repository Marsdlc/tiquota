import AppKit
import Observation
import TiquotaCore
import TiquotaProviders

/// 应用状态。把数据层的更新汇总到主线程，供界面使用。
@MainActor @Observable
final class AppModel {
    private(set) var providers: [ProviderDescriptor] = []
    private(set) var states: [ProviderID: QuotaState] = [:]
    private(set) var live = LiveSnapshot.empty
    private(set) var todayCost: UsageSummary?
    /// 数据库无法使用时的说明，不影响额度功能
    private(set) var problem: String?

    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: defaults)
            Task { await applySettings(previous: oldValue) }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let environment = CommandEnvironment.shared
    @ObservationIgnored private var scheduler: QuotaScheduler?
    @ObservationIgnored private var store: UsageStore?
    @ObservationIgnored private var systemEvents: SystemEvents?
    @ObservationIgnored private var costTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = AppSettings.load(from: defaults)
    }

    func start() async {
        providers = await ProviderRegistry.all(environment: environment)
        for (id, path) in settings.executablePaths { await setExecutable(path, for: id) }
        await startQuota()
        await startUsage()
    }

    func displayInput(now: Date) -> DisplayInput {
        DisplayInput(
            providers: providers.map { ($0.id, $0.displayName, $0.command) }, states: states, live: live,
            todayCost: todayCost, problem: problem, settings: settings, now: now)
    }

    // MARK: - 额度

    private func startQuota() async {
        let scheduler = QuotaScheduler(providers: providers, policy: settings.refresh)
        self.scheduler = scheduler
        await scheduler.setDisabled(settings.disabledProviders)
        let updates = await scheduler.updates()
        Task { [weak self] in
            for await state in updates { self?.states[state.provider] = state }
        }
        await scheduler.start()
        // 手动模式不会自动查询，启动时也要先取一次，否则面板是空的
        for provider in providers
        where settings.refresh.interval(for: provider.id) == .manual && !settings.disabledProviders.contains(provider.id) {
            Task { await scheduler.refresh(provider.id) }
        }
        systemEvents = SystemEvents(
            onSleep: { await scheduler.stop() },
            // 再次开始时会补查已经到期的
            onReady: { await scheduler.start() },
            // 断网期间失败的，不等退避时间，联网后立即重试
            onReconnect: { [weak self] in await self?.retryNetworkFailures() })
    }

    func refresh() {
        guard let scheduler else { return }
        Task { await scheduler.refreshAll() }
    }

    private func retryNetworkFailures() async {
        for state in states.values where !settings.disabledProviders.contains(state.provider) {
            if [.network, .timedOut].contains(state.error) { await scheduler?.refresh(state.provider) }
        }
    }

    private func applySettings(previous: AppSettings) async {
        await scheduler?.setPolicy(settings.refresh)
        await scheduler?.setDisabled(settings.disabledProviders)
        for provider in providers where settings.executablePaths[provider.id] != previous.executablePaths[provider.id] {
            await setExecutable(settings.executablePaths[provider.id], for: provider.id)
            await scheduler?.refresh(provider.id)
        }
    }

    private func setExecutable(_ path: String?, for id: ProviderID) async {
        guard let command = providers.first(where: { $0.id == id })?.command else { return }
        await environment.setOverride(path.map { URL(filePath: $0) }, for: command)
    }

    // MARK: - 用量和速率

    private func startUsage() async {
        let store: UsageStore
        do {
            store = try AppPaths.openStore()
        } catch {
            problem = "无法打开数据库：\(error)"
            return
        }
        self.store = store
        await updateCost()

        let updater = AppPaths.pricingUpdater()
        let ingestor = LogIngestor(sources: providers.compactMap(\.logs), store: store, catalog: await updater.catalog)
        let monitor = LiveMonitor()
        let snapshots = await monitor.updates()
        Task { [weak self] in
            for await snapshot in snapshots { self?.live = snapshot }
        }
        Task.detached(priority: .utility) { [weak self] in
            await ingestor.watch(onLive: { await monitor.apply($0) }, onScan: { [weak self] result in
                Task { [weak self] in await self?.scanFinished(result) }
            })
        }
        Task.detached(priority: .utility) { [weak self] in
            // 每小时检查一次，价格表满 24 小时才会真正下载
            while !Task.isCancelled {
                if await updater.refresh().contains(where: { $0.result == .updated }) {
                    _ = try? await ingestor.setCatalog(await updater.catalog)
                    await self?.updateCost()
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            Task { [weak self] in await self?.updateCost() }
        }
    }

    private func scanFinished(_ result: Result<ScanReport, any Error>) {
        switch result {
        case .failure(let error): problem = "无法保存用量：\(error)"
        case .success:
            problem = nil
            // 工作时每几秒就有新内容，合并成每秒最多查询一次
            guard costTask == nil else { return }
            costTask = Task {
                try? await Task.sleep(for: .seconds(1))
                costTask = nil
                await updateCost()
            }
        }
    }

    private func updateCost() async {
        guard let store else { return }
        let today = Calendar.current.startOfDay(for: Date())
        do {
            todayCost = UsageSummary.total(of: try await store.summarize(by: .provider, from: today), key: "今日")
        } catch {
            problem = "无法读取用量：\(error)"
        }
    }
}
