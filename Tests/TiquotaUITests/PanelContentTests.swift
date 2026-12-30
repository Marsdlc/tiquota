import AppKit
import SwiftUI
import Testing
@testable import TiquotaCore
import TiquotaProviders
@testable import TiquotaUI

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func window(
    _ id: String, _ label: String, _ percent: Double?, resets: TimeInterval? = 3600,
    duration: TimeInterval? = 18_000, group: String? = nil
) -> QuotaWindow {
    QuotaWindow(id: id, group: group, label: label, usedPercent: percent, resetsAt: resets.map { now + $0 }, duration: duration)
}

private func state(
    _ provider: ProviderID, _ windows: [QuotaWindow]?, captured: TimeInterval? = -60, error: QuotaError? = nil
) -> QuotaState {
    var state = QuotaState(provider: provider)
    state.snapshot = windows.map { QuotaSnapshot(provider: provider, windows: $0, capturedAt: captured.map { now + $0 }) }
    state.error = error
    state.lastAttemptAt = now - 60
    return state
}

private let week: TimeInterval = 7 * 86_400

/// 与定稿效果图相同的数据
private func sampleInput() -> DisplayInput {
    var input = DisplayInput()
    input.providers = [(.claude, "Claude", "claude"), (.codex, "Codex", "codex"), (.antigravity, "Antigravity", "agy")]
    input.now = now
    input.states = [
        .claude: state(.claude, [
            window("session", "5 小时", 22, resets: 9_990), window("week", "每周", 9, resets: 4.1 * 86_400, duration: week),
        ]),
        .codex: state(.codex, [
            window("a", "5 小时", 78, resets: 570), window("b", "每周", 31, resets: 6.1 * 86_400, duration: week),
        ]),
        .antigravity: state(.antigravity, [
            window("g5", "5 小时", 0, resets: 17_990, group: "Gemini Models"),
            window("gw", "每周", 10.2, resets: 3.1 * 86_400, duration: week, group: "Gemini Models"),
            window("c5", "5 小时", 0, resets: nil, group: "Claude and GPT models"),
            window("cw", "每周", 0, resets: nil, duration: week, group: "Claude and GPT models"),
        ]),
    ]
    func session(_ provider: ProviderID, _ project: String, _ phase: SessionPhase, _ seconds: Double, _ rate: Double, _ active: Bool) -> LiveSession {
        LiveSession(
            id: .init(provider: provider, sessionID: project), projectPath: "/work/" + project, model: "m", phase: phase,
            since: now - seconds, rate: LiveRate(outputPerSecond: rate, tokensPerMinute: rate * 2000, isActive: active))
    }
    input.live = LiveSnapshot(
        rate: LiveRate(outputPerSecond: 84, tokensPerMinute: 85_000, isActive: true),
        sessions: [
            session(.claude, "api-server", .generating, 12, 116, true),
            session(.codex, "web-app", .runningTool, 38, 47, false),
        ])
    input.todayCost = UsageSummary.total(of: [], key: "")
    return input
}

private func rows(_ content: PanelContent) -> [PanelContent.Row] {
    content.items.compactMap { if case .row(let row) = $0 { row } else { nil } }
}
private func notices(_ content: PanelContent) -> [PanelContent.Notice] {
    content.items.compactMap { if case .notice(let notice) = $0 { notice } else { nil } }
}

@Suite struct PanelContentTests {
    @Test func 正常内容() {
        let content = sampleInput().panel()
        #expect(rows(content).map(\.title) == ["Claude", "Codex", "Gemini", "Claude/GPT"])
        #expect(rows(content).map(\.prefix) == [nil, nil, "Antigravity", "Antigravity"])
        #expect(rows(content).map { $0.short?.note } == ["2 小时 46 分后", "9 分后", "4 小时 59 分后", ""])
        #expect(rows(content).map { $0.long?.note } == ["4 天后", "6 天后", "3 天后", ""])
        #expect(rows(content).map { $0.short?.badge } == [nil, "接近上限", nil, nil])
        #expect(rows(content).allSatisfy { $0.staleNote == nil })
        #expect(content.sessions.map(\.status) == ["生成中 12 秒", "执行工具 38 秒"])
        #expect(content.sessions.map(\.rate) == ["116 tok/s", "47 tok/s"])
        #expect(content.sessions.map(\.isDimmed) == [false, true])
        #expect(content.updateNote == "1 分钟前更新")
    }

