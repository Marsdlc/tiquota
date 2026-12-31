import AppKit
import ServiceManagement
import SwiftUI
import TiquotaCore

enum SettingsTab { case general, providers, alerts, data }

struct SettingsView: View {
    @Bindable var model: AppModel
    let notifier: SystemNotifier
    @State var tab = SettingsTab.general

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(model: model).tabItem { Label("通用", systemImage: "gearshape") }.tag(SettingsTab.general)
            ProviderSettings(model: model).tabItem { Label("工具", systemImage: "terminal") }.tag(SettingsTab.providers)
            AlertSettings(model: model, notifier: notifier).tabItem { Label("提醒", systemImage: "bell") }.tag(SettingsTab.alerts)
            DataSettings(model: model).tabItem { Label("数据", systemImage: "internaldrive") }.tag(SettingsTab.data)
        }
        .frame(width: 460, height: 500)
    }
}

private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @State private var launchesAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("额度") {
                Picker("刷新间隔", selection: $model.settings.refresh.global) {
                    ForEach(RefreshInterval.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Section("灵动岛") {
                Picker("收起时的内容", selection: $model.settings.usesBothWings) {
                    Text("只在刘海左侧").tag(false)
                    Text("刘海两侧").tag(true)
                }
                Text("放在两侧时，右边可能挡住菜单栏图标。").font(.caption).foregroundStyle(.secondary)
                Toggle("鼠标移到刘海时自动展开", isOn: $model.settings.expandsOnHover)
                Text("关闭后，点击刘海展开。没有刘海的屏幕使用菜单栏图标。").font(.caption).foregroundStyle(.secondary)
            }
            Section("速率") {
                Toggle("在刘海旁或菜单栏显示速率", isOn: $model.settings.showsRateInMenuBar)
                Picker("单位", selection: $model.settings.rateUnit) {
                    ForEach(RateUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("tok/s 只算输出；tok/min 包含输入和缓存。").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle("登录时自动启动", isOn: Binding(get: { launchesAtLogin }, set: setLaunchAtLogin))
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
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

private struct ProviderSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            ForEach(model.providers) { provider in
                Section {
                    Toggle(isOn: isEnabled(provider.id)) {
                        HStack(spacing: 6) {
                            ProviderIcon(provider: provider.id, size: 14)
                            Text(provider.displayName).fontWeight(.medium)
                        }
                    }
                    if !model.settings.disabledProviders.contains(provider.id) {
                        Picker("刷新间隔", selection: interval(provider.id)) {
                            Text("跟随通用设置").tag(RefreshInterval?.none)
                            ForEach(RefreshInterval.allCases, id: \.self) { Text($0.title).tag(RefreshInterval?.some($0)) }
                        }
                        LabeledContent("\(provider.command) 路径") {
                            HStack {
                                Text(model.settings.executablePaths[provider.id] ?? "自动查找")
                                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                if model.settings.executablePaths[provider.id] != nil {
                                    Button("恢复自动") { model.settings.executablePaths[provider.id] = nil }
                                }
                                Button("选择…") { choosePath(for: provider) }
                            }
                        }
                        status(model.states[provider.id])
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func status(_ state: QuotaState?) -> some View {
        LabeledContent("状态") {
            HStack {
                statusText(state)
                if let state {
                    Button("检查") { model.refresh(state.provider) }.disabled(state.isRefreshing)
                }
            }
        }
    }

    @ViewBuilder private func statusText(_ state: QuotaState?) -> some View {
        Group {
            if let state, !state.isRefreshing {
                if let error = state.error {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if state.lastAttemptAt != nil {
                    Label("正常", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else {
                    Text("尚未查询").foregroundStyle(.secondary)
                }
            } else {
                Text("正在查询…").foregroundStyle(.secondary)
            }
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
