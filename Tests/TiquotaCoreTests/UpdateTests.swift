import Foundation
import Testing
@testable import TiquotaCore

private let feed = URL(string: "https://example.com/latest")!

private func response(_ status: Int, _ body: String) -> HTTP.Fetch {
    { request in
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite struct AppReleaseTests {
    @Test func 版本号比较() throws {
        let versions = try ["0.2.0", "0.2.9", "0.2.10", "0.10.0", "1.0.0"].map { try #require(AppVersion($0)) }
        #expect(versions == versions.shuffled().sorted())
        #expect(AppVersion("0.3.0")?.description == "0.3.0" && AppVersion("0.3.0") == AppVersion("0.3.0"))
    }

    @Test(arguments: ["", "1", "1.2", "1.2.3.4", "1.2.x", "1..3", "1.2.-3", "v1.2.3", "1.2.3-beta", "1.2.٣"])
    func 不接受其他格式(text: String) { #expect(AppVersion(text) == nil) }

    @Test func 解析最新版本() async throws {
        let body = #"""
            {"tag_name":"v0.4.0","html_url":"https://example.com/v0.4.0","draft":false,"assets":[
              {"name":"Tiquota-0.4.0.dmg","browser_download_url":"https://example.com/a.dmg"},
              {"name":"Tiquota-0.4.0.zip","browser_download_url":"https://example.com/a.zip"}]}
            """#
        let release = try await AppRelease.latest(from: feed, fetch: response(200, body))
        #expect(release.version.description == "0.4.0" && release.package.lastPathComponent == "a.zip")
        #expect(release.page.absoluteString == "https://example.com/v0.4.0")
    }

    @Test func 无法使用的结果() async {
        // 没有对应的压缩包、标签不是版本号、内容不是 JSON
        for body in [
            #"{"tag_name":"v0.4.0","html_url":"https://a.com","assets":[{"name":"Tiquota-0.3.0.zip","browser_download_url":"https://a.com"}]}"#,
            #"{"tag_name":"nightly","html_url":"https://a.com","assets":[]}"#, "<html>",
        ] {
            await #expect(throws: UpdateError.badResponse) { try await AppRelease.latest(from: feed, fetch: response(200, body)) }
        }
        await #expect(throws: UpdateError.http(404)) { try await AppRelease.latest(from: feed, fetch: response(404, "{}")) }
        await #expect(throws: UpdateError.network(-1009)) {
            try await AppRelease.latest(from: feed) { _ in throw URLError(.notConnectedToInternet) }
        }
    }
}

/// 用假应用检查安装流程。大部分测试使用临时签名，签名要求只有标识；证书由“签名证书必须相同”单独检查。
@Suite struct AppInstallerTests {
    private let root: URL
    private var installed: URL { root.appending(path: "Applications/Tiquota.app", directoryHint: .isDirectory) }

    init() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "tiquota-update-\(UUID().uuidString)", directoryHint: .isDirectory)
        try await makeApp(at: installed, version: "0.3.0")
    }

    private func run(_ command: String, _ arguments: [String], environment: [String: String]? = nil) async throws {
        let process = Process()
        process.executableURL = URL(filePath: command)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardError = FileHandle.nullDevice
        // 不能同步等待，否则会占住线程，拖慢同时运行的计时测试
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        try #require(process.terminationStatus == 0, "\(command) \(arguments)")
    }

    private func makeApp(at app: URL, version: String, identifier: String = "test.tiquota", system: String = "14.0") async throws {
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/Tiquota"))
        let info = [
            "CFBundleIdentifier": identifier, "CFBundleExecutable": "Tiquota", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version, "LSMinimumSystemVersion": system,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        try await run("/usr/bin/codesign", ["--force", "-s", "-", "-r=designated => identifier \"\(identifier)\"", app.path])
    }

    private func package(
        version: String = "0.4.0", identifier: String = "test.tiquota", system: String = "14.0", tampering: Bool = false
    ) async throws -> Data {
        let folder = root.appending(path: UUID().uuidString)
        let app = folder.appending(path: "Tiquota.app", directoryHint: .isDirectory)
        try await makeApp(at: app, version: version, identifier: identifier, system: system)
        if tampering { try Data("x".utf8).write(to: app.appending(path: "Contents/extra")) }
        let archive = folder.appending(path: "a.zip")
        try await run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
        return try Data(contentsOf: archive)
    }

    private func installedVersion() throws -> String? {
        let data = try Data(contentsOf: installed.appending(path: "Contents/Info.plist"))
        return (try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    private let version = AppVersion("0.4.0")!

    @Test func 替换和撤销() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = AppInstaller(app: installed)
        let prepared = try await installer.prepare(package(), version: version)
        #expect(try installedVersion() == "0.3.0")
        try installer.install(prepared)
        #expect(try installedVersion() == "0.4.0")
        installer.discard(prepared, isInstalled: true)
        #expect(try installedVersion() == "0.3.0")
        #expect(!FileManager.default.fileExists(atPath: prepared.staging.path))
    }

    @Test func 拒绝不可信的安装包() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = AppInstaller(app: installed)
        for (data, error) in [
            (Data("不是压缩包".utf8), UpdateError.badPackage),
            (try await package(identifier: "test.other"), .differentSignature),
            (try await package(tampering: true), .differentSignature),
            (try await package(version: "0.2.0"), .unexpectedVersion),
            (try await package(system: "99.0"), .requiresSystem("99.0")),
        ] {
            await #expect(throws: error) { _ = try await installer.prepare(data, version: version) }
        }
        #expect(try installedVersion() == "0.3.0")
    }

    @Test func 只读位置不能更新() async throws {
        let folder = installed.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: root)
        }
        await #expect(throws: UpdateError.notReplaceable) {
            _ = try await AppInstaller(app: installed).prepare(Data(), version: version)
        }
    }

    /// 用打包脚本生成两张证书，确认标识相同、证书不同时也会拒绝。
    @Test func 签名证书必须相同() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../scripts/signing.sh").standardizedFileURL
        // 证书放在各自的临时主目录里，不影响正式的签名证书
        func sign(_ app: URL, by signer: String) async throws {
            let home = root.appending(path: signer)
            try FileManager.default.createDirectory(
                at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
            try await run(
                "/bin/bash", ["-c", "set -euo pipefail; source \"$0\"; sign_app \"$1\"", script.path, app.path],
                environment: ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        }
        func package(by signer: String, identifier: String = "test.tiquota") async throws -> Data {
            let app = root.appending(path: "\(UUID().uuidString)/Tiquota.app", directoryHint: .isDirectory)
            try await makeApp(at: app, version: "0.4.0", identifier: identifier)
            try await sign(app, by: signer)
            let archive = app.deletingLastPathComponent().appending(path: "a.zip")
            try await run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
            return try Data(contentsOf: archive)
        }
        try await sign(installed, by: "a")
        let installer = AppInstaller(app: installed)
        for data in [try await package(by: "b"), try await package(by: "a", identifier: "test.other"), try await self.package()] {
            await #expect(throws: UpdateError.differentSignature) { _ = try await installer.prepare(data, version: version) }
        }
        try installer.install(await installer.prepare(package(by: "a"), version: version))
        #expect(try installedVersion() == "0.4.0")
    }

    @Test func 下载期间已被替换时不覆盖() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = AppInstaller(app: installed)
        let prepared = try await installer.prepare(package(), version: version)
        try FileManager.default.moveItem(at: installed, to: root.appending(path: "old.app"))
        try await makeApp(at: installed, version: "0.5.0")
        #expect(throws: UpdateError.alreadyReplaced) { try installer.install(prepared) }
        #expect(try installedVersion() == "0.5.0")
    }

    enum Launch: CaseIterable { case confirmed, crashed, refused, cannotRestore }

    /// 等旧进程退出后才打开。只有新版本确认正常启动后才删除旧版本，否则换回去；换不回去时两个版本都要保留。
    @Test(arguments: Launch.allCases) func 重新打开(launch: Launch) async throws {
        let installer = AppInstaller(app: installed)
        let prepared = try await installer.prepare(package(), version: version)
        let old = prepared.app.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.path)
            try? FileManager.default.removeItem(at: prepared.staging)
            try? FileManager.default.removeItem(at: root)
        }
        try installer.install(prepared)
        let log = root.appending(path: "log")
        let opener = root.appending(path: "open.sh")
        // 代替系统的 open：记录打开时的版本和参数，新版本按各种情况返回
        let newVersion = switch launch {
        case .confirmed: "touch \"$4\""
        case .crashed: "exit 0"
        case .refused, .cannotRestore: "exit 1"
        }
        try Data("""
            #!/bin/sh
            version=$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist")
            echo "$version $3" >> '\(log.path)'
            [ "$version" = 0.3.0 ] || { \(newVersion); }
            """.utf8).write(to: opener)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: opener.path)
        if launch == .cannotRestore {
            // 旧版本所在的文件夹只读，无法移回去
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: old.path)
        }
        let running = Process()
        running.executableURL = URL(filePath: "/bin/sleep")
        running.arguments = ["30"]
        try running.run()
        try installer.relaunch(prepared, after: running.processIdentifier, open: opener.path, timeout: 1)
        try await Task.sleep(for: .milliseconds(800))
        #expect(!FileManager.default.fileExists(atPath: log.path))
        running.terminate()
        if launch == .cannotRestore {
            try await Task.sleep(for: .seconds(2))
            #expect(try installedVersion() == "0.4.0")
            #expect(FileManager.default.fileExists(atPath: prepared.app.appending(path: "Contents/Info.plist").path))
            return
        }
        for _ in 0..<100 where FileManager.default.fileExists(atPath: prepared.staging.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!FileManager.default.fileExists(atPath: prepared.staging.path))
        let opened = try String(contentsOf: log, encoding: .utf8)
        #expect(try installedVersion() == (launch == .confirmed ? "0.4.0" : "0.3.0"))
        #expect(opened == "0.4.0 --update-marker\n" + (launch == .confirmed ? "" : "0.3.0 --update-failed\n"))
    }
}
