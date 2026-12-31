import Foundation

/// 日志文件的读取记录，用来判断哪些内容是新的。
public struct LogFileRecord: Sendable, Equatable {
    public let path: String
    public let provider: ProviderID
    public let inode: UInt64
    public let size: Int64
    public let modifiedAt: Double
    public let parserVersion: Int
    public let cursor: LogCursor
    /// 读取位置之前一小段内容的摘要，用来发现文件被原地重写。只保存摘要，不保存内容。
    public let fingerprint: Data
}

/// 带成本的事件。`usd` 为 nil 表示未定价。
public struct PricedEvent: Sendable {
    public let event: UsageEvent
    public let usd: Double?
    public let priceRevision: String?
}

public enum UsageGrouping: String, Sendable, CaseIterable {
    case day, provider, model, project, session

    /// 时间按 UTC 保存，按本地时区的自然日统计。
    /// 先去掉小数部分：SQLite 会四舍五入到毫秒，午夜前的最后一瞬会被算到第二天。
    fileprivate static let localDay = "date(CAST(ended_at AS INTEGER), 'unixepoch', 'localtime')"

    fileprivate var expression: String {
        switch self {
        case .day: Self.localDay
        case .provider: "provider"
        case .model: "model"
        case .project: "coalesce(project, '')"
        case .session: "session_id"
        }
    }
}

public struct UsageSummary: Sendable, Equatable {
    /// 分组的值，例如日期、模型名、项目路径
    public let key: String
    /// 分组内只有一家工具时才有值
    public let provider: ProviderID?
    public let requests: Int
    public let tokens: TokenCounts
    /// 已定价部分的 API 等价成本
    public let usd: Double
    /// 未定价的请求数。大于 0 时，`usd` 只是一部分。
    public let unpricedRequests: Int
    public let lastUsedAt: Date

    /// 把多行合并成一行合计。没有数据时返回 nil。
    public static func total(of rows: [UsageSummary], key: String) -> UsageSummary? {
        guard let first = rows.first else { return nil }
        return UsageSummary(
            key: key, provider: rows.allSatisfy { $0.provider == first.provider } ? first.provider : nil,
            requests: rows.reduce(0) { $0 + $1.requests }, tokens: rows.reduce(TokenCounts()) { $0 + $1.tokens },
            usd: rows.reduce(0) { $0 + $1.usd }, unpricedRequests: rows.reduce(0) { $0 + $1.unpricedRequests },
            lastUsedAt: rows.map(\.lastUsedAt).max() ?? first.lastUsedAt)
    }
}

/// 一家工具在一个自然日的用量。
public struct DailyUsage: Sendable, Equatable {
    /// 本地时区的日期，例如 `2026-12-31`
    public let day: String
    public let provider: ProviderID
    public let tokens: TokenCounts
    /// 已定价部分的成本
    public let usd: Double
    public let requests: Int
    public let unpricedRequests: Int

    public init(
        day: String, provider: ProviderID, tokens: TokenCounts, usd: Double, requests: Int = 1, unpricedRequests: Int = 0
    ) {
        self.day = day
        self.provider = provider
        self.tokens = tokens
        self.usd = usd
        self.requests = requests
        self.unpricedRequests = unpricedRequests
    }
}

/// 一个会话在一个自然日里使用一个模型的用量。明细页的全部表格和图表都由它汇总得出。
public struct UsageDetail: Sendable, Equatable {
    /// 本地时区的日期，例如 `2026-12-31`
    public let day: String
    public let session: LiveSession.ID
    public let project: String?
    public let model: String
    public let tokens: TokenCounts
    /// 已定价部分的成本
    public let usd: Double
    public let requests: Int
    public let unpricedRequests: Int
    public let lastUsedAt: Date
    /// 会话日志的路径，用来读取标题。日志已经删除时为 nil
    public let logPath: String?

    public init(
        day: String, session: LiveSession.ID, project: String?, model: String, tokens: TokenCounts, usd: Double,
        requests: Int = 1, unpricedRequests: Int = 0, lastUsedAt: Date, logPath: String? = nil
    ) {
        self.day = day
        self.session = session
        self.project = project
        self.model = model
        self.tokens = tokens
        self.usd = usd
        self.requests = requests
        self.unpricedRequests = unpricedRequests
        self.lastUsedAt = lastUsedAt
        self.logPath = logPath
    }
}

