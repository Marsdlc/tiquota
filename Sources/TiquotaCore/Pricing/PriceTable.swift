import Foundation

public enum PriceTableError: Error, Equatable {
    case invalid(String)
}

/// 一个来源的完整价格表，已经换算成统一格式。
public struct PriceTable: Sendable, Equatable, Codable {
    public enum Source: String, Sendable, Codable {
        case liteLLM = "litellm"
        case modelsDev = "models.dev"
        case bundled = "内置"
    }

    /// 只保留这些供应商的官方价格
    static let vendors: Set<String> = ["anthropic", "openai", "gemini"]

    public let source: Source
    public let fetchedAt: Date
    public var etag: String?
    public let models: [ModelPrice]

    public init(source: Source, fetchedAt: Date, etag: String? = nil, models: [ModelPrice]) {
        self.source = source
        self.fetchedAt = fetchedAt
        self.etag = etag
        self.models = models
    }

    /// 替换旧数据之前的检查，避免上游出错时把价格清空或写坏。
    public func validate() throws {
        for vendor in ["anthropic", "openai"] where !models.contains(where: { $0.vendor == vendor }) {
            throw PriceTableError.invalid("缺少 \(vendor) 的模型")
        }
        if let bad = models.first(where: { !$0.isValid }) {
            throw PriceTableError.invalid("\(bad.model) 的价格不合理")
        }
    }

    // MARK: - LiteLLM

    /// 单位是美元 / token；分档和服务等级写在字段名后缀里，
    /// 例如 `input_cost_per_token_above_272k_tokens_priority`。
    public static func parseLiteLLM(_ data: Data, fetchedAt: Date, etag: String? = nil) throws -> PriceTable {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PriceTableError.invalid("LiteLLM 格式不符")
        }
        var models: [ModelPrice] = []
        for (name, value) in root {
            guard let entry = value as? [String: Any],
                  let vendor = entry["litellm_provider"] as? String, vendors.contains(vendor),
                  let mode = entry["mode"] as? String, ["chat", "responses"].contains(mode),
                  let base = liteLLMSchedule(entry, suffix: "")
            else { continue }
            // Gemini 的名称带有 `gemini/` 前缀；其他含斜杠的不是官方模型名
            let model = name.hasPrefix(vendor + "/") ? String(name.dropFirst(vendor.count + 1)) : name
            guard !model.contains("/") else { continue }

            var variants: [String: PriceSchedule] = [:]
            for tag in ["priority", "flex", "batches"] {
                if let schedule = liteLLMSchedule(entry, suffix: "_" + tag) {
                    variants[tag == "batches" ? "batch" : tag] = schedule
                }
            }
            var multipliers: [String: Double] = [:]
            let extra = entry["provider_specific_entry"] as? [String: Any] ?? [:]
            for tag in ["fast", "us"] { multipliers[tag] = (extra[tag] as? NSNumber)?.doubleValue }
            models.append(ModelPrice(
                vendor: vendor, model: model, standard: base, variants: variants, multipliers: multipliers))
        }
        return PriceTable(source: .liteLLM, fetchedAt: fetchedAt, etag: etag, models: sorted(models))
    }

    private static func liteLLMSchedule(_ entry: [String: Any], suffix: String) -> PriceSchedule? {
        func rate(_ field: String, _ tier: String = "") -> Double? {
            (entry[field + tier + suffix] as? NSNumber).map { perMillion($0.doubleValue) }
        }
        guard let input = rate("input_cost_per_token"), let output = rate("output_cost_per_token") else { return nil }
        let base = PriceRates(
            input: input, output: output,
            cacheRead: rate("cache_read_input_token_cost"),
            cacheWrite: rate("cache_creation_input_token_cost"),
            cacheWrite1h: rate("cache_creation_input_token_cost_above_1hr")
        )
        let prefix = "input_cost_per_token_above_", ending = "k_tokens" + suffix
        let tiers = entry.keys.compactMap { key -> PriceSchedule.Tier? in
            guard key.hasPrefix(prefix), key.hasSuffix(ending),
                  let thousands = Int(key.dropFirst(prefix.count).dropLast(ending.count)),
                  let input = rate("input_cost_per_token", "_above_\(thousands)k_tokens") else { return nil }
            let tier = "_above_\(thousands)k_tokens"
            return PriceSchedule.Tier(above: thousands * 1000, rates: PriceRates(
                input: input,
                output: rate("output_cost_per_token", tier) ?? output,
                cacheRead: rate("cache_read_input_token_cost", tier) ?? base.cacheRead,
                cacheWrite: rate("cache_creation_input_token_cost", tier) ?? base.cacheWrite,
                cacheWrite1h: rate("cache_creation_input_token_cost_above_1hr", tier) ?? base.cacheWrite1h
            ))
        }
        return PriceSchedule(base: base, tiers: tiers)
    }

    // MARK: - models.dev

    /// 单位是美元 / 百万 token。没有 1 小时缓存写入价和服务等级价。
    public static func parseModelsDev(_ data: Data, fetchedAt: Date, etag: String? = nil) throws -> PriceTable {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PriceTableError.invalid("models.dev 格式不符")
        }
        var models: [ModelPrice] = []
        for (name, vendor) in [("anthropic", "anthropic"), ("openai", "openai"), ("google", "gemini")] {
            let entries = (root[name] as? [String: Any])?["models"] as? [String: Any] ?? [:]
            for (model, value) in entries {
                guard let cost = (value as? [String: Any])?["cost"] as? [String: Any],
                      let base = modelsDevRates(cost, vendor: vendor, fallback: nil) else { continue }
                let tiers = (cost["tiers"] as? [[String: Any]] ?? []).compactMap { entry -> PriceSchedule.Tier? in
                    guard let tier = entry["tier"] as? [String: Any], tier["type"] as? String == "context",
                          let size = (tier["size"] as? NSNumber)?.intValue,
                          let rates = modelsDevRates(entry, vendor: vendor, fallback: base) else { return nil }
                    return PriceSchedule.Tier(above: size, rates: rates)
                }
                models.append(ModelPrice(
                    vendor: vendor, model: model, standard: PriceSchedule(base: base, tiers: tiers)))
            }
        }
        return PriceTable(source: .modelsDev, fetchedAt: fetchedAt, etag: etag, models: sorted(models))
    }

    private static func modelsDevRates(_ cost: [String: Any], vendor: String, fallback: PriceRates?) -> PriceRates? {
        func rate(_ field: String) -> Double? { (cost[field] as? NSNumber)?.doubleValue }
        guard let input = rate("input") ?? fallback?.input, let output = rate("output") ?? fallback?.output
        else { return nil }
        return PriceRates(
            input: input, output: output,
            cacheRead: rate("cache_read") ?? fallback?.cacheRead,
            cacheWrite: rate("cache_write") ?? fallback?.cacheWrite,
            // Anthropic 的 1 小时缓存写入固定为输入价的 2 倍
            cacheWrite1h: vendor == "anthropic" ? input * 2 : nil
        )
    }

    // MARK: - 工具

    /// 去掉浮点误差，例如 4e-06 × 1e6 = 3.9999999999999996
    private static func perMillion(_ perToken: Double) -> Double {
        (perToken * 1e12).rounded() / 1e6
    }

    private static func sorted(_ models: [ModelPrice]) -> [ModelPrice] {
        models.sorted { ($0.vendor, $0.model) < ($1.vendor, $1.model) }
    }
}
