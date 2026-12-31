import AppKit
import SwiftUI
import TiquotaCore

/// 一条额度提醒要显示的内容，灵动岛和系统通知共用。
struct AlertContent: Equatable, Identifiable {
    /// 对应的额度窗口。编号相同的系统通知会被替换
    let id: String
    let provider: ProviderID
    let title: String
    let detail: String
    let remaining: Double

    init(id: String, provider: ProviderID, title: String, detail: String, remaining: Double) {
        self.id = id
        self.provider = provider
        self.title = title
        self.detail = detail
        self.remaining = remaining
    }

    init(_ alert: QuotaAlert, name: String, now: Date) {
        let window = alert.window
        remaining = 100 - (window.usedPercent ?? 0)
        id = "\(alert.provider.rawValue)/\(window.id)"
        provider = alert.provider
        var label = [name, window.group.map(DisplayText.groupName), window.label].compactMap { $0 }.joined(separator: " ")
        // 以英文结尾时，与后面的中文隔开，例如“每周 · Sonnet 额度”
        if label.last?.isASCII == true { label += " " }
        let percent = DisplayText.percent(remaining)
        switch alert.kind {
        case .recovered:
            title = "\(label)额度已恢复"
            detail = "剩余 \(percent)"
        case .low:
            title = remaining > 0 ? "\(label)额度剩余 \(percent)" : "\(label)额度已用完"
            detail = window.resetsAt.map { time in
                time.timeIntervalSince(now) < 60 ? "即将重置" : DisplayText.countdown(to: time, now: now) + "后重置"
            } ?? "重置时间未知"
        }
    }

    var level: PanelContent.Level { PanelContent.Level(percent: 100 - remaining) }
}

/// 灵动岛展开成提醒时，刘海下方的内容。
struct AlertBanner: View {
    static let width: CGFloat = 340
    static let height: CGFloat = 54
    static let radius: CGFloat = 22

    let content: AlertContent

    var body: some View {
        HStack(spacing: 12) {
            QuotaRing(remaining: content.remaining, level: content.level, lineWidth: 3.4).frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(content.title).font(.system(size: 13.5, weight: .semibold))
                Text(content.detail).font(.system(size: 12)).foregroundStyle(.dimmed)
            }
            // 放不下时省略中间的名称，保留后面的百分比
            .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle)
            Spacer(minLength: 0)
            ProviderIcon(provider: content.provider, size: 18).foregroundStyle(ProviderIcon.tint(content.provider))
        }
        .monospacedDigit()
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .frame(width: Self.width, height: Self.height)
        .accessibilityElement(children: .combine)
        .accessibilityHint("查看用量")
        .accessibilityAddTraits(.isButton)
    }
}
