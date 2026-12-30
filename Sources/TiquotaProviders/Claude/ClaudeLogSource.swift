import Foundation
import TiquotaCore

/// 解析 Claude Code 的会话日志。
public struct ClaudeLogSource: SessionLogSource {
    public let provider = ProviderID.claude
    public let parserVersion = 3
    public let priceVendors = ["anthropic"]
    public let roots: [URL]

    public init(configDirectory: URL) {
        roots = [configDirectory.appending(path: "projects")]
    }

    public func canParse(_ file: URL) -> Bool { file.pathExtension == "jsonl" }

    private struct State: Codable {
        /// 会话开始时的目录。中途切换目录时，仍归到同一个项目。
        var project: String?
        /// 最近发出的请求，用来确定响应的开始时间
        var requests: [Request] = []
        /// 最近一次用户输入或工具结果的时间，旧版日志没有请求记录时使用
        var lastInputAt: Date?
        var sessionID: String?
        /// 最近使用的模型。发出请求时就能知道，不用等响应
        var model: String?
        var phase: PhaseTracker?

        struct Request: Codable {
            let id: String
            let at: Date
        }
    }

    private struct RequestLine: Decodable {
        struct Parameters: Decodable { let model: String? }
        let id: String?
        let sessionId: String?
        let params: Parameters?
    }
    private struct UserLine: Decodable { let cwd: String? }

    /// 用户中断时写入的消息。只看消息自身的文字，不看工具结果里的内容。
    private struct InterruptionLine: Decodable {
        struct Message: Decodable { let content: [Block] }
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        let message: Message

        var isInterruption: Bool {
            message.content.contains { $0.type == "text" && $0.text?.hasPrefix("[Request interrupted by user") == true }
        }
    }

    private struct AssistantLine: Decodable {
        struct Message: Decodable {
            let id: String?
            let model: String?
            let stop_reason: String?
            let usage: Usage?
        }
        struct Usage: Decodable {
            struct CacheCreation: Decodable {
                let ephemeral_1h_input_tokens: Int?
            }
            struct OutputDetails: Decodable {
                let thinking_tokens: Int?
            }
            let input_tokens: Int?
            let cache_read_input_tokens: Int?
            let cache_creation_input_tokens: Int?
            let cache_creation: CacheCreation?
            let output_tokens: Int?
            let output_tokens_details: OutputDetails?
            let speed: String?
            let inference_geo: String?
        }
        let sessionId: String?
        let requestId: String?
        let requestRef: String?
        let cwd: String?
        let message: Message
    }

