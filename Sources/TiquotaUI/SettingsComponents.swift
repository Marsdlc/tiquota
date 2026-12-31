import SwiftUI

/// 独立窗口的背景：深色液态玻璃，明细窗口和设置窗口共用。
struct WindowBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            if reduceTransparency {
                Color(hex: 0x16161E)
            } else {
                DarkGlass(shape: Rectangle())
            }
        }
        .ignoresSafeArea()
    }
}

/// 一组设置，标题在卡片外面。行与行之间用 `Separator` 隔开。
struct SettingsCard<Content: View>: View {
    var title: String?
    @ViewBuilder let content: Content
    private static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 15, style: .continuous) }

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.dimmed).padding(.leading, 6)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .padding(.horizontal, 14)
                .background(.white.opacity(0.035), in: Self.shape)
                .overlay(Self.shape.strokeBorder(EdgeHighlight.gradient.opacity(0.6), lineWidth: 0.7))
        }
    }
}

/// 一行设置：左边是名称和说明，右边是控件。
struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            SettingsLabel(title: title, detail: detail)
            Spacer(minLength: 0)
            control
        }
        .padding(.vertical, 8).frame(minHeight: 42)
    }
}

struct SettingsLabel: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).fontWeight(.medium)
            if let detail {
                Text(detail).font(.system(size: 11)).foregroundStyle(.dimmed).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// 带开关的一行。
struct SettingsToggle: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        SettingsRow(title, detail: detail) {
            Toggle(title, isOn: $isOn).toggleStyle(GlassToggleStyle())
        }
    }
}

/// 打开时为白色，与面板上选中的按钮一致。只画开关本身，名称用于朗读。
struct GlassToggleStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            Capsule().fill(.white.opacity(isOn ? 0.9 : 0.16))
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(isOn ? Color(hex: 0x1B1B26) : .white.opacity(0.75)).padding(2.5)
                }
                .frame(width: 34, height: 20)
                .contentShape(Capsule())
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isOn)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// 只有文字的胶囊按钮。
struct TextPillStyle: ButtonStyle {
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 12).frame(height: 24)
            .background(.white.opacity(configuration.isPressed ? 0.3 : isHovering ? 0.2 : 0.1), in: Capsule())
            .contentShape(Capsule())
            .pressEffect(configuration.isPressed, isHovering: isHovering)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { isHovering = $0 }
    }
}

/// 胶囊样式的下拉菜单。
struct PillPicker<Option: Hashable>: View {
    let title: String
    let options: [(value: Option, name: String)]
    @Binding var selection: Option

    var body: some View {
        let name = options.first { $0.value == selection }?.name ?? ""
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.name).tag($0.value) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Text(name)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11.5, weight: .medium)).fixedSize()
            .padding(.leading, 12).padding(.trailing, 10).frame(height: 24)
            .background(.white.opacity(0.1), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel(title).accessibilityValue(name)
    }
}

/// 表示状态的小圆点和文字。
struct StatusLabel: View {
    let text: String
    let level: PanelContent.Level?

    var body: some View {
        HStack(spacing: 5) {
            if let level { Circle().fill(level.color).frame(width: 6, height: 6) }
            Text(text).font(.system(size: 11)).foregroundStyle(.dimmed)
        }
        .accessibilityElement(children: .combine)
    }
}
