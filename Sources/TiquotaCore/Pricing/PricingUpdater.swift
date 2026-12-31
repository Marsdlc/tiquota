import Foundation

/// 下载并缓存价格表。任何一步失败都继续使用上次的有效版本。
public actor PricingUpdater {
    public struct Outcome: Sendable, Equatable {
        public enum Result: Sendable, Equatable {
            case updated
            case unchanged
            case failed(String)
        }
        public let source: PriceTable.Source
        public let result: Result
    }

    static let endpoints: [(PriceTable.Source, URL)] = [
        (.liteLLM, URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!),
        (.modelsDev, URL(string: "https://models.dev/api.json")!),
    ]
    static let maximumAge: TimeInterval = 24 * 60 * 60

    private let directory: URL
    private let fetch: HTTP.Fetch
    private let now: @Sendable () -> Date
    private var tables: [PriceTable.Source: PriceTable] = [:]
    private var lastCheck: [PriceTable.Source: Date] = [:]

    public init(directory: URL, environment: CommandEnvironment = .shared) {
        self.init(directory: directory, now: { Date() }, fetch: { try await HTTP.fetch($0, environment: environment) })
    }

    init(directory: URL, now: @escaping @Sendable () -> Date, fetch: @escaping HTTP.Fetch) {
        self.directory = directory
        self.now = now
        self.fetch = fetch
        for (source, _) in Self.endpoints {
            let file = Self.cacheFile(source, in: directory)
            guard let data = try? Data(contentsOf: file),
                  let table = try? JSONDecoder.pricing.decode(PriceTable.self, from: data) else { continue }
            tables[source] = table
            // 文件修改时间就是上次确认有效的时间
            lastCheck[source] = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
        }
    }

    public var catalog: PricingCatalog {
        PricingCatalog(tables: Self.endpoints.compactMap { tables[$0.0] } + [PricingCatalog.bundledTable])
    }

    /// 最近一次确认价格有效的时间。只有内置价格时为 nil。
    public var checkedAt: Date? { lastCheck.values.max() }

    /// 更新超过 24 小时的价格表。`force` 为 true 时立即更新全部。
    @discardableResult
    public func refresh(force: Bool = false) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for (source, url) in Self.endpoints {
            if !force, let last = lastCheck[source], now().timeIntervalSince(last) < Self.maximumAge { continue }
            outcomes.append(Outcome(source: source, result: await update(source, from: url)))
        }
        return outcomes
    }

    private func update(_ source: PriceTable.Source, from url: URL) async -> Outcome.Result {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        // 使用通用名称，不向外部服务暴露应用信息
        request.setValue("pricing-client/1.0", forHTTPHeaderField: "User-Agent")
        if let etag = tables[source]?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        do {
            let (data, response) = try await fetch(request)
            let time = now()
            if response.statusCode == 304, let current = tables[source] {
                try save(current)
                lastCheck[source] = time
                return .unchanged
            }
            guard response.statusCode == 200 else { return .failed("HTTP \(response.statusCode)") }
            let etag = response.value(forHTTPHeaderField: "ETag")
            let table = switch source {
            case .liteLLM: try PriceTable.parseLiteLLM(data, fetchedAt: time, etag: etag)
            case .modelsDev: try PriceTable.parseModelsDev(data, fetchedAt: time, etag: etag)
            case .bundled: throw PriceTableError.invalid("内置价格不能更新")
            }
            try table.validate()
            try save(table)
            tables[source] = table
            lastCheck[source] = time
            return .updated
        } catch let PriceTableError.invalid(reason) {
            return .failed(reason)
        } catch let error as URLError {
            return .failed("网络请求失败（\(error.code.rawValue)）")
        } catch {
            return .failed("格式无法识别或无法保存")
        }
    }

    private func save(_ table: PriceTable) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder.pricing.encode(table).write(to: Self.cacheFile(table.source, in: directory), options: .atomic)
    }

    private static func cacheFile(_ source: PriceTable.Source, in directory: URL) -> URL {
        directory.appending(path: "pricing-\(source.rawValue).json")
    }
}
