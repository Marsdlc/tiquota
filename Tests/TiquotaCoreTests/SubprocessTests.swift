import Foundation
import Testing
@testable import TiquotaCore

@Suite(.timeLimit(.minutes(1))) struct SubprocessTests {
    private func shell(_ script: String, timeout: TimeInterval = 10, limit: Int = 1_048_576) -> SubprocessRequest {
        SubprocessRequest(
            executable: URL(filePath: "/bin/sh"), arguments: ["-c", script],
            environment: ["PATH": "/usr/bin:/bin", "SAMPLE": "值"],
            workingDirectory: URL(filePath: "/private/tmp"), timeout: timeout, outputLimit: limit
        )
    }

    private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    @Test func 收集输出退出码环境和工作目录() async throws {
        let result = try await Subprocess.run(shell("echo \"$SAMPLE\"; pwd; echo 错误 >&2; exit 3"))
        #expect(result.exitCode == 3)
        #expect(String(decoding: result.stdout, as: UTF8.self) == "值\n/private/tmp\n")
        #expect(String(decoding: result.stderr, as: UTF8.self) == "错误\n")
    }

    @Test func 标准输入为空且没有控制终端() async throws {
        let result = try await Subprocess.run(shell("cat; (: </dev/tty) 2>/dev/null && echo 有终端 || echo 无终端"))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "无终端\n")
    }

    @Test func 大量输出不会阻塞或丢失() async throws {
        let result = try await Subprocess.run(shell("head -c 600000 /dev/zero; head -c 600000 /dev/zero >&2"))
        #expect(result.stdout.count == 600_000)
        #expect(result.stderr.count == 600_000)
    }

    @Test func 超时后结束整个进程组() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        // 孙进程忽略 SIGTERM，只有结束整个进程组才能清理掉
        let script = "(trap '' TERM; sleep 60) & echo $! > '\(file.path)'; wait"
        let start = ContinuousClock.now
        await #expect(throws: SubprocessError.timedOut) { try await Subprocess.run(shell(script, timeout: 0.5)) }
        #expect(ContinuousClock.now - start < .seconds(3))
        let text = try String(contentsOf: file, encoding: .utf8)
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!isAlive(pid))
    }

    @Test func 孙进程占用管道时不会一直等待() async throws {
        let start = ContinuousClock.now
        let result = try await Subprocess.run(shell("sleep 30 & echo 完成"))
        #expect(String(decoding: result.stdout, as: UTF8.self) == "完成\n")
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func 取消任务() async throws {
        let task = Task { try await Subprocess.run(shell("sleep 30")) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: SubprocessError.cancelled) { try await task.value }
    }

    @Test func 输出超过上限() async {
        await #expect(throws: SubprocessError.outputTooLarge) {
            try await Subprocess.run(shell("yes", limit: 100_000))
        }
    }

    @Test func 可执行文件不存在() async {
        var request = shell("")
        request.executable = URL(filePath: "/不存在")
        await #expect(throws: SubprocessError.launchFailed(errno: ENOENT)) { try await Subprocess.run(request) }
    }

    @Test func 按行对话() async throws {
        // 对方不会自己退出，完成对话后应主动结束
        let result = try await Subprocess.converse(
            shell("read a; echo \"收到 $a\"; read b; echo \"收到 $b\"; sleep 30"), opening: Data("一\n".utf8)
        ) { line in
            switch String(decoding: line, as: UTF8.self) {
            case "收到 一": .send(Data("二\n".utf8))
            case "收到 二": .finish
            default: .none
            }
        }
        #expect(String(decoding: result.stdout, as: UTF8.self) == "收到 一\n收到 二\n")
    }

    @Test func 对话完成后到达总超时仍返回结果() async throws {
        let result = try await Subprocess.converse(
            shell("echo 结果; sleep 30", timeout: 0.5), opening: Data()
        ) { _ in .finish }
        #expect(String(decoding: result.stdout, as: UTF8.self) == "结果\n")
    }

    @Test func 对话完成后的多余输出不影响结果() async throws {
        let result = try await Subprocess.converse(
            shell("echo 结果; sleep 0.2; yes", limit: 100_000), opening: Data()
        ) { _ in .finish }
        #expect(result.stdout.starts(with: Data("结果\n".utf8)))
    }

    @Test func 结果与大量多余输出同时到达() async throws {
        let result = try await Subprocess.converse(
            // 先写入文件再一次性输出，保证两部分在同一次读取里到达
            shell("f=$(mktemp); (echo 结果; head -c 60000 /dev/zero) > $f; cat $f; rm $f; sleep 30", limit: 1000),
            opening: Data()
        ) { _ in .finish }
        #expect(result.stdout.starts(with: Data("结果\n".utf8)))
    }

    @Test func 对方提前退出时写入不会导致崩溃() async throws {
        let result = try await Subprocess.converse(
            shell("exit 5"), opening: Data(repeating: 65, count: 500_000)
        ) { _ in .none }
        #expect(result.exitCode == 5)
    }
}

