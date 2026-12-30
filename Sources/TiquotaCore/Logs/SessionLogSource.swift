import Foundation

/// 上次读到的位置，以及继续解析所需的状态。状态的内容由各家解析器自己定义。
public struct LogCursor: Sendable, Equatable {
    public let offset: Int64
    public let state: Data

    public init(offset: Int64, state: Data) {
        self.offset = offset
        self.state = state
    }
}

public struct ParsedBatch: Sendable {
    public let events: [UsageEvent]
    public let cursor: LogCursor
    /// 含有用量但无法解析的行数，通常说明日志格式变了
    public let skippedLines: Int

    public init(events: [UsageEvent], cursor: LogCursor, skippedLines: Int) {
        self.events = events
        self.cursor = cursor
        self.skippedLines = skippedLines
    }
}

public protocol SessionLogSource: Sendable {
    var provider: ProviderID { get }
    /// 解析规则变化时加 1，已有文件会自动重新解析。
    var parserVersion: Int { get }
    /// 价格表中的供应商，按优先级排列。只在这些供应商里查价，避免用到转售渠道的价格。
    var priceVendors: [String] { get }
    /// 需要监听的目录，不存在的目录由调用方忽略。
    var roots: [URL] { get }
    func canParse(_ file: URL) -> Bool
    /// 从上次的位置继续解析，返回新事件和新位置。同一输入重复解析，结果必须相同。
    func parse(_ file: URL, from cursor: LogCursor?) throws -> ParsedBatch
    /// 读到这个位置时会话所处的状态。不支持时返回 nil。
    func activity(of file: URL, at cursor: LogCursor) -> SessionActivity?
}

extension SessionLogSource {
    public func activity(of file: URL, at cursor: LogCursor) -> SessionActivity? { nil }
}
