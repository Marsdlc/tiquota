import Foundation

/// 查价用的只读快照。按来源优先级查找，靠前的来源优先。
public struct PricingCatalog: Sendable {
    public struct Match: Sendable, Equatable {
        public let price: ModelPrice
        /// 价格版本，例如 `litellm@2026-12-30`，与成本一起保存
        public let revision: String
        public let source: PriceTable.Source
    }

    public let tables: [PriceTable]
    private let index: [String: Match]

    public init(tables: [PriceTable]) {
        self.tables = tables
        var index: [String: Match] = [:]
        for table in tables {
            let day = table.fetchedAt.formatted(.iso8601.year().month().day())
            for price in table.models {
                let key = Self.key(price.vendor, price.model)
                if index[key] == nil {
                    index[key] = Match(price: price, revision: "\(table.source.rawValue)@\(day)", source: table.source)
                }
            }
        }
        self.index = index
    }

    /// 实际生效的全部价格，每个模型一条，按供应商和名称排列。
    public var prices: [Match] {
        index.values.sorted { ($0.price.vendor, $0.price.model) < ($1.price.vendor, $1.price.model) }
    }

    /// 精确匹配模型名，只允许去掉 `[1m]` 这类后缀和末尾的日期，不做模糊匹配。
    public func match(model: String, vendors: [String]) -> Match? {
        func find(_ name: String) -> Match? {
            for vendor in vendors { if let match = index[Self.key(vendor, name)] { return match } }
            return nil
        }
        // 每条响应都要查价，大多数名称不需要处理，只在有后缀时才用正则表达式
        let plain = model.hasSuffix("]") ? model.replacing(/\[[^\]]*\]$/, with: "") : model
        if let match = find(plain) { return match }
        guard plain.last?.isNumber == true else { return nil }
        let undated = plain.replacing(/-(\d{8}|\d{4}-\d{2}-\d{2})$/, with: "")
        return undated == plain ? nil : find(undated)
    }

    /// 返回 nil 表示未定价，不能当作 0。
    public func cost(
        model: String, tokens: TokenCounts, tags: [String], vendors: [String]
    ) -> (usd: Double, revision: String)? {
        guard let match = match(model: model, vendors: vendors),
              let usd = match.price.cost(of: tokens, tags: tags) else { return nil }
        return (usd, match.revision)
    }

    private static func key(_ vendor: String, _ model: String) -> String { vendor + "/" + model }

    /// 随应用打包的备用价格，由 scripts/update-pricing.sh 生成。
    public static let bundledTable: PriceTable = {
        let data = Data(PackageResources.pricing_fallback_json)
        guard let table = try? JSONDecoder.pricing.decode(PriceTable.self, from: data)
        else { return PriceTable(source: .bundled, fetchedAt: .distantPast, models: []) }
        return PriceTable(source: .bundled, fetchedAt: table.fetchedAt, models: table.models)
    }()
}

extension JSONDecoder {
    static var pricing: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension JSONEncoder {
    public static var pricing: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
