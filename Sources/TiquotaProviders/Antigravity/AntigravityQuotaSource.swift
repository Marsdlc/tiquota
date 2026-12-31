import Foundation
import TiquotaCore

/// 通过 `agy usage --json` 查询额度，不消耗 token。
public struct AntigravityQuotaSource: QuotaSource {
    private let environment: CommandEnvironment

    public init(environment: CommandEnvironment = .shared) {
        self.environment = environment
    }

    public func fetch() async throws(QuotaError) -> QuotaSnapshot {
        let session = try await CLISession.open("agy", in: environment)
        let request = session.request(
            ["usage", "--json"],
            // 避免后台查询触发自动更新
            extraEnvironment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"],
            timeout: 60
        )
        let result: SubprocessResult
        do throws(SubprocessError) {
            result = try await Subprocess.run(request)
        } catch {
            throw QuotaError(error)
        }
        if result.exitCode != 0 || Self.reportsFailure(result.stdout) {
            throw .classify(
                String(decoding: result.stderr + result.stdout, as: UTF8.self),
                exitCode: result.exitCode == 0 ? nil : result.exitCode, loginHint: "请在终端运行 agy 完成登录"
            )
        }
        guard let snapshot = Self.parse(result.stdout, now: Date()) else { throw await session.unrecognizedFormat() }
        if snapshot.windows.isEmpty { throw .noQuota(reason: "当前账号没有额度窗口") }
        return snapshot
    }

    // MARK: - 解析

    /// 有明确的状态且不是成功。没有状态字段时交给后面的解析判断。
    private static func reportsFailure(_ data: Data) -> Bool {
        struct Status: Decodable { let status: String }
        guard let status = try? JSONDecoder().decode(Status.self, from: data).status else { return false }
        return status.uppercased() != "SUCCESS"
    }

    private struct Output: Decodable {
        struct Command: Decodable { let data: Payload }
        struct Payload: Decodable { let groups: [Group] }
        struct Group: Decodable {
            let name: String?
            var buckets: [Bucket]
        }
        struct Bucket: Decodable {
            let id: String
            let name: String?
            let window: String?
            let remainingFraction: Double?
            let resetTime: String?
            let disabled: Bool?
        }
        let command: Command
    }

    static func parse(_ data: Data, now: Date) -> QuotaSnapshot? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let output = try? decoder.decode(Output.self, from: data) else { return nil }
        let all = output.command.data.groups.filter { !$0.buckets.isEmpty }
        // 只显示 Antigravity 自己的 5 小时和每周额度，不显示 Claude 和 GPT 的那一组。
        // 认不出来时说明名称变了，全部保留，不能当作没有额度
        let own = all.compactMap { group in
            var group = group
            group.buckets.removeAll { !["gemini-5h", "gemini-weekly"].contains($0.id) }
            return group.buckets.isEmpty ? nil : group
        }
        let groups = own.isEmpty ? all : own
        let windows = groups.flatMap { group in
            group.buckets.map { bucket in
                let duration = Self.duration(of: bucket.window)
                return QuotaWindow(
                    id: bucket.id,
                    group: groups.count > 1 ? group.name : nil,
                    label: QuotaWindow.label(forDuration: duration, fallback: bucket.name ?? bucket.id),
                    usedPercent: bucket.disabled == true ? nil : Self.usedPercent(remaining: bucket.remainingFraction),
                    resetsAt: bucket.resetTime.flatMap(Self.resetDate),
                    duration: duration
                )
            }
            // 与另外两家一致，短窗口在前
            .sorted { ($0.duration ?? .infinity) < ($1.duration ?? .infinity) }
        }
        return QuotaSnapshot(provider: .antigravity, windows: windows, capturedAt: now)
    }

    /// 返回的是剩余比例，换算成已用。只容忍浮点误差，明显越界说明单位变了，视为未知。
    private static func usedPercent(remaining: Double?) -> Double? {
        guard let remaining, (-0.001...1.001).contains(remaining) else { return nil }
        return (1 - min(max(remaining, 0), 1)) * 100
    }

    private static func duration(of window: String?) -> TimeInterval? {
        guard let window = window?.lowercased() else { return nil }
        if window == "weekly" { return 7 * 24 * 3600 }
        if let match = window.wholeMatch(of: /(\d+)([hd])/), let value = Double(match.1) {
            return value * (match.2 == "h" ? 3600 : 24 * 3600)
        }
        return nil
    }

    /// 从未使用过的额度可能返回零值时间，视为没有重置时间。
    private static func resetDate(_ text: String) -> Date? {
        let date = (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        return date.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
    }
}
