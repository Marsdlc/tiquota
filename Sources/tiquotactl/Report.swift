import Foundation
import TiquotaCore

enum Report {
    static func text(_ state: QuotaState, name: String) -> String {
        var lines = [name]
        var currentGroup: String?
        for window in state.snapshot?.windows ?? [] {
            if window.group != currentGroup, let group = window.group { lines.append("  [\(group)]") }
            currentGroup = window.group
            let percent = window.usedPercent.map { String(format: "%5.1f%%", $0) } ?? "  未知"
            var line = "  \(percent) 已用  \(window.label)"
            if let resetsAt = window.resetsAt { line += "，\(time(resetsAt)) 重置（\(remaining(until: resetsAt))）" }
            lines.append(line)
        }
        if let error = state.error { lines.append("  ✗ \(error.localizedDescription)" + (state.isStale ? "，以上为旧数据" : "")) }
        if let snapshot = state.snapshot { lines.append("  采集于 \(snapshot.capturedAt.map(time) ?? "未知时间")") }
        if let next = state.nextRefreshAt { lines.append("  下次查询 \(time(next))") }
        return lines.joined(separator: "\n")
    }

    private struct Entry: Encodable {
        let provider: ProviderID
        let snapshot: QuotaSnapshot?
        let error: String?
    }

    static func printJSON(_ states: [QuotaState]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let entries = states.map {
            Entry(provider: $0.provider, snapshot: $0.snapshot, error: $0.error?.localizedDescription)
        }
        print(String(decoding: try encoder.encode(entries), as: UTF8.self))
    }

    private static func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func remaining(until date: Date) -> String {
        let seconds = date.timeIntervalSinceNow
        if seconds <= 0 { return "已到期" }
        if seconds < 60 { return "不到 1 分钟" }
        let minutes = Int(seconds / 60)
        let (days, hours, rest) = (minutes / 1440, minutes / 60 % 24, minutes % 60)
        if days > 0 { return "还有 \(days) 天 \(hours) 小时" }
        return hours > 0 ? "还有 \(hours) 小时 \(rest) 分" : "还有 \(rest) 分"
    }
}
