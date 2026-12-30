import Foundation
import TiquotaCore

/// 解析 Codex 的会话日志，支持 `.jsonl` 和 `.jsonl.zst`。
///
/// 用量有两种记录：
/// - `token_usage_record`：新格式，每次响应一条，带响应 ID；
/// - `token_count`：旧格式，只有会话累计值。新版本会在每条新格式记录之后再写一条，这时要跳过。
///
/// 旧会话用新版本继续时，同一个文件里前半段只有旧格式，所以不能按文件区分，要逐条判断。
public struct CodexLogSource: SessionLogSource {
    public let provider = ProviderID.codex
    public let parserVersion = 4
    public let priceVendors = ["openai"]
    public let roots: [URL]

    public init(home: URL) {
        roots = [home.appending(path: "sessions"), home.appending(path: "archived_sessions")]
    }

    public func canParse(_ file: URL) -> Bool {
        let name = file.lastPathComponent
        return name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst")
    }

    struct Usage: Codable, Equatable {
        var input_tokens: Int?
        var cached_input_tokens: Int?
        var cache_write_input_tokens: Int?
        var output_tokens: Int?
        var reasoning_output_tokens: Int?

        /// 输入包含缓存部分，要减去；输出已包含推理。
        var tokens: TokenCounts {
            let cached = cached_input_tokens ?? 0, written = cache_write_input_tokens ?? 0
            return TokenCounts(
                input: (input_tokens ?? 0) - cached - written, cacheRead: cached, cacheWrite: written,
                output: output_tokens ?? 0, reasoning: reasoning_output_tokens ?? 0)
        }

        /// 两次累计值之差。任何一项变小说明计数被重置，返回 nil。
        func minus(_ previous: Usage) -> Usage? {
            func difference(_ path: KeyPath<Usage, Int?>) -> Int { (self[keyPath: path] ?? 0) - (previous[keyPath: path] ?? 0) }
            let result = Usage(
                input_tokens: difference(\.input_tokens), cached_input_tokens: difference(\.cached_input_tokens),
                cache_write_input_tokens: difference(\.cache_write_input_tokens),
                output_tokens: difference(\.output_tokens),
                reasoning_output_tokens: difference(\.reasoning_output_tokens))
            let values = [
                result.input_tokens, result.cached_input_tokens, result.cache_write_input_tokens,
                result.output_tokens, result.reasoning_output_tokens,
            ]
            return values.allSatisfy { $0! >= 0 } ? result : nil
        }
    }

    private struct State: Codable {
        var sessionID: String?
        /// 最初的会话。旧格式没有响应 ID，用它识别分叉时复制过来的历史。
        var rootID: String?
        /// 累计值被重置的次数，区分重置前后相同的累计值
        var resets = 0
        var project: String?
        var model: String?
        var tier: String?
        var previousTotal: Usage?
        /// 刚处理过新格式记录，下一条旧格式计数是它的重复
        var awaitsCount = false
        var requestAt: Date?
        var phase: PhaseTracker?
        /// 已调用但还没有返回结果的工具
        var pendingCalls: Set<String> = []
        /// 回合已结束。之后才到的工具结果不能让会话重新变成生成中
        var isTurnEnded = false
    }

    private struct Line<Payload: Decodable>: Decodable {
        let payload: Payload
    }
    private struct SessionMeta: Decodable {
        let id: String?
        let cwd: String?
        let forked_from_id: String?
    }
    private struct TurnContext: Decodable {
        let model: String?
        let cwd: String?
    }
    private struct SettingsApplied: Decodable {
        struct Settings: Decodable { let service_tier: String? }
        let thread_settings: Settings
    }
    private struct UsageRecord: Decodable {
        let response_id: String
        let model: String?
        let usage: Usage
    }
    private struct TokenCount: Decodable {
        struct Info: Decodable {
            let total_token_usage: Usage
            let last_token_usage: Usage?
        }
        let info: Info?
    }
    private struct ToolCall: Decodable { let call_id: String? }
    private struct RawResponse: Decodable {
        struct Guardian: Decodable { let model: String? }
        let response_id: String?
        let token_usage: Usage?
        let guardian: Guardian?
    }

