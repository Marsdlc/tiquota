import AppKit
import ServiceManagement
import SwiftUI
import TiquotaCore

struct SettingsView: View {
    static let width: CGFloat = 520

    let model: AppModel
    let notifier: SystemNotifier
    let state: SettingsState
    /// 内容的高度变化时调用，窗口据此调整大小
    var onHeight: (CGFloat) -> Void = { _ in }

    var body: some View {
        ScrollView(.vertical) {
            SettingsPage(model: model, notifier: notifier, tab: state.tab).entrance().id(state.tab)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
        // 窗口跟着内容变高时会短暂放不下，滚动条会闪一下
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background { WindowBackground() }
    }
}

struct SettingsPage: View {
    let model: AppModel
    let notifier: SystemNotifier
    let tab: SettingsTab

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch tab {
            case .general: GeneralSettings(model: model)
            case .providers: ProviderSettings(model: model)
            case .alerts: AlertSettings(model: model, notifier: notifier)
            case .data: DataSettings(model: model)
            }
        }
        .padding(.init(top: 6, leading: 20, bottom: 20, trailing: 20))
        .frame(width: SettingsView.width)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

/// 卡片内两行之间的分隔线
private struct RowSeparator: View {
    var body: some View { Separator(opacity: 0.1) }
}

private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @State private var launchesAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        SettingsCard("额度") {
            SettingsRow("刷新间隔") {
                PillPicker(
                    title: "刷新间隔", options: RefreshInterval.allCases.map { ($0, $0.title) },
                    selection: $model.settings.refresh.global)
            }
            RowSeparator()
            SettingsRow("没有会话时休眠", detail: "暂停自动刷新，菜单栏图标显示 zzz，有新会话时恢复") {
                PillPicker(
                    title: "没有会话时休眠", options: DormancyDelay.allCases.map { ($0, $0.title) },
                    selection: $model.settings.dormancyDelay)
            }
        }
        SettingsCard("灵动岛") {
            SettingsRow("收起时的内容", detail: "放在两侧时，右边可能挡住菜单栏图标") {
                SegmentedPills(
                    options: [false, true], title: { $0 ? "两侧" : "刘海左侧" }, selection: $model.settings.usesBothWings)
            }
            RowSeparator()
            SettingsToggle(
                "鼠标移到刘海时展开", detail: "关闭后点击刘海展开。没有刘海的屏幕使用菜单栏图标", isOn: $model.settings.expandsOnHover)
        }
        SettingsCard("速率") {
            SettingsToggle("显示速率", detail: "显示在刘海旁或菜单栏", isOn: $model.settings.showsRateInMenuBar)
            RowSeparator()
            SettingsRow("单位", detail: "tok/s 只算输出；tok/min 包含输入和缓存") {
                SegmentedPills(options: RateUnit.allCases, title: \.title, selection: $model.settings.rateUnit)
            }
        }
        SettingsCard("启动") {
            SettingsToggle(
                "登录时自动启动", detail: loginError, isOn: Binding(get: { launchesAtLogin }, set: setLaunchAtLogin))
        }
        UpdateSettings(updates: model.updates, isAutomatic: $model.settings.checksForUpdates)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "设置失败：\(error.localizedDescription)"
        }
        launchesAtLogin = SMAppService.mainApp.status == .enabled
    }
}

private struct UpdateSettings: View {
    let updates: UpdateModel
    @Binding var isAutomatic: Bool

    var body: some View {
        SettingsCard("关于") {
            SettingsRow(Self.version, detail: status) { buttons }
            if updates.current != nil {
                RowSeparator()
                SettingsToggle("自动检查更新", detail: "每天从 GitHub 检查一次", isOn: $isAutomatic)
            }
        }
    }

    /// 打包时写入的完整版本，例如 `0.2.0`，或者带有提交编号的 `0.2.0-3-g1a2b3c4`
    private static let version = "Tiquota " + (Bundle.main.object(forInfoDictionaryKey: "TiquotaRevision") as? String ?? "开发版")

    private var status: String? {
        switch updates.phase {
        case .idle: nil
        case .checking: "正在检查更新…"
        case .upToDate: "已是最新版本"
        case .available(let release): "新版本 \(release.version) 可以安装，完成后自动重新打开"
        case .installing(let release): "正在下载并安装 \(release.version)…"
        case .failed(let reason, _): reason
        }
    }

    @ViewBuilder private var buttons: some View {
        if let release = updates.available {
            let hasFailed = updates.phase != .available(release)
            Button(hasFailed ? "下载页" : "更新内容") { NSWorkspace.shared.open(release.page) }.buttonStyle(TextPillStyle())
            Button(hasFailed ? "重试" : "立即更新") { Task { await updates.install(release) } }.buttonStyle(TextPillStyle())
        } else if updates.current != nil {
            Button("检查更新") { Task { await updates.check() } }.buttonStyle(TextPillStyle()).disabled(updates.isBusy)
        } else {
            Link("项目主页", destination: URL(string: "https://github.com/Marsdlc/tiquota")!).buttonStyle(TextPillStyle())
        }
    }
}