    @Test func 菜单栏显示最紧张的一项() {
        var input = sampleInput()
        #expect(input.menuBar() == MenuBarContent(percent: "78%", bars: [0.78, 0.31], rate: "84 tok/s", isRateActive: true))
        input.settings.rateUnit = .perMinute
        #expect(input.menuBar().rate == "85K tok/min")
        input.settings.showsRateInMenuBar = false
        input.settings.disabledProviders = [.codex]
        #expect(input.menuBar() == MenuBarContent(percent: "22%", bars: [0.22, 0.09]))
        input.states = [:]
        #expect(input.menuBar() == MenuBarContent())
    }

    @Test func 速率过期后显示生成时长() {
        var input = sampleInput()
        func live(_ active: Bool, _ phases: [(SessionPhase, Double)]) -> MenuBarContent {
            input.live = LiveSnapshot(
                rate: LiveRate(outputPerSecond: 84, tokensPerMinute: 1, isActive: active),
                sessions: phases.enumerated().map { index, item in
                    LiveSession(
                        id: .init(provider: .claude, sessionID: "\(index)"), projectPath: nil, model: nil,
                        phase: item.0, since: now - item.1, rate: nil)
                })
            return input.menuBar()
        }
        #expect(live(true, [(.generating, 5)]).rate == "84 tok/s")
        let counting = live(false, [(.generating, 23), (.generating, 75), (.runningTool, 200)])
        #expect(counting.rate == "生成中 1 分 15 秒" && counting.isRateActive && counting.isCounting)
        // 执行工具时没有新的速率，保留上一次的并变灰
        let tool = live(false, [(.runningTool, 3)])
        #expect(tool.rate == "84 tok/s" && !tool.isRateActive && !tool.isCounting)
        // 都停下后不再挂着旧数字
        #expect(live(false, [(.idle, 3)]).rate == nil)
    }

    @Test(arguments: [(74.9, nil), (75, "接近上限"), (89.9, "接近上限"), (90, "即将用完"), (99.9, "即将用完"), (100, "已用完")] as [(Double, String?)])
    func 提醒等级(percent: Double, badge: String?) {
        var input = sampleInput()
        input.states[.claude] = state(.claude, [window("w", "5 小时", percent)])
        #expect(rows(input.panel())[0].short?.badge == badge)
    }

    @Test func 未知用量不能显示成零() {
        #expect(DisplayText.percent(nil) == "—")
        #expect(DisplayText.percent(0) == "0%")
        #expect(DisplayText.percent(0.4) == "<1%")
        #expect(DisplayText.percent(99.9) == "99%")
    }

    @Test func 已过重置时间的额度不再显示旧百分比() {
        var input = sampleInput()
        input.states[.codex] = state(.codex, [
            window("a", "5 小时", 100, resets: -10), window("b", "每周", 31, resets: 86_400, duration: week),
        ], error: .network)
        let row = rows(input.panel())[1]
        #expect(row.short?.percent == nil && row.short?.badge == nil && row.short?.note == "已重置，待更新")
        #expect(row.long?.percent == 31)
        #expect(input.menuBar().percent == "31%")
        // 菜单栏要在最近的重置时刻更新
        #expect(sampleInput().nextReset == now + 570)
        #expect(input.nextReset == now + 9_990)
    }

    @Test func 旧数据的每一行都标记() {
        var input = sampleInput()
        input.states[.antigravity]?.error = .network
        let result = rows(input.panel()).filter { $0.provider == .antigravity }
        #expect(result.map(\.isStale) == [true, true])
        #expect(result.map(\.staleNote) == ["1 分钟前", nil])
    }

    @Test func 日志读取不完整时提示() {
        var input = sampleInput()
        #expect(input.panel().costWarning == nil)
        input.unreadableFiles = 2
        #expect(input.panel().costWarning == "有 2 个日志文件无法读取，统计不完整")
    }