    public func parse(_ file: URL, from cursor: LogCursor?) throws -> ParsedBatch {
        let decoder = JSONDecoder()
        var state = State()
        var offset: Int64 = 0
        if let cursor, file.pathExtension != "zst" {
            state = try decoder.decode(State.self, from: cursor.state)
            offset = cursor.offset
        }
        var events: [UsageEvent] = []
        var skipped = 0
        var phase = state.phase ?? PhaseTracker()

        func decode<T: Decodable>(_ type: T.Type, _ line: UnsafeRawBufferPointer) -> T? {
            let value = (try? decoder.decode(Line<T>.self, from: line.data))?.payload
            if value == nil { skipped += 1 }
            return value
        }
        func append(key: String, model: String?, usage: Usage, at endedAt: Date, startedAt: Date?, tags: [String]) {
            events.append(UsageEvent(
                provider: .codex, key: key,
                sessionID: state.sessionID ?? Self.sessionID(from: file), projectPath: state.project,
                model: model ?? state.model ?? "unknown",
                startedAt: startedAt.flatMap { $0 < endedAt ? $0 : nil }, endedAt: endedAt,
                tokens: usage.tokens, priceTags: tags))
        }

        offset = try LogReader.forEachLine(in: file, from: offset) { line in
            guard let header = LogLineHeader(line, readsPayload: true) else {
                if line.contains("token_usage") { skipped += 1 }
                return
            }
            phase.touch(header.timestamp)
            switch header.type {
            case "token_usage_record":
                guard let record = decode(UsageRecord.self, line), let at = header.timestamp else { return }
                append(
                    key: record.response_id, model: record.model, usage: record.usage, at: at,
                    startedAt: state.requestAt, tags: Self.tags(state.tier))
                state.requestAt = nil
                state.awaitsCount = true
            case "turn_context":
                guard let context = decode(TurnContext.self, line) else { return }
                state.model = context.model ?? state.model
                state.project = state.project ?? context.cwd
            case "session_meta":
                guard let meta = decode(SessionMeta.self, line) else { return }
                // 分叉的会话会把上级会话的信息依次写进来：第一条是自己的，最后一条指向最初的会话
                state.rootID = meta.forked_from_id ?? meta.id ?? state.rootID
                guard state.sessionID == nil else { return }
                state.sessionID = meta.id
                state.project = meta.cwd
            case "event_msg", "response_item":
                switch header.payloadType {
                case "token_count":
                    guard let count = decode(TokenCount.self, line), let info = count.info,
                          let at = header.timestamp else { return }
                    let total = info.total_token_usage, previous = state.previousTotal
                    let difference = previous.flatMap { total.minus($0) }
                    if previous != nil, difference == nil { state.resets += 1 }
                    state.previousTotal = total
                    if state.awaitsCount {
                        state.awaitsCount = false
                        return
                    }
                    guard total != previous else { return }
                    // 文件的第一条累计值可能包含之前的历史，只取最近一次的用量
                    let root = state.rootID ?? state.sessionID ?? Self.sessionID(from: file)
                    // 包含全部计数，避免分叉后各自产生的响应恰好相同
                    let parts = [
                        state.resets, total.input_tokens, total.cached_input_tokens, total.cache_write_input_tokens,
                        total.output_tokens, total.reasoning_output_tokens,
                    ]
                    append(
                        key: "count:\(root):" + parts.map { String($0 ?? 0) }.joined(separator: ":"), model: nil,
                        usage: difference ?? info.last_token_usage ?? total, at: at,
                        startedAt: state.requestAt, tags: Self.tags(state.tier))
                    state.requestAt = nil
                case "raw_response_completed":
                    // 自动审查等旁路请求，不在上面两种记录里
                    guard let response = decode(RawResponse.self, line), let id = response.response_id,
                          let usage = response.token_usage, let at = header.timestamp else { return }
                    append(key: id, model: response.guardian?.model, usage: usage, at: at, startedAt: nil, tags: [])
                case "thread_settings_applied":
                    state.tier = decode(SettingsApplied.self, line)?.thread_settings.service_tier
                case "task_started", "user_message":
                    state.requestAt = header.timestamp ?? state.requestAt
                    if header.payloadType == "task_started" { state.pendingCalls = [] }
                    state.isTurnEnded = false
                    phase.enter(.generating, at: header.timestamp)
                case "function_call", "custom_tool_call":
                    guard !state.isTurnEnded, let id = decode(ToolCall.self, line)?.call_id else { return }
                    state.pendingCalls.insert(id)
                    phase.enter(.runningTool, at: header.timestamp)
                case let type where type.hasSuffix("_output"):
                    // 工具全部返回后开始新一轮请求
                    guard !state.isTurnEnded, let call = decode(ToolCall.self, line) else { return }
                    // 有编号但配不上的是迟到或重复的结果，忽略；没有编号的是回合开始时注入的内容
                    if let id = call.call_id, state.pendingCalls.remove(id) == nil { return }
                    guard state.pendingCalls.isEmpty else { return }
                    state.requestAt = header.timestamp ?? state.requestAt
                    phase.enter(.generating, at: header.timestamp)
                case "task_complete", "turn_aborted":
                    state.pendingCalls = []
                    state.isTurnEnded = true
                    phase.enter(.idle, at: header.timestamp)
                default: break
                }
            default: break
            }
        }
        state.phase = phase
        return ParsedBatch(
            events: events, cursor: LogCursor(offset: offset, state: try JSONEncoder().encode(state)),
            skippedLines: skipped)
    }

    public func activity(of file: URL, at cursor: LogCursor) -> SessionActivity? {
        // 归档的会话已经结束
        guard file.pathExtension != "zst", let state = try? JSONDecoder().decode(State.self, from: cursor.state),
              let phase = state.phase, let since = phase.since, let updatedAt = phase.updatedAt else { return nil }
        return SessionActivity(
            provider: provider, sessionID: state.sessionID ?? Self.sessionID(from: file),
            projectPath: state.project, model: state.model, phase: phase.phase, since: since, updatedAt: updatedAt)
    }

    /// `priority` 等服务等级的单价不同；默认等级不加标记。
    private static func tags(_ tier: String?) -> [String] {
        switch tier {
        case nil, "default", "auto", "standard": []
        case "fast": ["priority"]
        case let tier?: [tier]
        }
    }

    /// 文件名形如 `rollout-2026-12-30T12-00-00-<会话 ID>.jsonl.zst`
    private static func sessionID(from file: URL) -> String {
        let name = file.lastPathComponent.split(separator: ".").first.map(String.init) ?? file.lastPathComponent
        return name.count > 36 ? String(name.suffix(36)) : name
    }
}