@Suite struct CommandEnvironmentTests {
    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private func makeExecutable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    @Test func 查找顺序() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let name = "tiquota-sample"
        let inShellPath = home.appending(path: "custom/\(name)")
        let inLocalBin = home.appending(path: ".local/bin/\(name)")
        let manual = home.appending(path: "manual/\(name)")
        let environment = CommandEnvironment(home: home, base: [:]) { ["PATH": home.path + "/custom"] }

        #expect(await environment.locate(name) == nil)
        try makeExecutable(inShellPath)
        #expect(await environment.locate(name)?.path == inShellPath.path)
        try makeExecutable(inLocalBin)
        #expect(await environment.locate(name)?.path == inLocalBin.path)

        // 手动指定的路径无效时不使用其他版本
        await environment.setOverride(manual, for: name)
        #expect(await environment.locate(name) == nil)
        try makeExecutable(manual)
        #expect(await environment.locate(name)?.path == manual.path)
    }

    @Test func 只传递允许的变量() async {
        let environment = CommandEnvironment(
            home: URL(filePath: "/home"), base: ["HTTPS_PROXY": "当前", "MY_SECRET": "x"]
        ) { ["CODEX_HOME": "/codex", "PATH": "/a:/b"] }
        let variables = await environment.variables(for: URL(filePath: "/tools/claude"))
        #expect(variables["CODEX_HOME"] == "/codex")
        #expect(variables["MY_SECRET"] == nil)
        #expect(variables["HOME"] == "/home")
        #expect(variables["PATH"]?.hasPrefix("/tools:/a:/b:") == true)
    }

    @Test func 代理变量整组取自同一来源() async {
        let shell = ["https_proxy": "shell", "HTTPS_PROXY": "shell", "no_proxy": "shell"]
        func proxies(base: [String: String]) async -> [String: String] {
            await CommandEnvironment(home: URL(filePath: "/home"), base: base) { shell }
                .variables(for: URL(filePath: "/tools/claude"))
                .filter { CommandEnvironment.proxyKeys.contains($0.key) }
        }
        #expect(await proxies(base: ["HTTPS_PROXY": "当前"]) == ["HTTPS_PROXY": "当前"])
        // 空值等于没有设置，不能覆盖 shell 里的有效值
        #expect(await proxies(base: ["HTTPS_PROXY": ""]) == shell)
        // 从 Finder 启动时没有代理变量，使用 shell 里的
        #expect(await proxies(base: [:]) == shell)
    }

    @Test func 解析shell输出时忽略启动文字() {
        let text = "欢迎\n__TIQUOTA_ENV__\0PATH=/a:/b\0MY_SECRET=x\0NO_PROXY=a=b\0__TIQUOTA_ENV__\0再见"
        #expect(CommandEnvironment.parseShellOutput(Data(text.utf8)) == ["PATH": "/a:/b", "NO_PROXY": "a=b"])
        #expect(CommandEnvironment.parseShellOutput(Data("启动失败".utf8)).isEmpty)
    }

    @Test func 能读取真实登录shell() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("echo 欢迎\nexport HTTPS_PROXY=http://127.0.0.1:1\n".utf8).write(to: home.appending(path: ".zshrc"))
        let result = await CommandEnvironment.readLoginShell(
            base: ["HOME": home.path, "SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin"], home: home)
        #expect(result["HTTPS_PROXY"] == "http://127.0.0.1:1")
    }
}
