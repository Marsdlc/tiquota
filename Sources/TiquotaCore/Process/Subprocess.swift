import Darwin
import Foundation

public struct SubprocessRequest: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: URL
    public var timeout: TimeInterval
    /// 标准输出和标准错误各自的上限（字节）
    public var outputLimit: Int

    public init(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        timeout: TimeInterval,
        outputLimit: Int = 1_048_576
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.outputLimit = outputLimit
    }
}

public struct SubprocessResult: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
}

public enum SubprocessError: Error, Sendable, Equatable {
    case launchFailed(errno: Int32)
    case timedOut
    case outputTooLarge
    case cancelled
}

/// 对话模式下，收到一行输出后的动作。
public enum LineAction: Sendable {
    case none
    /// 向标准输入写入数据
    case send(Data)
    /// 对话完成，关闭标准输入并等待进程退出
    case finish
}

/// 运行子进程。
///
/// 没有使用 Foundation 的 `Process`，因为它不能新建会话。这里每个子进程都在独立会话中运行：
/// - 超时后能结束整个进程组，不留下孤儿进程；
/// - 子进程没有控制终端，无法打开 `/dev/tty` 弹出登录提示。
public enum Subprocess {
    /// 运行并收集输出，标准输入为空。
    public static func run(_ request: SubprocessRequest) async throws(SubprocessError) -> SubprocessResult {
        try await execute(request, dialogue: nil)
    }

    /// 按行对话。`onLine` 会在后台线程上按顺序调用。
    public static func converse(
        _ request: SubprocessRequest,
        opening: Data,
        onLine: @escaping @Sendable (Data) -> LineAction
    ) async throws(SubprocessError) -> SubprocessResult {
        try await execute(request, dialogue: Dialogue(opening: opening, onLine: onLine))
    }

    struct Dialogue: Sendable {
        let opening: Data
        let onLine: @Sendable (Data) -> LineAction
    }

    private static func execute(
        _ request: SubprocessRequest,
        dialogue: Dialogue?
    ) async throws(SubprocessError) -> SubprocessResult {
        let cancellation = CancellationFlag()
        let result: Result<SubprocessResult, SubprocessError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // 读写循环会阻塞，用独立线程运行，避免占用 Swift 并发的线程池
                let thread = Thread {
                    do throws(SubprocessError) {
                        let loop = try SubprocessLoop(request, dialogue: dialogue, cancellation: cancellation)
                        continuation.resume(returning: .success(try loop.run()))
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
                thread.name = "tiquota.subprocess"
                thread.start()
            }
        } onCancel: {
            cancellation.cancel()
        }
        return try result.get()
    }
}

final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// 单个子进程的读写循环，只在一个线程上使用。
private final class SubprocessLoop {
    private let request: SubprocessRequest
    private let dialogue: Subprocess.Dialogue?
    private let cancellation: CancellationFlag
    private let deadline: ContinuousClock.Instant

    private var pid: pid_t = 0
    private var stdinFD: Int32 = -1
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1

    private var stdout = Data()
    private var stderr = Data()
    private var pendingInput = Data()
    /// 已经交给 `onLine` 的字节数
    private var consumed = 0
    private var finished = false

    init(
        _ request: SubprocessRequest,
        dialogue: Subprocess.Dialogue?,
        cancellation: CancellationFlag
    ) throws(SubprocessError) {
        self.request = request
        self.dialogue = dialogue
        self.cancellation = cancellation
        self.deadline = .now + .seconds(request.timeout)
        if cancellation.isCancelled { throw .cancelled }
        try spawn()
    }

    deinit { closeAll() }

    func run() throws(SubprocessError) -> SubprocessResult {
        if let dialogue { pendingInput = dialogue.opening }
        do throws(SubprocessError) {
            let exitCode = try loop()
            return SubprocessResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
        } catch {
            terminate()
            throw error
        }
    }

    // MARK: - 主循环

    private func loop() throws(SubprocessError) -> Int32 {
        var finishDeadline: ContinuousClock.Instant?
        while true {
            if cancellation.isCancelled { throw .cancelled }
            // 对话完成后结果已经拿到，之后只剩清理，不再受总超时限制
            if !finished, ContinuousClock.now >= deadline { throw .timedOut }

            // 先看进程是否退出，再读管道，保证退出前写入的数据不会漏掉
            let exited = hasExited()
            waitForIO(milliseconds: exited ? 0 : 50)
            flushInput()
            try drain(\.stdoutFD, into: \.stdout)
            try drain(\.stderrFD, into: \.stderr)

            if exited {
                // 孙进程可能仍占着管道，所以不等 EOF
                return reap()
            }
            if finished {
                closeFD(&stdinFD)
                let limit = finishDeadline ?? .now + .seconds(2)
                finishDeadline = limit
                if ContinuousClock.now >= limit {
                    // 对话已经完成，进程不肯退出时直接结束，不影响结果
                    terminate()
                    return 0
                }
            }
        }
    }

