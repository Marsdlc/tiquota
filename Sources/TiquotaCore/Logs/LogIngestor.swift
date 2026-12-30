import CryptoKit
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
}

/// 增量读取本地会话日志，计算成本后写入数据库。
public actor LogIngestor {
    /// 弥补漏掉的文件事件
    static let fullScanInterval: TimeInterval = 10 * 60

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
    private var onLive: (@Sendable (LiveUpdate) async -> Void)?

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
        try await enqueue { try await self.process(self.listAllFiles(), isFullScan: true) }
    }

    /// 持续监听并写入，直到任务取消。会先做一次完整扫描。
    /// - Parameters:
    ///   - onLive: 解析出新内容后立即调用，不等写入数据库
    ///   - onScan: 每次有新内容写入后调用
    public func watch(
        onLive: (@Sendable (LiveUpdate) async -> Void)? = nil,
        onScan: @escaping @Sendable (Result<ScanReport, any Error>) -> Void = { _ in }
    ) async {
        self.onLive = onLive
        let (changes, continuation) = AsyncStream.makeStream(of: DirectoryWatcher.Change.self)
        // 先开始监听再扫描，避免漏掉两者之间的变化
        let watcher = DirectoryWatcher(directories: roots.map(\.path)) { continuation.yield($0) }
        let timer = Task {
            while !Task.isCancelled {
                continuation.yield(.needsFullScan)
                try? await Task.sleep(for: .seconds(Self.fullScanInterval))
            }
        }
        await withTaskCancellationHandler {
            for await change in changes {
                let result: Result<ScanReport, any Error>
                do {
                    switch change {
                    case .needsFullScan: result = .success(try await scan())
                    case .files(let paths): result = .success(try await scan(paths: paths))
                    }
                } catch {
                    result = .failure(error)
                }
                if case .success(let report) = result, report.parsedFiles == 0, report.failedFiles.isEmpty { continue }
                onScan(result)
            }
        } onCancel: {
            continuation.finish()
        }
        timer.cancel()
        self.onLive = nil
        withExtendedLifetime(watcher) {}
    }

    private func scan(paths: Set<String>) async throws -> ScanReport {
        let files = sources.flatMap { source -> [(any SessionLogSource, String)] in
            let roots = Self.realRoots(of: source).map { $0.path + "/" }
            return paths.filter { path in
                source.canParse(URL(filePath: path)) && roots.contains { path.hasPrefix($0) }
            }.map { (source, $0) }
        }
        if files.isEmpty { return ScanReport() }
        return try await enqueue { try await self.process(files, isFullScan: false) }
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

    private func process(_ files: [(any SessionLogSource, String)], isFullScan: Bool) async throws -> ScanReport {
        let known: [String: LogFileRecord]
        if let records { known = records } else { known = try await store.fileRecords() }
        var updated = known
        var report = ScanReport(files: files.count)
        let candidates = files.compactMap { Self.candidate($0.1, source: $0.0, known: known[$0.1]) }

        if isFullScan, let onLive {
            // 启动时没有新内容的文件，也可能正处于生成中
            let recent = Date().timeIntervalSince1970 - LiveTracker.activityTimeout
            let update = LiveUpdate(activities: Dictionary(files.compactMap { source, path in
                known[path].flatMap { record in
                    guard record.modifiedAt > recent else { return nil }
                    return source.activity(of: URL(filePath: path), at: record.cursor).map { (path, $0) }
                }
            }, uniquingKeysWith: { first, _ in first }))
            if !update.isEmpty { await onLive(update) }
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
                    continue
                }
                if let onLive { await onLive(Self.liveUpdate(candidate.source, candidate.path, batch)) }
                let record = LogFileRecord(
                    path: candidate.path, provider: candidate.source.provider, inode: candidate.inode,
                    size: candidate.size, modifiedAt: candidate.modifiedAt,
                    parserVersion: candidate.source.parserVersion, cursor: batch.cursor,
                    fingerprint: Self.fingerprint(of: candidate.path, before: batch.cursor.offset) ?? Data())
                try await store.commit(record, events: batch.events.map(priced), replacing: candidate.replacing)
                updated[candidate.path] = record
                report.parsedFiles += 1
                report.events += batch.events.count
                report.skippedLines += batch.skippedLines
            }
        }

        if isFullScan {
            let present = Set(files.map(\.1))
            let missing = updated.keys.filter { !present.contains($0) && access($0, F_OK) != 0 }
            if !missing.isEmpty { try await store.forgetFiles(missing) }
            for path in missing { updated[path] = nil }
        }
        records = updated
        return report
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
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let inode = UInt64(info.st_ino), size = Int64(info.st_size)
        let modifiedAt = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        var cursor: LogCursor?
        var replacing = false
        if let known {
            if known.parserVersion != source.parserVersion {
                replacing = true
            } else if known.inode == inode {
                if known.size == size, known.modifiedAt == modifiedAt { return nil }
                // 只有变长、且已读部分没有变化时才接着读，否则说明被截断或重写，从头解析。
                // 去重键保证不会重复统计
                if size > known.size, known.fingerprint == fingerprint(of: path, before: known.cursor.offset) {
                    cursor = known.cursor
                }
            }
        }
        return Candidate(
            source: source, path: path, inode: inode, size: size, modifiedAt: modifiedAt,
            cursor: cursor, replacing: replacing)
    }

    /// 读取位置之前最多 1 KB 内容的摘要。
    private static func fingerprint(of path: String, before offset: Int64) -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: Int(min(offset, 1024)))
        guard pread(fd, &buffer, buffer.count, offset - Int64(buffer.count)) == buffer.count else { return nil }
        return Data(SHA256.hash(data: buffer))
    }

    // MARK: - 目录

    private var roots: [URL] { sources.flatMap(Self.realRoots) }

    /// FSEvents 返回的是真实路径，所以目录也统一解析成真实路径。
    private static func realRoots(of source: any SessionLogSource) -> [URL] {
        source.roots.map { root in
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
