import Foundation
import Testing
@testable import TiquotaCore
@testable import TiquotaProviders

private func date(_ text: String) -> Date { try! Date(text, strategy: .iso8601) }
private let now = date("2026-12-30T12:00:00Z")

@Suite struct ClaudeParsingTests {
    private let normal = """
        You are currently using your subscription to power your Claude Code usage

        Current session: 23% used · 4h 39m of 5h · resets Dec 30 at 6:40pm (Asia/Taipei)
        Current week (all models): 6.5% used · day 3 of 7 · resets Jan 4, 2027 at 4am (Asia/Taipei)
        Current week (Sonnet only): 0% used

        What's contributing to your usage?
        Last 24h · 170 requests · 5 sessions
          77%  Start fresh when you switch tasks · run /clear
          Top skills: /flow 3%
        """

    @Test func 正常输出() {
        let windows = ClaudeUsageText.windows(in: normal, now: now)
        #expect(windows == [
            QuotaWindow(
                id: "session", label: "5 小时", usedPercent: 23,
                resetsAt: date("2026-12-30T10:40:00Z"), duration: 18000),
            QuotaWindow(
                id: "week", label: "每周", usedPercent: 6.5,
                resetsAt: date("2027-01-03T20:00:00Z"), duration: 604_800),
            QuotaWindow(
                id: "week-sonnet", label: "每周 · Sonnet", usedPercent: 0, resetsAt: nil, duration: 604_800),
        ])
    }

    @Test(arguments: [
        ("Dec 31 at 2am (Asia/Taipei)", "2026-12-30T18:00:00Z"),
        ("Jan 2 at 12am (UTC)", "2027-01-02T00:00:00Z"),        // 没写年份，跨年
        ("Dec 30, 12:30pm (UTC)", "2026-12-30T12:30:00Z"),
        ("Jan 2, 2027, 10:59pm (Europe/Helsinki)", "2027-01-02T20:59:00Z"),
        ("3pm (UTC)", "2026-12-30T15:00:00Z"),
        ("11am (UTC)", "2026-12-31T11:00:00Z"),                 // 今天已过，取明天
    ])
    func 重置时间(text: String, expected: String) {
        #expect(ClaudeUsageText.resetDate(text, now: now) == date(expected))
    }

    @Test(arguments: ["Jan 4", "Monday", "Feb 30 at 1pm (UTC)", "3pm (Mars/Base)", "13pm (UTC)", "Dec 30 at 1:65pm (UTC)", ""])
    func 无法确定的重置时间不猜测(text: String) {
        #expect(ClaudeUsageText.resetDate(text, now: now) == nil)
    }

    private func parse(_ result: String, isError: Bool = false, exitCode: Int32 = 0) throws(QuotaError) -> QuotaSnapshot {
        let json = try! JSONEncoder().encode(["result": result])
        let text = String(decoding: json, as: UTF8.self).dropLast() + ",\"is_error\":\(isError)}"
        let output = SubprocessResult(exitCode: exitCode, stdout: Data(text.utf8), stderr: Data())
        return try ClaudeQuotaSource.parse(output, now: now, capturedAt: now - 600)
    }

    @Test func 采集时间使用CLI缓存的时间() throws {
        #expect(try parse(normal).capturedAt == now - 600)
    }

    @Test func 未登录时返回费用统计() {
        #expect(throws: QuotaError.noQuota(reason: "没有订阅额度：未登录订阅账号，或正在使用 API Key")) {
            try parse("Estimated cost:        $0.0000\nTotal duration (API):  0s")
        }
    }

    @Test func 有订阅但没有额度数据() {
        #expect(throws: QuotaError.noQuota(reason: "CLI 暂时没有返回额度数据")) {
            try parse("You are currently using your subscription to power your Claude Code usage")
        }
    }

    @Test func 格式变化时报错而不是显示零() {
        #expect(throws: QuotaError.unrecognizedFormat(cliVersion: nil)) { try parse("Session limit: 23% consumed") }
        // 有百分比但行格式变了，也不能误报为“没有数据”
        #expect(throws: QuotaError.unrecognizedFormat(cliVersion: nil)) {
            try parse("You are currently using your subscription\nSession 23% used")
        }
    }

    @Test func 登录过期() {
        #expect(throws: QuotaError.notLoggedIn(hint: "请在终端运行 claude 完成登录")) {
            try parse("OAuth token has expired. Please run /login", isError: true, exitCode: 1)
        }
    }

    @Test func 读取缓存时间() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(ClaudeQuotaSource.cacheDate(in: ["HOME": directory.path]) == nil)
        try Data(#"{"cachedUsageUtilization":{"fetchedAtMs":1800000000500,"utilization":{}}}"#.utf8)
            .write(to: directory.appending(path: ".claude.json"))
        let expected = Date(timeIntervalSince1970: 1_800_000_000.5)
        #expect(ClaudeQuotaSource.cacheDate(in: ["HOME": directory.path]) == expected)
        #expect(ClaudeQuotaSource.cacheDate(in: ["HOME": "/x", "CLAUDE_CONFIG_DIR": directory.path]) == expected)
    }
}

