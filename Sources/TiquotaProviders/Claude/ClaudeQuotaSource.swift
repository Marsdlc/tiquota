import Foundation
import TiquotaCore

/// 通过 `claude -p "/usage"` 查询额度，不消耗 token。
public struct ClaudeQuotaSource: QuotaSource {
    static let arguments = [
        "-p", "/usage", "--output-format", "json", "--no-session-persistence",
        // 以下两项不能省：前者避免触发用户的 hook，后者避免加载 MCP 服务
        "--setting-sources=", "--strict-mcp-config",
    ]

    private let environment: CommandEnvironment

    public init(environment: CommandEnvironment = .shared) {
        self.environment = environment
    }

    public func fetch() async throws(QuotaError) -> QuotaSnapshot {
        let session = try await CLISession.open("claude", in: environment)
        let result: SubprocessResult
        do throws(SubprocessError) {
            result = try await Subprocess.run(session.request(Self.arguments, timeout: 30))
        } catch {
            throw QuotaError(error)
        }
        do throws(QuotaError) {
            let now = Date()
            return try Self.parse(result, now: now, capturedAt: Self.cacheDate(in: session.environment))
        } catch .unrecognizedFormat {
            throw await session.unrecognizedFormat()
        }
    }

    /// CLI 记录的采集时间。
    ///
    /// 断网时 `/usage` 不报错，而是直接返回本地缓存，所以不能把查询时间当成采集时间。
    /// 读取失败时返回 nil，显示为“采集时间未知”。
    /// 这个文件里还有账号信息，这里只解码时间这一个字段。
    static func cacheDate(in environment: [String: String]) -> Date? {
        struct Config: Decodable {
            struct Cache: Decodable { let fetchedAtMs: Double }
            let cachedUsageUtilization: Cache?
        }
        guard let directory = environment["CLAUDE_CONFIG_DIR"] ?? environment["HOME"],
              let data = try? Data(contentsOf: URL(filePath: directory).appending(path: ".claude.json")),
              let cache = try? JSONDecoder().decode(Config.self, from: data).cachedUsageUtilization
        else { return nil }
        return Date(timeIntervalSince1970: cache.fetchedAtMs / 1000)
    }

    private struct Output: Decodable {
        let isError: Bool?
        let result: String?

        enum CodingKeys: String, CodingKey {
            case isError = "is_error"
            case result
        }
    }

    static func parse(_ output: SubprocessResult, now: Date, capturedAt: Date?) throws(QuotaError) -> QuotaSnapshot {
        let loginHint = "请在终端运行 claude 完成登录"
        guard let decoded = try? JSONDecoder().decode(Output.self, from: output.stdout), let text = decoded.result else {
            if output.exitCode != 0 {
                let message = String(decoding: output.stderr + output.stdout, as: UTF8.self)
                throw .classify(message, exitCode: output.exitCode, loginHint: loginHint)
            }
            throw .unrecognizedFormat(cliVersion: nil)
        }
        if decoded.isError == true || output.exitCode != 0 {
            throw .classify(text, exitCode: output.exitCode, loginHint: loginHint)
        }

        let windows = ClaudeUsageText.windows(in: text, now: now)
        if !windows.isEmpty {
            return QuotaSnapshot(provider: .claude, windows: windows, capturedAt: capturedAt.map { min($0, now) })
        }
        // 未登录时命令仍然返回成功，只是内容换成了本次会话的费用统计
        if text.contains("Total cost:") || text.contains("Estimated cost:") {
            throw .noQuota(reason: "没有订阅额度：未登录订阅账号，或正在使用 API Key")
        }
        // 已登录订阅，但 CLI 没有取到额度，也没有可用的缓存
        if text.contains("using your subscription"), !text.contains("% used") {
            throw .noQuota(reason: "CLI 暂时没有返回额度数据")
        }
        throw .unrecognizedFormat(cliVersion: nil)
    }
}
