import Foundation
import Testing
import TiquotaCore
@testable import TiquotaProviders

private func withDirectory(_ body: (URL) async throws -> Void) async throws {
    let base = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try await body(base)
}

private func append(_ text: String, to file: URL) throws {
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

@Suite struct TitleTests {
    @Test func Claude标题的优先级和增量读取() async throws {
        try await withDirectory { directory in
            let log = directory.appending(path: "s1.jsonl")
            try Data("{\"type\":\"user\"}\n".utf8).write(to: log)
            let source = ClaudeTitleSource()
            #expect(await source.title(of: "s1", log: log) == nil)
            try append("{\"type\":\"ai-title\",\"aiTitle\":\"自动\",\"sessionId\":\"s1\"}\n", to: log)
            #expect(await source.title(of: "s1", log: log) == "自动")
            try append("{\"type\":\"custom-title\",\"customTitle\":\"指定\",\"sessionId\":\"s1\"}\n", to: log)
            #expect(await source.title(of: "s1", log: log) == "指定")
            // 写了一半的行留到下次
            try append("{\"type\":\"agent-name\",\"agentName\":\"名", to: log)
            #expect(await source.title(of: "s1", log: log) == "指定")
            try append("称\"}\n{\"type\":\"ai-title\",\"aiTitle\":\"更新\"}\n", to: log)
            #expect(await source.title(of: "s1", log: log) == "名称")
            try append("{\"type\":\"user\",\"text\":\"agent-name\",\"x\":\"agent-name\",\"agentName\":\"假\"}\n", to: log)
            #expect(await source.title(of: "s1", log: log) == "名称")
            // 类型不在行首也要能识别
            try append("{\"agentName\":\"名称2\",\"sessionId\":\"\(String(repeating: "y", count: 80))\",\"type\":\"agent-name\"}\n", to: log)
            #expect(await source.title(of: "s1", log: log) == "名称2")
            try append("{\"type\":\"agent-name\",\"agentName\":\"名称\"}\n", to: log)
            // 对话内容里提到这些字样时不算
            try append("{\"type\":\"user\",\"text\":\"\(String(repeating: "x", count: 80))\\\"agent-name\\\"\",\"agentName\":\"假\"}\n", to: log)
            #expect(await source.title(of: "s1", log: log) == "名称")
            // 子任务使用主会话的标题
            let subtask = directory.appending(path: "s1/subagents/agent-1.jsonl")
            #expect(await source.title(of: "s1", log: subtask) == "名称")
            // 文件被重写后从头读
            try Data("{\"type\":\"ai-title\",\"aiTitle\":\"新\"}\n".utf8).write(to: log)
            #expect(await source.title(of: "s1", log: log) == "新")
            // 原地重写成同样长度，以及更长的内容
            for text in ["旧", "这次写入的内容比之前更长"] {
                let handle = try FileHandle(forWritingTo: log)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data("{\"type\":\"ai-title\",\"aiTitle\":\"\(text)\"}\n".utf8))
                try handle.close()
                #expect(await source.title(of: "s1", log: log) == text)
            }
            try FileManager.default.removeItem(at: log)
            #expect(await source.title(of: "s1", log: log) == nil)
            #expect(await source.title(of: "s1", log: nil) == nil)
        }
    }

    @Test func Codex标题以最后一次改名为准() async throws {
        try await withDirectory { directory in
            let source = CodexTitleSource(home: directory)
            #expect(await source.title(of: "a", log: nil) == nil)
            let index = directory.appending(path: "session_index.jsonl")
            try Data("{\"id\":\"a\",\"thread_name\":\"旧\"}\n{\"id\":\"b\",\"thread_name\":\" \"}\n坏行\n".utf8).write(to: index)
            #expect(await source.title(of: "a", log: nil) == "旧")
            #expect(await source.title(of: "b", log: nil) == nil)
            try append("{\"id\":\"a\",\"thread_name\":\"新\"}\n", to: index)
            #expect(await source.title(of: "a", log: nil) == "新")
            // 文件超过 1 KB 后，前面的内容被改成同样长度的新内容
            func content(_ title: String) -> Data {
                Data(("{\"id\":\"a\",\"thread_name\":\"\(title)\"}\n"
                    + (0..<100).map { "{\"id\":\"x\($0)\",\"thread_name\":\"其他会话\"}\n" }.joined()).utf8)
            }
            for title in ["甲", "乙"] {
                let handle = try FileHandle(forWritingTo: index)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: content(title))
                try handle.close()
                #expect(await source.title(of: "a", log: nil) == title)
            }
            // 索引被删除后不再使用旧标题
            try FileManager.default.removeItem(at: index)
            #expect(await source.title(of: "a", log: nil) == nil)
        }
    }
}
