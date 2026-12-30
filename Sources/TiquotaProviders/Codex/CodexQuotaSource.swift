import Foundation
import TiquotaCore

/// 通过 `codex app-server` 的 `account/rateLimits/read` 查询额度，不消耗 token。
public struct CodexQuotaSource: QuotaSource {
    private static let loginHint = "请在终端运行 codex login"

    private let environment: CommandEnvironment

    public init(environment: CommandEnvironment = .shared) {
        self.environment = environment
    }

    public func fetch() async throws(QuotaError) -> QuotaSnapshot {
        let session = try await CLISession.open("codex", in: environment)
        let dialogue = CodexRateLimitDialogue()
        let result: SubprocessResult
        do throws(SubprocessError) {
            result = try await Subprocess.converse(
                session.request(["app-server"], timeout: 30),
                opening: CodexRateLimitDialogue.opening,
                onLine: { dialogue.handle($0) }
            )
        } catch {
            throw QuotaError(error)
        }

        switch dialogue.reply {
        case .result(let line):
            guard let snapshot = Self.parse(line, now: Date()) else { throw await session.unrecognizedFormat() }
            if snapshot.windows.isEmpty { throw .noQuota(reason: "当前账号没有额度窗口") }
            return snapshot
        case .error(let message):
            throw .classify(message, exitCode: nil, loginHint: Self.loginHint)
        case nil:
            // 没有收到回复进程就退出了，例如旧版本不支持 app-server
            let message = String(decoding: result.stderr, as: UTF8.self)
            throw .classify(message, exitCode: result.exitCode, loginHint: Self.loginHint)
        }
    }

    // MARK: - 解析

    private struct Reply: Decodable { let result: RateLimits }

    private struct RateLimits: Decodable {
        let rateLimits: Limit
        let rateLimitsByLimitId: [String: Limit]?
    }

    private struct Limit: Decodable {
        let limitId: String?
        let limitName: String?
        let primary: Window?
        let secondary: Window?
    }

    private struct Window: Decodable {
        let usedPercent: Double
        let windowDurationMins: Double?
        let resetsAt: Double?
    }

    static func parse(_ line: Data, now: Date) -> QuotaSnapshot? {
        guard let limits = try? JSONDecoder().decode(Reply.self, from: line).result else { return nil }
        let mainID = limits.rateLimits.limitId ?? "codex"
        var windows = Self.windows(of: limits.rateLimits, id: mainID, group: nil)
        // 其他额度作为附加分组，按标识排序，保证每次顺序相同
        for (id, limit) in (limits.rateLimitsByLimitId ?? [:]).sorted(by: { $0.key < $1.key }) where id != mainID {
            windows += Self.windows(of: limit, id: id, group: limit.limitName ?? id)
        }
        return QuotaSnapshot(provider: .codex, windows: windows, capturedAt: now)
    }

    private static func windows(of limit: Limit, id: String, group: String?) -> [QuotaWindow] {
        [("primary", limit.primary), ("secondary", limit.secondary)].compactMap { name, window in
            guard let window else { return nil }
            // 名称取自窗口长度：primary 不一定是 5 小时
            let duration = window.windowDurationMins.map { $0 * 60 }
            return QuotaWindow(
                id: "\(id)-\(name)",
                group: group,
                label: QuotaWindow.label(forDuration: duration),
                usedPercent: window.usedPercent,
                resetsAt: window.resetsAt.map { Date(timeIntervalSince1970: $0) },
                duration: duration
            )
        }
    }
}

/// 与 `codex app-server` 的一次对话：握手，然后读取额度。
final class CodexRateLimitDialogue: @unchecked Sendable {
    enum Reply: Sendable, Equatable {
        case result(Data)
        case error(String)
    }

    static let opening = Data(
        (#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"tiquota","title":"Tiquota","version":"0.1.0"}}}"#
            + "\n").utf8
    )
    private static let query = Data(
        (#"{"method":"initialized"}"# + "\n" + #"{"id":2,"method":"account/rateLimits/read"}"# + "\n").utf8
    )

    private struct Message: Decodable {
        struct Failure: Decodable { let message: String }
        let id: Int?
        let method: String?
        let error: Failure?
    }

    private let lock = NSLock()
    private var storedReply: Reply?

    var reply: Reply? { lock.withLock { storedReply } }

    func handle(_ line: Data) -> LineAction {
        // 服务端会主动推送通知，都带 method，直接忽略
        guard let message = try? JSONDecoder().decode(Message.self, from: line), message.method == nil else {
            return .none
        }
        if let failure = message.error {
            lock.withLock { storedReply = .error(failure.message) }
            return .finish
        }
        switch message.id {
        case 1: return .send(Self.query)
        case 2:
            lock.withLock { storedReply = .result(line) }
            return .finish
        default: return .none
        }
    }
}
