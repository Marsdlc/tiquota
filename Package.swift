// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Tiquota",
    platforms: [.macOS(.v14)],
    targets: [
        // 数据模型、子进程、调度；不依赖任何一家工具，也不依赖 UI
        .target(name: "TiquotaCore"),
        // 各家工具的接入实现
        .target(name: "TiquotaProviders", dependencies: ["TiquotaCore"]),
        // 命令行工具，用于在没有界面时查看和验证数据
        .executableTarget(name: "tiquotactl", dependencies: ["TiquotaProviders"]),
        .testTarget(name: "TiquotaCoreTests", dependencies: ["TiquotaCore"]),
        .testTarget(name: "TiquotaProvidersTests", dependencies: ["TiquotaProviders", "TiquotaCore"]),
    ]
)
