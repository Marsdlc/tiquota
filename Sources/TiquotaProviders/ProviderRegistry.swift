import TiquotaCore

extension ProviderID {
    public static let claude = ProviderID(rawValue: "claude")
    public static let codex = ProviderID(rawValue: "codex")
    public static let antigravity = ProviderID(rawValue: "antigravity")
}

/// 全部已接入的工具。新增工具时在这里注册，列表顺序就是显示顺序。
public enum ProviderRegistry {
    public static func all(environment: CommandEnvironment = .shared) -> [ProviderDescriptor] {
        [
            ProviderDescriptor(
                id: .claude, displayName: "Claude", quota: ClaudeQuotaSource(environment: environment)),
            ProviderDescriptor(
                id: .codex, displayName: "Codex", quota: CodexQuotaSource(environment: environment)),
            ProviderDescriptor(
                id: .antigravity, displayName: "Antigravity", quota: AntigravityQuotaSource(environment: environment)),
        ]
    }
}
