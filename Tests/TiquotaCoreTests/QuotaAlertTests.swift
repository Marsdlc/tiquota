import Foundation
import Testing
@testable import TiquotaCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let hour: TimeInterval = 3600
private let claude = ProviderID(rawValue: "claude"), codex = ProviderID(rawValue: "codex")

@Suite struct QuotaAlertTests {
    /// 依次给出剩余额度，返回每次的提醒。
    private struct Harness {
        var tracker = QuotaAlertTracker()
        var thresholds: Set<Int> = [25, 10]

        mutating func see(_ remaining: Double?, at time: TimeInterval, resets: TimeInterval? = 5 * hour, captured: TimeInterval?? = nil) -> QuotaAlert.Kind? {
            let window = QuotaWindow(
                id: "session", label: "5 小时", usedPercent: remaining.map { 100 - $0 },
                resetsAt: resets.map { start + $0 }, duration: 5 * hour)
            let capturedAt = (captured ?? time).map { start + $0 }
            return tracker.update(
                provider: claude, window: window, capturedAt: capturedAt, thresholds: thresholds, now: start + time)?.kind
        }
    }

    @Test func 每个阈值只提醒一次() {
        var test = Harness()
        #expect(test.see(60, at: 0) == nil)
        #expect(test.see(25, at: 1) == .low(threshold: 25))
        #expect(test.see(20, at: 2) == nil)
        #expect(test.see(9, at: 3) == .low(threshold: 10))
        #expect(test.see(11, at: 4) == nil)
        #expect(test.see(8, at: 5) == nil)
        #expect(test.see(nil, at: 6) == nil)
        #expect(test.see(0, at: 7) == nil)
    }

    @Test func 一次跨过多个阈值只提醒最低的() {
        var test = Harness()
        #expect(test.see(5, at: 0) == .low(threshold: 10))
        #expect(test.see(4, at: 1) == nil)
        test.thresholds = [0]
        #expect(test.see(0.5, at: 2) == nil)
        #expect(test.see(0, at: 3) == .low(threshold: 0))
    }

    @Test func 重置后提醒恢复并重新开始() {
        var test = Harness()
        #expect(test.see(5, at: 0) == .low(threshold: 10))
        // 过了重置时间，但拿到的还是上个周期的数据
        #expect(test.see(5, at: 5 * hour + 1) == nil)
        #expect(test.see(98, at: 5 * hour + 20, resets: 10 * hour) == .recovered)
        #expect(test.see(97, at: 6 * hour, resets: 10 * hour) == nil)
        #expect(test.see(24, at: 7 * hour, resets: 10 * hour) == .low(threshold: 25))
        // 新周期开始时已经又用到了阈值
        #expect(test.see(22, at: 11 * hour, resets: 15 * hour) == .low(threshold: 25))
    }

    @Test func 没有提醒过的不通知恢复() {
        var test = Harness()
        #expect(test.see(60, at: 0) == nil)
        #expect(test.see(100, at: 6 * hour, resets: 11 * hour) == nil)
    }

    @Test func 提前重置也算恢复() {
        var test = Harness()
        #expect(test.see(9, at: 0) == .low(threshold: 10))
        #expect(test.see(100, at: 1, resets: 6 * hour) == .recovered)
    }

    @Test func 旧缓存和未知采集时间不算恢复() {
        var test = Harness()
        #expect(test.see(9, at: 100) == .low(threshold: 10))
        #expect(test.see(60, at: 200, captured: 50) == nil)
        #expect(test.see(60, at: 300, captured: .some(nil)) == nil)
        #expect(test.see(9, at: 400) == nil)
    }

    @Test func 重新启动后不重复提醒() throws {
        var test = Harness()
        #expect(test.see(9, at: 0) == .low(threshold: 10))
        test.tracker = try JSONDecoder().decode(QuotaAlertTracker.self, from: JSONEncoder().encode(test.tracker))
        #expect(test.see(8, at: 1) == nil)
        #expect(test.see(90, at: 6 * hour, resets: 11 * hour) == .recovered)
    }

    @Test func 不同窗口分别记录() {
        var tracker = QuotaAlertTracker()
        func window(_ id: String) -> QuotaWindow { QuotaWindow(id: id, label: id, usedPercent: 95, resetsAt: nil, duration: nil) }
        func update(_ provider: ProviderID, _ ids: [String]) -> Int {
            ids.filter {
                tracker.update(provider: provider, window: window($0), capturedAt: start, thresholds: [10], now: start) != nil
            }.count
        }
        #expect(update(claude, ["session"]) == 1)
        #expect(update(claude, ["session", "week"]) == 1)
        #expect(update(codex, ["session"]) == 1)
        #expect(update(codex, ["session"]) == 0)
    }
}

/// Codex 审核发现的问题。
extension QuotaAlertTests {
    @Test func 恢复后收到旧缓存不再提醒() {
        var test = Harness()
        #expect(test.see(9, at: 0) == .low(threshold: 10))
        #expect(test.see(100, at: 300) == .recovered)
        #expect(test.see(9, at: 360, captured: 0) == nil)
        #expect(test.see(9, at: 400) == .low(threshold: 10))
        // 一直正常时也一样
        var normal = Harness()
        #expect(normal.see(80, at: 300) == nil)
        #expect(normal.see(9, at: 360, captured: 0) == nil)
    }

    @Test func 采集时间一直未知时新周期仍会提醒() {
        var test = Harness()
        #expect(test.see(9, at: 0, captured: .some(nil)) == .low(threshold: 10))
        #expect(test.see(9, at: 4 * hour, captured: .some(nil)) == nil)
        #expect(test.see(95, at: 6 * hour, resets: 10 * hour, captured: .some(nil)) == .recovered)
        #expect(test.see(8, at: 7 * hour, resets: 10 * hour, captured: .some(nil)) == .low(threshold: 10))
        // 重置时间有一分钟误差，不能当成新的周期
        #expect(test.see(7, at: 10 * hour + 10, resets: 10 * hour + 60, captured: .some(nil)) == nil)
    }

    @Test func 修改阈值不会误报恢复() {
        var test = Harness()
        #expect(test.see(9, at: 0) == .low(threshold: 10))
        #expect(test.see(20, at: 60) == nil)
        test.thresholds = [10]
        #expect(test.see(20, at: 120, captured: 60) == nil)
        #expect(test.see(21, at: 180) == nil)
        #expect(test.see(9, at: 240) == .low(threshold: 10))
    }
}
