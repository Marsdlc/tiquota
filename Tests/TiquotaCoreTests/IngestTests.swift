import Foundation
import Testing
@testable import TiquotaCore

private let sample = ProviderID(rawValue: "sample")
private let start = Date(timeIntervalSince1970: 1_800_000_000)

private func event(
    _ key: String, session: String = "s1", output: Int = 10, at offset: TimeInterval = 0,
    startedAt: Date? = nil, model: String = "m", project: String? = "/p"
) -> UsageEvent {
    UsageEvent(
        provider: sample, key: key, sessionID: session, projectPath: project, model: model,
        startedAt: startedAt, endedAt: start + offset, tokens: TokenCounts(input: 100, output: output))
}

private func record(_ path: String, version: Int = 1) -> LogFileRecord {
    LogFileRecord(
        path: path, provider: sample, inode: .max, size: 1, modifiedAt: 1.25, parserVersion: version,
        cursor: LogCursor(offset: 7, state: Data([1, 2])), fingerprint: Data([3]))
}

private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try await body(base)
}

@Suite struct UsageStoreTests {
    private func commit(_ store: UsageStore, _ path: String, _ events: [UsageEvent], usd: Double? = 1, replacing: Bool = false) async throws {
        try await store.commit(
            record(path), events: events.map { PricedEvent(event: $0, usd: usd, priceRevision: usd.map { "v\($0)" }) },
            replacing: replacing)
    }

