import Foundation

/// 一家工具在某个时刻的全部额度。
public struct QuotaSnapshot: Sendable, Equatable, Codable {
    public let provider: ProviderID
    public let windows: [QuotaWindow]
    /// 数据的实际采集时间。CLI 返回缓存时，会早于查询时间。
    /// nil 表示无法确定，不能用查询时间代替。
    public let capturedAt: Date?

    public init(provider: ProviderID, windows: [QuotaWindow], capturedAt: Date?) {
        self.provider = provider
        self.windows = windows
        self.capturedAt = capturedAt
    }
}

/// 一个额度窗口，例如“5 小时”或“每周”。
public struct QuotaWindow: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    /// 所属的额度分组，例如 Antigravity 的 “Gemini Models”。只有一组时为 nil。
    public let group: String?
    public let label: String
    /// 已用百分比，0–100。nil 表示未知，不能当作 0。
    public let usedPercent: Double?
    public let resetsAt: Date?
    /// 窗口长度（秒）
    public let duration: TimeInterval?

    /// 数据来自外部程序，这里统一做范围检查：不合理的值一律视为未知。
    public init(
        id: String,
        group: String? = nil,
        label: String,
        usedPercent: Double?,
        resetsAt: Date?,
        duration: TimeInterval?
    ) {
        self.id = id
        self.group = group
        self.label = label
        // 超额使用时可能略高于 100，按用完处理
        self.usedPercent = usedPercent.flatMap { (0...1000).contains($0) ? min($0, 100) : nil }
        self.resetsAt = resetsAt.flatMap { Self.validResets.contains($0.timeIntervalSince1970) ? $0 : nil }
        self.duration = duration.flatMap { Self.validDurations.contains($0) ? $0 : nil }
    }

    /// 1 分钟到 10 年
    private static let validDurations: ClosedRange<TimeInterval> = 60...(10 * 366 * 24 * 3600)
    /// 1970 年之后、2100 年之前
    private static let validResets: ClosedRange<TimeInterval> = 1...4_102_444_800

    /// 按窗口长度生成名称，各家保持一致。长度未知或不合理时使用 `fallback`。
    public static func label(forDuration duration: TimeInterval?, fallback: String = "额度") -> String {
        guard let duration, validDurations.contains(duration) else { return fallback }
        let minutes = Int(duration / 60)
        switch minutes {
        case 7 * 24 * 60: return "每周"
        case let m where m % (24 * 60) == 0: return "\(m / (24 * 60)) 天"
        case let m where m % 60 == 0: return "\(m / 60) 小时"
        default: return "\(minutes) 分钟"
        }
    }
}

/// 查询失败的原因。只携带可以展示的信息，不包含 CLI 的原始输出，因为其中可能有账号信息。
public enum QuotaError: Error, Sendable, Equatable {
    case executableNotFound(String)
    case notLoggedIn(hint: String)
    /// CLI 正常，但当前账号没有可显示的额度。
    case noQuota(reason: String)
    case timedOut
    case network
    case cancelled
    /// CLI 返回了无法识别的内容，通常是版本更新改了格式。
    case unrecognizedFormat(cliVersion: String?)
    case commandFailed(exitCode: Int32?)
}

extension QuotaError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name): "未找到 \(name) 命令"
        case .notLoggedIn(let hint): "未登录，\(hint)"
        case .noQuota(let reason): reason
        case .timedOut: "查询超时"
        case .network: "网络请求失败，请检查网络或代理"
        case .cancelled: "查询已取消"
        case .unrecognizedFormat(let version):
            "无法识别返回内容，CLI 格式可能已变化" + (version.map { "（版本 \($0)）" } ?? "")
        case .commandFailed(let code): "CLI 运行失败" + (code.map { "（退出码 \($0)）" } ?? "")
        }
    }
}

public protocol QuotaSource: Sendable {
    /// 查询一次额度。实现方负责超时和取消，不得弹出登录界面。
    func fetch() async throws(QuotaError) -> QuotaSnapshot
}