    @Test func 旧数据标出采集时间() {
        var input = sampleInput()
        let windows = [window("w", "5 小时", 5)]
        func note(_ state: QuotaState) -> String? {
            input.states[.claude] = state
            return rows(input.panel())[0].staleNote
        }
        #expect(note(state(.claude, windows, captured: -720, error: .network)) == "12 分钟前")
        // Claude 断网时不报错，只能靠采集时间发现
        #expect(note(state(.claude, windows, captured: -720)) == "12 分钟前")
        #expect(note(state(.claude, windows, captured: -480)) == nil)
        #expect(note(state(.claude, windows, captured: nil)) == "采集时间未知")
        // 刷新间隔更长时，允许的延迟也更长
        input.settings.refresh.global = .thirtyMinutes
        #expect(note(state(.claude, windows, captured: -720)) == nil)
    }

    @Test func 没有数据时说明原因() {
        var input = sampleInput()
        var querying = QuotaState(provider: .claude)
        #expect({ input.states = [.claude: querying]; return notices(input.panel()).map(\.text) }() == ["尚未查询"])
        querying.isRefreshing = true
        input.states = [
            .claude: querying,
            .codex: state(.codex, nil, error: .notLoggedIn(hint: "请在终端运行 codex login")),
            .antigravity: state(.antigravity, nil, error: .executableNotFound("agy")),
        ]
        input.live = .empty
        let content = input.panel()
        #expect(notices(content).map(\.text) == ["正在查询…", "未登录，请在终端运行 codex login", "未找到 agy 命令"])
        #expect(notices(content).map(\.opensSettings) == [false, false, true])
        #expect(!content.showsColumnTitles && content.sessions.isEmpty)
        #expect(content.updateNote == "正在更新")
        input.states[.claude]?.isRefreshing = false
        #expect(input.panel().updateNote == "部分更新失败")
    }

    @Test func 附加窗口单独成行() {
        var input = sampleInput()
        input.states = [.claude: state(.claude, [
            window("s", "5 小时", 1), window("w", "每周", 2, duration: week), window("x", "每周 · Sonnet", 3, duration: week),
        ]), .codex: state(.codex, [window("d", "1 天", 4, duration: 86_400)])]
        let result = rows(input.panel())
        #expect(result.map(\.title) == ["Claude", "Sonnet", "Codex"])
        #expect(result[1].prefix == "Claude" && result[1].short == nil && result[1].long?.percent == 3)
        // 不是标准长度的窗口要写出名称
        #expect(result[2].long?.note == "1 天 · 1 小时后")
        #expect(Set(result.map(\.id)).count == 3)
    }

    @Test func 会话过多时折叠且不显示已停用的工具() {
        var input = sampleInput()
        input.live = LiveSnapshot(rate: nil, sessions: (0..<7).map { index in
            LiveSession(
                id: .init(provider: index == 0 ? .codex : .claude, sessionID: "\(index)"), projectPath: nil, model: nil,
                phase: .generating, since: now, rate: nil)
        })
        input.settings.disabledProviders = [.codex]
        let content = input.panel()
        #expect(content.sessions.count == 4 && content.hiddenSessions == 2)
        #expect(content.sessions[0].project == "未知项目" && content.sessions[0].rate == nil)
    }

    @Test(arguments: [(-5, "已重置"), (30, "不到 1 分钟"), (60, "1 分后"), (3600, "1 小时后"), (5400, "1 小时 30 分后"), (90_000, "1 天后")] as [(Double, String)])
    func 倒计时(seconds: Double, text: String) {
        #expect(DisplayText.countdown(to: now + seconds, now: now) == text)
    }

    @Test func 数据库出错时不显示零元() {
        var input = sampleInput()
        input.problem = "无法打开数据库"
        #expect(input.panel().cost == "—" && input.panel().costHelp == "无法打开数据库")
    }
}

