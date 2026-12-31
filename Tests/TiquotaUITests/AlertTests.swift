import AppKit
import SwiftUI
import Testing
@testable import TiquotaCore
import TiquotaProviders
@testable import TiquotaUI

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func content(_ kind: QuotaAlert.Kind, used: Double, resets: TimeInterval? = 6720, label: String = "5 小时", group: String? = nil) -> AlertContent {
    let window = QuotaWindow(
        id: "w", group: group, label: label, usedPercent: used, resetsAt: resets.map { now + $0 }, duration: nil)
    return AlertContent(QuotaAlert(provider: .claude, window: window, kind: kind), name: "Claude", now: now)
}

@Suite struct AlertContentTests {
    @Test func 提醒的文字() {
        let low = content(.low(threshold: 10), used: 91)
        #expect(low.title == "Claude 5 小时额度剩余 9%" && low.detail == "1 小时 52 分后重置" && low.level == .critical)
        #expect(content(.low(threshold: 0), used: 100).title == "Claude 5 小时额度已用完")
        #expect(content(.low(threshold: 10), used: 99.5).title == "Claude 5 小时额度剩余 <1%")
        #expect(content(.low(threshold: 10), used: 91, resets: 30).detail == "即将重置")
        #expect(content(.low(threshold: 10), used: 91, resets: nil).detail == "重置时间未知")
        #expect(content(.low(threshold: 25), used: 80, label: "每周 · Sonnet").title == "Claude 每周 · Sonnet 额度剩余 20%")
        let recovered = content(.recovered, used: 0, group: "Claude and GPT models")
        #expect(recovered.title == "Claude Claude/GPT 5 小时额度已恢复" && recovered.detail == "剩余 100%")
    }
}

@MainActor @Suite struct AlertModelTests {
    private func with(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "tiquota-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    private func makeModel(_ defaults: UserDefaults) -> AppModel {
        let model = AppModel(defaults: defaults)
        model.providers = [ProviderDescriptor(id: .claude, displayName: "Claude")]
        return model
    }

    private func state(used: Double, resets: TimeInterval = 3600, captured: Date? = Date()) -> QuotaState {
        var state = QuotaState(provider: .claude)
        state.snapshot = QuotaSnapshot(provider: .claude, windows: [
            QuotaWindow(id: "s", label: "5 小时", usedPercent: used, resetsAt: Date() + resets, duration: 18_000),
        ], capturedAt: captured)
        return state
    }

    /// 额度变化后显示的提醒，相当于一直能看到屏幕。
    private func see(_ model: AppModel, used: Double, _ channel: AppModel.AlertChannel = .island) -> String? {
        model.quotaChanged(state(used: used))
        let title = model.nextAlert(channel)?.title
        model.finishAlert(channel, shown: true)
        return title
    }

    @Test func 额度下降和恢复时提醒且重启后不重复() async throws {
        try await with { defaults in
            let model = makeModel(defaults)
            #expect(see(model, used: 50) == nil)
            #expect(see(model, used: 80) == "Claude 5 小时额度剩余 20%")
            #expect(see(model, used: 81) == nil)
            let restarted = makeModel(defaults)
            #expect(see(restarted, used: 82) == nil)
            #expect(see(restarted, used: 0) == "Claude 5 小时额度已恢复")
            #expect(see(restarted, used: 0) == nil)
        }
    }

    @Test func 没有显示的提醒之后按最新额度补上() async throws {
        try await with { defaults in
            let model = makeModel(defaults)
            // 锁屏期间没有人取，额度继续下降
            model.quotaChanged(state(used: 80))
            #expect(model.nextAlert(.island)?.title == "Claude 5 小时额度剩余 20%")
            model.finishAlert(.island, shown: false)
            model.quotaChanged(state(used: 92))
            // 还没显示就退出，重启后仍会提醒
            let restarted = makeModel(defaults)
            restarted.quotaChanged(state(used: 93))
            #expect(restarted.nextAlert(.island)?.title == "Claude 5 小时额度剩余 7%")
            restarted.finishAlert(.island, shown: true)
            #expect(restarted.nextAlert(.island) == nil)
            // 期间一直没有看到的情况，恢复后不用再说
            let unseen = makeModel(defaults)
            unseen.settings.alertsInSystem = true
            unseen.quotaChanged(state(used: 0))
            #expect(unseen.nextAlert(.system) == nil)
        }
    }

