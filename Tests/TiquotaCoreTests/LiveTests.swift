import Foundation
import Testing
@testable import TiquotaCore

private let sample = ProviderID(rawValue: "sample")
private let start = Date(timeIntervalSince1970: 1_800_000_000)

/// 在 `ended` 秒结束、耗时 `duration` 秒的响应
private func event(
    _ key: String, session: String = "a", ended: TimeInterval = 0, duration: TimeInterval? = 2,
    output: Int = 100, input: Int = 900
) -> UsageEvent {
    UsageEvent(
        provider: sample, key: key, sessionID: session, projectPath: "/p", model: "m",
        startedAt: duration.map { start + ended - $0 }, endedAt: start + ended,
        tokens: TokenCounts(input: input, output: output))
}

private func activity(
    _ phase: SessionPhase, session: String = "a", since: TimeInterval = 0, updated: TimeInterval? = nil,
    model: String = "m", isSubtask: Bool = false
) -> SessionActivity {
    SessionActivity(
        provider: sample, sessionID: session, projectPath: "/p", model: model, phase: phase,
        since: start + since, updatedAt: start + (updated ?? since), isSubtask: isSubtask)
}

@Suite struct LiveTrackerTests {
    private func tracker(_ events: [UsageEvent], _ activities: [String: SessionActivity] = [:], at time: TimeInterval = 0) -> LiveTracker {
        var tracker = LiveTracker()
        tracker.apply(LiveUpdate(events: events, activities: activities), now: start + time)
        return tracker
    }

    @Test func 计算速率并按时过期和清除() {
        let tracker = tracker([event("1")])
        #expect(tracker.snapshot(now: start).rate == LiveRate(outputPerSecond: 50, tokensPerMinute: 30_000, isActive: true))
        #expect(tracker.snapshot(now: start + 7.9).rate?.isActive == true)
        #expect(tracker.snapshot(now: start + 8).rate == LiveRate(outputPerSecond: 50, tokensPerMinute: 30_000, isActive: false))
        #expect(tracker.snapshot(now: start + 179).sessions.count == 1)
        #expect(tracker.snapshot(now: start + 180) == .empty)
    }

    @Test func 并发会话合并为输出之和除以耗时之和() {
        let snapshot = tracker([
            event("1", session: "a", duration: 2, output: 100), event("2", session: "b", duration: 8, output: 100),
        ]).snapshot(now: start)
        #expect(snapshot.rate?.outputPerSecond == 20)
        #expect(snapshot.sessions.map { $0.rate?.outputPerSecond } == [50, 12.5])
    }

    @Test func 部分样本过期后只计算剩余的() {
        var tracker = tracker([event("1", output: 100)])
        tracker.apply(LiveUpdate(events: [event("2", ended: 5, output: 300)]), now: start + 5)
        #expect(tracker.snapshot(now: start + 5).rate?.outputPerSecond == 100)
        #expect(tracker.snapshot(now: start + 9).rate?.outputPerSecond == 150)
        // 全部过期后保留最后一刻的数值，不会跳回两者的平均
        #expect(tracker.snapshot(now: start + 20).rate == LiveRate(outputPerSecond: 150, tokensPerMinute: 36_000, isActive: false))
    }

    @Test func 忽略不能计算速率的响应() {
        let snapshot = tracker([
            event("没有开始时间", duration: nil), event("没有输出", output: 0), event("耗时过短", duration: 0.05),
            event("历史", ended: -11), event("时钟错误", ended: 60),
        ]).snapshot(now: start)
        #expect(snapshot == .empty)
    }

    @Test func 同一响应分两次读到时不重复计算() {
        var tracker = tracker([event("1", ended: 0, duration: 2, output: 100)])
        tracker.apply(LiveUpdate(events: [event("1", ended: 1, duration: 3, output: 120)]), now: start + 1)
        #expect(tracker.snapshot(now: start + 1).rate?.outputPerSecond == 40)
    }