    private func waitForIO(milliseconds: Int32) {
        var fds: [pollfd] = []
        if stdoutFD >= 0 { fds.append(pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0)) }
        if stderrFD >= 0 { fds.append(pollfd(fd: stderrFD, events: Int16(POLLIN), revents: 0)) }
        if stdinFD >= 0, !pendingInput.isEmpty {
            fds.append(pollfd(fd: stdinFD, events: Int16(POLLOUT), revents: 0))
        }
        _ = poll(&fds, nfds_t(fds.count), milliseconds)
    }

    private func flushInput() {
        while stdinFD >= 0, !pendingInput.isEmpty {
            let written = pendingInput.withUnsafeBytes { write(stdinFD, $0.baseAddress, $0.count) }
            if written > 0 {
                pendingInput.removeFirst(written)
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                return
            } else {
                // 对方已关闭输入，由退出状态决定结果
                pendingInput.removeAll()
                closeFD(&stdinFD)
            }
        }
    }

    private func drain(
        _ fd: ReferenceWritableKeyPath<SubprocessLoop, Int32>,
        into buffer: ReferenceWritableKeyPath<SubprocessLoop, Data>
    ) throws(SubprocessError) {
        guard self[keyPath: fd] >= 0 else { return }
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(self[keyPath: fd], &chunk, chunk.count)
            if count > 0 {
                // 对话完成后的输出没有用处，读出来丢弃，避免对方因管道写满而无法退出。
                // 每轮只读一次，防止对方不停输出时无法离开这个循环
                if finished { return }
                self[keyPath: buffer].append(contentsOf: chunk[0..<count])
                // 先处理完整的行再检查上限，结果和多余输出可能在同一次读取里到达
                deliverLines()
                if !finished, self[keyPath: buffer].count > request.outputLimit { throw .outputTooLarge }
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                closeFD(&self[keyPath: fd])
                return
            }
        }
    }

    private func deliverLines() {
        guard let dialogue else { return }
        while !finished, let newline = stdout[(stdout.startIndex + consumed)...].firstIndex(of: 0x0A) {
            let line = stdout[(stdout.startIndex + consumed)..<newline]
            consumed = newline - stdout.startIndex + 1
            switch dialogue.onLine(Data(line)) {
            case .none: break
            case .send(let data): pendingInput.append(data)
            case .finish: finished = true
            }
        }
        flushInput()
    }

    // MARK: - 进程控制

    /// 只查看状态而不回收，这样在 `reap` 之前进程号不会被系统复用。
    private func hasExited() -> Bool {
        var info = siginfo_t()
        let status = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        return status == 0 && info.si_pid == pid
    }

    private func reap() -> Int32 {
        // 清理可能残留的孙进程
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }

    private func terminate() {
        kill(-pid, SIGTERM)
        let limit = ContinuousClock.now + .milliseconds(500)
        while !hasExited(), ContinuousClock.now < limit { usleep(10_000) }
        _ = reap()
    }

    private func spawn() throws(SubprocessError) {
        var input: [Int32] = [-1, -1]
        var output: [Int32] = [-1, -1]
        var errors: [Int32] = [-1, -1]
        guard pipe(&output) == 0, pipe(&errors) == 0, dialogue == nil || pipe(&input) == 0 else {
            let code = errno
            for fd in input + output + errors where fd >= 0 { close(fd) }
            throw .launchFailed(errno: code)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if dialogue == nil {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        } else {
            posix_spawn_file_actions_adddup2(&actions, input[0], 0)
        }
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errors[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, request.workingDirectory.path)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT：除上面指定的 0/1/2 外，不让子进程继承任何文件描述符
        var flags = Int32(POSIX_SPAWN_SETSID) | Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        flags |= Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_SETSIGDEF)
        posix_spawnattr_setflags(&attributes, Int16(truncatingIfNeeded: flags))
        var emptySet = sigset_t()
        sigemptyset(&emptySet)
        posix_spawnattr_setsigmask(&attributes, &emptySet)
        var defaultSet = sigset_t()
        sigemptyset(&defaultSet)
        sigaddset(&defaultSet, SIGPIPE)
        sigaddset(&defaultSet, SIGTERM)
        posix_spawnattr_setsigdefault(&attributes, &defaultSet)

        var argv: [UnsafeMutablePointer<CChar>?] =
            ([request.executable.path] + request.arguments).map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] =
            request.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for pointer in argv + envp { free(pointer) } }

        let code = posix_spawn(&pid, request.executable.path, &actions, &attributes, &argv, &envp)
        for fd in [input[0], output[1], errors[1]] where fd >= 0 { close(fd) }
        stdinFD = input[1]
        stdoutFD = output[0]
        stderrFD = errors[0]
        guard code == 0 else {
            closeAll()
            throw .launchFailed(errno: code)
        }
        for fd in [stdinFD, stdoutFD, stderrFD] where fd >= 0 {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }
        // 子进程提前退出时，写入只返回错误，不让 SIGPIPE 结束整个应用
        if stdinFD >= 0 { _ = fcntl(stdinFD, F_SETNOSIGPIPE, 1) }
    }

    private func closeFD(_ fd: inout Int32) {
        if fd >= 0 { close(fd) }
        fd = -1
    }

    private func closeAll() {
        closeFD(&stdinFD)
        closeFD(&stdoutFD)
        closeFD(&stderrFD)
    }
}