    @Test func 锁屏期间收到的旧缓存不会盖过新数据() async throws {
        try await with { defaults in
            let model = makeModel(defaults)
            // 期间没有显示提醒，所以记录里没有新数据的采集时间
            model.quotaChanged(state(used: 0))
            model.quotaChanged(state(used: 91, captured: Date() - 600))
            #expect(model.nextAlert(.island) == nil)
            model.quotaChanged(state(used: 1, captured: nil))
            model.quotaChanged(state(used: 92, captured: Date() - 600))
            #expect(model.nextAlert(.island) == nil)
            #expect(see(model, used: 93) == "Claude 5 小时额度剩余 7%")
        }
    }

    @Test func 两种方式分别记录() async throws {
        try await with { defaults in
            let model = makeModel(defaults)
            #expect(see(model, used: 95) != nil)
            #expect(model.nextAlert(.system) == nil)
            // 之后才打开系统通知，仍会按当前额度提醒
            model.settings.alertsInSystem = true
            #expect(model.nextAlert(.system)?.title == "Claude 5 小时额度剩余 5%")
            model.finishAlert(.system, shown: true)
            #expect(model.nextAlert(.system) == nil && model.nextAlert(.island) == nil)
        }
    }

    @Test func 设置变化后重新判断() async throws {
        try await with { defaults in
            let model = makeModel(defaults)
            var changes = 0
            model.onAlertsChanged = { changes += 1 }
            model.settings.alertsEnabled = false
            model.settings.alertsOnRecovery = false
            #expect(see(model, used: 95) == nil)
            model.settings.alertsEnabled = true
            #expect(model.allowsAlert(of: .claude, .island) && !model.allowsAlert(of: .claude, .system))
            #expect(model.nextAlert(.island)?.title == "Claude 5 小时额度剩余 5%")
            // 停用后不再适用
            model.settings.disabledProviders = [.claude]
            #expect(!model.allowsAlert(of: .claude, .island) && model.nextAlert(.island) == nil)
            model.settings.disabledProviders = []
            #expect(see(model, used: 96) == "Claude 5 小时额度剩余 4%")
            // 不通知恢复，但仍然重新开始
            #expect(see(model, used: 0) == nil)
            #expect(see(model, used: 80) == "Claude 5 小时额度剩余 20%")
            for _ in 0..<200 where changes < 5 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(changes >= 5)
        }
    }

    @Test func 改名后保留原来的设置() async throws {
        try await with { old in
            try await with { defaults in
                let name = "tiquota-old-\(UUID().uuidString)"
                defer { old.removePersistentDomain(forName: name) }
                var settings = AppSettings()
                settings.alertThresholds = [50]
                old.setPersistentDomain(["settings": try JSONEncoder().encode(settings), "other": 1], forName: name)
                defaults.set(2, forKey: "other")
                AppSettings.migrate(from: name, to: defaults)
                #expect(AppSettings.load(from: defaults) == settings)
                // 新标识下已有的不覆盖
                #expect(defaults.integer(forKey: "other") == 2)
                // 之后清除设置，不会再恢复成旧的
                defaults.removeObject(forKey: "settings")
                AppSettings.migrate(from: name, to: defaults)
                #expect(AppSettings.load(from: defaults) == AppSettings())
            }
        }
    }

    @Test func 长时间没有会话时休眠() async throws {
        try await with { defaults in
            let model = makeModel(defaults)
            let begin = ContinuousClock.now
            // 还不知道有没有会话时不能休眠
            model.updateDormancy(now: begin + .seconds(36_000))
            #expect(!model.isDormant)
            model.liveChanged(.empty)
            model.updateDormancy(now: begin + .seconds(29 * 60))
            #expect(!model.isDormant)
            model.updateDormancy(now: begin + .seconds(31 * 60))
            #expect(model.isDormant && model.displayInput(now: Date()).menuBar().isDormant)
            // 有会话时立即醒来，结束后重新计时
            func live(_ provider: ProviderID) -> LiveSnapshot {
                LiveSnapshot(rate: nil, sessions: [LiveSession(
                    id: .init(provider: provider, sessionID: "a"), projectPath: nil, model: nil, phase: .generating, since: Date(), rate: nil)])
            }
            model.liveChanged(live(.claude))
            #expect(!model.isDormant)
            model.updateDormancy(now: begin + .seconds(36_000))
            #expect(!model.isDormant)
            model.liveChanged(.empty)
            model.updateDormancy(now: .now + .seconds(29 * 60))
            #expect(!model.isDormant)
            model.updateDormancy(now: .now + .seconds(31 * 60))
            #expect(model.isDormant)
            // 关闭后醒来
            model.settings.dormancyDelay = .never
            #expect(!model.isDormant)
            model.updateDormancy(now: .now + .seconds(360_000))
            #expect(!model.isDormant)
            // 停用的工具有会话时不算
            model.settings.dormancyDelay = .fifteenMinutes
            model.settings.disabledProviders = [.claude]
            model.liveChanged(live(.claude))
            model.updateDormancy(now: .now + .seconds(16 * 60))
            #expect(model.isDormant)
            #expect(makeModel(defaults).settings.dormancyDelay == .fifteenMinutes)
        }
    }

