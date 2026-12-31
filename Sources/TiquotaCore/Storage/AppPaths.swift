import Foundation

/// 应用和命令行工具共用的数据位置。
public enum AppPaths {
    /// 可以用 `TIQUOTA_DATA_DIR` 指定，方便测试时不影响正式数据。
    public static var dataDirectory: URL {
        ProcessInfo.processInfo.environment["TIQUOTA_DATA_DIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? URL.applicationSupportDirectory.appending(path: "Tiquota", directoryHint: .isDirectory)
    }

    public static var databaseURL: URL { dataDirectory.appending(path: "tiquota.sqlite") }

    public static func openStore() throws -> UsageStore { try UsageStore(url: databaseURL) }

    public static func pricingUpdater() -> PricingUpdater { PricingUpdater(directory: dataDirectory) }
}
