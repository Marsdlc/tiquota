import Foundation
import Testing
@testable import TiquotaCore
@testable import TiquotaProviders

private func time(_ second: Int) -> String { String(format: "2026-12-30T12:00:%02d.500Z", second) }
private func date(_ second: Int) -> Date { LogTimestamp.parse(time(second))! }

private func withLog(_ name: String, _ lines: [String], _ body: (URL) throws -> Void) throws {
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: name)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
    try body(file)
}

/// 每次多写一行并继续解析，返回每一行之后的状态。
private func phases(_ source: any SessionLogSource, _ lines: [String], name: String) throws -> [SessionPhase?] {
    var result: [SessionPhase?] = []
    var cursor: LogCursor?
    try withLog(name, []) { file in
        for count in 1...lines.count {
            try Data(lines.prefix(count).map { $0 + "\n" }.joined().utf8).write(to: file)
            let next = try source.parse(file, from: cursor).cursor
            cursor = next
            result.append(source.activity(of: file, at: next)?.phase)
        }
    }
    return result
}

/// 每次只多给一行，检查分段读取合并后与一次读完相同。
private func parseLineByLine(_ source: any SessionLogSource, _ lines: [String], name: String) throws -> [UsageEvent] {
    var events: [UsageEvent] = []
    var cursor: LogCursor?
    try withLog(name, []) { file throws in
        try Data().write(to: file)
        for line in lines {
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
            try handle.close()
            let batch = try source.parse(file, from: cursor)
            cursor = batch.cursor
            events += batch.events
        }
    }
    return events
}

@Suite struct ClaudeLogTests {
    private let source = ClaudeLogSource(configDirectory: URL(filePath: "/config"))

    private func request(_ id: String, _ second: Int) -> String {
        #"{"type":"api-request","sessionId":"s","id":"\#(id)","timestamp":"\#(time(second))"}"#
    }

