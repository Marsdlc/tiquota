import Foundation
import TiquotaCore

public enum RateUnit: String, Codable, Sendable, CaseIterable {
    case perSecond, perMinute

    var title: String { self == .perSecond ? "tok/s" : "tok/min" }
}

/// 用户设置。读取时缺少的字段使用默认值，方便以后增加选项。
public struct AppSettings: Codable, Equatable, Sendable {
    var refresh = RefreshPolicy()
    var disabledProviders: Set<ProviderID> = []
    var executablePaths: [ProviderID: String] = [:]
    var showsRateInMenuBar = true
    var rateUnit = RateUnit.perSecond
    var expandsOnHover = true
    /// 收起时刘海右侧也显示内容。菜单栏图标多时会被挡住，所以默认关闭
    var usesBothWings = false
    var alertsEnabled = true
    /// 剩余额度降到这些百分比时提醒，0 表示用完
    var alertThresholds: Set<Int> = [25, 10]
    var alertsOnRecovery = true
    var alertsInIsland = true
    var alertsInSystem = false

    /// 可以选择的阈值
    static let thresholdOptions = [50, 25, 10, 0]

    init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // 单个字段损坏时只丢弃这一项
        func read<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? values.decodeIfPresent(T.self, forKey: key)).flatMap { $0 } ?? fallback
        }
        refresh = read(.refresh, refresh)
        disabledProviders = read(.disabledProviders, disabledProviders)
        executablePaths = read(.executablePaths, executablePaths)
        showsRateInMenuBar = read(.showsRateInMenuBar, showsRateInMenuBar)
        rateUnit = read(.rateUnit, rateUnit)
        expandsOnHover = read(.expandsOnHover, expandsOnHover)
        usesBothWings = read(.usesBothWings, usesBothWings)
        alertsEnabled = read(.alertsEnabled, alertsEnabled)
        alertThresholds = read(.alertThresholds, alertThresholds)
        alertsOnRecovery = read(.alertsOnRecovery, alertsOnRecovery)
        alertsInIsland = read(.alertsInIsland, alertsInIsland)
        alertsInSystem = read(.alertsInSystem, alertsInSystem)
    }

    private static let key = "settings"

    static func load(from defaults: UserDefaults) -> AppSettings {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) } ?? AppSettings()
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

extension RefreshInterval {
    var title: String { self == .manual ? "手动" : "\(rawValue) 分钟" }
}