private struct ProviderSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 10) { ForEach(model.providers) { card($0) } }
        HStack {
            Text("停用的工具不显示，日志仍会统计").font(.system(size: 11)).foregroundStyle(.dimmed)
            Spacer()
            Button("全部检查") { model.refresh() }.buttonStyle(TextPillStyle())
                .disabled(model.enabledProviders.isEmpty || model.enabledProviders.contains { model.states[$0]?.isRefreshing == true })
        }
        .padding(.horizontal, 6)
    }

    private func card(_ provider: ProviderDescriptor) -> some View {
        let isEnabled = !model.settings.disabledProviders.contains(provider.id)
        return SettingsCard {
            HStack(spacing: 8) {
                ProviderIcon(provider: provider.id, size: 17).foregroundStyle(ProviderIcon.tint(provider.id))
                Text(provider.displayName).fontWeight(.semibold)
                status(model.states[provider.id], isEnabled: isEnabled)
                Spacer(minLength: 8)
                Toggle(provider.displayName, isOn: self.isEnabled(provider.id)).toggleStyle(GlassToggleStyle())
            }
            .padding(.vertical, 8).frame(minHeight: 42)
            if isEnabled {
                RowSeparator()
                SettingsRow("刷新间隔") {
                    PillPicker(
                        title: "\(provider.displayName) 刷新间隔",
                        options: [(nil, "跟随通用设置")] + RefreshInterval.allCases.map { (Optional($0), $0.title) },
                        selection: interval(provider.id))
                }
                RowSeparator()
                SettingsRow("\(provider.command) 路径") {
                    let path = model.settings.executablePaths[provider.id]
                    Text(path.map { DisplayText.path($0) } ?? "自动查找").foregroundStyle(.dimmed)
                        .lineLimit(1).truncationMode(.middle).help(path ?? "")
                    if path != nil {
                        Button("恢复自动") { model.settings.executablePaths[provider.id] = nil }.buttonStyle(TextPillStyle())
                    }
                    Button("选择…") { choosePath(for: provider) }.buttonStyle(TextPillStyle())
                }
            }
        }
    }

    @ViewBuilder private func status(_ state: QuotaState?, isEnabled: Bool) -> some View {
        if !isEnabled {
            StatusLabel(text: "已停用", level: nil)
        } else if let state, !state.isRefreshing {
            if let error = state.error {
                StatusLabel(text: error.localizedDescription, level: .warning).lineLimit(2).help(error.localizedDescription)
            } else if state.lastAttemptAt != nil {
                StatusLabel(text: "正常", level: .normal)
            } else {
                StatusLabel(text: "尚未查询", level: nil)
            }
        } else {
            StatusLabel(text: "正在查询…", level: nil)
        }
    }

    private func isEnabled(_ id: ProviderID) -> Binding<Bool> {
        Binding(get: { !model.settings.disabledProviders.contains(id) }, set: { enabled in
            if enabled { model.settings.disabledProviders.remove(id) } else { model.settings.disabledProviders.insert(id) }
        })
    }

    private func interval(_ id: ProviderID) -> Binding<RefreshInterval?> {
        Binding(get: { model.settings.refresh.overrides[id] }, set: { model.settings.refresh.overrides[id] = $0 })
    }

    private func choosePath(for provider: ProviderDescriptor) {
        let panel = NSOpenPanel()
        panel.message = "选择 \(provider.command) 可执行文件"
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        // 保留符号链接的路径，CLI 升级后仍然有效
        panel.resolvesAliases = false
        if panel.runModal() == .OK, let url = panel.url { model.settings.executablePaths[provider.id] = url.path }
    }
}

private struct AlertSettings: View {
    @Bindable var model: AppModel
    let notifier: SystemNotifier
    @State private var permission = SystemNotifier.Permission.notRequested

