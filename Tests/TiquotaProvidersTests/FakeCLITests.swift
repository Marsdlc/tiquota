import Foundation
import Testing
@testable import TiquotaCore
@testable import TiquotaProviders

/// 用假的 CLI 脚本走完整流程：查找、启动、对话、解析、报错。
@Suite struct FakeCLITests {
    /// 在临时目录里放一个假 CLI，并返回只会找到它的环境。
    private func withCLI(
        _ name: String, _ script: String, _ body: (CommandEnvironment, URL) async throws -> Void
    ) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        let file = home.appending(path: name)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let environment = CommandEnvironment(home: home, base: ["HOME": home.path]) { [:] }
        await environment.setOverride(file, for: name)
        try await body(environment, home)
    }

    @Test func Claude使用规定的参数() async throws {
        let script = #"""
            printf '%s\n' "$@" > "$HOME/args"
            echo '{"is_error":false,"result":"Current session: 7% used · 1h of 5h · resets 3pm (UTC)"}'
            """#
        try await withCLI("claude", script) { environment, home in
            let snapshot = try await ClaudeQuotaSource(environment: environment).fetch()
            #expect(snapshot.windows.map(\.usedPercent) == [7])
            // 没有缓存文件时，采集时间未知，不能冒充为刚刚采集
            #expect(snapshot.capturedAt == nil)
            let arguments = try String(contentsOf: home.appending(path: "args"), encoding: .utf8)
            #expect(arguments.contains("--setting-sources=\n--strict-mcp-config\n"))
            #expect(arguments.contains("--no-session-persistence\n"))
        }
    }

    @Test func 格式无法识别时附上版本号() async throws {
        let script = #"[ "$1" = --version ] && echo "9.8.7 (Claude Code)" || echo '{"result":"全新格式"}'"#
        try await withCLI("claude", script) { environment, _ in
            await #expect(throws: QuotaError.unrecognizedFormat(cliVersion: "9.8.7")) {
                try await ClaudeQuotaSource(environment: environment).fetch()
            }
        }
    }

    @Test func Codex完整对话() async throws {
        // 严格按顺序：先握手，再收到 initialized，才回复额度；中间夹杂通知
        let script = #"""
            read a; case "$a" in *'"initialize"'*) ;; *) exit 9 ;; esac
            echo '{"id":1,"result":{"userAgent":"x"}}'
            echo '{"method":"skills/changed","params":{}}'
            read b; case "$b" in *'"initialized"'*) ;; *) exit 9 ;; esac
            read c; case "$c" in *'account/rateLimits/read'*) ;; *) exit 9 ;; esac
            echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300}}}}'
            read d
            """#
        try await withCLI("codex", script) { environment, _ in
            let snapshot = try await CodexQuotaSource(environment: environment).fetch()
            #expect(snapshot.windows.map(\.usedPercent) == [12])
        }
    }

    @Test func Codex未登录() async throws {
        let script = #"""
            read a; echo '{"id":1,"result":{}}'; read b; read c
            echo '{"id":2,"error":{"code":-32600,"message":"codex account authentication required to read rate limits"}}'
            """#
        try await withCLI("codex", script) { environment, _ in
            await #expect(throws: QuotaError.notLoggedIn(hint: "请在终端运行 codex login")) {
                try await CodexQuotaSource(environment: environment).fetch()
            }
        }
    }

    @Test func Codex旧版本没有对应命令() async throws {
        try await withCLI("codex", "echo 'unrecognized subcommand' >&2; exit 2") { environment, _ in
            await #expect(throws: QuotaError.commandFailed(exitCode: 2)) {
                try await CodexQuotaSource(environment: environment).fetch()
            }
        }
    }

    @Test func Antigravity断网() async throws {
        let script = #"""
            [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = true ] || exit 9
            echo 'Error: Post "https://example.com": dial tcp: connect: connection refused' >&2; exit 1
            """#
        try await withCLI("agy", script) { environment, _ in
            await #expect(throws: QuotaError.network) {
                try await AntigravityQuotaSource(environment: environment).fetch()
            }
        }
    }

    @Test func Antigravity退出码正常但状态为失败() async throws {
        let script = #"""
            echo '{"status":"ERROR","response":"not logged in","command":{"data":{"groups":[{"buckets":[{"id":"a","remaining_fraction":1}]}]}}}'
            """#
        try await withCLI("agy", script) { environment, _ in
            await #expect(throws: QuotaError.notLoggedIn(hint: "请在终端运行 agy 完成登录")) {
                try await AntigravityQuotaSource(environment: environment).fetch()
            }
        }
    }

    @Test(arguments: [
        ("proxyconnect tcp: 407 Proxy Authentication Required", QuotaError.network),
        ("codex account authentication required", .notLoggedIn(hint: "登录")),
        ("something else", .commandFailed(exitCode: 1)),
    ])
    func 错误分类(message: String, expected: QuotaError) {
        #expect(QuotaError.classify(message, exitCode: 1, loginHint: "登录") == expected)
    }

    @Test func 未安装() async {
        let environment = CommandEnvironment(home: URL(filePath: "/不存在"), base: [:]) { [:] }
        await environment.setOverride(URL(filePath: "/不存在/claude"), for: "claude")
        await #expect(throws: QuotaError.executableNotFound("claude")) {
            try await ClaudeQuotaSource(environment: environment).fetch()
        }
    }
}
