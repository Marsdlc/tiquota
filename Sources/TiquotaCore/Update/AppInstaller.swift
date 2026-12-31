import Darwin
import Foundation
import Security

/// 用下载的安装包替换正在运行的应用。
///
/// 应用没有经过 Apple 公证，安全性靠代码签名保证：新版本必须满足当前应用的签名要求，
/// 也就是标识相同，并且用同一张证书签名。下载地址被篡改时也无法安装别的程序。
public struct AppInstaller: Sendable {
    /// 正在运行的应用
    let app: URL
    /// 启动时应用所在的文件夹。之后被其他方式替换过的话会变化
    private let identity: FileIdentity?

    /// 应用启动时就要创建，才能发现之后的变化
    public init(app: URL = Bundle.main.bundleURL) {
        self.app = app
        identity = FileIdentity(app)
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            (device, inode) = (info.st_dev, info.st_ino)
        }
    }

    /// 已经解压并通过检查，可以安装的新版本
    public struct Prepared: Sendable {
        /// 与应用在同一个磁盘上的临时目录。替换后存放旧版本
        let staging: URL
        let app: URL
    }

    public func prepare(_ package: Data, version: AppVersion) async throws(UpdateError) -> Prepared {
        // 从 DMG 里直接打开，或者被系统隔离在只读位置时，无法替换
        guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              let staging = try? FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        else { throw .notReplaceable }
        do {
            return Prepared(staging: staging, app: try await unpack(package, version: version, in: staging))
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func unpack(_ package: Data, version: AppVersion, in staging: URL) async throws(UpdateError) -> URL {
        let archive = staging.appending(path: "package.zip")
        let content = staging.appending(path: "content", directoryHint: .isDirectory)
        guard (try? package.write(to: archive)) != nil,
              let result = try? await Subprocess.run(SubprocessRequest(
                executable: URL(filePath: "/usr/bin/ditto"), arguments: ["-x", "-k", archive.path, content.path],
                environment: [:], workingDirectory: staging, timeout: 120)),
              result.exitCode == 0 else { throw .badPackage }
        let new = content.appending(path: "Tiquota.app", directoryHint: .isDirectory)
        guard (try? FileManager.default.attributesOfItem(atPath: new.path))?[.type] as? FileAttributeType == .typeDirectory
        else { throw .badPackage }

        // 先确认签名，之后读取的内容才可信
        guard let requirement = Self.requirement(of: app), Self.isValid(new, requirement) else { throw .differentSignature }
        let data = try? Data(contentsOf: new.appending(path: "Contents/Info.plist"))
        let info = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
        // 防止用以前签过名的旧版本冒充新版本
        guard info?["CFBundleShortVersionString"] as? String == version.description else { throw .unexpectedVersion }
        if let minimum = info?["LSMinimumSystemVersion"] as? String, !Self.isSystem(atLeast: minimum) {
            throw .requiresSystem(minimum)
        }
        return new
    }

    /// 替换应用。两个文件夹在同一步里互换，不会出现只替换了一半的情况。
    public func install(_ prepared: Prepared) throws(UpdateError) {
        // 下载期间可能已经用其他方式装了更新的版本，不能覆盖
        guard let identity, FileIdentity(app) == identity else { throw .alreadyReplaced }
        try swap(prepared)
    }

    /// 取消安装：没有替换时只清理，已经替换时换回旧版本。
    public func discard(_ prepared: Prepared, isInstalled: Bool) {
        if isInstalled { guard (try? swap(prepared)) != nil else { return } }
        try? FileManager.default.removeItem(at: prepared.staging)
    }

    private func swap(_ prepared: Prepared) throws(UpdateError) {
        guard renamex_np(prepared.app.path, app.path, UInt32(RENAME_SWAP)) == 0 else { throw .replaceFailed(errno) }
    }

    /// 启动新版本时带上的参数，后面是确认文件的路径。新版本正常启动后创建这个文件
    public static let markerArgument = "--update-marker"
    /// 新版本没有正常启动、恢复旧版本后，打开旧版本时带上的参数
    public static let failedArgument = "--update-failed"

    /// 启动一个独立的脚本，等应用退出后打开新版本。新版本没有正常启动时恢复旧版本。
    public func relaunchAfterExit(_ prepared: Prepared) throws {
        try relaunch(prepared, after: getpid(), open: "/usr/bin/open", timeout: 30)
    }

    func relaunch(_ prepared: Prepared, after pid: pid_t, open command: String, timeout: Int) throws {
        // 只有确认新版本可用，或者旧版本已经恢复，才能清理临时目录，否则可能一个版本都不剩
        let script = """
            pid=$1 app=$2 old=$3 staging=$4 open=$5 timeout=$6
            while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
            sleep 0.5
            if "$open" "$app" --args \(Self.markerArgument) "$staging/launched"; then
              count=0
              while [ $count -lt $((timeout * 5)) ]; do
                if [ -e "$staging/launched" ]; then rm -rf "$staging"; exit; fi
                sleep 0.2
                count=$((count + 1))
              done
            fi
            mv "$app" "$staging/failed.app" || exit
            if mv "$old" "$app"; then
              "$open" "$app" --args \(Self.failedArgument)
              rm -rf "$staging"
            else
              mv "$staging/failed.app" "$app"
            fi
            """
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [
            "-c", script, "tiquota-update", "\(pid)", app.path, prepared.app.path, prepared.staging.path, command, "\(timeout)",
        ]
        process.currentDirectoryURL = URL(filePath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    // MARK: - 检查

    private static func requirement(of app: URL) -> SecRequirement? {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    private static func isValid(_ app: URL, _ requirement: SecRequirement) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    private static func isSystem(atLeast version: String) -> Bool {
        let parts = version.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2]))
    }
}
