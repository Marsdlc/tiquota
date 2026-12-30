// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Tiquota",
    platforms: [.macOS(.v14)],
    targets: [
        // zstd 解码器，只包含解压
        .target(name: "CZstd", exclude: ["LICENSE", "zstddeclib.inc"]),
        // 数据模型、子进程、调度、存储、价格；不依赖任何一家工具，也不依赖 UI
        .target(
            name: "TiquotaCore", dependencies: ["CZstd"],
            // 直接编译进程序，不依赖单独的资源包
            resources: [.embedInCode("Resources/pricing-fallback.json")]),
        // 各家工具的接入实现
        .target(name: "TiquotaProviders", dependencies: ["TiquotaCore"]),
        // 界面和应用状态，拆成库以便测试
        .target(name: "TiquotaUI", dependencies: ["TiquotaProviders"]),
        // 菜单栏应用，只有入口
        .executableTarget(name: "Tiquota", dependencies: ["TiquotaUI"]),
        // 命令行工具，用于在没有界面时查看和验证数据
        .executableTarget(name: "tiquotactl", dependencies: ["TiquotaProviders"]),
        .testTarget(name: "TiquotaCoreTests", dependencies: ["TiquotaCore"]),
        .testTarget(name: "TiquotaProvidersTests", dependencies: ["TiquotaProviders", "TiquotaCore"]),
        .testTarget(name: "TiquotaUITests", dependencies: ["TiquotaUI", "TiquotaCore", "TiquotaProviders"]),
    ]
)