    @Test func 按天和按会话汇总() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            try await commit(store, "/a", [
                event("1", at: 0), event("2", at: 60), event("3", session: "s2", at: 2 * 86_400),
            ])
            let days = try await store.dailyUsage(providers: [sample])
            #expect(days.map(\.tokens.total) == [220, 110] && days.map(\.usd) == [2, 1])
            #expect(days.allSatisfy { $0.day.count == 10 && $0.provider == sample })
            #expect(days.map(\.requests) == [2, 1])
            // 午夜前的最后一瞬仍属于当天
            let midnight = Calendar.current.startOfDay(for: start + 10 * 86_400)
            try await commit(store, "/b", [event("late", session: "s3", at: midnight.timeIntervalSince(start) - 0.0001)], usd: nil)
            let late = try #require(try await store.dailyUsage(providers: [sample]).last)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            #expect(Int(late.day.suffix(2)) == calendar.component(.day, from: midnight - 1))
            #expect(late.requests == 1 && late.unpricedRequests == 1)
            #expect(try await store.dailyUsage(providers: []).isEmpty)
            #expect(try await store.dailyUsage(providers: [ProviderID(rawValue: "x")]).isEmpty)
            let id = LiveSession.ID(provider: sample, sessionID: "s1")
            // 会话 ID 相同但工具不同的，不能算在一起
            let other = LiveSession.ID(provider: ProviderID(rawValue: "x"), sessionID: "s2")
            #expect(try await store.sessionTokens([id, other]) == [id: 220])
            #expect(try await store.sessionTokens([]).isEmpty)
        }
    }

    @Test func 明细与汇总一致() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            try await commit(store, "/a", [
                event("1", at: 0), event("2", at: 60), event("3", at: 120, model: "n"), event("4", at: 180, project: nil),
                event("5", session: "s2", at: 86_400),
            ])
            try await commit(store, "/b", [event("6", at: 90)], usd: nil)
            let all = try await store.details(from: .distantPast, to: .distantFuture, providers: [sample])
            #expect(all.count == 4 && all.reduce(0) { $0 + $1.requests } == 6 && all.reduce(0) { $0 + $1.unpricedRequests } == 1)
            let total = try #require(UsageSummary.total(of: try await store.summarize(by: .provider), key: ""))
            #expect(all.reduce(TokenCounts()) { $0 + $1.tokens } == total.tokens && all.reduce(0) { $0 + $1.usd } == total.usd)
            let main = all.first { $0.requests == 3 }
            #expect(main?.project == "/p" && main?.logPath == "/a" && main?.lastUsedAt == start + 90)
            // 结束时间不包含在内
            #expect(try await store.details(from: start, to: start + 60, providers: [sample]).map(\.requests) == [1])
            #expect(try await store.details(from: .distantPast, to: .distantFuture, providers: []).isEmpty)
            #expect(try await store.projectPaths() == ["/p"])
            // 日志删除后统计仍在，只是没有路径
            try await store.forgetFiles(["/a", "/b"])
            let kept = try await store.details(from: .distantPast, to: .distantFuture, providers: [sample])
            #expect(kept.count == 4 && kept.allSatisfy { $0.logPath == nil })
        }
    }

    @Test func 重复写入结果不变且重启后可读取() async throws {
        try await withDirectory { directory in
            let url = directory.appending(path: "sub/db.sqlite")
            let store = try UsageStore(url: url)
            try await commit(store, "/a", [event("1"), event("2")])
            try await commit(store, "/a", [event("1"), event("2")])
            let reopened = try UsageStore(url: url)
            let rows = try await reopened.summarize(by: .provider)
            #expect(rows.map(\.requests) == [2] && rows[0].usd == 2 && rows[0].tokens.output == 20)
            #expect(try await reopened.fileRecords() == ["/a": record("/a")])
        }
    }

    @Test func 同一响应分两次写入时取完整的一份() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("1", output: 10, at: 5, startedAt: start)], usd: 1)
            try await commit(store, "/a", [event("1", output: 30, at: 9)], usd: 3)
            try await commit(store, "/a", [event("1", output: 20, at: 7)], usd: 2)
            let row = try #require(try await store.summarize(by: .session).first)
            #expect(row.tokens.output == 30 && row.usd == 3 && row.lastUsedAt == start + 9)
        }
    }

    @Test(arguments: [false, true])
    func 分叉复制的历史归最早的会话(reversed: Bool) async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            let events = [event("1", session: "原会话", at: 0), event("1", session: "分叉", at: 60)]
            for item in reversed ? events.reversed() : events { try await commit(store, "/" + item.sessionID, [item]) }
            #expect(try await store.summarize(by: .session).map(\.key) == ["原会话"])
        }
    }

    @Test func 调价不影响已有成本() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("1")], usd: 1)
            try await commit(store, "/a", [event("1")], usd: 5)
            #expect(try await store.summarize(by: .provider)[0].usd == 1)
        }
    }

    @Test func 未定价单独计数并可补算() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("1")], usd: 1)
            try await commit(store, "/b", [event("2", model: "new")], usd: nil)
            let before = try await store.summarize(by: .provider)[0]
            #expect(before.usd == 1 && before.unpricedRequests == 1)
            let count = try await store.priceMissing { _, model, tokens, _ in
                model == "new" ? (Double(tokens.output), "v2") : nil
            }
            let after = try await store.summarize(by: .provider)[0]
            #expect(count == 1 && after.usd == 11 && after.unpricedRequests == 0)
        }
    }

    @Test func 解析规则变化时替换旧事件() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("旧键")])
            try await commit(store, "/b", [event("其他文件")])
            try await commit(store, "/a", [event("新键")], replacing: true)
            #expect(try await store.summarize(by: .provider)[0].requests == 2)
        }
    }

    @Test func 重新解析时保留历史成本() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("不变"), event("修正", output: 10), event("消失")], usd: 99)
            #expect(try await store.summarize(by: .provider).first?.lastUsedAt == start)
            // 官方已经调价；新规则修正了其中一条的 token 数，并且不再产生另一条
            try await commit(store, "/a", [event("不变"), event("修正", output: 4)], usd: 1, replacing: true)
            let row = try #require(try await store.summarize(by: .provider).first)
            #expect(row.requests == 2 && row.usd == 100 && row.tokens.output == 14)
        }
    }

    @Test func 去重键变化时保留历史成本() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("旧键1", at: 1), event("旧键2", output: 20, at: 2)], usd: 99)
            // 新规则换了键；第二条的 token 也变了，应按新价格计算
            try await commit(store, "/a", [event("新键1", at: 1), event("新键2", output: 30, at: 2)], usd: 1, replacing: true)
            let row = try #require(try await store.summarize(by: .provider).first)
            #expect(row.requests == 2 && row.usd == 100)
        }
    }

    @Test func 额度历史只在变化时写入并按期清理() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            func save(_ percent: Double?, at offset: TimeInterval) async throws {
                try await store.saveQuota(QuotaSnapshot(provider: sample, windows: [
                    QuotaWindow(id: "w", label: "5 小时", usedPercent: percent, resetsAt: start + 9000, duration: 18_000),
                ], capturedAt: start + offset))
            }
            for (percent, offset) in [(10, 0), (10, 60), (12, 120), (nil, 180), (12, 240), (0, 300)] as [(Double?, Double)] {
                try await save(percent, at: offset)
            }
            #expect(try await store.quotaHistory(provider: sample, window: "w").map(\.percent) == [10, 12, 0])
            try await save(5, at: 91 * 86_400)
            #expect(try await store.quotaHistory(provider: sample, window: "w").map(\.percent) == [5])
        }
    }

    @Test func 重新解析时以新的起止时间为准() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("1", at: 10)])
            try await commit(store, "/a", [event("1", at: 5)], replacing: true)
            #expect(try await store.summarize(by: .provider).first?.lastUsedAt == start + 5)
        }
    }

    @Test func 分段写入时结束时间与一次写入相同() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            try await commit(store, "/a", [event("1", output: 9, at: 1)], usd: 9)
            try await commit(store, "/a", [event("1", output: 2, at: 5)], usd: 2)
            let row = try #require(try await store.summarize(by: .provider).first)
            #expect(row.lastUsedAt == start + 5 && row.tokens.output == 9 && row.usd == 9)
        }
    }

    @Test func 按本地自然日分组() async throws {
        try await withDirectory { directory in
            let store = try UsageStore(url: directory.appending(path: "db"))
            let midnight = Calendar.current.startOfDay(for: start)
            let before = midnight.timeIntervalSince(start) - 1, after = midnight.timeIntervalSince(start) + 1
            try await commit(store, "/a", [event("1", at: before), event("2", at: after), event("3", at: after + 5)])
            #expect(try await store.summarize(by: .day).map(\.requests) == [1, 2])
            #expect(try await store.summarize(by: .day, from: midnight).map(\.requests) == [2])
            #expect(try await store.summarize(by: .day, to: midnight).map(\.requests) == [1])
            #expect(try await store.summarize(by: .day, providers: [ProviderID(rawValue: "x")]).isEmpty)
        }
    }

    @Test func 多个连接同时新建数据库() async throws {
        for _ in 0..<10 {
            try await withDirectory { directory in
                let url = directory.appending(path: "db")
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for index in 0..<6 {
                        group.addTask {
                            let store = try UsageStore(url: url)
                            try await store.commit(
                                record("/\(index)"), events: [PricedEvent(event: event("\(index)"), usd: 1, priceRevision: "v")],
                                replacing: false)
                        }
                    }
                    try await group.waitForAll()
                }
                #expect(try await UsageStore(url: url).summarize(by: .provider)[0].requests == 6)
            }
        }
    }

    @Test func 从第一版数据库升级() async throws {
        try await withDirectory { directory in
            let url = directory.appending(path: "db")
            let store = try UsageStore(url: url)
            try await commit(store, "/a", [event("1")])
            // 还原成第一版的结构
            try SQLiteDatabase(path: url.path).execute(
                """
                ALTER TABLE log_file DROP COLUMN fingerprint; DROP TABLE quota_sample; DROP INDEX usage_event_session;
                PRAGMA user_version = 1
                """)
            let upgraded = try UsageStore(url: url)
            #expect(try await upgraded.fileRecords()["/a"]?.fingerprint == Data())
            #expect(try await upgraded.summarize(by: .provider)[0].usd == 1)
        }
    }

    @Test func 拒绝打开更新版本的数据库() async throws {
        try await withDirectory { directory in
            let url = directory.appending(path: "db")
            _ = try UsageStore(url: url)
            try SQLiteDatabase(path: url.path).execute("PRAGMA user_version = 99")
            #expect(throws: SQLiteError.self) { try UsageStore(url: url) }
        }
    }
}

