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

/// 测试里已有名为 `state` 的变量时使用
private func makeState(_ provider: ProviderID, _ windows: [QuotaWindow]?, captured: TimeInterval? = -60, error: QuotaError? = nil) -> QuotaState {
    state(provider, windows, captured: captured, error: error)
}

private let week: TimeInterval = 7 * 86_400

/// 与定稿效果图相同的数据
private func sampleInput() -> DisplayInput {
    var input = DisplayInput()
    input.providers = [
        ProviderInfo(id: .claude, name: "Claude", command: "claude"),
        ProviderInfo(id: .codex, name: "Codex", command: "codex"),
        ProviderInfo(id: .antigravity, name: "Antigravity", command: "agy", hasUsage: false),
    ]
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
        #expect(rows(content).map { $0.short?.note } == ["2 小时 46 分", "9 分", "4 小时 59 分", ""])
        #expect(rows(content).map { $0.long?.note } == ["4 天", "6 天", "3 天", ""])
        #expect(rows(content).allSatisfy { $0.short?.isLong != true && $0.long?.isLong != false })
        #expect(rows(content)[0].short?.color != rows(content)[0].long?.color)
        #expect(rows(content).map { $0.short?.level } == [.normal, .warning, .normal, .normal])
        #expect(rows(content).map { $0.short?.remaining } == [78, 22, 100, 100])
        // 左上角显示最紧张的一个窗口
        #expect(content.tightest?.remaining == 22 && content.tightest?.note == "9 分")
        #expect(rows(content).allSatisfy { $0.staleNote == nil })
        #expect(content.sessions.map(\.status) == ["生成中", "执行工具"])
        #expect(content.sessions.map(\.elapsed) == ["12 秒", "38 秒"])
        #expect(content.sessionCount == "2 个会话" && content.sessionStates == "1 生成中 · 1 执行工具")
        #expect(content.sessions.map(\.rate) == ["116 tok/s", "47 tok/s"])
        #expect(content.sessions.map(\.isRateActive) == [true, false])
        #expect(content.updateNote == "1 分钟前更新")
    }

    @Test func 菜单栏显示最紧张的一项() {
        var input = sampleInput()
        #expect(input.menuBar() == MenuBarContent(percent: "22%", bars: [0.22, 0.69], rate: "84 tok/s", isRateActive: true))
        input.settings.rateUnit = .perMinute
        #expect(input.menuBar().rate == "85K tok/min")
        input.settings.showsRateInMenuBar = false
        input.settings.disabledProviders = [.codex]
        #expect(input.menuBar() == MenuBarContent(percent: "78%", bars: [0.78, 0.91]))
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

    @Test(arguments: [(74.9, .normal, "25%"), (75, .warning, "25%"), (89.9, .warning, "10%"), (90, .critical, "10%"), (99.9, .critical, "<1%"), (100, .critical, "0%")] as [(Double, PanelContent.Level, String)])
    func 提醒等级(percent: Double, level: PanelContent.Level, text: String) {
        var input = sampleInput()
        input.states[.claude] = state(.claude, [window("w", "5 小时", percent)])
        let cell = rows(input.panel())[0].short
        #expect(cell?.level == level && DisplayText.percent(cell?.remaining) == text)
    }

    @Test func 未知用量不能显示成零() {
        #expect(DisplayText.percent(nil) == "—")
        #expect(DisplayText.percent(0) == "0%")
        #expect(DisplayText.percent(0.4) == "<1%")
        #expect(DisplayText.percent(99.9) == "99%")
        // Antigravity 返回的是剩余比例，来回换算后每个整数百分比都要准确
        for percent in 0...100 {
            let used = (1 - Double(percent) / 100) * 100
            #expect(DisplayText.percent(100 - used) == "\(percent)%")
        }
        // 剩余和已用同时显示时，相加必须是 100%
        #expect(DisplayText.used(remaining: 25.1) == "75%" && DisplayText.used(remaining: 100) == "0%")
        #expect(DisplayText.used(remaining: 0.3) == ">99%" && DisplayText.used(remaining: 0) == "100%")
        #expect(DisplayText.used(remaining: nil) == nil)
        #expect(DisplayText.percent(0.4, rounded: true) == "<1%" && DisplayText.percent(29.6, rounded: true) == "30%")
    }

    @Test func 已过重置时间的额度不再显示旧百分比() {
        var input = sampleInput()
        input.states[.codex] = state(.codex, [
            window("a", "5 小时", 100, resets: -10), window("b", "每周", 31, resets: 86_400, duration: week),
        ], error: .network)
        let row = rows(input.panel())[1]
        #expect(row.short?.percent == nil && row.short?.remaining == nil && row.short?.level == .normal && row.short?.note == "已重置，待更新")
        #expect(row.long?.percent == 31)
        #expect(input.menuBar().percent == "69%")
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

    @Test func 休眠时的文字() {
        var input = sampleInput()
        input.isDormant = true
        #expect(input.panel().updateNote == "1 分钟前更新 · 休眠中")
        input.states[.claude]?.isRefreshing = true
        #expect(input.panel().updateNote == "正在更新")
        input.states = [:]
        #expect(input.panel().updateNote == "休眠中")
    }

    /// 菜单栏图标，分别放在浅色和深色背景上。设置 `TIQUOTA_SNAPSHOT_DIR` 时保存放大后的图片。
    @MainActor @Test func 菜单栏图标() throws {
        let icons = [StatusItemController.icon([0.22, 0.69]), StatusItemController.icon([0.22, 0.69], isDormant: true)]
        #expect(icons.allSatisfy(\.isTemplate) && icons[1].size.width > icons[0].size.width && icons[1].size.height <= 22)
        guard let output = ProcessInfo.processInfo.environment["TIQUOTA_SNAPSHOT_DIR"] else { return }
        let view = VStack(spacing: 0) {
            ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
                HStack(spacing: 14) { ForEach(0..<2, id: \.self) { Image(nsImage: icons[$0]).renderingMode(.template) } }
                    .foregroundStyle(scheme == .dark ? .white : .black)
                    .frame(width: 90, height: 24).background(scheme == .dark ? Color(white: 0.15) : Color(white: 0.92))
            }
        }
        let renderer = ImageRenderer(content: view)
        renderer.scale = 8
        let image = try #require(renderer.cgImage)
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
            .write(to: URL(filePath: output).appending(path: "menubar-icon.png"))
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
        #expect(content.sessions.isEmpty && content.tightest == nil && content.sessionCount == "没有进行中的会话")
        #expect(content.notice(of: .codex)?.title == "Codex" && content.rows(of: .codex).isEmpty)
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
        #expect(result[2].long?.name == "1 天" && result[2].long?.note == "1 小时")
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
        #expect(content.sessions.count == 5 && content.hiddenSessions == 1)
        #expect(content.sessions[0].title == "未知项目" && content.sessions[0].project == nil && content.sessions[0].rate == nil)
    }

    @Test(arguments: [(-5, "已重置"), (30, "不到 1 分"), (60, "1 分"), (3600, "1 小时"), (5400, "1 小时 30 分"), (90_000, "1 天")] as [(Double, String)])
    func 倒计时(seconds: Double, text: String) {
        #expect(DisplayText.countdown(to: now + seconds, now: now) == text)
    }

    @Test func 会话标题和用量() {
        var input = sampleInput()
        let id = input.live.sessions[0].id
        input.titles = [id: "修复登录"]
        input.sessionTokens = [id: 4_210_000]
        let sessions = input.panel().sessions
        #expect(sessions[0].title == "修复登录" && sessions[0].project == "api-server" && sessions[0].tokens == "4.2M tok")
        // 没有标题时用项目名代替，不重复显示
        #expect(sessions[1].title == "web-app" && sessions[1].project == nil && sessions[1].tokens == nil)
    }

    @Test func 刘海两侧() {
        var input = sampleInput()
        func live(_ active: Bool?, _ phases: [(SessionPhase, Double)]) -> WingContent? {
            input.live = LiveSnapshot(
                rate: active.map { LiveRate(outputPerSecond: 84, tokensPerMinute: 1, isActive: $0) },
                sessions: phases.enumerated().map { index, item in
                    LiveSession(
                        id: .init(provider: .claude, sessionID: "\(index)"), projectPath: nil, model: nil,
                        phase: item.0, since: now - item.1, rate: nil)
                })
            return input.wings()
        }
        #expect(live(true, [(.generating, 5)]) == WingContent(symbol: .phase(.generating), left: "生成中", right: "84 tok/s"))
        #expect(live(false, [(.generating, 5), (.generating, 23)])
            == WingContent(symbol: .phase(.generating), left: "生成中", right: "23 秒", isCounting: true))
        #expect(live(nil, [(.runningTool, 5), (.runningTool, 6)])?.right == "2 个会话")
        #expect(live(nil, [(.runningTool, 5), (.idle, 6)])?.right == "5 秒")
        // 空闲且额度充足时只剩刘海
        #expect(live(false, [(.idle, 1)]) == nil && live(nil, []) == nil)
        // 额度快用完时，空闲也要提醒；工作时替换状态文字
        input.states[.codex] = state(.codex, [window("a", "5 小时", 91, resets: 2_300)])
        #expect(live(nil, []) == WingContent(
            symbol: .quota(0.09), left: "9%", right: "38 分", isLeftCritical: true, isRightCritical: true))
        #expect(live(true, [(.generating, 5)]) == WingContent(
            symbol: .phase(.generating), left: "9%", right: "84 tok/s", isLeftCritical: true))
        // 数据过时后变淡，说明里写出原因
        input.states[.codex]?.error = .network
        #expect(input.menuBar().isStale && !sampleInput().menuBar().isStale)
        #expect(live(nil, [])?.isStale == true && input.panel().tightest?.isStale == true)
        #expect(input.panel().tightest?.help.contains("上次更新失败") == true)
        // 只在左侧显示时，优先速率或时长；额度快用完时显示百分比
        #expect(live(true, [(.generating, 5)])?.single == "9%")
        input.settings.disabledProviders = [.codex]
        #expect(live(nil, []) == nil)
        #expect(live(true, [(.generating, 5)])?.single == "84 tok/s" && live(nil, [(.runningTool, 5)])?.single == "5 秒")
    }

    @Test func 数字和模型名称() {
        #expect([999, 1000, 99_949, 99_950, 999_499, 999_500, 807_700_000, 999_950_000].map(DisplayText.tokens)
            == ["999", "1.0K", "99.9K", "100K", "999K", "1.0M", "807.7M", "1.00B"])
        #expect(["claude-opus-5-6", "claude-haiku-5-5-20261001", "claude-sonnet-5", "gpt-6.3-astra", "gpt-5.6", "codex-auto-review", "gemini-4-neon", "gemini-helium", "gemini-3.5-flash-lite"]
            .map(DisplayText.modelName)
            == ["Opus 5.6", "Haiku 5.5", "Sonnet 5", "GPT-6.3 Astra", "GPT-5.6", "codex-auto-review", "Gemini 4 Neon", "Gemini Helium", "Gemini 3.5 Flash Lite"])
    }

    @Test func 刘海位置() throws {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 950, width: 663.5, height: 32), right = CGRect(x: 848.5, y: 950, width: 663.5, height: 32)
        let geometry = try #require(NotchGeometry(screen: screen, topInset: 32, left: left, right: right))
        #expect(geometry.notch == CGRect(x: 663.5, y: 950, width: 185, height: 32))
        #expect(geometry.collapsedArea(hasWings: false, isLeftOnly: true) == IslandArea(size: CGSize(width: 185, height: 32)))
        #expect(geometry.frame(for: geometry.collapsedArea(hasWings: true, isLeftOnly: false)) == CGRect(x: 585.5, y: 950, width: 341, height: 32))
        // 只在左侧显示时，右边正好停在刘海边缘，不碰右侧的菜单栏图标
        let left94 = geometry.collapsedArea(hasWings: true, isLeftOnly: true)
        #expect(geometry.frame(for: left94) == CGRect(x: 569.5, y: 950, width: 279, height: 32))
        #expect(geometry.contains(CGPoint(x: 570, y: 960), area: left94) && !geometry.contains(CGPoint(x: 850, y: 960), area: left94))
        #expect(geometry.frame(for: IslandArea(size: CGSize(width: 560, height: 300))) == CGRect(x: 476, y: 682, width: 560, height: 300))
        // 顶边算在里面，停在其他三边外侧时必须算移出
        let size = IslandArea(size: CGSize(width: 560, height: 300))
        #expect(geometry.contains(CGPoint(x: 756, y: 982), area: size) && geometry.contains(CGPoint(x: 476, y: 700), area: size))
        for point in [CGPoint(x: 475, y: 900), CGPoint(x: 1037, y: 900), CGPoint(x: 756, y: 681)] {
            #expect(!geometry.contains(point, area: size))
        }
        #expect(NotchGeometry(screen: screen, topInset: 0, left: nil, right: nil) == nil)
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
        settings.alertThresholds = [0]
        settings.alertsInSystem = true
        settings.save(to: defaults)
        #expect(AppSettings.load(from: defaults) == settings)
        // 旧版本保存的内容缺少字段，或者某个值已不支持
        let partial = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"showsRateInMenuBar":false,"rateUnit":"未知"}"#.utf8))
        #expect(!partial.showsRateInMenuBar && partial.rateUnit == .perSecond && partial.refresh == RefreshPolicy())
        #expect(partial.alertsEnabled && partial.alertThresholds == [25, 10] && partial.alertsInIsland && !partial.alertsInSystem)
    }
}