    var body: some View {
        SettingsCard {
            SettingsToggle("额度提醒", detail: "同一个周期里，每一档只提醒一次", isOn: $model.settings.alertsEnabled)
        }
        .task { await updatePermission() }
        // 从系统设置回来后更新
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await updatePermission() }
        }
        if model.settings.alertsEnabled {
            SettingsCard("什么时候提醒") {
                SettingsRow("剩余额度低于") {
                    HStack(spacing: 5) { ForEach(AppSettings.thresholdOptions, id: \.self) { threshold($0) } }
                }
                RowSeparator()
                SettingsToggle("额度恢复时", detail: "只通知之前提醒过的额度", isOn: $model.settings.alertsOnRecovery)
            }
            SettingsCard("提醒方式") {
                SettingsToggle(
                    "灵动岛", detail: model.hasIsland ? "从刘海展开 6 秒，不需要系统权限" : "当前没有带刘海的屏幕，请使用系统通知",
                    isOn: $model.settings.alertsInIsland)
                RowSeparator()
                SettingsToggle(
                    "系统通知", detail: "适合外接屏或离开电脑时，首次开启会请求权限",
                    isOn: Binding(get: { model.settings.alertsInSystem }, set: setSystem))
                if model.settings.alertsInSystem, let problem {
                    RowSeparator()
                    HStack {
                        StatusLabel(text: problem, level: .warning)
                        Spacer(minLength: 8)
                        if permission == .denied {
                            Button("打开系统设置") { SystemNotifier.openSystemSettings() }.buttonStyle(TextPillStyle())
                        }
                    }
                    .padding(.vertical, 8).frame(minHeight: 42)
                }
            }
            HStack {
                Spacer()
                Button("试一下") { model.onTestAlert() }.buttonStyle(TextPillStyle()).disabled(!canTest)
            }
            .padding(.horizontal, 6)
        }
    }

    private func threshold(_ value: Int) -> some View {
        let isSelected = model.settings.alertThresholds.contains(value)
        return Button(value == 0 ? "用完" : "\(value)%") {
            if isSelected { model.settings.alertThresholds.remove(value) } else { model.settings.alertThresholds.insert(value) }
        }
        .buttonStyle(SegmentButtonStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var problem: String? {
        switch permission {
        case .allowed: nil
        case .denied: "系统没有允许 Tiquota 发送通知"
        case .notRequested: "还没有获得通知权限，请重新开启"
        case .unavailable: "当前的运行方式不支持系统通知"
        }
    }

    private var canTest: Bool {
        !model.enabledProviders.isEmpty && (model.settings.alertsInIsland && model.hasIsland
            || model.settings.alertsInSystem && permission == .allowed)
    }

    private func setSystem(_ enabled: Bool) {
        model.settings.alertsInSystem = enabled
        guard enabled else { return }
        Task {
            permission = await notifier.requestPermission()
            // 等待授权期间没有发出的提醒，现在补发
            if permission == .allowed { model.onAlertsChanged() }
        }
    }

    private func updatePermission() async {
        let old = permission
        permission = await notifier.permission()
        if permission == .allowed, old != .allowed { model.onAlertsChanged() }
    }
}

private struct DataSettings: View {
    let model: AppModel

    var body: some View {
        let storage = model.storage
        HStack(alignment: .top, spacing: 8) {
            Statistic(title: "占用空间", value: storage.map { $0.bytes.formatted(.byteCount(style: .file)) } ?? "—")
            Statistic(title: "用量记录", value: storage.map { $0.requests.formatted() } ?? "—")
            Statistic(title: "会话日志", value: storage.map { $0.logFiles.formatted() } ?? "—")
        }
        .padding(.horizontal, 6)
        .task(id: model.usageVersion) { await model.loadStorage() }
        SettingsCard {
            if let problem = model.problem {
                SettingsRow("数据库") { StatusLabel(text: problem, level: .warning).textSelection(.enabled) }
                RowSeparator()
            }
            SettingsRow("最早记录") { Text(storage?.earliest.map(Self.day) ?? "—").foregroundStyle(.dimmed) }
            RowSeparator()
            SettingsRow("日志状态") {
                if storage == nil {
                    StatusLabel(text: "—", level: nil)
                } else if model.unreadableFiles > 0 {
                    StatusLabel(text: "\(model.unreadableFiles.formatted()) 个文件无法读取", level: .warning)
                } else {
                    StatusLabel(text: "全部可读取", level: .normal)
                }
            }
            RowSeparator()
            SettingsRow("数据库文件") {
                Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.databaseURL]) }
                    .buttonStyle(TextPillStyle())
            }
        }
        SettingsCard("维护") {
            SettingsRow("重新扫描", detail: rescanDetail) {
                if model.isRescanning { ProgressView().controlSize(.small) }
                Button("重新扫描") { Task { await model.rescan() } }.buttonStyle(TextPillStyle()).disabled(!model.canRescan)
            }
        }
        Text("只保存 token 数、时间、模型、会话编号和项目路径，不保存对话内容。")
            .font(.system(size: 11)).foregroundStyle(.dimmed).padding(.horizontal, 6)
    }

    private var rescanDetail: String {
        model.isRescanning ? "正在读取全部日志…" : model.rescanResult ?? "从头读取全部日志，已删除日志的统计会保留"
    }

    private static func day(_ date: Date) -> String {
        let parts = Calendar.local.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)年\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }
}
