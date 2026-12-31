import Foundation
import TiquotaCore

/// 解析 Antigravity 的会话库。每个会话是一个 SQLite 文件，内容是未公开的 protobuf。
///
/// 用量的字段编号参考了 CodexBar（MIT）。时间、耗时和关联方式用本机的 4796 次响应核对过：
/// `steps` 里每次响应都带有用量和起止时间，与 `gen_metadata` 的响应 ID 和各项用量完全一致；
/// 模型名只在 `gen_metadata` 里有。
public struct AntigravityLogSource: SessionLogSource {
    public let provider = ProviderID.antigravity
    public let parserVersion = 1
    /// 除 Gemini 外，也可以在 Antigravity 里使用 Claude 和 GPT
    public let priceVendors = ["gemini", "anthropic", "openai"]
    private let home: URL

    public init(home: URL) { self.home = home }

    private var official: [URL] {
        ["antigravity-cli", "antigravity-acp", "antigravity"]
            .map { home.appending(path: ".gemini").appending(path: $0).appending(path: "conversations") }
    }

    /// T3 Code 为每个账号单独建立目录
    private var profiles: URL { home.appending(path: ".t3/userdata/providers/antigravity") }

    /// 账号的数量会变化，所以每次重新列出。
    public var roots: [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: profiles.path)) ?? []
        return official + names.sorted().map { profiles.appending(path: $0).appending(path: "antigravity-acp/conversations") }
    }

    /// 监听上级目录，之后新增的账号也能及时发现。
    public var watchedDirectories: [URL] { official + [profiles] }

    public func canParse(_ file: URL) -> Bool { file.pathExtension == "db" }

    /// 会话进行中时，新内容先写入 `-wal` 文件，主文件不变。
    public func companions(of file: URL) -> [URL] { [URL(filePath: file.path + "-wal")] }

    public func owner(ofCompanion file: URL) -> URL? {
        file.pathExtension == "db-wal" ? URL(filePath: String(file.path.dropLast(4))) : nil
    }

    private struct State: Codable {
        var project: String?
        var model: String?
        var phase = PhaseTracker()
    }

    private struct Usage {
        var modelID: Int?
        var responseID: String?
        var tokens = TokenCounts()
    }

    private struct Step {
        var usage: Usage?
        var startedAt: Date?
        var endedAt: Date?
    }

    /// `steps.step_type` 的取值
    private enum StepType {
        static let userInput: Int64 = 14, response: Int64 = 15, error: Int64 = 17
    }
    /// `steps.status` 的取值，其他值表示还在进行
    private enum Status {
        static let completed: Int64 = 3, cancelled: Int64 = 6, failed: Int64 = 7
    }

    /// 每次都完整读取：会话库里的行可能被修改，不能只看新增的。去重键保证不会重复统计。
    public func parse(_ file: URL, from cursor: LogCursor?) throws -> ParsedBatch {
        for _ in 0..<2 {
            do { return try parse(file) } catch is SQLiteSnapshot.Changed {
                // 刚好碰上写入，稍等再读
                usleep(50_000)
            }
        }
        return try parse(file)
    }

    private func parse(_ file: URL) throws -> ParsedBatch {
        let sessionID = file.deletingPathExtension().lastPathComponent
        let content = try SQLiteSnapshot.read(file, empty: (State(), [], 0)) { database -> (State, [UsageEvent], Int) in
            var state = State()
            var events: [UsageEvent] = []
            var skipped = 0
            guard try database.hasTables(["gen_metadata", "steps"]) else { return (state, events, skipped) }
            if try database.hasTables(["trajectory_metadata_blob"]) {
                state.project = try database.query("SELECT data FROM trajectory_metadata_blob LIMIT 1") {
                    Self.project([UInt8]($0.blob(0)))
                }.first ?? nil
            }
            var models: [String: String] = [:]
            var modelNames: [Int: String] = [:]
            let generations = try database.query("SELECT data FROM gen_metadata ORDER BY idx") {
                Self.generation([UInt8]($0.blob(0)))
            }
            for (usage, model) in generations {
                guard let model else { continue }
                if let id = usage?.responseID { models[id] = model }
                if let id = usage?.modelID { modelNames[id] = model }
            }
            let rows = try database.query("SELECT idx, step_type, status, metadata FROM steps ORDER BY idx") {
                (index: $0.int(0), type: $0.int(1), status: $0.int(2), step: Self.step([UInt8]($0.blob(3))))
            }
            for row in rows {
                guard let step = row.step else {
                    if row.type == StepType.response { skipped += 1 }
                    continue
                }
                track(type: row.type, status: row.status, step: step, in: &state.phase)
                guard let usage = step.usage, usage.tokens.total > 0 else { continue }
                let model = usage.responseID.flatMap { models[$0] } ?? usage.modelID.flatMap { modelNames[$0] }
                state.model = model ?? state.model
                // 还没有结束的响应，等结束后再统计
                guard let endedAt = step.endedAt else { continue }
                events.append(UsageEvent(
                    provider: .antigravity, key: usage.responseID ?? "\(sessionID):\(row.index)",
                    sessionID: sessionID, projectPath: state.project, model: model ?? "unknown",
                    startedAt: step.startedAt.flatMap { $0 < endedAt ? $0 : nil }, endedAt: endedAt,
                    tokens: usage.tokens))
            }
            return (state, events, skipped)
        }
        // 位置固定为 0：文件不是顺序追加的，是否变化由大小和修改时间判断
        return ParsedBatch(
            events: content.1, cursor: LogCursor(offset: 0, state: try JSONEncoder().encode(content.0)),
            skippedLines: content.2)
    }

    /// 最后一步决定会话的状态。
    private func track(type: Int64, status: Int64, step: Step, in phase: inout PhaseTracker) {
        phase.touch(step.startedAt)
        phase.touch(step.endedAt)
        // 有的步骤没有结束时间，例如用户输入，所以要看状态
        let isFinished = step.endedAt != nil || [Status.completed, Status.cancelled, Status.failed].contains(status)
        let time = isFinished ? step.endedAt ?? step.startedAt : step.startedAt
        switch type {
        case StepType.response:
            // 需要执行工具时，工具的步骤紧接着出现；没有后续步骤说明回合结束
            phase.enter(isFinished ? .idle : .generating, at: time)
        case StepType.userInput:
            phase.enter(.generating, at: time)
        case StepType.error:
            phase.enter(.idle, at: time)
        default:
            // 工具执行完开始新一轮请求；被取消或出错后没有新的步骤，就停在空闲
            phase.enter(!isFinished ? .runningTool : status == Status.completed ? .generating : .idle, at: time)
        }
    }

    public func activity(of file: URL, at cursor: LogCursor) -> SessionActivity? {
        guard let state = try? JSONDecoder().decode(State.self, from: cursor.state),
              let since = state.phase.since, let updatedAt = state.phase.updatedAt else { return nil }
        return SessionActivity(
            provider: provider, sessionID: file.deletingPathExtension().lastPathComponent, projectPath: state.project,
            model: state.model, phase: state.phase.phase, since: since, updatedAt: updatedAt)
    }

    // MARK: - 字段

    /// `gen_metadata.data`：`1.4` 是用量，`1.19` 是模型名
    private static func generation(_ data: [UInt8]) -> (Usage?, model: String?) {
        var usage: Usage?, model: String?
        try? ProtobufReader.forEachField(data[...]) { number, value in
            guard number == 1, let chat = value.message else { return }
            try ProtobufReader.forEachField(chat) { number, value in
                if number == 4, let message = value.message { usage = try Self.usage(message) }
                if number == 19 { model = value.text.map(modelName) }
            }
        }
        return (usage, model)
    }

    /// `steps.metadata`：`1` 开始时间，`8` 结束时间，`9` 用量
    private static func step(_ data: [UInt8]) -> Step? {
        guard !data.isEmpty else { return nil }
        var step = Step()
        do {
            try ProtobufReader.forEachField(data[...]) { number, value in
                guard let message = value.message else { return }
                switch number {
                case 1: step.startedAt = try time(message)
                case 8: step.endedAt = try time(message)
                case 9: step.usage = try usage(message)
                default: break
                }
            }
        } catch { return nil }
        return step
    }

    /// 1 模型编号，2 输入（不含缓存），3 输出（含推理），4 缓存写入，5 缓存读取，9 推理，11 响应 ID
    private static func usage(_ message: ArraySlice<UInt8>) throws -> Usage {
        var usage = Usage(), counts: [Int: Int] = [:]
        try ProtobufReader.forEachField(message) { number, value in
            if number == 1 { usage.modelID = value.count }
            if number == 11 { usage.responseID = value.text }
            if case .integer = value, (2...10).contains(number) {
                // 单次响应不可能超过十亿，这样的数值说明内容损坏或格式变了
                guard let count = value.count, count <= 1_000_000_000 else { throw ProtobufReader.Malformed() }
                counts[number] = count
            }
        }
        usage.tokens = TokenCounts(
            input: counts[2] ?? 0, cacheRead: counts[5] ?? 0, cacheWrite: counts[4] ?? 0,
            output: counts[3] ?? 0, reasoning: counts[9] ?? 0)
        return usage
    }

    private static func time(_ message: ArraySlice<UInt8>) throws -> Date? {
        var seconds: Int?, nanoseconds = 0
        try ProtobufReader.forEachField(message) { number, value in
            if number == 1 { seconds = value.count }
            if number == 2 { nanoseconds = value.count ?? 0 }
        }
        // 1970 年之后、2100 年之前
        guard let seconds, (1...4_102_444_800).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9)
    }

    /// `trajectory_metadata_blob.data`：`1.1` 是工作目录
    private static func project(_ data: [UInt8]) -> String? {
        var result: String?
        try? ProtobufReader.forEachField(data[...]) { number, value in
            guard number == 1, let workspace = value.message else { return }
            try ProtobufReader.forEachField(workspace) { number, value in
                if number == 1, result == nil { result = value.text }
            }
        }
        guard let result else { return nil }
        return result.hasPrefix("file://") ? URL(string: result)?.path(percentEncoded: false) : result
    }

    /// 去掉只影响路由和推理强度的后缀，得到官方模型名，否则查不到价格。
    ///
    /// 会话每次变化都要重新处理全部响应，所以不用正则表达式。
    static func modelName(_ raw: String) -> String {
        let name = suffixes.first { raw.hasSuffix($0) }.map { String(raw.dropLast($0.count)) } ?? raw
        return aliases[name] ?? name
    }

    private static let suffixes = ["-minimal", "-low", "-medium", "-high", "-xhigh", "-max", "-thinking", "-tiered"]
    /// 与 gemini-4-neon 的模型编号相同（实测）；helium 的官方名称里没有 4，参考 CodexBar
    private static let aliases = ["gemini-4-neon-c": "gemini-4-neon", "gemini-4-helium": "gemini-helium"]
}
