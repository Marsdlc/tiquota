import AppKit
import SwiftUI
import TiquotaCore
import TiquotaProviders

/// 工具的标志。使用应用包里的单色图标；没有打包图标时，改用几何图形。
///
/// 这些标志是各公司的商标，只随安装包提供，不在仓库里，见 docs/DEVELOPMENT.md 第 14 节。
struct ProviderIcon: View {
    let provider: ProviderID
    var size: CGFloat = 13

    /// 图表里各家的颜色。三种颜色在色觉障碍下也能区分，修改时要重新校验
    static func seriesColor(_ provider: ProviderID) -> Color {
        switch provider {
        case .claude: Color(hex: 0xD0714A)
        case .codex: Color(hex: 0x3F7FD6)
        case .antigravity: Color(hex: 0x1FA58F)
        default: Color(hex: 0x7C7C88)
        }
    }

    /// 深色面板上使用的颜色
    static func tint(_ provider: ProviderID) -> Color { provider == .claude ? Color(hex: 0xE08763) : .white }

    var body: some View {
        Group {
            if let image = Self.image(for: provider) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                shape
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var shape: some View {
        switch provider {
        case .claude: Circle().padding(size * 0.12)
        case .codex: RoundedRectangle(cornerRadius: size * 0.14).padding(size * 0.16)
        case .antigravity: Triangle().padding(size * 0.1)
        default: Circle().stroke(lineWidth: 1.5).padding(size * 0.16)
        }
    }

    private struct Triangle: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.midX, y: rect.minY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.closeSubpath()
            }
        }
    }

    @MainActor private static var cache: [ProviderID: NSImage?] = [:]
    /// 图标目录。测试时可以指定。
    @MainActor static var directory = Bundle.main.resourceURL?.appending(path: "ProviderIcons") {
        didSet { cache = [:] }
    }

    @MainActor private static func image(for provider: ProviderID) -> NSImage? {
        if let cached = cache[provider] { return cached }
        let file = directory?.appending(path: provider.rawValue + ".svg")
        let image = file.flatMap { try? Data(contentsOf: $0) }.flatMap(NSImage.init(data:))
        image?.isTemplate = true
        cache[provider] = image
        return image
    }
}
