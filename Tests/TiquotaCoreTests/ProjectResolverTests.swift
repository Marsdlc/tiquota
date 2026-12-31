import Foundation
import Testing
@testable import TiquotaCore

@Suite struct ProjectResolverTests {
    private func resolver(_ paths: [String], _ files: [String: String] = [:]) -> ProjectResolver {
        ProjectResolver(paths: paths) { files[$0] }
    }

    @Test func 已删除的工作树按项目名归并() {
        let trees = ["/h/.t3/worktrees/app/t3-1", "/h/.t3/worktrees/app/t3-2/Sources", "/h/.t3/worktrees/app/t3-3/backend"]
        let resolver = resolver(["/h/work/app", "/h/work/app/backend"] + trees)
        // 项目里有同名子目录的记录时归到子目录，否则归到项目
        #expect(trees.map { resolver.identity(of: $0).id } == ["/h/work/app", "/h/work/app", "/h/work/app/backend"])
        #expect(trees.allSatisfy(resolver.isWorktree) && !resolver.isWorktree("/h/work/app") && !resolver.isWorktree(nil))
        #expect(resolver.identity(of: "/h/work/app") == ProjectIdentity(id: "/h/work/app", name: "app"))
    }

    @Test func 重名时不猜() {
        let resolver = resolver(["/a/app", "/b/app", "/h/.t3/worktrees/app/1", "/h/.t3/worktrees/app/2", "/h/.t3/worktrees/new/1"])
        // 同一个项目名的工作树仍合并在一起
        #expect(resolver.identity(of: "/h/.t3/worktrees/app/1") == ProjectIdentity(id: "/h/.t3/worktrees/app", name: "app"))
        #expect(resolver.identity(of: "/h/.t3/worktrees/app/2").id == "/h/.t3/worktrees/app")
        #expect(resolver.identity(of: "/h/.t3/worktrees/new/1").name == "new")
    }

    @Test func 工作树还在时以仓库记录为准() {
        let files = [
            "/h/.t3/worktrees/app/1/.git": "gitdir: /b/app/.git/worktrees/1\n",
            "/h/.paseo/worktrees/x1/task/.git": "gitdir: /b/other/.git/worktrees/task",
            "/h/.t3/worktrees/app/bad/.git": "不是工作树",
            "/h/.t3/worktrees/app/3/.git": "gitdir: ../../../../../b/app/.git/worktrees/3",
        ]
        let paths = files.keys.map { String($0.dropLast(5)) } + ["/a/app", "/h/.paseo/worktrees/x2/task"]
        let resolver = resolver(paths, files)
        #expect(resolver.identity(of: "/h/.t3/worktrees/app/1").id == "/b/app")
        #expect(resolver.identity(of: "/h/.paseo/worktrees/x1/task").id == "/b/other")
        #expect(resolver.identity(of: "/h/.t3/worktrees/app/bad").id == "/a/app")
        #expect(resolver.identity(of: "/h/.t3/worktrees/app/3").id == "/b/app")
        // 其他工具的目录名是编号，找不到就保持原样
        #expect(resolver.identity(of: "/h/.paseo/worktrees/x2/task").id == "/h/.paseo/worktrees/x2/task")
    }

    @Test func 只处理隐藏目录里的工作树() {
        var read: [String] = []
        let resolver = ProjectResolver(
            paths: ["/docs/worktrees/app/examples", "/h/.t3/worktrees/app/1"],
            known: ["/src/app", "/h/.t3/worktrees/app/2", "/Volumes/x/.t3/worktrees/app/3"]
        ) { read.append($0); return nil }
        // 碰巧叫 worktrees 的普通目录不动
        #expect(resolver.identity(of: "/docs/worktrees/app/examples").id == "/docs/worktrees/app/examples")
        #expect(resolver.identity(of: "/h/.t3/worktrees/app/1").id == "/src/app")
        // 只读取当前需要的目录，不碰历史记录里的其他路径
        #expect(Set(read) == ["/h/.t3/worktrees/app/.git", "/h/.t3/worktrees/app/1/.git"])
    }

    @Test func 只读普通的小文件() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appending(path: "directory"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("gitdir: x".utf8).write(to: base.appending(path: "ok"))
        try Data(count: 5000).write(to: base.appending(path: "large"))
        #expect(mkfifo(base.appending(path: "pipe").path, 0o600) == 0)
        #expect(["ok", "large", "directory", "pipe", "missing"].map { ProjectResolver.readFile(base.appending(path: $0).path) }
            == ["gitdir: x", nil, nil, nil, nil])
    }

    @Test func 其他目录() {
        let resolver = resolver(["/w/app/.claude/worktrees/x", "/h/.t3/scratch/2026-1", "/h/.t3/scratch/2026-2"])
        #expect(resolver.identity(of: "/w/app/.claude/worktrees/x").id == "/w/app")
        #expect(resolver.identity(of: "/h/.t3/scratch/2026-1") == resolver.identity(of: "/h/.t3/scratch/2026-2"))
        #expect(resolver.identity(of: "/h/.t3/scratch/2026-1").name == "T3 临时目录")
        #expect(resolver.identity(of: nil) == .unknown && resolver.identity(of: "") == .unknown)
        #expect(resolver.identity(of: "/没见过").name == "没见过")
    }
}