    public func parse(_ file: URL, from cursor: LogCursor?) throws -> ParsedBatch {
        let decoder = JSONDecoder()
        var state = try cursor.map { try decoder.decode(State.self, from: $0.state) } ?? State()
        var events: [UsageEvent] = []
        var positions: [String: Int] = [:]
        var skipped = 0
        var phase = state.phase ?? PhaseTracker()

        let offset = try LogReader.forEachLine(in: file, from: cursor?.offset ?? 0) { line in
            guard let header = LogLineHeader(line) else {
                if line.contains("\"output_tokens\"") { skipped += 1 }
                return
            }
            phase.touch(header.timestamp)
            switch header.type {
            case "api-request":
                guard let request = try? decoder.decode(RequestLine.self, from: line.data),
                      let at = header.timestamp else { return }
                state.requests.append(State.Request(id: request.id ?? "", at: at))
                if state.requests.count > 32 { state.requests.removeFirst() }
                state.sessionID = request.sessionId ?? state.sessionID
                state.model = request.params?.model ?? state.model
                phase.enter(.generating, at: at)
            case "assistant":
                guard let entry = try? decoder.decode(AssistantLine.self, from: line.data),
                      let endedAt = header.timestamp else {
                    if line.contains("\"output_tokens\"") { skipped += 1 }
                    return
                }
                if state.project == nil { state.project = entry.cwd }
                state.sessionID = entry.sessionId ?? state.sessionID
                // 需要执行工具时回合还没结束；其他原因（包括报错产生的合成消息）都表示停下了
                if entry.message.stop_reason != nil || entry.message.model == "<synthetic>" {
                    phase.enter(entry.message.stop_reason == "tool_use" ? .runningTool : .idle, at: endedAt)
                }
                guard let id = entry.message.id, let usage = entry.message.usage,
                      let model = entry.message.model, model != "<synthetic>" else { return }

                let key = id + ":" + (entry.requestId ?? "")
                let tokens = Self.tokens(usage)
                if let position = positions[key] {
                    // 一条响应按内容块写成多行，每行都带完整用量，只保留一份
                    events[position].endedAt = max(events[position].endedAt, endedAt)
                    if tokens.output >= events[position].tokens.output { events[position].tokens = tokens }
                    return
                }
                let request = entry.requestRef.flatMap { ref in state.requests.last { $0.id == ref } }
                    ?? state.requests.last
                let startedAt = request?.at ?? state.lastInputAt
                positions[key] = events.count
                events.append(UsageEvent(
                    provider: .claude, key: key,
                    sessionID: entry.sessionId ?? file.deletingPathExtension().lastPathComponent,
                    projectPath: state.project, model: model,
                    startedAt: startedAt.flatMap { $0 < endedAt ? $0 : nil }, endedAt: endedAt, tokens: tokens,
                    priceTags: (usage.speed == "fast" ? ["fast"] : []) + (usage.inference_geo == "us" ? ["us"] : [])
                ))
            case "user":
                state.lastInputAt = header.timestamp ?? state.lastInputAt
                if state.project == nil { state.project = (try? decoder.decode(UserLine.self, from: line.data))?.cwd }
                if line.contains("[Request interrupted by user"),
                   (try? decoder.decode(InterruptionLine.self, from: line.data))?.isInterruption == true {
                    phase.enter(.idle, at: header.timestamp)
                } else if state.requests.isEmpty {
                    // 旧版日志没有请求记录，用户输入和工具结果之后就是新的请求
                    phase.enter(.generating, at: header.timestamp)
                }
            default: break
            }
        }
        state.phase = phase
        let newState = try JSONEncoder().encode(state)
        return ParsedBatch(
            events: events, cursor: LogCursor(offset: offset, state: newState), skippedLines: skipped)
    }

    public func activity(of file: URL, at cursor: LogCursor) -> SessionActivity? {
        guard let state = try? JSONDecoder().decode(State.self, from: cursor.state),
              let phase = state.phase, let since = phase.since, let updatedAt = phase.updatedAt else { return nil }
        return SessionActivity(
            provider: provider, sessionID: state.sessionID ?? file.deletingPathExtension().lastPathComponent,
            projectPath: state.project, model: state.model, phase: phase.phase, since: since, updatedAt: updatedAt,
            isSubtask: file.pathComponents.contains("subagents"))
    }

    private static func tokens(_ usage: AssistantLine.Usage) -> TokenCounts {
        // 两种时长的单价不同；总数减去 1 小时的部分，其余都是 5 分钟
        let oneHour = usage.cache_creation?.ephemeral_1h_input_tokens ?? 0
        return TokenCounts(
            input: usage.input_tokens ?? 0,
            cacheRead: usage.cache_read_input_tokens ?? 0,
            cacheWrite: (usage.cache_creation_input_tokens ?? 0) - oneHour,
            cacheWrite1h: oneHour,
            output: usage.output_tokens ?? 0,
            reasoning: usage.output_tokens_details?.thinking_tokens ?? 0
        )
    }
}

extension UnsafeRawBufferPointer {
    /// 不复制内容，只能在当前行的处理过程中使用。
    var data: Data {
        guard let baseAddress else { return Data() }
        return Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress), count: count, deallocator: .none)
    }
}
