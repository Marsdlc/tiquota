import Foundation

/// 单价，单位为美元 / 百万 token。
public struct PriceRates: Sendable, Equatable, Codable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double?
    public var cacheWrite: Double?
    public var cacheWrite1h: Double?

    public init(
        input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil, cacheWrite1h: Double? = nil
    ) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.cacheWrite1h = cacheWrite1h
    }

    func cost(of tokens: TokenCounts) -> Double {
        // 没有单独的缓存价时，按普通输入计费
        let cacheWriteRate = cacheWrite ?? input
        let sum = Double(tokens.input) * input
            + Double(tokens.cacheRead) * (cacheRead ?? input)
            + Double(tokens.cacheWrite) * cacheWriteRate
            + Double(tokens.cacheWrite1h) * (cacheWrite1h ?? cacheWriteRate)
            + Double(tokens.output) * output
        return sum / 1_000_000
    }

    var isValid: Bool {
        [input, output, cacheRead ?? 0, cacheWrite ?? 0, cacheWrite1h ?? 0].allSatisfy { $0.isFinite && $0 >= 0 }
    }
}

/// 一套价目：基础价，以及超过指定上下文长度后的分档价。
public struct PriceSchedule: Sendable, Equatable, Codable {
    public struct Tier: Sendable, Equatable, Codable {
        /// 上下文超过这个 token 数时，整个请求按本档计费
        public var above: Int
        public var rates: PriceRates
    }

    public var base: PriceRates
    /// 按 `above` 从小到大排列
    public var tiers: [Tier]

    public init(base: PriceRates, tiers: [Tier] = []) {
        self.base = base
        self.tiers = tiers.sorted { $0.above < $1.above }
    }

    func rates(forContext context: Int) -> PriceRates {
        tiers.last { context > $0.above }?.rates ?? base
    }
}

public struct ModelPrice: Sendable, Equatable, Codable {
    public var vendor: String
    public var model: String
    public var standard: PriceSchedule
    /// 其他服务等级的价目，例如 `priority`、`flex`
    public var variants: [String: PriceSchedule]
    /// 在价目基础上再乘的倍数，例如 `fast`、`us`
    public var multipliers: [String: Double]

    public init(
        vendor: String, model: String, standard: PriceSchedule,
        variants: [String: PriceSchedule] = [:], multipliers: [String: Double] = [:]
    ) {
        self.vendor = vendor
        self.model = model
        self.standard = standard
        self.variants = variants
        self.multipliers = multipliers
    }

    /// 计算一次请求的成本。有无法识别的价格标记时返回 nil，不按标准价低估。
    public func cost(of tokens: TokenCounts, tags: [String]) -> Double? {
        var schedule = standard
        var factor = 1.0
        for tag in tags {
            if let variant = variants[tag] {
                schedule = variant
            } else if let multiplier = multipliers[tag] {
                factor *= multiplier
            } else {
                return nil
            }
        }
        return schedule.rates(forContext: tokens.context).cost(of: tokens) * factor
    }

    var isValid: Bool {
        ([standard] + variants.values).allSatisfy { $0.base.isValid && $0.tiers.allSatisfy(\.rates.isValid) }
            && multipliers.values.allSatisfy { $0.isFinite && $0 > 0 }
    }
}