@Suite struct AppSettingsTests {
    @Test func 保存读取和缺少字段() throws {
        let name = "tiquota-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(AppSettings.load(from: defaults) == AppSettings())
        var settings = AppSettings()
        settings.refresh = RefreshPolicy(global: .oneMinute, overrides: [.codex: .manual])
        settings.disabledProviders = [.antigravity]
        settings.executablePaths = [.claude: "/x/claude"]
        settings.rateUnit = .perMinute
        settings.save(to: defaults)
        #expect(AppSettings.load(from: defaults) == settings)
        // 旧版本保存的内容缺少字段，或者某个值已不支持
        let partial = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"showsRateInMenuBar":false,"rateUnit":"未知"}"#.utf8))
        #expect(!partial.showsRateInMenuBar && partial.rateUnit == .perSecond && partial.refresh == RefreshPolicy())
    }
}

@MainActor @Suite(.serialized) struct RenderTests {
    /// 渲染面板。设置 `TIQUOTA_SNAPSHOT_DIR` 时保存图片，用于和效果图核对。
    private func render(_ content: PanelContent, _ name: String) throws -> CGSize {
        ProviderIcon.directory = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Resources/ProviderIcons").standardizedFileURL
        var size = CGSize.zero
        for (scheme, color) in [(ColorScheme.light, Color(white: 0.93)), (.dark, Color(white: 0.16))] {
            let appearance = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            var data: Data?
            appearance.performAsCurrentDrawingAppearance {
                let renderer = ImageRenderer(
                    content: PanelView(content: content).background(color).environment(\.colorScheme, scheme))
                renderer.scale = 2
                if let image = renderer.cgImage {
                    size = CGSize(width: image.width / 2, height: image.height / 2)
                    data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                }
            }
            let png = try #require(data)
            if let directory = ProcessInfo.processInfo.environment["TIQUOTA_SNAPSHOT_DIR"] {
                try png.write(to: URL(filePath: directory).appending(path: "\(name)-\(scheme).png"))
            }
        }
        return size
    }

    @Test func 面板尺寸() throws {
        var content = sampleInput().panel()
        content.cost = "$41.51"
        let size = try render(content, "normal")
        #expect(size.width == 320 && (330...430).contains(size.height))

        // 名称较长又有提醒时，提醒另起一行，不能盖住名称
        var warnings = sampleInput()
        warnings.states[.antigravity] = state(.antigravity, [
            window("g5", "5 小时", 80, group: "Gemini Models"),
            window("gw", "每周", 95, duration: week, group: "Gemini Models"),
            window("c5", "5 小时", 5, group: "Claude and GPT models"),
            window("cw", "每周", 76, duration: week, group: "Claude and GPT models"),
        ], captured: -720, error: .network)
        #expect(try render(warnings.panel(), "warnings").height > size.height)
        let titles = rows(warnings.panel())
        #expect(titles.map(PanelView.badgesFitBesideTitle) == [true, true, false, true])

        var input = sampleInput()
        input.states[.claude] = state(.claude, [
            window("s", "5 小时", 22, resets: 9_990), window("w", "每周", 9, resets: 4.1 * 86_400, duration: week),
        ], captured: -720, error: .network)
        input.states[.codex] = state(.codex, [
            window("a", "5 小时", 94, resets: 570), window("b", "每周", 100, resets: 6.1 * 86_400, duration: week),
        ])
        input.states[.antigravity] = state(.antigravity, nil, error: .executableNotFound("agy"))
        #expect(try render(input.panel(), "problems").width == 320)

        input.states = [
            .claude: state(.claude, nil, error: .noQuota(reason: "没有订阅额度：未登录订阅账号，或正在使用 API Key")),
            .codex: state(.codex, nil, error: .notLoggedIn(hint: "请在终端运行 codex login")),
            .antigravity: QuotaState(provider: .antigravity),
        ]
        input.live = .empty
        #expect(try render(input.panel(), "empty").width == 320)
    }

    @Test func 菜单栏图标() {
        let image = StatusItemController.icon([0.78, 0.31])
        #expect(image.isTemplate && image.size == NSSize(width: 16, height: 12))
        let title = StatusItemController.title(MenuBarContent(percent: "78%", bars: [], rate: "84 tok/s", isRateActive: false))
        #expect(title.string == " 78%  84 tok/s")
    }
}
