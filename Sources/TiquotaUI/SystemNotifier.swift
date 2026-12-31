import AppKit
import TiquotaCore
import UserNotifications

/// 通过 macOS 的通知中心发送额度提醒。
@MainActor
final class SystemNotifier: NSObject, UNUserNotificationCenterDelegate {
    enum Permission: Equatable {
        case allowed, denied, notRequested
        /// 直接运行可执行文件、没有应用包时，系统不提供通知
        case unavailable
    }

    private nonisolated static let providerKey = "provider"
    /// 点击通知时调用
    var onOpen: (ProviderID) -> Void = { _ in }

    /// 没有应用包时访问通知中心会崩溃
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    /// 要在启动完成前设置，否则点击通知启动应用时收不到。
    func start() { center?.delegate = self }

    func permission() async -> Permission {
        guard let center else { return .unavailable }
        return switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notRequested
        case .denied: .denied
        default: .allowed
        }
    }

    /// 首次调用时系统会询问用户，之后直接返回结果。
    func requestPermission() async -> Permission {
        guard let center else { return .unavailable }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        return await permission()
    }

    /// 调用前先确认有权限。系统没有接受时返回 false。
    func send(_ alert: AlertContent) async -> Bool {
        guard let center else { return false }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.detail
        content.sound = .default
        content.userInfo = [Self.providerKey: alert.provider.rawValue]
        // 编号相同的旧通知会被替换
        do {
            try await center.add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }

    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 设置窗口在前台时也要显示。
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let id = response.notification.request.content.userInfo[Self.providerKey] as? String else { return }
        await MainActor.run { onOpen(ProviderID(rawValue: id)) }
    }
}
