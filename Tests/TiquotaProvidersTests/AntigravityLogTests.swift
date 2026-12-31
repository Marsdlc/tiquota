import Foundation
import SQLite3
import Testing
@testable import TiquotaCore
@testable import TiquotaProviders

// MARK: - 生成 protobuf

private func varint(_ value: Int) -> [UInt8] {
    var value = UInt64(value), result: [UInt8] = []
    repeat {
        result.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0))
        value >>= 7
    } while value > 0
    return result
}
private func number(_ field: Int, _ value: Int) -> [UInt8] { varint(field << 3) + varint(value) }
private func message(_ field: Int, _ bytes: [UInt8]) -> [UInt8] { varint(field << 3 | 2) + varint(bytes.count) + bytes }
private func text(_ field: Int, _ value: String) -> [UInt8] { message(field, Array(value.utf8)) }

private let start = 1_798_000_000
private func time(_ field: Int, _ second: Int) -> [UInt8] {
    message(field, number(1, start + second) + number(2, 500_000_000))
}
private func date(_ second: Int) -> Date { Date(timeIntervalSince1970: Double(start + second) + 0.5) }

private func usage(_ id: String?, model: Int = 1532, input: Int = 100, output: Int = 50, reasoning: Int = 20, cached: Int = 1000) -> [UInt8] {
    number(1, model) + number(2, input) + number(3, output) + number(5, cached) + number(9, reasoning)
        + number(10, output - reasoning) + (id.map { text(11, $0) } ?? [])
}
private func generation(_ id: String?, model: String?, modelID: Int = 1532) -> [UInt8] {
    message(1, message(4, usage(id, model: modelID)) + (model.map { text(19, $0) } ?? [])) + text(4, "uuid")
}
private struct Step {
    var type: Int
    var status = 3
    var from: Int
    var to: Int?
    var usage: [UInt8]?
    var data: [UInt8] { time(1, from) + (to.map { time(8, $0) } ?? []) + (usage.map { message(9, $0) } ?? []) }
}

private final class Conversation {
    let file: URL
    private var handle: OpaquePointer?