    private func assistant(
        _ id: String, _ second: Int, ref: String = "r", output: Int = 50, model: String = "claude-x",
        cwd: String = "/p", extra: String = ""
    ) -> String {
        #"""
        {"parentUuid":"u","cwd":"\#(cwd)","sessionId":"s","message":{"id":"\#(id)","model":"\#(model)","content":[{"type":"text","text":"正文 \"type\":\"user\""}],"usage":{"input_tokens":3,"cache_read_input_tokens":100,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":20},"output_tokens":\#(output),"output_tokens_details":{"thinking_tokens":5}\#(extra)}},"requestId":"q","requestRef":"\#(ref)","type":"assistant","timestamp":"\#(time(second))"}
        """#
    }

    private func user(_ second: Int) -> String {
        #"{"cwd":"/p","type":"user","message":{"content":"你好"},"timestamp":"\#(time(second))"}"#
    }

    @Test func 多行响应只统计一次() throws {
        let lines = [user(0), request("r", 1), assistant("m", 3), assistant("m", 4), assistant("m", 6)]
        try withLog("s.jsonl", lines) { file throws in
            let batch = try source.parse(file, from: nil)
            #expect(batch.events == [UsageEvent(
                provider: .claude, key: "m:q", sessionID: "s", projectPath: "/p", model: "claude-x",
                startedAt: date(1), endedAt: date(6),
                tokens: TokenCounts(input: 3, cacheRead: 100, cacheWrite: 10, cacheWrite1h: 20, output: 50, reasoning: 5))])
            #expect(batch.skippedLines == 0)
        }
    }

    @Test func 分段读取时保留状态() throws {
        let events = try parseLineByLine(
            source, [user(0), request("r", 1), assistant("m", 3), assistant("m", 6)], name: "s.jsonl")
        // 两段各产生一份，由数据库按键合并
        #expect(events.map(\.key) == ["m:q", "m:q"])
        #expect(events.map(\.startedAt) == [date(1), date(1)])
        #expect(events.map(\.projectPath) == ["/p", "/p"])
    }

    @Test func 按请求编号配对开始时间() throws {
        let lines = [request("a", 1), request("b", 5), assistant("m1", 8, ref: "a"), assistant("m2", 9, ref: "b")]
        try withLog("s.jsonl", lines) { file throws in
            #expect(try source.parse(file, from: nil).events.map(\.startedAt) == [date(1), date(5)])
        }
    }

    @Test func 旧日志没有请求记录时使用输入时间() throws {
        try withLog("s.jsonl", [user(2), assistant("m", 4)]) { file throws in
            #expect(try source.parse(file, from: nil).events.map(\.startedAt) == [date(2)])
        }
        try withLog("s.jsonl", [assistant("m", 4)]) { file throws in
            #expect(try source.parse(file, from: nil).events.map(\.startedAt) == [nil])
        }
    }

    @Test func 忽略合成消息并识别价格标记() throws {
        let lines = [
            assistant("m1", 1, model: "<synthetic>"),
            assistant("m2", 2, extra: #","speed":"fast","inference_geo":"us""#),
            assistant("m3", 3, extra: #","speed":"standard","inference_geo":"global""#),
        ]
        try withLog("s.jsonl", lines) { file throws in
            #expect(try source.parse(file, from: nil).events.map(\.priceTags) == [["fast", "us"], []])
        }
    }

    @Test func 切换目录后仍归到开始时的项目() throws {
        try withLog("s.jsonl", [assistant("m1", 1), assistant("m2", 2, cwd: "/p/sub")]) { file throws in
            #expect(try source.parse(file, from: nil).events.map(\.projectPath) == ["/p", "/p"])
        }
    }

    @Test(arguments: ["api-request", "user", "assistant"])
    func 工具参数里的类型字段不影响判断(type: String) throws {
        let line = assistant("m", 3).replacing(
            #"{"type":"text","text":"正文 \"type\":\"user\""}"#, with: #"{"type":"tool_use","input":{"type":"\#(type)","timestamp":"x"}}"#)
        let result = #"{"type" : "user", "toolUseResult":{"type":"assistant"}, "timestamp":"\#(time(2))"}"#
        try withLog("s.jsonl", [result, line]) { file throws in
            let batch = try source.parse(file, from: nil)
            #expect(batch.events.map(\.key) == ["m:q"] && batch.events[0].startedAt == date(2))
            #expect(batch.skippedLines == 0)
        }
    }

    @Test func 无法解析的用量会计数() throws {
        let bad = #"{"type":"assistant","timestamp":123,"message":{"usage":{"output_tokens":5}}}"#
        try withLog("s.jsonl", [bad, "不是 JSON", assistant("m", 1)]) { file throws in
            let batch = try source.parse(file, from: nil)
            #expect(batch.skippedLines == 1 && batch.events.count == 1)
        }
    }

    private func stopped(_ reason: String, _ second: Int, model: String = "claude-x") -> String {
        assistant("m\(second)", second, model: model).replacing(#""content":"#, with: #""stop_reason":"\#(reason)","content":"#)
    }

    @Test func 会话状态() throws {
        // 字段之间的空格不影响识别
        let interrupted = #"{"type":"user","message":{"content":[{"type":"text", "text" : "[Request interrupted by user for tool use]"}]},"timestamp":"\#(time(9))"}"#
        let lines = [
            request("r", 1), stopped("tool_use", 3), user(4), request("r2", 5), stopped("end_turn", 6),
            request("r3", 7), stopped("tool_use", 8), interrupted, request("r4", 10), stopped("stop_sequence", 11, model: "<synthetic>"),
        ]
        try withLog("s.jsonl", lines) { file throws in
            let activity = try #require(source.activity(of: file, at: source.parse(file, from: nil).cursor))
            #expect(activity == SessionActivity(
                provider: .claude, sessionID: "s", projectPath: "/p", model: nil,
                phase: .idle, since: date(11), updatedAt: date(11)))
        }
        #expect(try phases(source, lines, name: "s.jsonl") == [
            .generating, .runningTool, .runningTool, .generating, .idle, .generating, .runningTool, .idle, .generating, .idle,
        ])
    }

    @Test func 工具结果里的中断文字不影响状态() throws {
        let result = #"{"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"text","text":"[Request interrupted by user]"}]}]},"toolUseResult":{"text":"[Request interrupted by user]"},"timestamp":"\#(time(4))"}"#
        #expect(try phases(source, [request("r", 1), stopped("tool_use", 3), result], name: "s.jsonl").last == .runningTool)
    }

    @Test func 识别子任务() throws {
        try withLog("s.jsonl", [request("r", 1)]) { file throws in
            let cursor = try source.parse(file, from: nil).cursor
            #expect(source.activity(of: file, at: cursor)?.isSubtask == false)
            #expect(source.activity(of: URL(filePath: "/p/s/subagents/agent-1.jsonl"), at: cursor)?.isSubtask == true)
        }
    }

    @Test func 发出请求时就能知道模型() throws {
        let line = request("r", 1).replacing(#""id":"#, with: #""params":{"model":"claude-y"},"id":"#)
        try withLog("s.jsonl", [line]) { file throws in
            #expect(try source.activity(of: file, at: source.parse(file, from: nil).cursor)?.model == "claude-y")
        }
    }

    @Test func 旧日志用输入判断生成中() throws {
        try withLog("s.jsonl", [user(1)]) { file throws in
            #expect(try source.activity(of: file, at: source.parse(file, from: nil).cursor)?.phase == .generating)
        }
    }

    @Test func 日志目录() {
        #expect(source.roots.map(\.path) == ["/config/projects"])
        #expect(source.canParse(URL(filePath: "/a/b.jsonl")) && !source.canParse(URL(filePath: "/a/b.json")))
    }
}

@Suite struct CodexLogTests {
    private let source = CodexLogSource(home: URL(filePath: "/codex"))
    private let name = "rollout-2026-12-30T12-00-00-01a2c4aa-299a-7d22-906b-100d09295c4e.jsonl"

    private func line(_ second: Int, _ type: String, _ payload: String) -> String {
        #"{"timestamp":"\#(time(second))","type":"\#(type)","payload":\#(payload)}"#
    }
    private func meta(_ id: String = "s", fork: String? = nil, cwd: String = "/p") -> String {
        let fork = fork.map { #","forked_from_id":"\#($0)""# } ?? ""
        return line(0, "session_meta", #"{"id":"\#(id)","cwd":"\#(cwd)"\#(fork)}"#)
    }
    private func model(_ model: String) -> String { line(0, "turn_context", #"{"model":"\#(model)","cwd":"/p/sub"}"#) }
    private func tier(_ tier: String) -> String {
        line(0, "event_msg", #"{"type":"thread_settings_applied","thread_settings":{"service_tier":\#(tier)}}"#)
    }
    private func usage(_ input: Int, _ cached: Int, _ output: Int) -> String {
        #"{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":1,"total_tokens":\#(input + output)}"#
    }
    private func record(_ id: String, _ second: Int, _ usage: String, model: String? = nil) -> String {
        let model = model.map { #","model":"\#($0)""# } ?? ""
        return line(second, "token_usage_record", #"{"response_id":"\#(id)","usage":\#(usage)\#(model)}"#)
    }
    private func count(_ second: Int, total: String, last: String) -> String {
        line(second, "event_msg", #"{"type":"token_count","info":{"total_token_usage":\#(total),"last_token_usage":\#(last)}}"#)
    }
    private func output(_ second: Int) -> String {
        line(second, "response_item", #"{"type":"function_call_output","output":"内容"}"#)   // 没有编号
    }

    private func parse(_ lines: [String]) throws -> [UsageEvent] {
        var events: [UsageEvent] = []
        try withLog(name, lines) { file throws in
            let batch = try source.parse(file, from: nil)
            #expect(batch.skippedLines == 0)
            events = batch.events
        }
        // 分段读取的结果必须相同
        #expect(try parseLineByLine(source, lines, name: name) == events)
        return events
    }

    @Test func 新格式() throws {
        let events = try parse([
            meta(), model("gpt-x"), line(1, "event_msg", #"{"type":"task_started"}"#),
            record("r1", 3, usage(100, 60, 10)), count(3, total: usage(100, 60, 10), last: usage(100, 60, 10)),
            output(5), output(6),
            record("r2", 9, usage(200, 100, 20), model: "gpt-y"), count(9, total: usage(300, 160, 30), last: usage(200, 100, 20)),
            record("r3", 12, usage(1, 0, 1)),
        ])
        #expect(events.map(\.key) == ["r1", "r2", "r3"])
        #expect(events.map(\.model) == ["gpt-x", "gpt-y", "gpt-x"])
        #expect(events.map(\.startedAt) == [date(1), date(6), nil])
        #expect(events.map(\.projectPath) == ["/p", "/p", "/p"])
        #expect(events[0].tokens == TokenCounts(input: 40, cacheRead: 60, output: 10, reasoning: 1))
    }

    @Test func 旧格式使用累计差值() throws {
        let events = try parse([
            meta(), model("gpt-x"),
            // 继续之前的会话：累计值包含历史，只算最近一次
            count(1, total: usage(1000, 500, 100), last: usage(100, 50, 10)),
            count(2, total: usage(1000, 500, 100), last: usage(100, 50, 10)),   // 重复通知
            count(3, total: usage(1300, 600, 150), last: usage(200, 50, 25)),   // 中间漏了一次
            count(4, total: usage(80, 0, 5), last: usage(80, 0, 5)),            // 计数重置
            line(5, "event_msg", #"{"type":"token_count","info":null}"#),
        ])
        #expect(events.map(\.tokens.output) == [10, 50, 5])
        #expect(events.map(\.tokens.input) == [50, 200, 80])
        #expect(Set(events.map(\.key)).count == 3)
    }

    @Test func 会话中途升级到新格式() throws {
        let events = try parse([
            meta(), model("gpt-x"),
            count(1, total: usage(100, 0, 10), last: usage(100, 0, 10)),
            record("r2", 2, usage(50, 0, 5)), count(2, total: usage(150, 0, 15), last: usage(50, 0, 5)),
        ])
        #expect(events.map(\.tokens.output) == [10, 5])
    }

    @Test func 分叉会话复制的历史使用相同的键() throws {
        let history = count(1, total: usage(100, 0, 10), last: usage(100, 0, 10))
        let parent = try parse([meta("a"), model("m"), history])
        let child = try parse([meta("b", fork: "a", cwd: "/q"), meta("a"), model("m"), history])
        #expect(parent.map(\.key) == child.map(\.key))
        #expect(child.map(\.sessionID) == ["b"] && child.map(\.projectPath) == ["/q"])
    }

    @Test func 多级分叉复制的历史使用相同的键() throws {
        let history = count(1, total: usage(100, 0, 10), last: usage(100, 0, 10))
        let first = try parse([meta("a"), model("m"), history])
        let second = try parse([meta("b", fork: "a"), meta("a"), model("m"), history])
        let third = try parse([meta("c", fork: "b"), meta("b", fork: "a"), meta("a"), model("m"), history])
        #expect(first.map(\.key) == second.map(\.key) && second.map(\.key) == third.map(\.key))
        #expect(third.map(\.sessionID) == ["c"])
    }

    @Test func 分叉后各自产生的响应不会互相覆盖() throws {
        let history = count(1, total: usage(100, 0, 10), last: usage(100, 0, 10))
        let left = try parse([meta("a"), model("m"), history, count(2, total: usage(150, 0, 20), last: usage(50, 0, 10))])
        let right = try parse([
            meta("b", fork: "a"), meta("a"), model("m"), history,
            count(3, total: usage(150, 0, 20), last: usage(50, 0, 10)).replacing(
                #""reasoning_output_tokens":1"#, with: #""reasoning_output_tokens":7"#),
        ])
        #expect(left[0].key == right[0].key && left[1].key != right[1].key)
    }

    @Test func 计数重置后累计值相同仍是不同请求() throws {
        let events = try parse([
            meta(), model("m"),
            count(1, total: usage(10, 0, 1), last: usage(10, 0, 1)),
            count(2, total: usage(4, 0, 1), last: usage(4, 0, 1)),
            count(3, total: usage(10, 0, 1), last: usage(6, 0, 0)),
        ])
        #expect(events.map(\.tokens.input) == [10, 4, 6] && Set(events.map(\.key)).count == 3)
    }

    @Test func 字段顺序和空白不影响判断() throws {
        let filler = String(repeating: "x", count: 1000)
        let events = try parse([
            meta(), model("m"),
            #"{ "payload" : {"note":"\#(filler)", "response_id":"r1", "usage":\#(usage(5, 0, 1))}, "type" : "token_usage_record", "timestamp" : "\#(time(1))" }"#,
            line(2, "event_msg", #"{"note":"\#(filler)\\\"","type":"raw_response_completed","response_id":"r2","token_usage":\#(usage(6, 0, 1))}"#),
        ])
        #expect(events.map(\.key) == ["r1", "r2"])
    }

    @Test func 服务等级和自动审查() throws {
        let guardian = line(4, "event_msg", """
            {"type":"raw_response_completed","response_id":"g","guardian":{"model":"luna"},"token_usage":\(usage(9, 0, 2))}
            """)
        let events = try parse([
            meta(), model("m"), tier(#""priority""#), record("r1", 1, usage(1, 0, 1)),
            tier(#""default""#), record("r2", 2, usage(1, 0, 1)), tier("null"), record("r3", 3, usage(1, 0, 1)), guardian,
        ])
        #expect(events.map(\.priceTags) == [["priority"], [], [], []])
        #expect(events.last?.key == "g" && events.last?.model == "luna" && events.last?.startedAt == nil)
    }

    @Test func 会话状态() throws {
        func item(_ second: Int, _ type: String, _ id: String = "a") -> String {
            line(second, "response_item", #"{"type":"\#(type)","call_id":"\#(id)"}"#)
        }
        func message(_ second: Int, _ type: String) -> String { line(second, "event_msg", #"{"type":"\#(type)"}"#) }
        let lines = [
            message(1, "task_started"), item(2, "function_call"), item(2, "custom_tool_call", "b"), record("r1", 2, usage(1, 0, 1)),
            // 两个工具并行，全部返回后才算开始生成
            item(4, "custom_tool_call_output", "b"), item(5, "custom_tool_call_output", "b"),
            item(6, "function_call_output"), record("r2", 8, usage(1, 0, 1)),
            message(8, "task_complete"), message(9, "task_started"), item(10, "function_call"), message(11, "turn_aborted"),
            // 中断之后才到的工具结果，不能让会话重新变成生成中
            item(11, "function_call_output"),
            message(12, "task_started"),
        ]
        #expect(try phases(source, lines, name: name) == [
            .generating, .runningTool, .runningTool, .runningTool, .runningTool, .runningTool, .generating, .generating,
            .idle, .generating, .runningTool, .idle, .idle, .generating,
        ])
    }

    @Test func 无效的工具返回不影响开始时间() throws {
        func item(_ second: Int, _ type: String, _ id: String?) -> String {
            line(second, "response_item", #"{"type":"\#(type)"\#(id.map { #","call_id":"\#($0)""# } ?? "")}"#)
        }
        let started = line(1, "event_msg", #"{"type":"task_started"}"#)
        // 上一个回合迟到的结果
        #expect(try parse([started, item(4, "function_call_output", "旧"), record("r", 5, usage(1, 0, 1))]).map(\.startedAt) == [date(1)])
        // 重复返回
        #expect(try parse([
            started, item(2, "function_call", "a"), item(3, "function_call_output", "a"),
            item(6, "function_call_output", "a"), record("r", 7, usage(1, 0, 1)),
        ]).map(\.startedAt) == [date(3)])
        // 没有编号的是回合开始时注入的内容，之后立即发出请求
        #expect(try parse([started, item(4, "function_call_output", nil), record("r", 5, usage(1, 0, 1))]).map(\.startedAt) == [date(4)])
    }

    @Test func 归档的会话没有实时状态() throws {
        try withLog(name, [line(1, "event_msg", #"{"type":"task_started"}"#)]) { file throws in
            let cursor = try source.parse(file, from: nil).cursor
            #expect(source.activity(of: file, at: cursor)?.phase == .generating)
            #expect(source.activity(of: file.appendingPathExtension("zst"), at: cursor) == nil)
        }
    }

    @Test func 没有会话信息时使用文件名() throws {
        #expect(try parse([record("r", 1, usage(1, 0, 1))]).map(\.sessionID) == ["01a2c4aa-299a-7d22-906b-100d09295c4e"])
    }

    @Test func 正文中的同名文字不会误判() throws {
        let text = line(1, "response_item", #"{"type":"message","text":"{\"type\":\"token_usage_record\"}"}"#)
        #expect(try parse([meta(), text]).isEmpty)
    }

    @Test func 支持的文件() {
        #expect(source.canParse(URL(filePath: "/a.jsonl")) && source.canParse(URL(filePath: "/a.jsonl.zst")))
        #expect(!source.canParse(URL(filePath: "/a.json")) && !source.canParse(URL(filePath: "/a.jsonl.tmp")))
    }
}
