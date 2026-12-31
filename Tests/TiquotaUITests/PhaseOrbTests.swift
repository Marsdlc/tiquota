import AppKit
import SwiftUI
import Testing
@testable import TiquotaCore
@testable import TiquotaUI

@MainActor struct PhaseOrbTests {
    /// 鼠标经过会话卡片时，光球的动画要接着播放，不能从头开始。
    @Test func hoverKeepsAnimation() async throws {
        _ = NSApplication.shared
        var input = DisplayInput()
        input.providers = [ProviderInfo(id: .claude, name: "Claude", command: "claude")]
        input.live = LiveSnapshot(rate: nil, sessions: [LiveSession(
            id: .init(provider: .claude, sessionID: "s"), projectPath: "/work/demo", model: "m", phase: .generating,
            since: input.now, rate: LiveRate(outputPerSecond: 1, tokensPerMinute: 1, isActive: true))])
        let state = BoardState()
        state.page = .sessions
        let view = NSHostingView(rootView: BoardView(content: input.panel(), state: state))
        view.frame.size = view.fittingSize
        let window = NSWindow(
            contentRect: view.frame.offsetBy(dx: -2000, dy: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .seconds(0.4))

        let orb = try #require(orbs(in: view).first)
        let start = try #require(beginTime(orb))
        let before = try #require(snapshot(view))
        try await Task.sleep(for: .seconds(0.2))
        // 截图不包含光球的动画，没有悬停时应该完全一样
        #expect(snapshot(view) == before)
        // 光球右侧，在卡片里面
        let inside = orb.convert(NSPoint(x: orb.bounds.midX + 60, y: orb.bounds.midY), to: nil)
        // 事件要带上视图自己的跟踪区域，否则 SwiftUI 会忽略
        let area = try #require(view.trackingAreas.first { $0.owner === view })
        view.mouseEntered(with: try #require(NSEvent.enterExitEvent(
            with: .mouseEntered, location: inside, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil)))
        try await Task.sleep(for: .seconds(0.4))
        // 确认真的触发了悬停效果，否则这个测试没有意义
        #expect(snapshot(view) != before)
        #expect(beginTime(orb) == start)

        view.mouseMoved(with: try #require(NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: -50, y: -50), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0)))
        try await Task.sleep(for: .seconds(0.4))
        #expect(snapshot(view) == before)
        #expect(beginTime(orb) == start)
    }

    @Test func streamSpeedFollowsRate() {
        #expect(PhaseStream.speed(50) == 1)
        #expect(PhaseStream.speed(20) < 0.7 && PhaseStream.speed(120) > 1.5)
        // 极端的速率也不会停住或快得看不清
        #expect(PhaseStream.speed(0.1) == 0.4 && PhaseStream.speed(5000) == 2.4)
        #expect(PhaseStream.speed(nil) == 0.7)
    }

    /// 变速时光束要从当前位置接着走，空闲后动画要停掉。
    @Test func streamChangesSpeedInPlace() async throws {
        _ = NSApplication.shared
        let view = StreamView()
        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: 100, width: 532, height: 56), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        view.update(phase: .generating, speed: 0.5)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .seconds(0.2))

        let layer = try #require(view.flow.sublayers?.first)
        #expect(layer.animationKeys()?.isEmpty == false)
        func time() -> CFTimeInterval { view.flow.convertTime(CACurrentMediaTime(), from: nil) }
        let before = time()
        view.update(phase: .generating, speed: 2)
        #expect(abs(time() - before) < 0.05)
        try await Task.sleep(for: .seconds(0.2))
        #expect(time() - before > 0.35)

        view.update(phase: .idle, speed: 2)
        try await Task.sleep(for: .seconds(0.9))
        #expect(layer.animation(forKey: "position.x") == nil)
        view.update(phase: .runningTool, speed: 2)
        #expect(layer.animation(forKey: "position.x") != nil)
    }

    private func orbs(in view: NSView) -> [NSView] {
        (beginTime(view) == nil ? [] : [view]) + view.subviews.flatMap(orbs)
    }

    private func beginTime(_ view: NSView) -> CFTimeInterval? {
        view.layer?.sublayers?.lazy.compactMap { $0.animation(forKey: "transform.scale.y")?.beginTime }.first
    }

    private func snapshot(_ view: NSView) -> Data? {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap.tiffRepresentation
    }
}
