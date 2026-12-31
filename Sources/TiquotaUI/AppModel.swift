import AppKit
import Observation
import TiquotaCore
import TiquotaProviders

/// 应用状态。把数据层的更新汇总到主线程，供界面使用。
@MainActor @Observable
final class AppModel {
    var providers: [ProviderDescriptor] = []
    private(set) var states: [ProviderID: QuotaState] = [:]
    private(set) var live = LiveSnapshot.empty
    private(set) var todayCost: UsageSummary?
    /// 活跃会话的标题。可能来自提示词，只留在内存里
    var titles: [LiveSession.ID: String] = [:]
    /// 活跃会话的累计 token
    private(set) var sessionTokens: [LiveSession.ID: Int] = [:]
    /// 用量页的统计，打开用量页时才读取
    private var report: UsageReport?
    /// 用量每次变化后加 1，明细窗口据此重新读取
    var usageVersion = 0
    var prices: PriceState?
    /// 长时间没有会话，已暂停自动刷新额度
    private(set) var isDormant = false
    /// 数据库无法使用时的说明，不影响额度功能
    private(set) var problem: String?
    /// 无法读取的日志文件数，大于 0 时统计不完整
    private(set) var unreadableFiles = 0

    /// 数据库的大小和内容，打开设置的“数据”页时才读取
    private(set) var storage: StorageInfo?
    private(set) var isRescanning = false
    private(set) var rescanResult: String?
    let updates: UpdateModel
    /// 当前是否有灵动岛可以显示提醒
    var hasIsland = false

