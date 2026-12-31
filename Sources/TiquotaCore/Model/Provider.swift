/// 工具的唯一标识。用结构体而不是枚举，新增工具时不需要改核心模块。
public struct ProviderID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// 一家工具的描述。各项能力都是可选的，只支持其中一种也能接入。
public struct ProviderDescriptor: Sendable, Identifiable {
    public let id: ProviderID
    public let displayName: String
    /// 命令行程序的名称，例如 `agy`
    public let command: String
    public let quota: (any QuotaSource)?
    public let logs: (any SessionLogSource)?
    public let titles: (any SessionTitleSource)?

    public init(
        id: ProviderID, displayName: String, command: String = "",
        quota: (any QuotaSource)? = nil, logs: (any SessionLogSource)? = nil,
        titles: (any SessionTitleSource)? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.command = command
        self.quota = quota
        self.logs = logs
        self.titles = titles
    }
}
