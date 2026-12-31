import AppKit
import SwiftUI
import Testing
@testable import TiquotaCore
@testable import TiquotaUI

@MainActor @Suite struct UpdateModelTests {
    /// 可以在测试中途修改返回的内容
    private final class Server: @unchecked Sendable {
        var latest: String? = "0.4.0"
        var package: Data?
        /// 下载安装包时返回的状态码
        var status = 200
        /// 为 true 时，检查请求一直等待
        var isBlocked = false
    }

    private func makeModel(_ server: Server, current: String? = "0.3.0") -> UpdateModel {
        UpdateModel(
            current: current.flatMap(AppVersion.init), feed: URL(string: "https://example.com/latest"),
            installer: AppInstaller(app: URL(filePath: "/nonexistent/Tiquota.app")),
            fetch: { request in
                let isFeed = request.url!.path == "/latest"
                let latest = server.latest
                while isFeed, server.isBlocked { try await Task.sleep(for: .milliseconds(5)) }
                let body: Data? = isFeed
                    ? latest.map { Data(#"{"tag_name":"v\#($0)","html_url":"https://example.com/p","assets":[{"name":"Tiquota-\#($0).zip","browser_download_url":"https://example.com/zip"}]}"#.utf8) }
                    : server.package
                guard let body else { throw URLError(.notConnectedToInternet) }
                return (body, HTTPURLResponse(url: request.url!, statusCode: isFeed ? 200 : server.status, httpVersion: nil, headerFields: nil)!)
            }, quit: { Issue.record("不应退出") })
    }

    @Test func 检查更新() async {
        let server = Server()
        let model = makeModel(server)
        #expect(await model.check() && model.available?.version.description == "0.4.0")
        for version in ["0.3.0", "0.2.0"] {
            server.latest = version
            #expect(await model.check() && model.phase == .upToDate && model.available == nil)
        }
    }

    @Test func 自动检查失败时保留原来的状态() async {
        let server = Server()
        let model = makeModel(server)
        await model.check()
        let found = model.phase
        server.latest = nil
        #expect(await !model.check(isAutomatic: true) && model.phase == found)
        #expect(await !model.check() && model.phase == .failed("无法连接 GitHub（-1009）", nil))
    }

    @Test func 开发版不检查() async {
        let model = makeModel(Server(), current: nil)
        #expect(await !model.check() && model.phase == .idle)
    }

    /// 有新版本时的设置页和设置按钮。设置 `TIQUOTA_SNAPSHOT_DIR` 时保存图片。
    @Test func 新版本的界面() async throws {
        let name = "tiquota-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults, updates: makeModel(Server()))
        await model.updates.check()
        let state = BoardState()
        state.page = .usage(nil)
        let views: [(String, AnyView)] = [
            ("update-settings", AnyView(SettingsPage(model: model, notifier: SystemNotifier(), tab: .general).background(Color(white: 0.2)))),
            ("update-board", AnyView(LiveBoardView(model: model, state: state).background(Color(white: 0.08)))),
        ]
        for (name, view) in views {
            let hosting = NSHostingView(rootView: view)
            hosting.appearance = NSAppearance(named: .darkAqua)
            hosting.frame = CGRect(origin: .zero, size: hosting.fittingSize)
            #expect((200...760).contains(hosting.frame.height), "\(name)：\(hosting.frame.height)")
            guard let output = ProcessInfo.processInfo.environment["TIQUOTA_SNAPSHOT_DIR"] else { continue }
            let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: output).appending(path: "\(name).png"))
        }
    }

    private func install(_ model: UpdateModel) async throws { await model.install(try #require(model.available)) }

    @Test func 安装失败后可以重试() async throws {
        let server = Server()
        let model = makeModel(server)
        await model.check()
        try await install(model)
        let failure = UpdateModel.Phase.failed("无法连接 GitHub（-1009）", model.available)
        #expect(model.phase == failure && model.available != nil)
        // 自动检查到同一个版本时，继续显示失败的原因；有更新的版本时才改变
        #expect(await model.check(isAutomatic: true) && model.phase == failure)
        server.package = Data()
        try await install(model)
        #expect(model.phase == .failed(UpdateError.notReplaceable.localizedDescription, model.available) && model.available != nil)
        server.latest = "0.5.0"
        await model.check(isAutomatic: true)
        let newest = try #require(model.available)
        #expect(newest.version.description == "0.5.0" && model.phase == .available(newest))
    }

    @Test func 版本撤回后改为最新的版本() async throws {
        let server = Server()
        let model = makeModel(server)
        await model.check()
        let old = try #require(model.available)
        (server.latest, server.package, server.status) = ("0.5.0", Data(), 404)
        await model.install(old)
        #expect(model.available?.version.description == "0.5.0")
        // 菜单里显示的版本已经变化时不安装
        let found = model.phase
        await model.install(old)
        #expect(model.phase == found)
    }

    @Test func 手动检查不受后台检查影响() async {
        let server = Server()
        let model = makeModel(server)
        server.isBlocked = true
        let background = Task { await model.check(isAutomatic: true) }
        try? await Task.sleep(for: .milliseconds(20))
        // 后台检查时界面没有变化
        #expect(model.phase == .idle)
        server.latest = "0.5.0"
        let manual = Task { await model.check() }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(model.phase == .checking)
        server.isBlocked = false
        #expect(await manual.value)
        #expect(await !background.value)
        #expect(model.available?.version.description == "0.5.0")
    }

    @Test func 更新后首次启动() throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let model = makeModel(Server())
        model.confirmLaunch()
        model.didLaunch(arguments: ["Tiquota", "--update-marker", marker.path])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        model.confirmLaunch()
        #expect(FileManager.default.fileExists(atPath: marker.path) && model.phase == .idle)

        let restored = makeModel(Server())
        restored.didLaunch(arguments: ["Tiquota", "--update-failed"])
        #expect(restored.phase == .failed("新版本无法启动，已恢复原来的版本", nil))
    }
}
