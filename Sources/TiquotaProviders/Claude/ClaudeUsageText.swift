import Foundation
import TiquotaCore

/// 解析 `/usage` 的文本。格式没有稳定性承诺，所以单独放在这里，方便修复。
///
/// ```text
/// Current session: 23% used · 4h 39m of 5h · resets Dec 30 at 6:40pm (Asia/Taipei)
/// Current week (all models): 6% used · day 3 of 7 · resets Jan 4, 2027 at 4am (Asia/Taipei)
/// ```
enum ClaudeUsageText {
    static func windows(in text: String, now: Date) -> [QuotaWindow] {
        text.split(whereSeparator: \.isNewline).compactMap { window(in: String($0), now: now) }
    }

    /// 必须匹配行首的 `Current …`。后面的用量分析里也有很多百分比，不能当成额度。
    private static func window(in line: String, now: Date) -> QuotaWindow? {
        let pattern = /^\s*Current (session|week)(?:\s*\(([^)]+)\))?:\s*<?(\d+(?:\.\d+)?)% used(.*)$/.ignoresCase()
        guard let match = line.wholeMatch(of: pattern), let percent = Double(match.3) else { return nil }

        let parts = match.4.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
        let resetsAt = parts.lazy
            .compactMap { $0.wholeMatch(of: /resets\s+(.+)/.ignoresCase())?.1 }
            .first.flatMap { resetDate(String($0), now: now) }

        if match.1.lowercased() == "session" {
            let hours = parts.lazy.compactMap { $0.wholeMatch(of: /.*\bof (\d+)h/)?.1 }.first.flatMap { Double($0) }
            let duration = (hours ?? 5) * 3600
            return QuotaWindow(
                id: "session", label: QuotaWindow.label(forDuration: duration),
                usedPercent: percent, resetsAt: resetsAt, duration: duration
            )
        }

        let scope = match.2.map(String.init) ?? "all models"
        let isOverall = scope.lowercased() == "all models"
        let model = scope.replacing(/\ only$/.ignoresCase(), with: "")
        return QuotaWindow(
            id: isOverall ? "week" : "week-" + model.lowercased().replacing(" ", with: "-"),
            label: isOverall ? "每周" : "每周 · \(model)",
            usedPercent: percent, resetsAt: resetsAt, duration: 7 * 24 * 3600
        )
    }

    /// 支持 `Dec 30 at 6:40pm (时区)`、`Jan 4, 2027 at 4am (时区)`、`3pm (时区)`。
    /// 没有具体时刻时返回 nil，不猜测。
    static func resetDate(_ text: String, now: Date) -> Date? {
        let pattern =
            /(?:([A-Za-z]{3})[a-z]*\s+(\d{1,2})(?:,\s*(\d{4}))?(?:,|\s+at)?\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)(?:\s*\(([^)]+)\))?/
            .ignoresCase()
        guard let match = text.trimmingCharacters(in: .whitespaces).wholeMatch(of: pattern),
              let hour12 = Int(match.4), (1...12).contains(hour12),
              let minute = Int(match.5 ?? "0"), (0...59).contains(minute)
        else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        if let name = match.7 {
            // 时区无法识别时，算出来的时间一定是错的，不如不显示
            guard let zone = TimeZone(identifier: String(name)) else { return nil }
            calendar.timeZone = zone
        }
        let hour = hour12 % 12 + (match.6.lowercased() == "pm" ? 12 : 0)

        guard let monthName = match.1, let day = match.2.flatMap({ Int($0) }) else {
            // 只有时刻：取下一次到达的时间
            return calendar.nextDate(
                after: now, matching: DateComponents(hour: hour, minute: minute, second: 0), matchingPolicy: .nextTime
            )
        }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let month = months.firstIndex(of: monthName.lowercased()).map({ $0 + 1 }) else { return nil }

        func date(year: Int) -> Date? {
            let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
            guard let date = calendar.date(from: components),
                  calendar.component(.day, from: date) == day else { return nil }
            return date
        }
        if let year = match.3.flatMap({ Int($0) }) { return date(year: year) }
        // 没写年份：取离现在最近的一年，处理跨年
        let current = calendar.component(.year, from: now)
        return (current - 1...current + 1).compactMap(date(year:))
            .min { abs($0.timeIntervalSince(now)) < abs($1.timeIntervalSince(now)) }
    }
}
