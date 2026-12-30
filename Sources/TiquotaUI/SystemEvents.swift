import AppKit
import Network

/// 监听睡眠、唤醒和网络变化。
@MainActor
final class SystemEvents {
    private let onSleep: @MainActor () async -> Void
    private let onReady: @MainActor () async -> Void
    private let onReconnect: @MainActor () async -> Void
    private let monitor = NWPathMonitor()
    private var isOnline = true
    /// 已经唤醒，等网络恢复后再开始查询
    private var isWaitingForNetwork = false

    init(
        onSleep: @escaping @MainActor () async -> Void,
        onReady: @escaping @MainActor () async -> Void,
        onReconnect: @escaping @MainActor () async -> Void
    ) {
        self.onSleep = onSleep
        self.onReady = onReady
        self.onReconnect = onReconnect
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.onSleep() }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.didWake() }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in await self?.pathChanged(online) }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    deinit { monitor.cancel() }

    private func didWake() async {
        if isOnline { await onReady() } else { isWaitingForNetwork = true }
    }

    private func pathChanged(_ online: Bool) async {
        let reconnected = online && !isOnline
        isOnline = online
        guard reconnected else { return }
        if isWaitingForNetwork {
            isWaitingForNetwork = false
            await onReady()
        }
        await onReconnect()
    }
}
