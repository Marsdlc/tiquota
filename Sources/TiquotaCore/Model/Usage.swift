import Foundation

/// 一次响应的 token 数。除 `reasoning` 外各项互不重叠，相加就是总量。
public struct TokenCounts: Sendable, Equatable, Codable {
    /// 不含缓存
    public var input: Int
    public var cacheRead: Int
    /// 默认时长的缓存写入。Claude 为 5 分钟，Codex 只有这一种。
    public var cacheWrite: Int
    /// 1 小时缓存写入，只有 Claude 使用
    public var cacheWrite1h: Int
    /// 包含推理 token
    public var output: Int
    /// `output` 的子集，只用于展示
    public var reasoning: Int

    public init(
        input: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, cacheWrite1h: Int = 0,
        output: Int = 0, reasoning: Int = 0
    ) {
        self.input = max(input, 0)
        self.cacheRead = max(cacheRead, 0)
        self.cacheWrite = max(cacheWrite, 0)
        self.cacheWrite1h = max(cacheWrite1h, 0)
        self.output = max(output, 0)
        self.reasoning = min(max(reasoning, 0), max(output, 0))
    }

    /// 送入模型的全部 token，用于判断长上下文分档
    public var context: Int { input + cacheRead + cacheWrite + cacheWrite1h }
    public var total: Int { context + output }

    public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(
            input: a.input + b.input, cacheRead: a.cacheRead + b.cacheRead,
            cacheWrite: a.cacheWrite + b.cacheWrite, cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h,
            output: a.output + b.output, reasoning: a.reasoning + b.reasoning
        )
    }
}

/// 一次模型响应的用量。
public struct UsageEvent: Sendable, Equatable {
    public let provider: ProviderID
    /// 去重键，在同一家工具内唯一
    public let key: String
    public let sessionID: String
    public let projectPath: String?
    public let model: String
    /// nil 时不参与速率计算
    public var startedAt: Date?
    public var endedAt: Date
    public var tokens: TokenCounts
    /// 影响单价的标记，例如 `priority`、`fast`、`us`
    public let priceTags: [String]

    public init(
        provider: ProviderID, key: String, sessionID: String, projectPath: String?, model: String,
        startedAt: Date?, endedAt: Date, tokens: TokenCounts, priceTags: [String] = []
    ) {
        self.provider = provider
        self.key = key
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.model = model
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.tokens = tokens
        self.priceTags = priceTags.sorted()
    }
}