@Suite struct CodexParsingTests {
    @Test func 正常输出和附加额度() throws {
        let line = """
            {"id":2,"result":{"rateLimits":{"limitId":"codex","limitName":null,
            "primary":{"usedPercent":18,"windowDurationMins":300,"resetsAt":1798644168},
            "secondary":{"usedPercent":5,"windowDurationMins":10080,"resetsAt":1799200619},"planType":"team"},
            "rateLimitsByLimitId":{
            "codex":{"limitId":"codex","primary":{"usedPercent":18,"windowDurationMins":300,"resetsAt":1798644168}},
            "extra":{"limitId":"extra","limitName":"附加模型","primary":{"usedPercent":40,"windowDurationMins":1440}}}}}
            """
        let windows = try #require(CodexQuotaSource.parse(Data(line.utf8), now: now)).windows
        #expect(windows.map(\.id) == ["codex-primary", "codex-secondary", "extra-primary"])
        #expect(windows.map(\.label) == ["5 小时", "每周", "1 天"])
        #expect(windows.map(\.usedPercent) == [18, 5, 40])
        #expect(windows.map(\.group) == [nil, nil, "附加模型"])
        #expect(windows[0].resetsAt == Date(timeIntervalSince1970: 1_798_644_168))
        #expect(windows[2].resetsAt == nil)
    }

    @Test func 名称取自窗口长度而不是字段名() throws {
        let line = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":10080}}}}"#
        #expect(try #require(CodexQuotaSource.parse(Data(line.utf8), now: now)).windows.map(\.label) == ["每周"])
    }

    @Test(arguments: ["1e20", "-5", "0"])
    func 异常的窗口长度不会崩溃(minutes: String) throws {
        let line = #"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":1,"windowDurationMins":\#(minutes),"resetsAt":1e300}}}}"#
        let window = try #require(CodexQuotaSource.parse(Data(line.utf8), now: now)?.windows.first)
        #expect(window.duration == nil && window.label == "额度" && window.resetsAt == nil)
    }

    @Test func 格式不符时返回空() {
        #expect(CodexQuotaSource.parse(Data(#"{"id":2,"result":{}}"#.utf8), now: now) == nil)
    }
}

@Suite struct AntigravityParsingTests {
    private func parse(_ groups: String) -> [QuotaWindow]? {
        let json = #"{"status":"SUCCESS","command":{"data":{"groups":[\#(groups)]}}}"#
        return AntigravityQuotaSource.parse(Data(json.utf8), now: now)?.windows
    }

    @Test(arguments: ["75", "-3", "1e300"])
    func 越界的剩余比例视为未知(fraction: String) throws {
        let windows = try #require(parse(#"{"buckets":[{"id":"a","window":"5h","remaining_fraction":\#(fraction)}]}"#))
        #expect(windows.map(\.usedPercent) == [nil])
    }

    @Test func 只有一个分组时不显示组名() throws {
        let one = #"{"name":"A","buckets":[{"id":"a"}]}"#
        #expect(try #require(parse(one)).map(\.group) == [nil])
        #expect(try #require(parse(one + #",{"name":"空","buckets":[]}"#)).map(\.group) == [nil])
        #expect(try #require(parse(one + #",{"name":"B","buckets":[{"id":"b"}]}"#)).map(\.group) == ["A", "B"])
    }

    @Test func 剩余比例换算为已用() throws {
        let json = """
            {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
            {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","name":"Weekly","window":"weekly","remaining_fraction":0.75,"reset_time":"2027-01-02T16:41:01Z"},
            {"id":"gemini-5h","name":"Five Hour","window":"5h","remaining_fraction":1,"reset_time":"2026-12-30T18:25:26.5Z"}]},
            {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","reset_time":"0001-01-01T00:00:00Z"},
            {"id":"3p-other","name":"Other","window":"custom","remaining_fraction":0,"disabled":true}]}]}}}
            """
        // 只保留 Antigravity 自己的 Gemini 额度，剩下一组时不再需要分组名称
        let own = try #require(AntigravityQuotaSource.parse(Data(json.utf8), now: now)).windows
        #expect(own.map(\.id) == ["gemini-5h", "gemini-weekly"] && own.allSatisfy { $0.group == nil })
        // 编号认不出来时全部保留
        let renamed = json.replacing("gemini-weekly", with: "g-weekly").replacing("gemini-5h", with: "g-5h")
        let windows = try #require(AntigravityQuotaSource.parse(Data(renamed.utf8), now: now)).windows
        #expect(windows.map(\.id) == ["g-5h", "g-weekly", "3p-weekly", "3p-other"])
        #expect(windows.map(\.usedPercent) == [0, 25, nil, nil])
        #expect(windows.map(\.label) == ["5 小时", "每周", "每周", "Other"])
        #expect(windows[1].resetsAt == date("2027-01-02T16:41:01Z"))
        #expect(windows[0].resetsAt != nil)
        #expect(windows[2].resetsAt == nil)
    }

    @Test func 格式不符时返回空() {
        #expect(AntigravityQuotaSource.parse(Data(#"{"status":"SUCCESS"}"#.utf8), now: now) == nil)
    }
}