    @Test func 重复读到相同的响应不延长有效期() {
        var tracker = tracker([event("1")])
        tracker.apply(LiveUpdate(events: [event("1")]), now: start + 5)
        #expect(tracker.snapshot(now: start + 7.9).rate?.isActive == true)
        #expect(tracker.snapshot(now: start + 8).rate?.isActive == false)
        // 内容有更新时重新计时
        tracker.apply(LiveUpdate(events: [event("1", output: 200)]), now: start + 9)
        #expect(tracker.snapshot(now: start + 16).rate == LiveRate(outputPerSecond: 100, tokensPerMinute: 33_000, isActive: true))
    }

    @Test func 会话状态和超时() {
        let tracker = tracker([], ["/1": activity(.generating, since: -5, updated: 0), "/2": activity(.idle, session: "b")])
        let snapshot = tracker.snapshot(now: start + 1)
        #expect(snapshot.sessions.map(\.phase) == [.generating] && snapshot.sessions[0].since == start - 5)
        #expect(snapshot.rate == nil)
        // 进程被强行结束后不会一直显示生成中
        #expect(tracker.snapshot(now: start + 600) == .empty)
    }

    @Test func 子任务与主会话合并显示() {
        let sessions = tracker([], [
            "/主": activity(.runningTool, since: 0, updated: 50, model: "大"),
            "/子1": activity(.generating, since: 10, updated: 20, model: "小", isSubtask: true),
            "/子2": activity(.idle, since: 60, isSubtask: true),
        ], at: 60).snapshot(now: start + 60).sessions
        #expect(sessions.count == 1)
        #expect(sessions[0].phase == .generating && sessions[0].model == "小" && sessions[0].since == start + 10)
    }

    @Test func 部分子任务结束时主会话仍在执行工具() {
        let sessions = tracker([], [
            "/主": activity(.runningTool, since: 0),
            "/子1": activity(.idle, since: 50, isSubtask: true),
            "/子2": activity(.runningTool, since: 40, isSubtask: true),
        ], at: 60).snapshot(now: start + 60).sessions
        #expect(sessions.map(\.phase) == [.runningTool])
    }

