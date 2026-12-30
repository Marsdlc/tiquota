import Foundation
import TiquotaCore

/// 已经定位好的 CLI，以及运行它需要的环境。三家共用。
struct CLISession: Sendable {
    let executable: URL
    let environment: [String: String]
    let workingDirectory: URL

    static func open(_ command: String, in environment: CommandEnvironment) async throws(QuotaError) -> CLISession {
        guard let executable = await environment.locate(command) else { throw .executableNotFound(command) }
        return CLISession(
            executable: executable,
            environment: await environment.variables(for: executable),
            workingDirectory: try emptyDirectory()
        )
    }

    func request(
        _ arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeout: TimeInterval
    ) -> SubprocessRequest {
        SubprocessRequest(
            executable: executable,
            arguments: arguments,
            environment: environment.merging(extraEnvironment) { _, extra in extra },
            workingDirectory: workingDirectory,
            timeout: timeout
        )
    }

    /// 附上 CLI 版本号，方便判断是不是升级导致的格式变化。
    func unrecognizedFormat() async -> QuotaError {
        let result = try? await Subprocess.run(request(["--version"], timeout: 5))
        let text = String(decoding: result?.stdout ?? Data(), as: UTF8.self)
        let version = text.firstMatch(of: /\d+\.\d+\.\d+/).map { String($0.output) }
        return .unrecognizedFormat(cliVersion: version)
    }

    /// 在空目录里运行，避免把用户项目的配置带进来。
    private static func emptyDirectory() throws(QuotaError) -> URL {
        let directory = URL.cachesDirectory.appending(path: "Tiquota/cli-workdir", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .commandFailed(exitCode: nil)
        }
        return directory
    }
}

extension QuotaError {
    init(_ error: SubprocessError) {
        switch error {
        case .launchFailed: self = .commandFailed(exitCode: nil)
        case .timedOut: self = .timedOut
        case .outputTooLarge: self = .unrecognizedFormat(cliVersion: nil)
        case .cancelled: self = .cancelled
        }
    }

    /// 从 CLI 的错误文字判断原因。只返回固定的分类，原文不会外传。
    ///
    /// 关键词参考了 CodexBar（MIT）的 ClaudeStatusProbe 和 AntigravityCLIPrintFailure。
    static func classify(_ message: String, exitCode: Int32?, loginHint: String) -> QuotaError {
        let text = message.lowercased()
        // 代理自身的认证失败也含有 “authentication required”，要先判断，否则会误报为未登录
        let proxy = ["proxyconnect", "proxy authentication", "proxy error"]
        if proxy.contains(where: text.contains) { return .network }
        let login = [
            "authentication required", "authentication_error", "not logged in", "not logged into", "not authenticated",
            "select login method", "please log in", "please sign in", "run /login", "invalid_grant", "invalid api key",
            "token has expired", "token_expired", "expired or revoked", "unauthorized", "api error: 401",
        ]
        if login.contains(where: text.contains) { return .notLoggedIn(hint: loginHint) }
        let network = [
            "dial tcp", "no such host", "connection refused", "connection reset", "timed out",
            "i/o timeout", "deadline exceeded", "network is unreachable", "error sending request", "dns error",
            "enotfound", "econnrefused", "econnreset", "fetch failed", "tls handshake",
        ]
        if network.contains(where: text.contains) { return .network }
        return .commandFailed(exitCode: exitCode)
    }
}