    var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: defaults)
            updateDormancy()
            updates.setAutomatic(settings.checksForUpdates)
            Task { await applySettings(previous: oldValue) }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let environment = CommandEnvironment.shared
    @ObservationIgnored private var scheduler: QuotaScheduler?
    @ObservationIgnored var store: UsageStore?
    @ObservationIgnored private var updater: PricingUpdater?
    @ObservationIgnored private var ingestor: LogIngestor?
    /// 价格表已更新，但还没有成功补算
    @ObservationIgnored private var needsRepricing = false
    @ObservationIgnored private var systemEvents: SystemEvents?
    @ObservationIgnored private var costTask: Task<Void, Never>?
    /// 正在显示用量页的面板数
    @ObservationIgnored private var usageViewers = 0
    @ObservationIgnored private var titleTask: Task<Void, Never>?
    /// 读取标题期间又有变化，完成后要再读一次
    @ObservationIgnored private var needsTitles = false
    @ObservationIgnored private let monitor = LiveMonitor()
    @ObservationIgnored private var reconnectedAt: Date?
    /// 从什么时候开始没有会话，有会话时为 nil
    @ObservationIgnored private var idleSince: ContinuousClock.Instant?
    /// 已经开始监听会话。数据库无法使用时不知道有没有会话，不能休眠
    @ObservationIgnored private var isTrackingSessions = false
    @ObservationIgnored private var dormancyTask: Task<Void, Never>?
    /// 开发时缩短休眠前的等待时间，方便核对
    @ObservationIgnored var dormancyOverride: Duration?
    /// 两种提醒方式分别记录，其中一种暂时无法显示时，不影响另一种
    @ObservationIgnored private var alerts: [AlertChannel: QuotaAlertTracker]
    /// 用来判断提醒的额度，以及已知最新的采集时间
    @ObservationIgnored private var alertSnapshots: [ProviderID: (snapshot: QuotaSnapshot, capturedAt: Date?)] = [:]
    /// 正在显示的提醒对应的记录，显示完才保存
    @ObservationIgnored private var pendingAlerts: [AlertChannel: QuotaAlertTracker] = [:]
    /// 额度、提醒设置或通知权限变化后调用
    @ObservationIgnored var onAlertsChanged: () -> Void = {}
    @ObservationIgnored var onTestAlert: () -> Void = {}

    init(defaults: UserDefaults = .standard, updates: UpdateModel? = nil) {
        self.defaults = defaults
        self.updates = updates ?? UpdateModel()
        settings = AppSettings.load(from: defaults)
        alerts = defaults.data(forKey: Self.alertsKey)
            .flatMap { try? JSONDecoder().decode([AlertChannel: QuotaAlertTracker].self, from: $0) } ?? [:]
    }

    func start() async {
        updates.setAutomatic(settings.checksForUpdates)
        providers = await ProviderRegistry.all(environment: environment)
        for (id, path) in settings.executablePaths { await setExecutable(path, for: id) }
        await startQuota()
        await startUsage()
    }

    /// 有没有可以显示的会话
    var hasSessions: Bool { live.sessions.contains { !settings.disabledProviders.contains($0.id.provider) } }

    func displayInput(now: Date) -> DisplayInput {
        DisplayInput(
            providers: providers.map {
                ProviderInfo(id: $0.id, name: $0.displayName, command: $0.command, hasUsage: $0.logs != nil)
            }, states: states, live: live, titles: titles, sessionTokens: sessionTokens, todayCost: todayCost, problem: problem, unreadableFiles: unreadableFiles, isDormant: isDormant, settings: settings, now: now)
    }

    // MARK: - 额度

    private func startQuota() async {
        let scheduler = QuotaScheduler(providers: providers, policy: settings.refresh)
        self.scheduler = scheduler
        await scheduler.setDisabled(settings.disabledProviders)
        let updates = await scheduler.updates()
        Task { [weak self] in
            for await state in updates { self?.quotaChanged(state) }
        }
        await scheduler.start()
        // 手动模式不会自动查询，启动时也要先取一次，否则面板是空的
        for provider in providers
        where settings.refresh.interval(for: provider.id) == .manual && !settings.disabledProviders.contains(provider.id) {
            Task { await scheduler.refresh(provider.id) }
        }
        systemEvents = SystemEvents(
            onSleep: { await scheduler.stop() },
            onReady: { [weak self] in
                // 先判断是否休眠，再补查已经到期的
                self?.updateDormancy()
                await scheduler.setDormant(self?.isDormant == true)
                await scheduler.start()
            },
            onReconnect: { [weak self] in
                guard let self else { return }
                reconnectedAt = Date()
                states.values.forEach(retryIfReconnected)
            })
    }

    func refresh() {
        guard let scheduler else { return }
        Task { await scheduler.refreshAll() }
    }

    /// 检查单个工具。
    func refresh(_ id: ProviderID) {
        guard let scheduler else { return }
        Task { await scheduler.refresh(id) }
    }

    // MARK: - 休眠

    /// 根据没有会话的时长决定是否休眠。会话、设置变化和到时间后调用。
    func updateDormancy(now: ContinuousClock.Instant = .now) {
        dormancyTask?.cancel()
        dormancyTask = nil
        guard isTrackingSessions, !hasSessions else {
            idleSince = nil
            return setDormant(false)
        }
        let start = idleSince ?? now
        idleSince = start
        guard let delay = settings.dormancyDelay.duration else { return setDormant(false) }
        let end = start + (dormancyOverride ?? delay)
        setDormant(now >= end)
        guard !isDormant else { return }
        dormancyTask = Task { [weak self] in
            // 这个时钟在系统睡眠时也会走，不受修改系统时间影响
            try? await Task.sleep(until: end, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.updateDormancy()
        }
    }

    private func setDormant(_ dormant: Bool) {
        guard isDormant != dormant else { return }
        isDormant = dormant
        // 连续变化时，每次都以最新的状态为准
        Task { await scheduler?.setDormant(isDormant) }
    }

    /// 打开面板时调用。休眠时额度可能已经很旧，补查一次。
    func boardOpened() {
        preloadReport()
        guard isDormant, let scheduler else { return }
        Task { await scheduler.refreshOverdue() }
    }

    func quotaChanged(_ state: QuotaState) {
        let previous = states.updateValue(state, forKey: state.provider)
        retryIfReconnected(state)
        guard let snapshot = state.snapshot, snapshot != previous?.snapshot else { return }
        // CLI 可能返回更早的缓存，不能盖过新的数据，否则之后会按旧额度提醒
        let latest = alertSnapshots[state.provider]
        if let captured = snapshot.capturedAt, let last = latest?.capturedAt, captured < last {} else {
            alertSnapshots[state.provider] = (snapshot, snapshot.capturedAt ?? latest?.capturedAt)
        }
        onAlertsChanged()
        if let store { Task { try? await store.saveQuota(snapshot) } }
    }

    /// 断网期间开始的查询失败后，联网时立即重试，不等退避时间。
    /// 网络可能先恢复、查询随后才报错，所以联网时和收到结果时都要检查。
    private func retryIfReconnected(_ state: QuotaState) {
        guard let reconnectedAt, let startedAt = state.lastStartedAt, startedAt < reconnectedAt,
              !state.isRefreshing, state.error == .network || state.error == .timedOut else { return }
        refresh(state.provider)
    }

    // MARK: - 额度提醒

    enum AlertChannel: String, Codable, CaseIterable { case island, system }

    private static let alertsKey = "quotaAlerts"

    /// 取出下一条需要提醒的内容，没有时返回 nil。
    ///
    /// 能显示的时候才调用：内容由最新的额度算出，锁屏期间积压的旧情况不会再出现。
    /// 显示后必须调用 `finishAlert`，在那之前不算提醒过，下次还会返回。
    func nextAlert(_ channel: AlertChannel, now: Date = Date()) -> AlertContent? {
        guard isAlertEnabled(channel) else { return nil }
        let saved = alerts[channel] ?? QuotaAlertTracker()
        var tracker = saved
        for provider in providers where !settings.disabledProviders.contains(provider.id) {
            guard let snapshot = alertSnapshots[provider.id]?.snapshot else { continue }
            for window in snapshot.windows {
                guard let alert = tracker.update(
                    provider: provider.id, window: window, capturedAt: snapshot.capturedAt,
                    thresholds: settings.alertThresholds, now: now),
                    alert.kind != .recovered || settings.alertsOnRecovery else { continue }
                pendingAlerts[channel] = tracker
                return AlertContent(alert, name: provider.displayName, now: now)
            }
        }
        if tracker != saved { saveAlerts(tracker, for: channel) }
        return nil
    }

    /// - Parameter shown: 用户是否有机会看到。没看到的之后会再次提醒
    func finishAlert(_ channel: AlertChannel, shown: Bool) {
        if let tracker = pendingAlerts.removeValue(forKey: channel), shown { saveAlerts(tracker, for: channel) }
    }

    /// 设置变化后，正在显示的提醒是否仍然适用。
    func allowsAlert(of provider: ProviderID, _ channel: AlertChannel) -> Bool {
        isAlertEnabled(channel) && !settings.disabledProviders.contains(provider)
    }

    private func isAlertEnabled(_ channel: AlertChannel) -> Bool {
        settings.alertsEnabled && (channel == .island ? settings.alertsInIsland : settings.alertsInSystem)
    }

    private func saveAlerts(_ tracker: QuotaAlertTracker, for channel: AlertChannel) {
        alerts[channel] = tracker
        saveAlerts()
    }

    private func saveAlerts() {
        if let data = try? JSONEncoder().encode(alerts) { defaults.set(data, forKey: Self.alertsKey) }
    }

    /// 一条示例，让用户看到提醒的样子。
    var sampleAlert: AlertContent? {
        providers.first { !settings.disabledProviders.contains($0.id) }.map {
            AlertContent(
                id: "test", provider: $0.id, title: "\($0.displayName) 5 小时额度剩余 10%", detail: "这是一条测试提醒", remaining: 10)
        }
    }

    // MARK: - 数据管理

    var canRescan: Bool { ingestor != nil && !isRescanning }

    func loadStorage() async {
        guard let store, let info = try? await store.storageInfo() else { return }
        if storage != info { storage = info }
    }

    func rescan() async {
        guard let ingestor, !isRescanning else { return }
        isRescanning = true
        rescanResult = nil
        do {
            let report = try await ingestor.rescan()
            unreadableFiles = await ingestor.unreadableFiles.count
            problem = nil
            rescanResult = "已重新读取 \(report.parsedFiles.formatted()) 个日志文件"
                + (report.failedFiles.isEmpty ? "" : "，\(report.failedFiles.count) 个无法读取")
        } catch {
            rescanResult = "没有完成：\(error)"
        }
        isRescanning = false
        await updateCost()
        await updateSessionTokens()
        await loadStorage()
    }

    private func applySettings(previous: AppSettings) async {
        if !settings.alertsEnabled, previous.alertsEnabled {
            // 重新打开时按当时的额度重新判断
            alerts = [:]
            pendingAlerts = [:]
            saveAlerts()
        }
        onAlertsChanged()
        await scheduler?.setPolicy(settings.refresh)
        await scheduler?.setDisabled(settings.disabledProviders)
        if settings.disabledProviders != previous.disabledProviders {
            await monitor.setExcluded(settings.disabledProviders)
            await updateCost()
        }
        for provider in providers where settings.executablePaths[provider.id] != previous.executablePaths[provider.id] {
            await setExecutable(settings.executablePaths[provider.id], for: provider.id)
            await scheduler?.refreshAfterChange(provider.id)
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
        self.updater = updater
        let ingestor = LogIngestor(sources: providers.compactMap(\.logs), store: store, catalog: await updater.catalog)
        self.ingestor = ingestor
        await loadPrices()
        let monitor = monitor
        await monitor.setExcluded(settings.disabledProviders)
        let snapshots = await monitor.updates()
        Task { [weak self] in
            for await snapshot in snapshots { self?.liveChanged(snapshot) }
        }
        Task.detached(priority: .utility) { [weak self] in
            await ingestor.watch(onLive: { await monitor.apply($0) }, onScan: { [weak self] result in
                Task { [weak self] in await self?.scanFinished(result, unreadable: await ingestor.unreadableFiles.count) }
            })
        }
        Task(priority: .utility) { [weak self] in
            // 每小时检查一次，价格表满 24 小时才会真正下载
            while !Task.isCancelled {
                await self?.updatePrices()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        // 日期或时区变化后，每天的用量要重新划分
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                NSTimeZone.resetSystemTimeZone()
                tzset()
                Task { [weak self] in await self?.updateCost() }
            }
        }
    }

    // MARK: - 价格

    struct PriceState {
        var catalog: PricingCatalog
        /// 最近一次确认有效的时间，只有内置价格时为 nil
        var checkedAt: Date?
        var isUpdating = false
        var error: String?
    }

    private func loadPrices() async {
        guard let updater else { return }
        let (catalog, checkedAt) = (await updater.catalog, await updater.checkedAt)
        if prices == nil { prices = PriceState(catalog: catalog) }
        prices?.catalog = catalog
        prices?.checkedAt = checkedAt
    }

    /// - Parameter force: 用户要求立即更新，不等 24 小时
    func updatePrices(force: Bool = false) async {
        guard let updater, let ingestor, prices?.isUpdating != true else { return }
        prices?.isUpdating = true
        defer { prices?.isUpdating = false }
        let outcomes = await updater.refresh(force: force)
        if outcomes.contains(where: { $0.result == .updated }) { needsRepricing = true }
        var failures = outcomes.compactMap { outcome -> String? in
            guard case .failed(let reason) = outcome.result else { return nil }
            return "\(outcome.source.rawValue)：\(reason)"
        }
        let retries = needsRepricing
        if needsRepricing {
            do {
                // 只为之前没有价格的请求补算，已有的成本不变
                try await ingestor.setCatalog(await updater.catalog)
                needsRepricing = false
                await updateCost()
            } catch {
                // 价格表已经保存，之后不会再下载，所以要记住下次重试
                failures.append("补算成本：\(error)")
            }
        }
        await loadPrices()
        // 没到更新时间时什么也没做，保留上次的结果
        if !outcomes.isEmpty || retries { prices?.error = failures.isEmpty ? nil : failures.joined(separator: "\n") }
    }

    /// 收到会话状态，包括开始监听时的第一次。
    func liveChanged(_ snapshot: LiveSnapshot) {
        isTrackingSessions = true
        let hasNewSession = !Set(snapshot.sessions.map(\.id)).isSubset(of: live.sessions.map(\.id))
        live = snapshot
        updateDormancy()
        updateTitles()
        if hasNewSession { Task { await updateSessionTokens() } }
    }

    /// 标题会在会话进行中生成或修改，所以每次状态变化都检查。读取是增量的，同一时间只进行一次。
    func updateTitles() {
        guard titleTask == nil else {
            needsTitles = true
            return
        }
        let sessions = live.sessions
        let sources = Dictionary(uniqueKeysWithValues: providers.compactMap { item in item.titles.map { (item.id, $0) } })
        titleTask = Task {
            var result: [LiveSession.ID: String] = [:]
            for session in sessions {
                result[session.id] = await sources[session.id.provider]?.title(
                    of: session.id.sessionID, log: session.logPath.map { URL(filePath: $0) })
            }
            if titles != result { titles = result }
            titleTask = nil
            if needsTitles {
                needsTitles = false
                updateTitles()
            }
        }
    }

    /// 用量页显示时调用，返回后不再更新。
    func observeUsage() async {
        usageViewers += 1
        defer { usageViewers -= 1 }
        await updateReport()
        // 视图消失时任务会被取消
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
    }

    /// 工具、日期或时区已经变化时返回 nil，不显示旧的统计。
    func report(now: Date) -> UsageReport? {
        report.flatMap { $0.isValid(providers: enabledProviders, now: now) ? $0 : nil }
    }

    var enabledProviders: [ProviderID] {
        providers.map(\.id).filter { !settings.disabledProviders.contains($0) }
    }

    /// 打开面板时提前读取，切换到用量页时高度就能一次到位。
    private func preloadReport() {
        guard report(now: Date()) == nil else { return }
        Task { await updateReport(force: true) }
    }

    private func updateReport(force: Bool = false) async {
        guard force || usageViewers > 0, let store else { return }
        let enabled = enabledProviders, calendar = Calendar.local
        do {
            let rows = try await store.dailyUsage(providers: enabled)
            // 查询期间设置或时区变了，结果作废。变化的一方会再次触发查询
            guard enabled == enabledProviders, calendar == .local else { return }
            let result = UsageReport(rows, providers: enabled, now: Date(), calendar: calendar)
            if report != result { report = result }
        } catch {
            report = nil
            problem = "无法读取用量：\(error)"
        }
    }

    private func updateSessionTokens() async {
        guard let store, let tokens = try? await store.sessionTokens(live.sessions.map(\.id)) else { return }
        if sessionTokens != tokens { sessionTokens = tokens }
    }

    private func scanFinished(_ result: Result<ScanReport, any Error>, unreadable: Int) {
        unreadableFiles = unreadable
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
                await updateSessionTokens()
                // 只写入标题时，会话状态没有变化，不会触发上面的更新
                updateTitles()
            }
        }
    }

    private func updateCost() async {
        usageVersion += 1
        await updateReport()
        guard let store else { return }
        let today = Calendar.local.startOfDay(for: Date())
        // 与面板显示的工具保持一致
        let enabled = enabledProviders
        guard !enabled.isEmpty else { return todayCost = nil }
        do {
            todayCost = UsageSummary.total(
                of: try await store.summarize(by: .provider, from: today, providers: enabled), key: "今日")
        } catch {
            problem = "无法读取用量：\(error)"
        }
    }
}