    @Test(arguments: [SessionPhase.generating, .runningTool])
    func 主会话停下后忽略残留的子任务(phase: SessionPhase) {
        let main = activity(.idle, since: 50, updated: 55)
        // 用户中断时，子任务的日志停在中途
        #expect(tracker([], ["/主": main, "/子": activity(phase, since: 30, isSubtask: true)], at: 60)
            .snapshot(now: start + 60) == .empty)
        // 后台子任务在主会话停下之后仍有动静
        #expect(tracker([], ["/主": main, "/子": activity(phase, since: 30, updated: 52, isSubtask: true)], at: 60)
            .snapshot(now: start + 60).sessions.map(\.phase) == [phase])
    }

    @Test func 主会话重新活动后残留的子任务仍然忽略() {
        var tracker = tracker([], ["/子": activity(.generating, since: 30, isSubtask: true)], at: 30)
        tracker.apply(LiveUpdate(activities: ["/主": activity(.idle, since: 50)]), now: start + 50)
        tracker.apply(LiveUpdate(activities: ["/主": activity(.runningTool, since: 70)]), now: start + 70)
        #expect(tracker.snapshot(now: start + 71).sessions.map(\.phase) == [.runningTool])
        // 子任务有了新的动静，才重新参与
        tracker.apply(LiveUpdate(activities: ["/子": activity(.generating, since: 80, isSubtask: true)]), now: start + 80)
        #expect(tracker.snapshot(now: start + 80).sessions.map(\.phase) == [.generating])
    }

    @Test func 不显示已停用的工具() {
        var tracker = tracker([event("1")], ["/1": activity(.generating)])
        tracker.excluded = [sample]
        #expect(tracker.snapshot(now: start) == .empty)
        tracker.excluded = []
        #expect(tracker.snapshot(now: start).sessions.count == 1)
    }

    @Test func 空闲信息过期也会改变显示() {
        let tracker = tracker([event("1")], ["/1": activity(.idle, since: -580, model: "旧")])
        #expect(tracker.snapshot(now: start + 19).sessions[0].model == "旧")
        #expect(tracker.snapshot(now: start + 21).sessions[0].model == "m")
        #expect(tracker.nextChange(after: start + 8) == start + 20)
    }

    @Test func 活跃会话排在前面且顺序固定() {
        let snapshot = tracker([event("1", session: "a")], [
            "/c": activity(.generating, session: "c"), "/b": activity(.runningTool, session: "b"),
        ]).snapshot(now: start)
        #expect(snapshot.sessions.map(\.id.sessionID) == ["b", "c", "a"])
    }

    @Test func 下一次变化的时间() {
        let tracker = tracker([event("1")], ["/1": activity(.generating), "/2": activity(.idle, session: "b")])
        #expect(tracker.nextChange(after: start) == start + 8)
        #expect(tracker.nextChange(after: start + 8) == start + 180)
        #expect(tracker.nextChange(after: start + 180) == start + 600)
        #expect(tracker.nextChange(after: start + 600) == nil)
        // 每个时间点前后，内容都应该确实不同；时间点之间没有变化
        for time in [8.0, 180, 600] {
            #expect(tracker.snapshot(now: start + time - 0.01) != tracker.snapshot(now: start + time))
        }
        #expect(tracker.snapshot(now: start + 9) == tracker.snapshot(now: start + 179))
    }

    @Test func 状态计时() {
        var phase = PhaseTracker()
        phase.enter(.runningTool, at: start)
        phase.enter(.runningTool, at: start + 1)
        #expect(phase.since == start)
        phase.enter(.generating, at: start + 2)
        phase.enter(.generating, at: start + 3)
        #expect(phase.since == start + 3)
        phase.touch(start + 9)
        phase.touch(start + 4)
        phase.touch(nil)
        #expect(phase.updatedAt == start + 9)
    }
}

@Suite(.timeLimit(.minutes(1))) struct LiveMonitorTests {
    @Test func 内容变化时才通知() async throws {
        let monitor = LiveMonitor(tracker: LiveTracker(activeDuration: 0.3))
        // 历史事件不产生通知：只收到订阅时的初始状态
        let quiet = await monitor.updates()
        let counting = Task { await quiet.reduce(0) { count, _ in count + 1 } }
        await monitor.apply(LiveUpdate(events: [event("旧", ended: -1_000_000_000)]))
        try await Task.sleep(for: .milliseconds(100))
        counting.cancel()
        #expect(await counting.value == 1)

        var updates = await monitor.updates().makeAsyncIterator()
        #expect(await updates.next() == .empty)
        let now = Date()
        let live = UsageEvent(
            provider: sample, key: "1", sessionID: "a", projectPath: nil, model: "m",
            startedAt: now - 1, endedAt: now, tokens: TokenCounts(output: 10))
        await monitor.apply(LiveUpdate(events: [live]))
        #expect(await updates.next()?.rate?.isActive == true)
        // 没有新数据时，到时间自动变为过期
        #expect(await updates.next()?.rate?.isActive == false)
        #expect((0.3...1.3).contains(Date().timeIntervalSince(now)))
    }

    @Test func 订阅时重新计算而不是返回缓存() async {
        let monitor = LiveMonitor(tracker: LiveTracker(activeDuration: 60))
        let now = Date()
        // 状态在 0.2 秒后超时
        await monitor.apply(LiveUpdate(activities: ["/1": SessionActivity(
            provider: sample, sessionID: "a", projectPath: nil, model: nil, phase: .generating,
            since: now, updatedAt: now - LiveTracker.activityTimeout + 0.2)]))
        await monitor.stopTimer()
        try? await Task.sleep(for: .milliseconds(250))
        var updates = await monitor.updates().makeAsyncIterator()
        #expect(await updates.next() == .empty)
    }
}