/// 数据库的大小和内容，用于数据管理。
public struct StorageInfo: Sendable, Equatable {
    /// 包括还没有合并的 `-wal`
    public let bytes: Int64
    public let requests: Int
    /// 最早的一次请求
    public let earliest: Date?
    public let logFiles: Int

    public init(bytes: Int64, requests: Int, earliest: Date?, logFiles: Int) {
        self.bytes = bytes
        self.requests = requests
        self.earliest = earliest
        self.logFiles = logFiles
    }
}

/// 用量数据库。
///
/// 只保存 token 数、时间、模型、会话 ID 和项目路径，不保存提示词、回复、工具参数和账号信息。
public actor UsageStore {
    static let schemaVersion = 4
    /// 额度历史保留的时间
    static let quotaHistoryDuration: TimeInterval = 90 * 86_400

    private let database: SQLiteDatabase
    private let url: URL

    public init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        database = try SQLiteDatabase(path: url.path)
        try Self.migrate(database)
    }

    /// 切换日志模式时不受 `busy_timeout` 保护，其他进程正在切换会立即报错，所以自己重试。
    private static func enableWAL(_ database: SQLiteDatabase) throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            do {
                try database.execute("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;")
                return
            } catch let error as SQLiteError where error.isBusy && ContinuousClock.now < deadline {
                usleep(20_000)
            }
        }
    }

    private static func migrate(_ database: SQLiteDatabase) throws {
        try enableWAL(database)
        // 检查和升级在同一个事务里，避免两个进程同时升级
        try database.transaction {
            let version = try database.query("PRAGMA user_version") { Int($0.int(0)) }.first ?? 0
            guard version <= schemaVersion else {
                throw SQLiteError(code: 0, message: "数据库由更新的版本创建（\(version)），请升级应用")
            }
            if version < 1 {
                try database.execute("""
                    CREATE TABLE log_file (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        path TEXT NOT NULL UNIQUE,
                        provider TEXT NOT NULL,
                        inode INTEGER NOT NULL,
                        size INTEGER NOT NULL,
                        modified_at REAL NOT NULL,
                        parser_version INTEGER NOT NULL,
                        offset INTEGER NOT NULL,
                        state BLOB NOT NULL
                    );
                    CREATE TABLE usage_event (
                        provider TEXT NOT NULL,
                        key TEXT NOT NULL,
                        file_id INTEGER NOT NULL,
                        session_id TEXT NOT NULL,
                        project TEXT,
                        model TEXT NOT NULL,
                        started_at REAL,
                        ended_at REAL NOT NULL,
                        input INTEGER NOT NULL,
                        cache_read INTEGER NOT NULL,
                        cache_write INTEGER NOT NULL,
                        cache_write_1h INTEGER NOT NULL,
                        output INTEGER NOT NULL,
                        reasoning INTEGER NOT NULL,
                        price_tags TEXT NOT NULL,
                        cost_usd REAL,
                        price_rev TEXT,
                        PRIMARY KEY (provider, key)
                    ) WITHOUT ROWID;
                    CREATE INDEX usage_event_time ON usage_event (ended_at);
                    CREATE INDEX usage_event_file ON usage_event (file_id);
                    """)
            }
            if version < 2 {
                // 默认值为空，与任何内容都不匹配，已有文件会重新解析一次
                try database.execute("ALTER TABLE log_file ADD COLUMN fingerprint BLOB NOT NULL DEFAULT x''")
            }
            if version < 3 {
                try database.execute("""
                    CREATE TABLE quota_sample (
                        provider TEXT NOT NULL,
                        window TEXT NOT NULL,
                        captured_at REAL NOT NULL,
                        used_percent REAL NOT NULL,
                        resets_at REAL,
                        PRIMARY KEY (provider, window, captured_at)
                    ) WITHOUT ROWID;
                    """)
            }
            if version < 4 {
                // 有会话在工作时，每秒都会查询它们的累计 token
                try database.execute("CREATE INDEX usage_event_session ON usage_event (session_id)")
            }
            try database.execute("PRAGMA user_version = \(schemaVersion)")
        }
    }

    // MARK: - 写入

    public func fileRecords() throws -> [String: LogFileRecord] {
        let records = try database.query("""
            SELECT path, provider, inode, size, modified_at, parser_version, offset, state, fingerprint FROM log_file
            """) { row in
            LogFileRecord(
                path: row.text(0), provider: ProviderID(rawValue: row.text(1)),
                inode: UInt64(bitPattern: row.int(2)), size: row.int(3), modifiedAt: row.double(4),
                parserVersion: Int(row.int(5)), cursor: LogCursor(offset: row.int(6), state: row.blob(7)),
                fingerprint: row.blob(8))
        }
        return Dictionary(uniqueKeysWithValues: records.map { ($0.path, $0) })
    }

    /// 在同一个事务里写入事件和读取位置，中途崩溃时不会丢失或重复。
    /// - Parameter replacing: 用新事件替换这个文件之前产生的全部事件，用于解析规则变化后的重新解析
    public func commit(_ record: LogFileRecord, events: [PricedEvent], replacing: Bool) throws {
        try database.transaction {
            let id = try database.query("""
                INSERT INTO log_file (
                    path, provider, inode, size, modified_at, parser_version, offset, state, fingerprint
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (path) DO UPDATE SET
                    provider = excluded.provider, inode = excluded.inode, size = excluded.size,
                    modified_at = excluded.modified_at, parser_version = excluded.parser_version,
                    offset = excluded.offset, state = excluded.state, fingerprint = excluded.fingerprint
                RETURNING id
                """, [
                    .text(record.path), .text(record.provider.rawValue), .integer(Int64(bitPattern: record.inode)),
                    .integer(record.size), .real(record.modifiedAt), .integer(Int64(record.parserVersion)),
                    .integer(record.cursor.offset), .blob(record.cursor.state),
                    .blob(record.fingerprint),
                ]) { $0.int(0) }[0]
            let old = replacing ? try oldEvents(fileID: id) : []
            let keys = Set(events.map(\.event.key))
            // 先合并再删除不再产生的记录，没有变化的事件才能保留原来的成本。
            // 新规则可能只改了去重键，这时按内容找到原来的记录
            let removed = old.filter { !keys.contains($0.key) }
            let costs = Dictionary(removed.map { ($0.content, $0) }, uniquingKeysWith: { first, _ in first })
            for event in events {
                if let same = costs[Self.content(of: event.event)] {
                    try insert(PricedEvent(
                        event: event.event, usd: same.usd ?? event.usd,
                        priceRevision: same.usd == nil ? event.priceRevision : same.priceRevision
                    ), fileID: id, replacing: true)
                } else {
                    try insert(event, fileID: id, replacing: replacing)
                }
            }
            for key in removed.map(\.key) {
                try database.run(
                    "DELETE FROM usage_event WHERE provider = ? AND key = ?", [.text(record.provider.rawValue), .text(key)])
            }
        }
    }

    private struct OldEvent {
        let key: String
        let content: String
        let usd: Double?
        let priceRevision: String?
    }

    private func oldEvents(fileID: Int64) throws -> [OldEvent] {
        try database.query("""
            SELECT key, session_id, ended_at, model, price_tags,
                input, cache_read, cache_write, cache_write_1h, output, reasoning, cost_usd, price_rev
            FROM usage_event WHERE file_id = ?
            """, [.integer(fileID)]) { row in
            OldEvent(
                key: row.text(0),
                content: Self.content(
                    session: row.text(1), endedAt: row.double(2), model: row.text(3), tags: row.text(4),
                    tokens: Self.tokens(row, from: 5)),
                usd: row.isNull(11) ? nil : row.double(11), priceRevision: row.optionalText(12))
        }
    }

    /// 决定成本的全部内容，加上会话和时间，足以认出同一条响应。
    private static func content(of event: UsageEvent) -> String {
        content(
            session: event.sessionID, endedAt: event.endedAt.timeIntervalSince1970, model: event.model,
            tags: event.priceTags.joined(separator: ","), tokens: event.tokens)
    }

    private static func content(
        session: String, endedAt: Double, model: String, tags: String, tokens: TokenCounts
    ) -> String {
        "\(session)|\(Int((endedAt * 1000).rounded()))|\(model)|\(tags)|\(tokens)"
    }

    /// 键相同时的处理：
    /// - 同一会话：是同一条响应的后续内容，时间范围取并集，token 取更完整的一份；
    /// - 不同会话：是分叉时复制的历史，归最早的会话，结果与读取顺序无关。
    ///
    /// token 没有变化时保留原来的成本，官方调价不影响历史数据。
    /// - Parameter replacing: 解析规则变化时，完全以新的结果为准
    private static func insertSQL(replacing: Bool) -> String {
        let sameSession = "session_id = excluded.session_id"
        let mergesTime = replacing ? "0" : sameSession
        let takesNew = replacing ? "1" : "(session_id <> excluded.session_id OR excluded.output >= output)"
        let content = [
            "model", "price_tags", "input", "cache_read", "cache_write", "cache_write_1h", "output", "reasoning",
        ]
        let unchanged = "(\(content.joined(separator: ", "))) = "
            + "(\(content.map { "excluded." + $0 }.joined(separator: ", ")))"
        let keepsCost = "(NOT \(takesNew) OR (cost_usd IS NOT NULL AND \(unchanged)))"
        return """
            INSERT INTO usage_event (
                provider, key, file_id, session_id, project, model, started_at, ended_at,
                input, cache_read, cache_write, cache_write_1h, output, reasoning, price_tags, cost_usd, price_rev
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (provider, key) DO UPDATE SET
                file_id = excluded.file_id,
                session_id = excluded.session_id,
                project = excluded.project,
                started_at = CASE WHEN \(mergesTime)
                    THEN min(coalesce(started_at, excluded.started_at), coalesce(excluded.started_at, started_at))
                    ELSE excluded.started_at END,
                ended_at = CASE WHEN \(mergesTime) THEN max(ended_at, excluded.ended_at) ELSE excluded.ended_at END,
                cost_usd = CASE WHEN \(keepsCost) THEN cost_usd ELSE excluded.cost_usd END,
                price_rev = CASE WHEN \(keepsCost) THEN price_rev ELSE excluded.price_rev END,
                \(content.map { "\($0) = CASE WHEN \(takesNew) THEN excluded.\($0) ELSE \($0) END" }.joined(separator: ", "))
            WHERE \(sameSession) OR (excluded.ended_at, excluded.session_id) < (ended_at, session_id)
            """
    }

    private static let mergingSQL = insertSQL(replacing: false)
    private static let replacingSQL = insertSQL(replacing: true)

    private func insert(_ priced: PricedEvent, fileID: Int64, replacing: Bool) throws {
        let event = priced.event, tokens = event.tokens
        try database.run(replacing ? Self.replacingSQL : Self.mergingSQL, [
            .text(event.provider.rawValue), .text(event.key), .integer(fileID),
            .text(event.sessionID), .optional(event.projectPath), .text(event.model),
            .optional(event.startedAt?.timeIntervalSince1970), .real(event.endedAt.timeIntervalSince1970),
            .integer(Int64(tokens.input)), .integer(Int64(tokens.cacheRead)),
            .integer(Int64(tokens.cacheWrite)), .integer(Int64(tokens.cacheWrite1h)),
            .integer(Int64(tokens.output)), .integer(Int64(tokens.reasoning)),
            .text(event.priceTags.joined(separator: ",")), .optional(priced.usd), .optional(priced.priceRevision),
        ])
    }

    /// 保存额度历史，用来分析消耗速度。只在数值变化时写入。
    public func saveQuota(_ snapshot: QuotaSnapshot) throws {
        guard let capturedAt = snapshot.capturedAt?.timeIntervalSince1970 else { return }
        try database.transaction {
            for window in snapshot.windows {
                guard let percent = window.usedPercent else { continue }
                let latest = try database.query("""
                    SELECT used_percent, captured_at FROM quota_sample
                    WHERE provider = ? AND window = ? ORDER BY captured_at DESC LIMIT 1
                    """, [.text(snapshot.provider.rawValue), .text(window.id)]) { ($0.double(0), $0.double(1)) }.first
                if let latest, latest.0 == percent || latest.1 >= capturedAt { continue }
                try database.run("INSERT INTO quota_sample VALUES (?, ?, ?, ?, ?)", [
                    .text(snapshot.provider.rawValue), .text(window.id), .real(capturedAt), .real(percent),
                    .optional(window.resetsAt?.timeIntervalSince1970),
                ])
            }
            try database.run(
                "DELETE FROM quota_sample WHERE captured_at < ?", [.real(capturedAt - Self.quotaHistoryDuration)])
        }
    }

    public func quotaHistory(provider: ProviderID, window: String) throws -> [(capturedAt: Date, percent: Double)] {
        try database.query("""
            SELECT captured_at, used_percent FROM quota_sample WHERE provider = ? AND window = ? ORDER BY captured_at
            """, [.text(provider.rawValue), .text(window)]) { (Date(timeIntervalSince1970: $0.double(0)), $0.double(1)) }
    }

    /// 源日志已删除时，只删除读取记录，保留统计数据。
    public func forgetFiles(_ paths: [String]) throws {
        try database.transaction {
            for path in paths { try database.run("DELETE FROM log_file WHERE path = ?", [.text(path)]) }
        }
    }

    /// 让全部日志在下次扫描时从头解析，并替换之前的结果。
    /// 源日志已删除的统计，以及没有变化的历史成本都会保留。
    public func invalidateFiles() throws {
        // 与任何解析器的版本都不同
        try database.run("UPDATE log_file SET parser_version = -1")
    }

    /// 为未定价的事件补算成本，返回补上的数量。已有成本的不变。
    public func priceMissing(
        using price: @Sendable (ProviderID, String, TokenCounts, [String]) -> (usd: Double, revision: String)?
    ) throws -> Int {
        try database.transaction {
            let missing = try database.query("""
                SELECT provider, key, model, input, cache_read, cache_write, cache_write_1h, output, reasoning, price_tags
                FROM usage_event WHERE cost_usd IS NULL
                """) { row in
                (provider: row.text(0), key: row.text(1), model: row.text(2), tokens: Self.tokens(row, from: 3),
                 tags: row.text(9).split(separator: ",").map(String.init))
            }
            var count = 0
            for item in missing {
                guard let cost = price(ProviderID(rawValue: item.provider), item.model, item.tokens, item.tags)
                else { continue }
                count += try database.run(
                    "UPDATE usage_event SET cost_usd = ?, price_rev = ? WHERE provider = ? AND key = ?",
                    [.real(cost.usd), .text(cost.revision), .text(item.provider), .text(item.key)])
            }
            return count
        }
    }

    // MARK: - 查询

    public func storageInfo() throws -> StorageInfo {
        let files = ["", "-wal", "-shm"].map { url.path + $0 }
        let bytes = files.reduce(Int64(0)) { total, path in
            total + ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0)
        }
        return try database.query("""
            SELECT count(*), min(ended_at), (SELECT count(*) FROM log_file) FROM usage_event
            """) { row in
            StorageInfo(
                bytes: bytes, requests: Int(row.int(0)),
                earliest: row.isNull(1) ? nil : Date(timeIntervalSince1970: row.double(1)),
                logFiles: Int(row.int(2)))
        }[0]
    }

    /// 按维度汇总。时间范围为 `[from, to)`。
    public func summarize(
        by grouping: UsageGrouping, from: Date? = nil, to: Date? = nil,
        providers: [ProviderID] = [], session: String? = nil
    ) throws -> [UsageSummary] {
        var conditions: [String] = []
        var values: [SQLiteValue] = []
        if let session { conditions.append("session_id = ?"); values.append(.text(session)) }
        if let from { conditions.append("ended_at >= ?"); values.append(.real(from.timeIntervalSince1970)) }
        if let to { conditions.append("ended_at < ?"); values.append(.real(to.timeIntervalSince1970)) }
        if !providers.isEmpty {
            conditions.append("provider IN (\(providers.map { _ in "?" }.joined(separator: ", ")))")
            values += providers.map { .text($0.rawValue) }
        }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        // 不同工具的模型名和会话 ID 互不相关，不能合并
        let separate = [.model, .session].contains(grouping) ? ", provider" : ""
        return try database.query("""
            SELECT \(grouping.expression) AS grouping_key,
                CASE WHEN min(provider) = max(provider) THEN min(provider) END,
                count(*), total(cost_usd), sum(cost_usd IS NULL), max(ended_at),
                sum(input), sum(cache_read), sum(cache_write), sum(cache_write_1h), sum(output), sum(reasoning)
            FROM usage_event \(filter)
            GROUP BY grouping_key\(separate)
            ORDER BY \(grouping == .day ? "grouping_key" : "total(cost_usd) DESC, grouping_key")
            """, values) { row in
            UsageSummary(
                key: row.text(0), provider: row.optionalText(1).map(ProviderID.init(rawValue:)),
                requests: Int(row.int(2)), tokens: Self.tokens(row, from: 6),
                usd: row.double(3), unpricedRequests: Int(row.int(4)),
                lastUsedAt: Date(timeIntervalSince1970: row.double(5)))
        }
    }

    /// 每个自然日、每家工具一行，按日期排列。
    public func dailyUsage(providers: [ProviderID]) throws -> [DailyUsage] {
        guard !providers.isEmpty else { return [] }
        return try database.query("""
            SELECT \(UsageGrouping.localDay) AS day, provider,
                sum(input), sum(cache_read), sum(cache_write), sum(cache_write_1h), sum(output), sum(reasoning),
                total(cost_usd), count(*), sum(cost_usd IS NULL)
            FROM usage_event WHERE provider IN (\(providers.map { _ in "?" }.joined(separator: ", ")))
            GROUP BY day, provider ORDER BY day, provider
            """, providers.map { .text($0.rawValue) }) { row in
            DailyUsage(
                day: row.text(0), provider: ProviderID(rawValue: row.text(1)), tokens: Self.tokens(row, from: 2),
                usd: row.double(8), requests: Int(row.int(9)), unpricedRequests: Int(row.int(10)))
        }
    }

    /// 明细。时间范围为 `[from, to)`。
    public func details(from: Date, to: Date, providers: [ProviderID]) throws -> [UsageDetail] {
        guard !providers.isEmpty else { return [] }
        return try database.query("""
            SELECT \(UsageGrouping.localDay) AS day, event.provider, session_id, project, model,
                sum(input), sum(cache_read), sum(cache_write), sum(cache_write_1h), sum(output), sum(reasoning),
                total(cost_usd), count(*), sum(cost_usd IS NULL), max(ended_at), min(log_file.path)
            FROM usage_event AS event LEFT JOIN log_file ON log_file.id = event.file_id
            WHERE ended_at >= ? AND ended_at < ?
                AND event.provider IN (\(providers.map { _ in "?" }.joined(separator: ", ")))
            GROUP BY day, event.provider, session_id, project, model
            ORDER BY day, event.provider, session_id, project, model
            """, [.real(from.timeIntervalSince1970), .real(to.timeIntervalSince1970)] + providers.map { .text($0.rawValue) }
        ) { row in
            UsageDetail(
                day: row.text(0),
                session: LiveSession.ID(provider: ProviderID(rawValue: row.text(1)), sessionID: row.text(2)),
                project: row.optionalText(3), model: row.text(4), tokens: Self.tokens(row, from: 5),
                usd: row.double(11), requests: Int(row.int(12)), unpricedRequests: Int(row.int(13)),
                lastUsedAt: Date(timeIntervalSince1970: row.double(14)), logPath: row.optionalText(15))
        }
    }

    /// 全部出现过的项目目录，用来归并工作树。
    public func projectPaths() throws -> [String] {
        try database.query("SELECT DISTINCT project FROM usage_event WHERE project IS NOT NULL") { $0.text(0) }
    }

    /// 指定会话的累计 token 总量。没有记录的会话不在结果里。
    public func sessionTokens(_ sessions: [LiveSession.ID]) throws -> [LiveSession.ID: Int] {
        guard !sessions.isEmpty else { return [:] }
        let rows = try database.query("""
            SELECT provider, session_id, sum(input + cache_read + cache_write + cache_write_1h + output)
            FROM usage_event WHERE session_id IN (\(sessions.map { _ in "?" }.joined(separator: ", ")))
            GROUP BY provider, session_id
            """, sessions.map { .text($0.sessionID) }) { row in
            (LiveSession.ID(provider: ProviderID(rawValue: row.text(0)), sessionID: row.text(1)), Int(row.int(2)))
        }
        let wanted = Set(sessions)
        return Dictionary(rows.filter { wanted.contains($0.0) }, uniquingKeysWith: +)
    }

    private static func tokens(_ row: SQLiteDatabase.Row, from index: Int32) -> TokenCounts {
        TokenCounts(
            input: Int(row.int(index)), cacheRead: Int(row.int(index + 1)),
            cacheWrite: Int(row.int(index + 2)), cacheWrite1h: Int(row.int(index + 3)),
            output: Int(row.int(index + 4)), reasoning: Int(row.int(index + 5)))
    }
}