@MainActor @Suite(.serialized) struct RenderTests {
    /// 渲染面板。设置 `TIQUOTA_SNAPSHOT_DIR` 时保存图片，用于和效果图核对。
    private func render(_ view: some View, _ name: String) throws -> CGSize {
        ProviderIcon.directory = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Resources/ProviderIcons").standardizedFileURL
        let renderer = ImageRenderer(content: view.background(Color(white: 0.08)).environment(\.colorScheme, .dark))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        if let directory = ProcessInfo.processInfo.environment["TIQUOTA_SNAPSHOT_DIR"] {
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(filePath: directory).appending(path: "\(name).png"))
        }
        return CGSize(width: image.width / 2, height: image.height / 2)
    }

    @Test func 会话页尺寸() throws {
        let state = BoardState()
        var input = sampleInput()
        input.titles = [input.live.sessions[0].id: "一个特别长的会话标题，用来确认它会被截断而不会把右边的模型名称和时间挤出卡片"]
        input.sessionTokens = [input.live.sessions[0].id: 4_210_000]
        let size = try render(BoardView(content: input.panel(), state: state), "sessions")
        // 顶部 46、两张卡片 136、底部 50
        #expect(size.width == 560 && (200...260).contains(size.height))
        input.live = .empty
        #expect(try render(BoardView(content: input.panel(), state: state), "sessions-empty").width == 560)
    }

    @Test func 用量页尺寸() throws {
        let state = BoardState()
        var input = sampleInput()
        // 固定的假数据，数值从 0 到几亿不等
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var days: [DailyUsage] = []
        for index in 0..<300 {
            let day = formatter.string(from: calendar.date(byAdding: .day, value: -index, to: now)!)
            let value = (index + 4) * 7919 % 101
            if value > 25 {
                days.append(DailyUsage(
                    day: day, provider: .claude,
                    tokens: TokenCounts(input: value * 9_000, cacheRead: value * 400_000), usd: Double(value) / 3))
            }
            if value % 3 == 0 {
                days.append(DailyUsage(day: day, provider: .codex, tokens: TokenCounts(input: value * 90_000), usd: Double(value) / 5))
            }
        }
        let report = UsageReport(days, now: now)
        func page(_ page: BoardPage, _ report: UsageReport?, _ name: String) throws -> CGSize {
            state.page = page
            return try render(BoardView(content: input.panel(), state: state, providers: input.enabled, report: report), name)
        }
        let size = try page(.usage(nil), report, "overview")
        #expect(size.width == 560 && (560...680).contains(size.height))
        #expect(try page(.usage(.claude), report, "claude").height < size.height)
        #expect(try page(.usage(.antigravity), report, "antigravity").width == 560)

        // 旧数据、即将用完、附加窗口、未登录、找不到命令
        input.states[.claude] = makeState(.claude, [
            window("s", "5 小时", 94, resets: 9_990), window("w", "每周", 9, resets: 4.1 * 86_400, duration: week),
            window("x", "每周 · Sonnet", 80, resets: 4.1 * 86_400, duration: week),
        ], captured: -720, error: .network)
        input.states[.codex] = makeState(.codex, nil, error: .notLoggedIn(hint: "请在终端运行 codex login"))
        input.states[.antigravity] = makeState(.antigravity, nil, error: .executableNotFound("agy"))
        input.unreadableFiles = 1
        #expect(try page(.usage(nil), nil, "overview-problems").width == 560)
        #expect(try page(.usage(.claude), UsageReport([], now: now), "claude-problems").width == 560)
        // 正在查看的工具被停用后回到总览
        input.settings.disabledProviders = [.codex]
        #expect(try page(.usage(.codex), report, "disabled").width == 560)
    }

    @Test func 内容比窗口高时仍贴着顶边() {
        final class Box { var frame: CGRect? }
        for height in [100.0, 400] {
            let box = Box()
            let view = NSHostingView(rootView: Color.red.frame(width: 200, height: 300)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { box.frame = $0 }
                .pinnedToTop())
            view.sizingOptions = []
            view.frame = CGRect(x: 0, y: 0, width: 200, height: height)
            view.layoutSubtreeIfNeeded()
            #expect(box.frame == CGRect(x: 0, y: 0, width: 200, height: 300))
        }
    }

    @Test func 占比条的宽度() {
        #expect(ShareSection.widths([0.7, 0.3], total: 104, spacing: 4) == [70, 30])
        let widths = ShareSection.widths([0.999, 0.001], total: 104, spacing: 4)
        #expect(widths == [86, 14])
        #expect(ShareSection.widths([1], total: 100, spacing: 4) == [100])
    }

    @Test func 单工具页列出全部窗口且名称不重复() {
        var input = sampleInput()
        input.states[.claude] = state(.claude, [
            window("s", "5 小时", 1), window("w", "每周", 2, duration: week), window("x", "每周 · Sonnet", 3, duration: week),
        ])
        #expect(ProviderPage.bars(input.panel().rows(of: .claude)).map(\.title) == ["5 小时", "每周", "Sonnet · 每周"])
        #expect(ProviderPage.bars(input.panel().rows(of: .antigravity)).map(\.title)
            == ["Gemini · 5 小时", "Gemini · 每周", "Claude/GPT · 5 小时", "Claude/GPT · 每周"])
    }

    @Test func 总览只显示两组额度() {
        var input = sampleInput()
        input.states[.antigravity] = state(.antigravity, [
            window("a", "5 小时", 1, group: "A models"), window("b", "5 小时", 2, group: "B models"),
            window("c", "5 小时", 90, group: "C models"),
        ])
        let rows = input.panel().rows(of: .antigravity)
        #expect(QuotaTile.displayed(rows).map(\.title) == ["A", "C"])
        #expect(QuotaTile.displayed(Array(rows.prefix(2))).map(\.title) == ["A", "B"])
    }

    @Test func 刘海两侧的文字放得下() throws {
        for (index, content) in [
            WingContent(symbol: .phase(.generating), left: "生成中", right: "120 tok/s"),
            WingContent(symbol: .phase(.runningTool), left: "工具", right: "12 分 34 秒"),
            WingContent(symbol: .quota(0.09), left: "9%", right: "1 小时 52 分", isLeftCritical: true, isRightCritical: true),
        ].enumerated() {
            let size = try render(WingsView(content: content, notchWidth: 185).frame(height: 32), "wings-\(index)")
            #expect(size == CGSize(width: 341, height: 32))
            let single = WingsView(content: content, notchWidth: 185, isLeftOnly: true)
            #expect(try render(single.frame(height: 32), "wings-left-\(index)") == CGSize(width: 279, height: 32))
        }
    }

    @Test func 菜单栏图标() {
        let image = StatusItemController.icon([0.78, 0.31])
        #expect(image.isTemplate && image.size == NSSize(width: 16, height: 12))
        let title = StatusItemController.title(MenuBarContent(percent: "78%", bars: [], rate: "84 tok/s", isRateActive: false))
        #expect(title.string == " 78%  84 tok/s")
    }
}