    init(_ directory: URL, name: String = "c1", journal: String = "WAL") {
        file = directory.appending(path: "\(name).db")
        sqlite3_open(file.path, &handle)
        run("PRAGMA journal_mode = \(journal); PRAGMA wal_autocheckpoint = 0")
        run("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER)")
        run("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB)")
        run("CREATE TABLE trajectory_metadata_blob (id TEXT PRIMARY KEY, data BLOB)")
        run("INSERT INTO trajectory_metadata_blob VALUES ('main', \(blob(message(1, text(1, "file:///work/my%20app")))))")
    }
    deinit { close() }

    private func blob(_ bytes: [UInt8]) -> String { "x'" + bytes.map { String(format: "%02x", $0) }.joined() + "'" }
    func run(_ sql: String) { #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK) }
    func add(_ index: Int, generation: [UInt8]) { run("INSERT INTO gen_metadata VALUES (\(index), \(blob(generation)), 0)") }
    func set(_ index: Int, _ step: Step) {
        run("INSERT OR REPLACE INTO steps VALUES (\(index), \(step.type), \(step.status), \(blob(step.data)), NULL)")
    }
    func close() {
        sqlite3_close(handle)
        handle = nil
    }
    var log: URL { URL(filePath: file.path + "-wal") }
}

private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    // 路径里带有 URI 的特殊字符，确认能正常打开
    let base = FileManager.default.temporaryDirectory.appending(path: "tiquota #1?-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try await body(base)
}

@Suite struct AntigravityLogTests {
    private let source = AntigravityLogSource(home: URL(filePath: "/nonexistent"))

    @Test func 用量模型和时间() async throws {
        try await withDirectory { directory in
            let conversation = Conversation(directory)
            conversation.add(0, generation: generation("r1", model: "gemini-4-neon-c"))
            conversation.add(1, generation: generation("r2", model: "claude-sonnet-5-5-high", modelID: 1405))
            conversation.set(0, Step(type: 14, from: 0, to: 0))
            conversation.set(1, Step(type: 15, from: 1, to: 11, usage: usage("r1")))
            conversation.set(2, Step(type: 132, from: 11, to: 12))
            conversation.set(3, Step(type: 15, from: 12, to: 20, usage: usage("r2", model: 1405, cached: 0)))
            // 压缩上下文的请求不在 gen_metadata 里，按模型编号找到模型名
            conversation.set(4, Step(type: 23, from: 20, to: 25, usage: usage("r3")))
            // 没有用量的响应，以及还没有结束的响应
            conversation.set(5, Step(type: 15, from: 26, to: 27, usage: number(1, 1532)))
            conversation.set(6, Step(type: 15, status: 2, from: 28, to: nil, usage: usage("r4")))
            conversation.close()

            let batch = try source.parse(conversation.file, from: nil)
            #expect(batch.events.map(\.key) == ["r1", "r2", "r3"] && batch.skippedLines == 0)
            #expect(batch.events.map(\.model) == ["gemini-4-neon", "claude-sonnet-5-5", "gemini-4-neon"])
            #expect(batch.events[0].tokens == TokenCounts(input: 100, cacheRead: 1000, output: 50, reasoning: 20))
            #expect(batch.events[0].startedAt == date(1) && batch.events[0].endedAt == date(11))
            #expect(batch.events.allSatisfy { $0.projectPath == "/work/my app" && $0.sessionID == "c1" })
            // 重复解析结果相同
            #expect(try source.parse(conversation.file, from: batch.cursor).events == batch.events)
        }
    }

    @Test func 读取尚未合并的内容且不改动文件() async throws {
        try await withDirectory { directory in
            let conversation = Conversation(directory)
            conversation.run("PRAGMA wal_checkpoint(TRUNCATE)")
            #expect(try source.parse(conversation.file, from: nil).events.isEmpty)
            conversation.add(0, generation: generation("r1", model: "gemini-4-neon"))
            conversation.set(0, Step(type: 15, from: 1, to: 2, usage: usage("r1")))
            // 内容还在 -wal 里
            #expect(try source.parse(conversation.file, from: nil).events.map(\.key) == ["r1"])
            conversation.close()

            func modified(_ file: URL) throws -> Date? {
                try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
            }
            let before = try modified(conversation.file)
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
            _ = try source.parse(conversation.file, from: nil)
            #expect(try modified(conversation.file) == before)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == files)
        }
    }

    @Test func 空文件缺少表和损坏内容() async throws {
        try await withDirectory { directory in
            let empty = directory.appending(path: "empty.db")
            try Data().write(to: empty)
            #expect(try source.parse(empty, from: nil).events.isEmpty)
            let invalid = directory.appending(path: "invalid.db")
            try Data(repeating: 7, count: 4096).write(to: invalid)
            #expect(throws: (any Error).self) { try source.parse(invalid, from: nil) }

            let conversation = Conversation(directory)
            conversation.run("INSERT INTO steps VALUES (0, 15, 3, x'0affff', NULL), (1, 15, 3, NULL, NULL)")
            conversation.set(2, Step(type: 15, from: 1, to: 2, usage: usage("r1")))
            conversation.close()
            let batch = try source.parse(conversation.file, from: nil)
            #expect(batch.events.map(\.model) == ["unknown"] && batch.skippedLines == 2)
        }
    }

    @Test func 异常的数值不会崩溃() async throws {
        try await withDirectory { directory in
            let conversation = Conversation(directory)
            conversation.set(0, Step(type: 15, from: 1, to: 2, usage: usage("r1", input: .max, output: 1, reasoning: 0)))
            // 超出 Int 的范围
            conversation.set(1, Step(type: 15, from: 1, to: 2, usage: [16] + [UInt8](repeating: 0xFF, count: 9) + [1]))
            conversation.set(2, Step(type: 15, from: 1, to: 2, usage: usage("r2")))
            conversation.close()
            let batch = try source.parse(conversation.file, from: nil)
            #expect(batch.events.map(\.key) == ["r2"] && batch.skippedLines == 2)
        }
        let huge = TokenCounts(input: .max, cacheRead: .max, cacheWrite: .max, cacheWrite1h: .max, output: .max)
        #expect((huge + huge).total > 0)
    }

    @Test func 查询期间的写入不影响结果() async throws {
        try await withDirectory { directory in
            for journal in ["WAL", "DELETE"] {
                let conversation = Conversation(directory, name: journal, journal: journal)
                conversation.set(0, Step(type: 15, from: 1, to: 2, usage: usage("r1")))
                func count(_ database: SQLiteDatabase) throws -> Int64 {
                    try database.query("SELECT count(*) FROM steps") { $0.int(0) }[0]
                }
                let counts = try SQLiteSnapshot.read(conversation.file, empty: [Int64]()) { database in
                    let first = try count(database)
                    // 非 WAL 模式下，读取期间对方的写入要等待，这里只验证 WAL
                    if journal == "WAL" { conversation.set(1, Step(type: 14, from: 3)) }
                    return [first, try count(database)]
                }
                #expect(counts == [1, 1])
            }
            // 没有未合并的内容时不加锁，期间有写入则作废
            let idle = Conversation(directory, name: "idle")
            idle.run("PRAGMA wal_checkpoint(TRUNCATE)")
            #expect(throws: SQLiteSnapshot.Changed.self) {
                try SQLiteSnapshot.read(idle.file, empty: ()) { _ in idle.set(1, Step(type: 14, from: 3)) }
            }
        }
    }

    private func ingestor(_ home: URL, _ store: UsageStore) -> LogIngestor {
        LogIngestor(sources: [AntigravityLogSource(home: home)], store: store, catalog: PricingCatalog(tables: []))
    }

    @Test func 主文件和未合并的内容作为一个会话入库() async throws {
        try await withDirectory { home in
            let directory = home.appending(path: ".gemini/antigravity-cli/conversations")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let store = try UsageStore(url: home.appending(path: "db.sqlite"))
            let conversation = Conversation(directory)
            conversation.set(0, Step(type: 15, from: 1, to: 2, usage: usage("r1")))
            func total() async throws -> Int? {
                try await store.summarize(by: .provider).first?.requests
            }
            let ingestor = ingestor(home, store)
            #expect(try await ingestor.scan().parsedFiles == 1)
            #expect(try await total() == 1)
            #expect(try await store.fileRecords().keys.map { URL(filePath: $0).lastPathComponent } == ["c1.db"])
            // 只有 -wal 变化时也能发现
            conversation.set(1, Step(type: 15, from: 3, to: 4, usage: usage("r2")))
            #expect(try await ingestor.scan().parsedFiles == 1)
            #expect(try await total() == 2)
            // 退出时合并并删除 -wal，不会重复统计
            conversation.close()
            _ = try await ingestor.scan()
            #expect(try await total() == 2)
            #expect(try await ingestor.scan().parsedFiles == 0)
        }
    }

    @Test(.timeLimit(.minutes(1))) func 监听期间新增的账号() async throws {
        try await withDirectory { home in
            let profiles = home.appending(path: ".t3/userdata/providers/antigravity")
            try FileManager.default.createDirectory(at: profiles, withIntermediateDirectories: true)
            let ingestor = ingestor(home, try UsageStore(url: home.appending(path: "db.sqlite")))
            let (updates, continuation) = AsyncStream.makeStream(of: SessionPhase.self)
            let task = Task {
                await ingestor.watch(onLive: { $0.activities.values.forEach { continuation.yield($0.phase) } })
            }
            defer { task.cancel() }
            try await Task.sleep(for: .milliseconds(500))
            let directory = profiles.appending(path: "new/antigravity-acp/conversations")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let conversation = Conversation(directory)
            conversation.set(0, Step(type: 14, from: 0))
            var iterator = updates.makeAsyncIterator()
            #expect(await iterator.next() == .generating)
            // 写入 -wal 后更新同一个会话
            conversation.set(1, Step(type: 132, status: 2, from: 1))
            while let phase = await iterator.next(), phase != .runningTool {}
        }
    }

    @Test func 会话状态() async throws {
        try await withDirectory { directory in
            let conversation = Conversation(directory)
            var phases: [SessionPhase?] = []
            func check() throws {
                let batch = try source.parse(conversation.file, from: nil)
                phases.append(source.activity(of: conversation.file, at: batch.cursor)?.phase)
            }
            try check()
            conversation.set(0, Step(type: 14, from: 0, to: 0)); try check()
            conversation.set(1, Step(type: 15, status: 2, from: 1)); try check()
            conversation.set(1, Step(type: 15, from: 1, to: 3, usage: usage("r1")))
            conversation.set(2, Step(type: 132, status: 2, from: 3)); try check()
            conversation.set(2, Step(type: 132, from: 3, to: 4)); try check()
            conversation.set(3, Step(type: 15, from: 4, to: 6, usage: usage("r2"))); try check()
            // 用户输入和其他步骤可能只有开始时间，要按状态判断是否完成
            conversation.set(4, Step(type: 14, from: 6)); try check()
            conversation.set(5, Step(type: 101, from: 6)); try check()
            conversation.set(6, Step(type: 132, status: 6, from: 6, to: 7)); try check()
            #expect(phases == [nil, .generating, .generating, .runningTool, .generating, .idle, .generating, .generating, .idle])
            let batch = try source.parse(conversation.file, from: nil)
            let activity = source.activity(of: conversation.file, at: batch.cursor)
            #expect(activity?.sessionID == "c1" && activity?.updatedAt == date(7))
        }
    }

    @Test func 目录和标题() async throws {
        try await withDirectory { home in
            let profile = home.appending(path: ".t3/userdata/providers/antigravity/abc/antigravity-acp")
            let directory = profile.appending(path: "conversations")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let source = AntigravityLogSource(home: home)
            #expect(source.roots.count == 4 && source.roots.last?.path == directory.path)
            let file = directory.appending(path: "a.db"), log = directory.appending(path: "a.db-wal")
            #expect(source.canParse(file) && ["a.db-wal", "a.db-shm", "a.pb"].allSatisfy { !source.canParse(directory.appending(path: $0)) })
            #expect(source.companions(of: file).map(\.path) == [log.path] && source.owner(ofCompanion: log)?.path == file.path)
            #expect(source.owner(ofCompanion: file) == nil)

            var handle: OpaquePointer?
            sqlite3_open(profile.appending(path: "conversation_summaries.db").path, &handle)
            sqlite3_exec(handle, """
                CREATE TABLE conversation_summaries (conversation_id TEXT, title TEXT);
                INSERT INTO conversation_summaries VALUES ('c1', ' 修复登录 '), ('c2', '');
                """, nil, nil, nil)
            sqlite3_close(handle)
            let titles = AntigravityTitleSource()
            #expect(await titles.title(of: "c1", log: directory.appending(path: "c1.db-wal")) == "修复登录")
            #expect(await titles.title(of: "c2", log: directory.appending(path: "c2.db")) == nil)
            #expect(await titles.title(of: "c1", log: nil) == nil)

            // 有 T3 Code 的线程时用线程的标题，改名后随之更新；没有对应的线程时仍用原来的
            let state = home.appending(path: ".t3/userdata/statev2.sqlite").path
            func run(_ sql: String) {
                sqlite3_open(state, &handle)
                #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
                sqlite3_close(handle)
            }
            run("""
                CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, title TEXT);
                CREATE TABLE orchestration_v2_projection_provider_threads (
                    thread_id TEXT, driver TEXT, updated_at TEXT, payload_json TEXT);
                INSERT INTO orchestration_v2_projection_threads VALUES ('t1', '新线程'), ('t2', '别的线程');
                INSERT INTO orchestration_v2_projection_provider_threads VALUES
                    ('t1', 'antigravity', '1', '{"nativeThreadRef":{"nativeId":"c2"}}'),
                    ('t2', 'codex', '2', '{"nativeThreadRef":{"nativeId":"c2"}}'), ('t2', 'antigravity', '3', '坏数据');
                """)
            #expect(await titles.title(of: "c2", log: directory.appending(path: "c2.db")) == "新线程")
            run("UPDATE orchestration_v2_projection_threads SET title = '整理零件' WHERE thread_id = 't1'")
            #expect(await titles.title(of: "c2", log: directory.appending(path: "c2.db")) == "整理零件")
            #expect(await titles.title(of: "c1", log: directory.appending(path: "c1.db")) == "修复登录")
            run("DROP TABLE orchestration_v2_projection_threads")
            #expect(await titles.title(of: "c1", log: directory.appending(path: "c1.db")) == "修复登录")
        }
    }

    @Test func 模型名称() {
        #expect(["gemini-4-neon", "gemini-4-neon-c", "gemini-4-helium", "claude-opus-5-5-thinking", "gpt-6.3-astra-xhigh", "gemini-3.8-flash"]
            .map(AntigravityLogSource.modelName)
            == ["gemini-4-neon", "gemini-4-neon", "gemini-helium", "claude-opus-5-5", "gpt-6.3-astra", "gemini-3.8-flash"])
    }
}