    @Test func 点击开关() async throws {
        final class Box { var isOn = false }
        let box = Box()
        let size = CGSize(width: 300, height: 44)
        let hosting = FirstMouseHostingView(rootView: SettingsToggle(
            "选项", isOn: Binding(get: { box.isOn }, set: { box.isOn = $0 })).frame(width: size.width, height: size.height))
        hosting.frame = CGRect(origin: .zero, size: size)
        // 窗口没有显示时收不到点击，所以放在屏幕外面并设为透明
        let window = NSWindow(contentRect: hosting.frame.offsetBy(dx: -2000, dy: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        func click(x: CGFloat) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: x, y: size.height / 2), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                try await Task.sleep(for: .milliseconds(60))
            }
        }
        try await click(x: 283)
        #expect(box.isOn)
        // 点名称没有反应，与系统开关一致
        try await click(x: 20)
        #expect(box.isOn)
        try await click(x: 283)
        #expect(!box.isOn)
    }

    /// 离屏渲染提醒和设置页。设置 `TIQUOTA_SNAPSHOT_DIR` 时保存图片。
    @Test func 布局() async throws {
        try await with { defaults in
            ProviderIcon.directory = URL(filePath: #filePath).deletingLastPathComponent()
                .appending(path: "../../Resources/ProviderIcons").standardizedFileURL
            let directory = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let model = makeModel(defaults)
            model.store = try UsageStore(url: directory.appending(path: "db.sqlite"))
            model.hasIsland = true
            @MainActor func save(_ view: some View, _ size: CGSize, _ name: String) async throws {
                let hosting = NSHostingView(rootView: view)
                hosting.sizingOptions = []
                hosting.appearance = NSAppearance(named: .darkAqua)
                hosting.frame = CGRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: hosting.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = hosting
                try await Task.sleep(for: .milliseconds(300))
                hosting.layoutSubtreeIfNeeded()
                let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                #expect(bitmap.size == size)
                if let output = ProcessInfo.processInfo.environment["TIQUOTA_SNAPSHOT_DIR"] {
                    try bitmap.representation(using: .png, properties: [:])?
                        .write(to: URL(filePath: output).appending(path: "\(name).png"))
                }
            }
            let long = AlertContent(
                id: "x", provider: .antigravity, title: "Antigravity Claude/GPT 每周额度剩余 <1%", detail: "3 天后重置", remaining: 0.4)
            for (index, alert) in [content(.low(threshold: 10), used: 91), content(.recovered, used: 0), long].enumerated() {
                try await save(
                    AlertBanner(content: alert).background(.black), CGSize(width: AlertBanner.width, height: AlertBanner.height),
                    "alert-\(index)")
            }
            model.providers = [.claude, .codex, .antigravity].map { ProviderDescriptor(id: $0, displayName: $0.rawValue.capitalized) }
            var failed = QuotaState(provider: .codex)
            failed.error = .unrecognizedFormat(cliVersion: "2.1.358")
            failed.lastAttemptAt = Date()
            model.quotaChanged(failed)
            model.quotaChanged(state(used: 10))
            model.settings.disabledProviders = [.antigravity]
            for tab in SettingsTab.allCases {
                // 窗口的高度由内容决定，每一页都要放得进小屏幕
                let height = NSHostingView(rootView: SettingsPage(model: model, notifier: SystemNotifier(), tab: tab)).fittingSize.height
                #expect((300...700).contains(height), "\(tab)：\(height)")
                try await save(
                    SettingsView(model: model, notifier: SystemNotifier(), state: SettingsState(tab: tab)),
                    CGSize(width: SettingsView.width, height: height), "settings-\(tab)")
            }
            #expect(model.storage?.requests == 0)
        }
    }
}
