import AppKit
import Observation
import TiquotaCore

/// 检查和安装新版本。
@MainActor @Observable
final class UpdateModel {
    enum Phase: Equatable {
        case idle, checking, upToDate
        case available(AppRelease)
        case installing(AppRelease)
        /// 下载或安装失败时带有对应的版本，可以重试
        case failed(String, AppRelease?)
    }

    private(set) var phase = Phase.idle
    /// 正在运行的版本。直接编译运行、没有打包时为 nil，不能更新
    let current: AppVersion?

    /// 可以安装的新版本
    var available: AppRelease? {
        switch phase {
        case .available(let release), .failed(_, let release?): release
        default: nil
        }
    }

    @ObservationIgnored private let feed: URL?
    @ObservationIgnored private let installer: AppInstaller
    @ObservationIgnored private let fetch: HTTP.Fetch
    @ObservationIgnored private let quit: @MainActor () -> Void
    @ObservationIgnored private var schedule: Task<Void, Never>?
    /// 最近一次检查的编号，较早的检查晚返回时忽略结果
    @ObservationIgnored private var lastCheck = 0
    /// 新版本等待确认的文件
    @ObservationIgnored private var marker: URL?

    init(
        current: AppVersion? = UpdateModel.bundledVersion, feed: URL? = UpdateModel.bundledFeed,
        installer: AppInstaller = AppInstaller(),
        // 网络慢时下载安装包可能要几分钟
        fetch: @escaping HTTP.Fetch = { try await HTTP.fetch($0, timeout: 600) },
        quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.current = feed == nil ? nil : current
        self.feed = feed
        self.installer = installer
        self.fetch = fetch
        self.quit = quit
    }

    private static var bundledVersion: AppVersion? {
        // 打包时才写入 TiquotaRevision
        guard Bundle.main.object(forInfoDictionaryKey: "TiquotaRevision") != nil else { return nil }
        return (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    }

    private static var bundledFeed: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "TiquotaUpdateFeed") as? String).flatMap(URL.init)
    }

    /// 启动后检查一次，之后每天一次。失败时一小时后再试，不打扰用户。
    func setAutomatic(_ enabled: Bool) {
        guard enabled, current != nil else {
            schedule?.cancel()
            schedule = nil
            return
        }
        guard schedule == nil else { return }
        schedule = Task { [weak self] in
            // 避开启动时的额度查询和日志扫描
            var delay = Duration.seconds(10)
            while true {
                try? await Task.sleep(for: delay, tolerance: delay / 10, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                delay = await self.check(isAutomatic: true) ? .seconds(24 * 60 * 60) : .seconds(60 * 60)
            }
        }
    }

    /// 自动检查在后台进行，失败时不显示错误，也不改变正在显示的内容。
    /// - Returns: 是否得到了结果
    @discardableResult
    func check(isAutomatic: Bool = false) async -> Bool {
        guard let current, let feed, !isBusy else { return false }
        lastCheck += 1
        let id = lastCheck
        if !isAutomatic { phase = .checking }
        let result: Result<AppRelease, UpdateError>
        do throws(UpdateError) {
            result = .success(try await AppRelease.latest(from: feed, fetch: fetch))
        } catch {
            result = .failure(error)
        }
        // 等待期间用户可能又检查了一次，或者开始安装
        guard id == lastCheck else { return false }
        if case .installing = phase { return false }
        switch result {
        case .success(let release):
            // 同一个版本安装失败的原因要继续显示
            if isAutomatic, case .failed(_, release) = phase { return true }
            phase = release.version > current ? .available(release) : .upToDate
            return true
        case .failure(let error):
            if !isAutomatic { phase = .failed(error.localizedDescription, nil) }
            return false
        }
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .installing: true
        default: false
        }
    }

    /// 下载并替换应用，然后退出，由独立的脚本打开新版本。
    /// - Parameter release: 用户看到的版本。已经变化时不安装
    func install(_ release: AppRelease) async {
        guard available == release else { return }
        phase = .installing(release)
        do {
            let package = try await release.download(fetch: fetch)
            let prepared = try await installer.prepare(package, version: release.version)
            var isInstalled = false
            do {
                try installer.install(prepared)
                isInstalled = true
                try installer.relaunchAfterExit(prepared)
            } catch {
                installer.discard(prepared, isInstalled: isInstalled)
                throw error
            }
            quit()
        } catch {
            phase = .failed(error.localizedDescription, release)
            // 这个版本可能已经撤回，看看有没有别的版本
            if error as? UpdateError == .http(404) { await check(isAutomatic: true) }
        }
    }

    // MARK: - 更新后首次启动

    /// 读取启动参数。更新后的新版本要确认自己可以正常运行，否则会换回旧版本。
    func didLaunch(arguments: [String] = CommandLine.arguments) {
        if arguments.contains(AppInstaller.failedArgument) {
            phase = .failed(UpdateError.launchFailed.localizedDescription, nil)
        }
        guard let index = arguments.firstIndex(of: AppInstaller.markerArgument), index + 1 < arguments.count else { return }
        marker = URL(filePath: arguments[index + 1])
        Task {
            // 启动后马上崩溃的话来不及确认
            try? await Task.sleep(for: .seconds(3))
            confirmLaunch()
        }
    }

    /// 用户在确认之前就退出时也要调用，这不算启动失败。
    func confirmLaunch() {
        guard let marker else { return }
        self.marker = nil
        FileManager.default.createFile(atPath: marker.path, contents: nil)
    }
}
