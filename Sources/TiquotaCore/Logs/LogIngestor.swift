import Foundation

public struct ScanReport: Sendable, Equatable {
    public var files = 0
    /// 有新内容、实际解析的文件数
    public var parsedFiles = 0
    public var events = 0
    /// 含有用量但无法解析的行数
    public var skippedLines = 0
    /// 无法读取的文件，下次扫描会重试
    public var failedFiles: [String] = []

    mutating func add(_ other: ScanReport) {
        files += other.files
        parsedFiles += other.parsedFiles
        events += other.events
        skippedLines += other.skippedLines
        failedFiles += other.failedFiles
    }
}

/// 增量读取本地会话日志，计算成本后写入数据库。
public actor LogIngestor {
    /// 弥补漏掉的文件事件
    static let fullScanInterval: TimeInterval = 10 * 60
    static let openFileDuration: TimeInterval = 86_400
    /// 每批处理的文件数。两批之间可以先处理刚刚变化的文件。
    static let batchSize = 12

    private struct Candidate: Sendable {
        let source: any SessionLogSource
        let path: String
        let inode: UInt64
        let size: Int64
        let modifiedAt: Double
        /// nil 表示从头解析
        let cursor: LogCursor?
        let replacing: Bool
    }

    private let sources: [any SessionLogSource]
    private let store: UsageStore
    private let vendors: [ProviderID: [String]]
    private var catalog: PricingCatalog
    private var records: [String: LogFileRecord]?
    private var lastJob: Task<ScanReport, any Error>?
    /// 目前仍无法读取的文件，成功读取或文件删除后移除
    public private(set) var unreadableFiles: Set<String> = []
    /// 每个监听者上次得知的无法读取的文件
    private var reportedUnreadable: [UUID: Set<String>] = [:]
    private var liveHandlers: [UUID: @Sendable (LiveUpdate) async -> Void] = [:]

    public init(sources: [any SessionLogSource], store: UsageStore, catalog: PricingCatalog) {
        self.sources = sources
        self.store = store
        self.catalog = catalog
        vendors = Dictionary(sources.map { ($0.provider, $0.priceVendors) }, uniquingKeysWith: { first, _ in first })
    }

    /// 更换价格表，并为之前未定价的事件补算成本。返回补上的数量。
    @discardableResult
    public func setCatalog(_ newCatalog: PricingCatalog) async throws -> Int {
        catalog = newCatalog
        let vendors = vendors
        return try await store.priceMissing { provider, model, tokens, tags in
            newCatalog.cost(model: model, tokens: tokens, tags: tags, vendors: vendors[provider] ?? [])
        }
    }

    /// 完整扫描全部目录，只处理新增或变化的内容。
    @discardableResult
    public func scan() async throws -> ScanReport {
        let files = listAllFiles()
        let report = try await processInBatches(files, restoresActivity: true)
        _ = try await enqueue { try await self.forgetMissingFiles(present: Set(files.map(\.1))) }
        return report
    }

    /// 从头解析全部日志，用新的结果替换原来的。源日志已删除的统计和没有变化的历史成本会保留。
    @discardableResult
    public func rescan() async throws -> ScanReport {
        // 与扫描排在同一个队列里，进行中的扫描不会把旧的读取记录写回来
        _ = try await enqueue {
            try await self.invalidateRecords()
            return ScanReport()
        }
        return try await scan()
    }

    private func invalidateRecords() async throws {
        try await store.invalidateFiles()
        records = nil
    }

    /// 持续监听并写入，直到任务取消。会先做一次完整扫描。
    /// - Parameters:
    ///   - onLive: 解析出新内容后立即调用，不等写入数据库
    ///   - onScan: 每次有新内容写入后调用
    public func watch(
        onLive: (@Sendable (LiveUpdate) async -> Void)? = nil,
        onScan: @escaping @Sendable (Result<ScanReport, any Error>) -> Void = { _ in }
    ) async {
        let id = UUID()
        liveHandlers[id] = onLive
        defer {
            liveHandlers[id] = nil
            reportedUnreadable[id] = nil
        }

        let (changes, continuation) = AsyncStream.makeStream(of: Set<String>.self)
        let openFiles = OpenFileWatcher { continuation.yield($0) }

        @Sendable func report(_ scan: () async throws -> ScanReport) async {
            do {
                let result = try await scan()
                // 无法读取的文件被删除后也要通知，否则提醒会一直留着
                let unreadableChanged = await unreadableChanged(for: id)
                openFiles.watch(await recentFiles())
                if result.parsedFiles > 0 || !result.failedFiles.isEmpty || unreadableChanged { onScan(.success(result)) }
            } catch {
                onScan(.failure(error))
            }
        }

        let (rescans, rescan) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        // 先开始监听再扫描，避免漏掉两者之间的变化
        let watcher = DirectoryWatcher(directories: watchedDirectories.map(\.path)) { change in
            switch change {
            case .files(let paths): continuation.yield(paths)
            case .needsFullScan: rescan.yield()
            }
        }
        // 完整扫描和增量更新分开进行，前者不会挡住后者
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    rescan.yield()
                    try? await Task.sleep(for: .seconds(Self.fullScanInterval))
                }
            }
            group.addTask { for await _ in rescans { await report { try await self.scan() } } }
            group.addTask {
                // 系统可能一次送来大量变化。各批变化分别处理，后到的不用等前面的全部完成
                await withDiscardingTaskGroup { group in
                    for await paths in changes {
                        group.addTask { await report { try await self.scan(paths: paths) } }
                    }
                }
            }
        }
        withExtendedLifetime(watcher) {}
    }

    /// 一天之内修改过的文件，最近的在前，可能还在被写入。
    ///
    /// 有附属文件时只监听附属文件。SQLite 的主文件不能额外打开：关闭时会解除本进程持有的文件锁。
    private func recentFiles() -> [String] {
        let recent = Date().timeIntervalSince1970 - Self.openFileDuration
        let sources = Dictionary(sources.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
        return (records ?? [:]).values.filter { $0.modifiedAt > recent }
            .sorted { $0.modifiedAt > $1.modifiedAt }.prefix(OpenFileWatcher.maximumFiles)
            .flatMap { record in
                let companions = sources[record.provider]?.companions(of: URL(filePath: record.path)) ?? []
                return companions.isEmpty ? [record.path] : companions.map(\.path)
            }
    }

    private func unreadableChanged(for id: UUID) -> Bool {
        let old = reportedUnreadable.updateValue(unreadableFiles, forKey: id) ?? []
        return old != unreadableFiles
    }

    private func scan(paths: Set<String>) async throws -> ScanReport {
        let files = sources.flatMap { source -> [(any SessionLogSource, String)] in
            let roots = Self.realRoots(of: source).map { $0.path + "/" }
            // 附属文件变化时处理它所属的日志。两者同时变化也只处理一次
            let logs = Set(paths.map { source.owner(ofCompanion: URL(filePath: $0))?.path ?? $0 })
            return logs.filter { path in
                source.canParse(URL(filePath: path)) && roots.contains { path.hasPrefix($0) }
            }.map { (source, $0) }
        }
        return try await processInBatches(files, restoresActivity: false)
    }

    /// 最近修改过的先处理，实时状态不用等其他文件读完。
    private func processInBatches(
        _ files: [(any SessionLogSource, String)], restoresActivity: Bool
    ) async throws -> ScanReport {
        let sorted = files.map { (file: $0, modifiedAt: Self.version(of: $0.1, source: $0.0)?.modifiedAt ?? 0) }
            .sorted { $0.modifiedAt > $1.modifiedAt }.map(\.file)
        var report = ScanReport()
        for start in stride(from: 0, to: sorted.count, by: Self.batchSize) {
            let batch = Array(sorted[start..<min(start + Self.batchSize, sorted.count)])
            report.add(try await enqueue { try await self.process(batch, restoresActivity: restoresActivity) })
        }
        return report
    }

    // MARK: - 执行

    /// 排队执行，保证同一时间只有一个扫描，不会重复处理同一个文件。
    private func enqueue(_ job: @escaping @Sendable () async throws -> ScanReport) async throws -> ScanReport {
        let previous = lastJob
        let task = Task {
            _ = await previous?.result
            return try await job()
        }
        lastJob = task
        return try await task.value
    }

    /// - Parameter restoresActivity: 没有新内容的文件是否也上报状态，用于启动时恢复
    private func process(_ files: [(any SessionLogSource, String)], restoresActivity: Bool) async throws -> ScanReport {
        let known: [String: LogFileRecord]
        if let records { known = records } else { known = try await store.fileRecords() }
        var updated = known
        var report = ScanReport(files: files.count)
        let candidates = files.compactMap { Self.candidate($0.1, source: $0.0, known: known[$0.1]) }
        for (_, path) in files where unreadableFiles.contains(path) && access(path, F_OK) != 0 {
            unreadableFiles.remove(path)
        }

        if restoresActivity, !liveHandlers.isEmpty {
            // 有新内容的文件等解析后再上报，否则会先显示一个过时的状态
            let changed = Set(candidates.map(\.path))
            let recent = Date().timeIntervalSince1970 - LiveTracker.activityTimeout
            var update = LiveUpdate()
            for (source, path) in files where !changed.contains(path) {
                guard let record = known[path], record.modifiedAt > recent else { continue }
                update.activities[path] = source.activity(of: URL(filePath: path), at: record.cursor)
            }
            await sendLive(update)
        }

        // 解析占用 CPU，限制并发数，避免影响其他程序
        let width = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 2))
        try await withThrowingTaskGroup(of: (Candidate, ParsedBatch?).self) { group in
            var pending = candidates.makeIterator()
            func startNext() {
                guard let next = pending.next() else { return }
                group.addTask(priority: .utility) {
                    (next, try? next.source.parse(URL(filePath: next.path), from: next.cursor))
                }
            }
            for _ in 0..<width { startNext() }
            while let (candidate, batch) = try await group.next() {
                startNext()
                guard let batch else {
                    report.failedFiles.append(candidate.path)
                    unreadableFiles.insert(candidate.path)
                    continue
                }
                if !liveHandlers.isEmpty { await sendLive(Self.liveUpdate(candidate.source, candidate.path, batch)) }
                let record = LogFileRecord(
                    path: candidate.path, provider: candidate.source.provider, inode: candidate.inode,
                    size: candidate.size, modifiedAt: candidate.modifiedAt,
                    parserVersion: candidate.source.parserVersion, cursor: batch.cursor,
                    fingerprint: LogReader.fingerprint(of: candidate.path, before: batch.cursor.offset) ?? Data())
                try await store.commit(record, events: batch.events.map(priced), replacing: candidate.replacing)
                updated[candidate.path] = record
                unreadableFiles.remove(candidate.path)
                report.parsedFiles += 1
                report.events += batch.events.count
                report.skippedLines += batch.skippedLines
            }
        }

        records = updated
        return report
    }

    /// 源日志已删除时清理读取记录，统计数据保留。
    private func forgetMissingFiles(present: Set<String>) async throws -> ScanReport {
        unreadableFiles.formIntersection(present)
        let missing = (records ?? [:]).keys.filter { !present.contains($0) && access($0, F_OK) != 0 }
        if !missing.isEmpty { try await store.forgetFiles(missing) }
        for path in missing { records?[path] = nil }
        return ScanReport()
    }

    private func sendLive(_ update: LiveUpdate) async {
        guard !update.isEmpty else { return }
        for handler in liveHandlers.values { await handler(update) }
    }

    private static func liveUpdate(
        _ source: any SessionLogSource, _ path: String, _ batch: ParsedBatch
    ) -> LiveUpdate {
        // 历史扫描会产生大量旧事件，提前去掉
        let recent = Date() - LiveTracker.freshness
        return LiveUpdate(
            events: batch.events.filter { $0.endedAt >= recent },
            activities: source.activity(of: URL(filePath: path), at: batch.cursor).map { [path: $0] } ?? [:])
    }

    private func priced(_ event: UsageEvent) -> PricedEvent {
        let cost = catalog.cost(
            model: event.model, tokens: event.tokens, tags: event.priceTags, vendors: vendors[event.provider] ?? [])
        return PricedEvent(event: event, usd: cost?.usd, priceRevision: cost?.revision)
    }

    /// 判断文件是否需要解析，以及从哪里开始。
    private static func candidate(
        _ path: String, source: any SessionLogSource, known: LogFileRecord?
    ) -> Candidate? {
        guard let (inode, size, modifiedAt) = version(of: path, source: source) else { return nil }
        var cursor: LogCursor?
        var replacing = false
        if let known {
            if known.parserVersion != source.parserVersion {
                replacing = true
            } else if known.inode == inode {
                if known.size == size, known.modifiedAt == modifiedAt { return nil }
                // 只有变长、且已读部分没有变化时才接着读，否则说明被截断或重写，从头解析。
                // 去重键保证不会重复统计
                if size > known.size, known.fingerprint == LogReader.fingerprint(of: path, before: known.cursor.offset) {
                    cursor = known.cursor
                }
            }
        }
        return Candidate(
            source: source, path: path, inode: inode, size: size, modifiedAt: modifiedAt,
            cursor: cursor, replacing: replacing)
    }

    // MARK: - 目录

    /// 用来判断日志是否变化，包含附属文件：大小取总和，修改时间取最新的。
    private static func version(
        of path: String, source: any SessionLogSource
    ) -> (inode: UInt64, size: Int64, modifiedAt: Double)? {
        func read(_ path: String) -> stat? {
            var info = stat()
            return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG ? info : nil
        }
        guard let main = read(path) else { return nil }
        let all = [main] + source.companions(of: URL(filePath: path)).compactMap { read($0.path) }
        return (
            UInt64(main.st_ino), all.reduce(0) { $0 + Int64($1.st_size) },
            all.map { Double($0.st_mtimespec.tv_sec) + Double($0.st_mtimespec.tv_nsec) / 1e9 }.max() ?? 0)
    }

    private var watchedDirectories: [URL] {
        sources.flatMap { Self.realPaths($0.watchedDirectories) }
    }

    /// FSEvents 返回的是真实路径，所以目录也统一解析成真实路径。
    private static func realRoots(of source: any SessionLogSource) -> [URL] { realPaths(source.roots) }

    private static func realPaths(_ directories: [URL]) -> [URL] {
        directories.map { root in
            guard let resolved = realpath(root.path, nil) else { return root }
            defer { free(resolved) }
            return URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
        }.map { URL(filePath: $0.path) }
    }

    private func listAllFiles() -> [(any SessionLogSource, String)] {
        sources.flatMap { source in
            Self.realRoots(of: source).flatMap { root -> [(any SessionLogSource, String)] in
                guard let entries = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
                return entries.compactMap { entry in
                    guard let url = entry as? URL, source.canParse(url) else { return nil }
                    return (source, url.path)
                }
            }
        }
    }
}
