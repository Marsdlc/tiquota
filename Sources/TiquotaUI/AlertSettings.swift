import SwiftUI
import TiquotaCore

/// 设置的“提醒”页。
struct AlertSettings: View {
    @Bindable var model: AppModel
    let notifier: SystemNotifier
    @State private var permission = SystemNotifier.Permission.notRequested

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.settings.alertsEnabled) { label("额度提醒", "同一个周期里，每一档只提醒一次") }
            }
            if model.settings.alertsEnabled {
                Section("什么时候提醒") {
                    LabeledContent("剩余额度低于") {
                        HStack(spacing: 5) {
                            ForEach(AppSettings.thresholdOptions, id: \.self) { value in
                                let title = value == 0 ? "用完" : "\(value)%"
                                // 窗口不在前台时，系统的选中颜色很不明显，所以加上对勾
                                Toggle(isOn: isSelected(value)) {
                                    Text((isSelected(value).wrappedValue ? "✓ " : "") + title)
                                }
                                .toggleStyle(.button).accessibilityLabel(title)
                            }
                        }
                        .controlSize(.small)
                    }
                    Toggle(isOn: $model.settings.alertsOnRecovery) { label("额度恢复时", "只通知之前提醒过的额度") }
                }
                Section("提醒方式") {
                    Toggle(isOn: $model.settings.alertsInIsland) {
                        label("灵动岛", model.hasIsland ? "从刘海展开 6 秒，不需要系统权限" : "当前没有带刘海的屏幕，请使用系统通知")
                    }
                    Toggle(isOn: Binding(get: { model.settings.alertsInSystem }, set: setSystem)) {
                        label("系统通知", "适合外接屏或离开电脑时。首次开启会请求权限")
                    }
                    if model.settings.alertsInSystem, let problem {
                        HStack {
                            Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                            Spacer()
                            if permission == .denied { Button("打开系统设置") { SystemNotifier.openSystemSettings() } }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("试一下") { model.onTestAlert() }.disabled(!canTest)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await updatePermission() }
        // 从系统设置回来后更新
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await updatePermission() }
        }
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

    private func isSelected(_ value: Int) -> Binding<Bool> {
        Binding(get: { model.settings.alertThresholds.contains(value) }, set: { selected in
            if selected { model.settings.alertThresholds.insert(value) } else { model.settings.alertThresholds.remove(value) }
        })
    }
}

/// 设置的“数据”页。
struct DataSettings: View {
    let model: AppModel

    var body: some View {
        Form {
            Section("本地数据库") {
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                LabeledContent("占用空间", value: model.storage.map { $0.bytes.formatted(.byteCount(style: .file)) } ?? "—")
                LabeledContent("用量记录", value: model.storage.map { "\($0.requests.formatted()) 次请求" } ?? "—")
                LabeledContent("最早记录", value: model.storage?.earliest.map(Self.day) ?? "—")
                LabeledContent("会话日志", value: files)
                HStack {
                    Spacer()
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.databaseURL]) }
                }
            }
            Section {
                LabeledContent {
                    Button("重新扫描") { Task { await model.rescan() } }.disabled(!model.canRescan)
                } label: {
                    label("重新扫描", "从头读取全部日志。已删除日志的统计和历史成本会保留")
                }
                if model.isRescanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取全部日志…").foregroundStyle(.secondary)
                    }
                } else if let result = model.rescanResult {
                    Text(result).foregroundStyle(.secondary)
                }
            } header: {
                Text("维护")
            } footer: {
                Text("只保存 token 数、时间、模型、会话编号和项目路径，不保存对话内容。").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .task(id: model.usageVersion) { await model.loadStorage() }
    }

    private var files: String {
        guard let storage = model.storage else { return "—" }
        return "\(storage.logFiles.formatted()) 个文件，"
            + (model.unreadableFiles > 0 ? "\(model.unreadableFiles.formatted()) 个无法读取" : "全部可读取")
    }

    private static func day(_ date: Date) -> String {
        let parts = Calendar.local.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)年\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }
}

@MainActor private func label(_ title: String, _ detail: String) -> some View {
    VStack(alignment: .leading, spacing: 1) {
        Text(title)
        Text(detail).font(.caption).foregroundStyle(.secondary)
    }
}
