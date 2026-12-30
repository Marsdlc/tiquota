import Foundation
import TiquotaCore

extension ProviderID {
    public static let claude = ProviderID(rawValue: "claude")
    public static let codex = ProviderID(rawValue: "codex")
    public static let antigravity = ProviderID(rawValue: "antigravity")
}

/// 全部已接入的工具。新增工具时在这里注册，列表顺序就是显示顺序。
public enum ProviderRegistry {
    public static func all(environment: CommandEnvironment = .shared) async -> [ProviderDescriptor] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let claude = await environment.value("CLAUDE_CONFIG_DIR").map { URL(filePath: $0) }
        let codex = await environment.value("CODEX_HOME").map { URL(filePath: $0) }
        return [
            ProviderDescriptor(
                id: .claude, displayName: "Claude", command: "claude",
                quota: ClaudeQuotaSource(environment: environment),
                logs: ClaudeLogSource(configDirectory: claude ?? home.appending(path: ".claude"))),
            ProviderDescriptor(
                id: .codex, displayName: "Codex", command: "codex",
                quota: CodexQuotaSource(environment: environment),
                logs: CodexLogSource(home: codex ?? home.appending(path: ".codex"))),
            ProviderDescriptor(
                id: .antigravity, displayName: "Antigravity", command: "agy",
                quota: AntigravityQuotaSource(environment: environment)),
        ]
    }
}