/// 每行格式为 `键 会话 输出`。
private struct TextSource: SessionLogSource {
    let provider = sample
    var parserVersion = 1
    let priceVendors = ["anthropic"]
    let roots: [URL]
    var phase: SessionPhase?
    var reportsOffset = false
    /// 解析文件名含 `slow` 的文件时等待，用来模拟耗时很长的首次扫描
    var delay: TimeInterval = 0

    func canParse(_ file: URL) -> Bool { file.pathExtension == "txt" }

    func activity(of file: URL, at cursor: LogCursor) -> SessionActivity? {
        phase.map {
            SessionActivity(
                provider: provider, sessionID: "s", projectPath: nil,
                model: reportsOffset ? "\(cursor.offset)" : nil, phase: $0, since: start, updatedAt: start)
        }
    }

    func parse(_ file: URL, from cursor: LogCursor?) throws -> ParsedBatch {
        var events: [UsageEvent] = []
        var skipped = 0
        if file.lastPathComponent.contains("slow") { Thread.sleep(forTimeInterval: delay) }
        let offset = try LogReader.forEachLine(in: file, from: cursor?.offset ?? 0) { line in
            let parts = String(decoding: line, as: UTF8.self).split(separator: " ")
            guard parts.count == 3, let output = Int(parts[2]) else { skipped += 1; return }
            events.append(event("\(parserVersion)-\(parts[0])", session: String(parts[1]), output: output, at: -100_000_000, model: "claude-x"))
        }
        return ParsedBatch(events: events, cursor: LogCursor(offset: offset, state: Data()), skippedLines: skipped)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LogIngestorTests {
    private let catalog = PricingCatalog(tables: [PriceTable(source: .liteLLM, fetchedAt: start, models: [
        ModelPrice(vendor: "anthropic", model: "claude-x", standard: PriceSchedule(base: PriceRates(input: 0, output: 1_000_000))),
    ])])

    private func append(_ text: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    @Test func 增量读取截断移动和删除() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs"), archive = directory.appending(path: "archive")
            for url in [logs, archive] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            let file = logs.appending(path: "a.txt")
            try Data("k1 s 1\nk2 s 2\n坏行\nk3 s".utf8).write(to: file)
            try Data("忽略".utf8).write(to: logs.appending(path: "b.log"))

            let store = try UsageStore(url: directory.appending(path: "db"))
            let source = TextSource(roots: [logs, archive, directory.appending(path: "不存在")])
            let ingestor = LogIngestor(sources: [source], store: store, catalog: catalog)
            #expect(try await ingestor.scan() == ScanReport(files: 1, parsedFiles: 1, events: 2, skippedLines: 1))
            #expect(try await ingestor.scan().parsedFiles == 0)

            // 只读取新增部分
            try append(" 3\n", to: file)
            #expect(try await ingestor.scan() == ScanReport(files: 1, parsedFiles: 1, events: 1))
            func usd() async throws -> Double { try await store.summarize(by: .provider).first?.usd ?? 0 }
            #expect(try await usd() == 6)

            // 重新启动后不重复读取
            let restarted = LogIngestor(sources: [source], store: store, catalog: catalog)
            #expect(try await restarted.scan().parsedFiles == 0)

            // 截断后从头解析，结果不变
            try Data("k1 s 1\n".utf8).write(to: file)
            #expect(try await restarted.scan().events == 1)
            #expect(try await usd() == 6)

            // 归档移动后不重复统计
            try FileManager.default.moveItem(at: file, to: archive.appending(path: "a.txt"))
            #expect(try await restarted.scan().parsedFiles == 1)
            #expect(try await usd() == 6)
            #expect(try await store.fileRecords().count == 1)

            // 源日志删除后，统计仍然保留
            try FileManager.default.removeItem(at: archive.appending(path: "a.txt"))
            #expect(try await restarted.scan().files == 0)
            #expect(try await store.fileRecords().isEmpty)
            #expect(try await usd() == 6)
        }
    }

    @Test(arguments: ["k2 s 2\n", "k2 s 2\nk3 s 3\nk4 s 4\n"])
    func 原地重写后从头解析(content: String) async throws {
        try await withDirectory { directory in
            let file = directory.appending(path: "a.txt")
            try Data("k1 s 1\n".utf8).write(to: file)
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            let ingestor = LogIngestor(sources: [TextSource(roots: [directory])], store: store, catalog: catalog)
            _ = try await ingestor.scan()
            // 不换 inode，只替换内容
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data(content.utf8))
            try handle.close()
            #expect(try await ingestor.scan().events == content.split(separator: "\n").count)
        }
    }

