import Foundation

/// 查找 CLI，并准备子进程的环境变量。
///
/// 从 Finder 启动的应用拿不到终端里的 `PATH` 和代理设置，所以会通过登录 shell 读取一次并缓存。
public actor CommandEnvironment {
    public static let shared = CommandEnvironment()

    /// 只传递这些变量。不整体继承，避免把无关的密钥带给子进程，也让终端和 Finder 启动时行为一致。
    static let allowedKeys = proxyKeys.union([
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
        "CLAUDE_CONFIG_DIR", "CODEX_HOME",
    ])

    static let proxyKeys: Set<String> = [
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "no_proxy",
    ]

    private let home: URL
    private let base: [String: String]
    private let loadShell: @Sendable () async -> [String: String]
    private var overrides: [String: URL] = [:]
    private var shellTask: Task<[String: String], Never>?

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.init(home: home, base: base, loadShell: { await Self.readLoginShell(base: base, home: home) })
    }

    init(home: URL, base: [String: String], loadShell: @escaping @Sendable () async -> [String: String]) {
        self.home = home
        // 空值等于没有设置，提前去掉，避免覆盖 shell 里的有效值
        self.base = base.filter { !$0.value.isEmpty }
        self.loadShell = loadShell
    }

    /// 用户手动指定的路径，优先级最高。传 nil 恢复自动查找。
    public func setOverride(_ url: URL?, for command: String) {
        overrides[command] = url
    }

    /// 查找可执行文件。手动指定的路径无效时返回 nil，不悄悄换成别的版本。
    public func locate(_ command: String) async -> URL? {
        if let override = overrides[command] {
            return Self.isExecutable(override) ? override : nil
        }
        for directory in fixedDirectories {
            let candidate = directory.appending(path: command)
            if Self.isExecutable(candidate) { return candidate }
        }
        for path in await shellEnvironment()["PATH", default: ""].split(separator: ":") where path.hasPrefix("/") {
            let candidate = URL(filePath: String(path)).appending(path: command)
            if Self.isExecutable(candidate) { return candidate }
        }
        return nil
    }

    /// 子进程使用的环境变量。`executable` 所在目录会放在 `PATH` 最前面。
    public func variables(for executable: URL) async -> [String: String] {
        let shell = await shellEnvironment()
        // 当前进程的值优先，例如在终端里临时设置的变量
        var result = shell.merging(base) { _, current in current }
            .filter { Self.allowedKeys.contains($0.key) && !Self.proxyKeys.contains($0.key) && !$0.value.isEmpty }
            .merging(await proxies()) { _, proxy in proxy }

        var paths = [executable.deletingLastPathComponent().path]
        for source in [shell["PATH"], base["PATH"]] {
            paths += (source ?? "").split(separator: ":").map(String.init)
        }
        paths += fixedDirectories.map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        result["PATH"] = paths.filter { seen.insert($0).inserted }.joined(separator: ":")
        result["HOME"] = result["HOME"] ?? home.path
        result["LANG"] = result["LANG"] ?? "en_US.UTF-8"
        return result
    }

    /// 读取一个白名单内的变量，当前进程优先，其次是登录 shell。
    public func value(_ key: String) async -> String? {
        guard Self.allowedKeys.contains(key) else { return nil }
        if let current = base[key] { return current }
        return await shellEnvironment()[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 代理变量。大小写都有效，必须整组取自同一来源，否则会出现两套代理混用。
    /// 当前进程有设置时优先使用，例如在终端里临时设置的代理。
    public func proxies() async -> [String: String] {
        let current = base.filter { Self.proxyKeys.contains($0.key) }
        if !current.isEmpty { return current }
        return await shellEnvironment().filter { Self.proxyKeys.contains($0.key) && !$0.value.isEmpty }
    }

    private var fixedDirectories: [URL] {
        [home.appending(path: ".local/bin"), URL(filePath: "/opt/homebrew/bin"), URL(filePath: "/usr/local/bin")]
    }

    private func shellEnvironment() async -> [String: String] {
        if let shellTask { return await shellTask.value }
        let task = Task { [loadShell] in await loadShell() }
        shellTask = task
        return await task.value
    }

    private static func isExecutable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }

    // MARK: - 登录 shell

    private static let marker = "__TIQUOTA_ENV__"

    /// 通过登录 shell 读取环境变量。失败时返回空字典，由固定目录兜底。
    static func readLoginShell(base: [String: String], home: URL) async -> [String: String] {
        let shell = URL(filePath: base["SHELL"] ?? "/bin/zsh")
        guard ["zsh", "bash"].contains(shell.lastPathComponent) else { return [:] }
        // -i 是必须的：很多人把 PATH 和代理写在 .zshrc 里
        let request = SubprocessRequest(
            executable: shell,
            arguments: ["-l", "-i", "-c", "printf '\(marker)\\0'; /usr/bin/env -0; printf '\(marker)\\0'"],
            environment: base,
            workingDirectory: home,
            timeout: 5
        )
        guard let result = try? await Subprocess.run(request) else { return [:] }
        return parseShellOutput(result.stdout)
    }

    /// 只取两个标记之间的内容，忽略 shell 启动时打印的其他文字。
    static func parseShellOutput(_ data: Data) -> [String: String] {
        let text = String(decoding: data, as: UTF8.self)
        let sections = text.components(separatedBy: marker + "\0")
        guard sections.count >= 3 else { return [:] }
        var result: [String: String] = [:]
        for entry in sections[1].split(separator: "\0") {
            guard let separator = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<separator])
            if allowedKeys.contains(key) { result[key] = String(entry[entry.index(after: separator)...]) }
        }
        return result
    }
}
