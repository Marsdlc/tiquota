import Foundation

/// 归并后的项目。
public struct ProjectIdentity: Sendable, Hashable, Identifiable {
    /// 项目目录；没有记录目录时为空
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    public static let unknown = ProjectIdentity(id: "", name: "未知项目")
}

/// 把 git 工作树归到原来的项目。
///
/// 编程工具会为每个任务建立临时工作树，用完就删，直接按目录统计会把一个项目拆成几十个。
public struct ProjectResolver: Sendable {
    private let identities: [String: ProjectIdentity]

    /// - Parameters:
    ///   - paths: 需要归并的目录。只读取其中工作树的 `.git` 文件
    ///   - known: 全部出现过的项目目录，用来按名称查找
    ///   - readGitFile: 读取工作树里的 `.git` 文件，不存在时返回 nil
    public init(
        paths targets: some Sequence<String>, known history: some Sequence<String> = [String](),
        readGitFile: (String) -> String? = Self.readFile
    ) {
        let targets = Set(targets), paths = targets.union(history)
        // 目录名对应的项目。重名时无法确定是哪一个，不猜
        let known = Dictionary(grouping: paths.filter { !$0.contains(Self.marker) && !Self.isTemporary($0) }) {
            URL(filePath: $0).lastPathComponent
        }
        var identities: [String: ProjectIdentity] = [:]
        for path in targets {
            identities[path] = Self.resolve(path, known: known, paths: paths, readGitFile: readGitFile)
        }
        self.identities = identities
    }

    public func identity(of path: String?) -> ProjectIdentity {
        guard let path, !path.isEmpty else { return .unknown }
        return identities[path] ?? Self.plain(path)
    }

    /// 是否为归并过来的工作树。
    public func isWorktree(_ path: String?) -> Bool {
        path.map { $0.contains(Self.marker) && identity(of: $0).id != $0 } ?? false
    }

    private static let marker = "/worktrees/"

    private static func resolve(
        _ path: String, known: [String: [String]], paths: Set<String>, readGitFile: (String) -> String?
    ) -> ProjectIdentity {
        if let range = path.range(of: "/.t3/scratch/") {
            return ProjectIdentity(id: String(path[..<range.upperBound].dropLast()), name: "T3 临时目录")
        }
        guard let range = path.range(of: marker) else { return plain(path) }
        // Claude Code 的工作树就在项目目录里：`<项目>/.claude/worktrees/<名称>`
        let prefix = String(path[..<range.lowerBound])
        if prefix.hasSuffix("/.claude") { return plain(String(prefix.dropLast(8))) }
        // 工具都把工作树放在隐藏目录里，例如 `~/.t3/worktrees`。其他叫 `worktrees` 的只是普通目录
        guard prefix.split(separator: "/").last?.hasPrefix(".") == true else { return plain(path) }

        // 其余形如 `<目录>/worktrees/<项目名或编号>/<名称>/<子目录>`
        let parts = path[range.upperBound...].split(separator: "/").map(String.init)
        let root = String(path[..<range.upperBound])
        func original(_ base: String, depth: Int) -> ProjectIdentity {
            // 在工作树的子目录里工作，而项目里也有这个子目录的记录时，归到子目录
            let nested = ([base] + parts.dropFirst(depth)).joined(separator: "/")
            return plain(paths.contains(nested) ? nested : base)
        }
        // 工作树还在时，`.git` 文件里写着原来的仓库
        for depth in 1...2 where parts.count >= depth {
            let directory = root + parts.prefix(depth).joined(separator: "/")
            if let base = readGitFile(directory + "/.git").flatMap({ repository($0, in: directory) }) { return original(base, depth: depth) }
        }
        guard parts.count >= 2 else { return plain(path) }
        // 工作树已经删除，按项目名找
        if let matches = known[parts[0]], matches.count == 1 { return original(matches[0], depth: 2) }
        return path.contains("/.t3/worktrees/") ? plain(root + parts[0]) : plain(path)
    }

    /// `gitdir: /项目/.git/worktrees/名称` → `/项目`
    /// 也可能是相对路径，以工作树的目录为基准。
    private static func repository(_ content: String, in directory: String) -> String? {
        guard let line = content.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir: "),
              let range = line.range(of: "/.git/worktrees/") else { return nil }
        let base = String(line[line.index(line.startIndex, offsetBy: 8)..<range.lowerBound])
        return base.hasPrefix("/") ? base : NSString(string: directory + "/" + base).standardizingPath
    }

    private static func isTemporary(_ path: String) -> Bool { path.contains("/.t3/scratch/") }

    private static func plain(_ path: String) -> ProjectIdentity {
        ProjectIdentity(id: path, name: URL(filePath: path).lastPathComponent)
    }

    public static func readFile(_ path: String) -> String? {
        // 只读普通的小文件，避免卡在管道、设备或异常的大文件上
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4096 else { return nil }
        return try? String(contentsOf: URL(filePath: path), encoding: .utf8)
    }
}