    @Test func 解析器升级后重新解析() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try Data("k1 s 1\n".utf8).write(to: logs.appending(path: "a.txt"))
            let store = try UsageStore(url: directory.appending(path: "db"))
            var source = TextSource(roots: [logs])
            _ = try await LogIngestor(sources: [source], store: store, catalog: catalog).scan()
            source.parserVersion = 2
            #expect(try await LogIngestor(sources: [source], store: store, catalog: catalog).scan().parsedFiles == 1)
            #expect(try await store.summarize(by: .provider).map(\.requests) == [1])
        }
    }

    @Test func 重新扫描保留历史统计() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let kept = logs.appending(path: "a.txt"), deleted = logs.appending(path: "b.txt")
            try Data("k1 s 1\nk2 s 2\n".utf8).write(to: kept)
            try Data("k3 s 3\n".utf8).write(to: deleted)
            let store = try UsageStore(url: directory.appending(path: "db"))
            let ingestor = LogIngestor(sources: [TextSource(roots: [logs])], store: store, catalog: catalog)
            #expect(try await store.storageInfo().earliest == nil)
            _ = try await ingestor.scan()
            try FileManager.default.removeItem(at: deleted)
            _ = try await ingestor.scan()
            func total() async throws -> [Double] { try await store.summarize(by: .provider).flatMap { [Double($0.requests), $0.usd] } }

            let info = try await store.storageInfo()
            #expect(info.requests == 3 && info.logFiles == 1 && info.bytes > 0)
            #expect(info.earliest == start - 100_000_000)

            // 涨价后重新扫描，历史成本和已删除日志的统计都不变
            try await ingestor.setCatalog(PricingCatalog(tables: [PriceTable(source: .liteLLM, fetchedAt: start, models: [
                ModelPrice(vendor: "anthropic", model: "claude-x", standard: PriceSchedule(base: PriceRates(input: 0, output: 2_000_000))),
            ])]))
            #expect(try await ingestor.rescan().parsedFiles == 1)
            #expect(try await total() == [3, 6])
            #expect(try await ingestor.scan().parsedFiles == 0)
        }
    }

    @Test func 扫描期间重新扫描结果仍然完整() async throws {
        try await withDirectory { directory in
            for index in 0..<16 { try Data("k\(index) s 1\n".utf8).write(to: directory.appending(path: "slow\(index).txt")) }
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            let ingestor = LogIngestor(sources: [TextSource(roots: [directory], delay: 0.002)], store: store, catalog: catalog)
            async let first = ingestor.scan()
            async let second = ingestor.rescan()
            _ = try await (first, second)
            #expect(try await store.summarize(by: .provider).first?.requests == 16)
            #expect(try await store.fileRecords().count == 16)
        }
    }

    @Test func 无法读取的文件会重试() async throws {
        try await withDirectory { directory in
            let file = directory.appending(path: "a.txt")
            try Data("k1 s 1\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            let ingestor = LogIngestor(sources: [TextSource(roots: [directory])], store: store, catalog: catalog)
            #expect(try await ingestor.scan().failedFiles.count == 1)
            // 问题没有解决之前，后续扫描也要继续报告
            #expect(await ingestor.unreadableFiles.count == 1)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            #expect(try await ingestor.scan().events == 1)
            #expect(await ingestor.unreadableFiles.isEmpty)
        }
    }

    @Test func 补上价格后自动补算() async throws {
        try await withDirectory { directory in
            try Data("k1 s 1\n".utf8).write(to: directory.appending(path: "a.txt"))
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            let ingestor = LogIngestor(
                sources: [TextSource(roots: [directory])], store: store, catalog: PricingCatalog(tables: []))
            _ = try await ingestor.scan()
            #expect(try await store.summarize(by: .provider)[0].unpricedRequests == 1)
            #expect(try await ingestor.setCatalog(catalog) == 1)
            #expect(try await store.summarize(by: .provider)[0].usd == 1)
        }
    }

    @Test func 实时更新只包含最近的响应和状态() async throws {
        try await withDirectory { directory in
            let file = directory.appending(path: "a.txt")
            try Data("k1 s 1\n".utf8).write(to: file)
            let store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            var source = TextSource(roots: [directory])
            source.phase = .generating
            func firstUpdate(_ ingestor: LogIngestor) async -> LiveUpdate? {
                let (updates, continuation) = AsyncStream.makeStream(of: LiveUpdate.self)
                let task = Task { await ingestor.watch(onLive: { continuation.yield($0) }) }
                defer { task.cancel() }
                var iterator = updates.makeAsyncIterator()
                return await iterator.next()
            }
            // 首次扫描：响应是历史数据，只上报状态
            let first = await firstUpdate(LogIngestor(sources: [source], store: store, catalog: catalog))
            #expect(first?.events.isEmpty == true && first?.activities.values.map(\.phase) == [.generating])
            // 重新启动后文件没有新内容，仍能恢复状态
            let restored = await firstUpdate(LogIngestor(sources: [source], store: store, catalog: catalog))
            #expect(restored?.activities.values.map(\.phase) == [.generating])
            // 有新内容时，读完之前不能先上报上次保存的状态
            try append("k2 s 2\n", to: file)
            source.reportsOffset = true
            let latest = await firstUpdate(LogIngestor(sources: [source], store: store, catalog: catalog))
            #expect(latest?.activities.values.map(\.model) == ["14"])
            // 很久没有动静的文件不上报
            try FileManager.default.setAttributes([.modificationDate: Date() - 3600], ofItemAtPath: file.path)
            _ = try await LogIngestor(sources: [source], store: store, catalog: catalog).scan()
            let ingestor = LogIngestor(sources: [source], store: store, catalog: catalog)
            let task = Task { await ingestor.watch(onLive: { _ in Issue.record("不应该上报") }) }
            try await Task.sleep(for: .milliseconds(300))
            task.cancel()
            await task.value
        }
    }

    @Test func 首次扫描期间优先处理新变化() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            for index in 0..<300 {
                let file = logs.appending(path: "slow\(index).txt")
                try Data("k\(index) s 1\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: Date() - 86_400], ofItemAtPath: file.path)
            }
            let live = logs.appending(path: "live.txt")
            try Data("a s 1\n".utf8).write(to: live)
            var source = TextSource(roots: [logs])
            source.phase = .generating
            source.reportsOffset = true
            source.delay = 0.05
            let ingestor = LogIngestor(
                sources: [source], store: try UsageStore(url: directory.appending(path: "db")), catalog: catalog)
            let (updates, continuation) = AsyncStream.makeStream(of: (String, String?).self)
            let task = Task {
                await ingestor.watch(onLive: { update in
                    for (path, activity) in update.activities {
                        continuation.yield((URL(filePath: path).lastPathComponent, activity.model))
                    }
                })
            }
            defer { task.cancel() }
            var before = 0, iterator = updates.makeAsyncIterator()
            // 最近修改过的文件最先处理。系统可能先送来样本文件的创建事件，所以允许多等一批
            while let (name, _) = await iterator.next(), name != "live.txt" { before += 1 }
            #expect(before <= LogIngestor.batchSize * 2)
            before = 0
            try append("b s 1\n", to: live)
            let begin = ContinuousClock.now
            while let (name, model) = await iterator.next(), !(name == "live.txt" && model == "12") { before += 1 }
            // 全部历史文件要读 2.5 秒以上，实时更新不需要等它们
            let elapsed = ContinuousClock.now - begin
            #expect(elapsed < .seconds(1.5), "用时 \(elapsed)，之前处理了 \(before) 个文件")
        }
    }

    @Test(.timeLimit(.minutes(1))) func 无法读取的文件删除后也会通知() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let file = logs.appending(path: "a.txt")
            try Data("a s 1\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            let ingestor = LogIngestor(
                sources: [TextSource(roots: [logs])], store: try UsageStore(url: directory.appending(path: "db")), catalog: catalog)
            let (scans, continuation) = AsyncStream.makeStream(of: Void.self)
            let task = Task { await ingestor.watch(onScan: { _ in continuation.yield() }) }
            defer { task.cancel() }
            var iterator = scans.makeAsyncIterator()
            await iterator.next()
            #expect(await ingestor.unreadableFiles.count == 1)
            try FileManager.default.removeItem(at: file)
            repeat { await iterator.next() } while await !ingestor.unreadableFiles.isEmpty
        }
    }

    @Test(.timeLimit(.minutes(1))) func 文件一直打开时也能及时更新() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let file = logs.appending(path: "a.txt")
            try Data("a s 1\n".utf8).write(to: file)
            var source = TextSource(roots: [logs])
            source.phase = .generating
            source.reportsOffset = true
            let ingestor = LogIngestor(
                sources: [source], store: try UsageStore(url: directory.appending(path: "db")), catalog: catalog)
            let (updates, continuation) = AsyncStream.makeStream(of: String?.self)
            let task = Task {
                await ingestor.watch(onLive: { $0.activities.values.forEach { continuation.yield($0.model) } })
            }
            defer { task.cancel() }
            var iterator = updates.makeAsyncIterator()
            _ = await iterator.next()
            // 等监听建立
            try await Task.sleep(for: .milliseconds(600))
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            for index in 2...4 {
                try handle.write(contentsOf: Data("b s \(index)\n".utf8))
                let begin = ContinuousClock.now
                while let model = await iterator.next(), model != "\(index * 6)" {}
                #expect(ContinuousClock.now - begin < .seconds(2))
            }
        }
    }

    @Test func 多个监听互不影响() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try Data("a s 1\n".utf8).write(to: logs.appending(path: "a.txt"))
            var source = TextSource(roots: [logs])
            source.phase = .generating
            let ingestor = LogIngestor(
                sources: [source], store: try UsageStore(url: directory.appending(path: "db")), catalog: catalog)
            let (updates, continuation) = AsyncStream.makeStream(of: String.self)
            func watch(_ name: String) -> Task<Void, Never> {
                Task {
                    await ingestor.watch(onLive: { update in
                        for path in update.activities.keys { continuation.yield(name + URL(filePath: path).lastPathComponent) }
                    })
                }
            }
            var iterator = updates.makeAsyncIterator()
            let first = watch("一")
            #expect(await iterator.next() == "一a.txt")
            let second = watch("二")
            while let name = await iterator.next(), name != "二a.txt" {}
            first.cancel()
            await first.value
            try Data("b s 1\n".utf8).write(to: logs.appending(path: "b.txt"))
            // 停止第一个监听后，第二个仍能收到新文件
            while let name = await iterator.next(), name != "二b.txt" { #expect(name != "一b.txt") }
            second.cancel()
        }
    }

    @Test func 监听到变化后一秒内写入() async throws {
        try await withDirectory { directory in
            let logs = directory.appending(path: "logs/深层/目录")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try Data("k1 s 1\n".utf8).write(to: logs.appending(path: "a.txt"))
            let store = try UsageStore(url: directory.appending(path: "db"))
            let ingestor = LogIngestor(
                sources: [TextSource(roots: [directory.appending(path: "logs")])], store: store, catalog: catalog)
            let (reports, continuation) = AsyncStream.makeStream(of: Int.self)
            let task = Task {
                await ingestor.watch(onScan: { if case .success(let report) = $0 { continuation.yield(report.events) } })
            }
            // 监听失效时及时结束，不等到 10 分钟后的完整扫描
            let watchdog = Task {
                try await Task.sleep(for: .seconds(10))
                continuation.finish()
            }
            var iterator = reports.makeAsyncIterator()
            // 首次扫描读到已有的文件，说明监听已经就绪，之后的变化只能由监听发现
            #expect(await iterator.next() == 1)
            let begin = ContinuousClock.now
            try Data("k2 s 2\n".utf8).write(to: logs.appending(path: "b.txt"))
            #expect(await iterator.next() == 1)
            #expect(ContinuousClock.now - begin < .seconds(1))
            #expect(try await store.summarize(by: .provider).first?.usd == 3)
            watchdog.cancel()
            task.cancel()
            await task.value
        }
    }
}
