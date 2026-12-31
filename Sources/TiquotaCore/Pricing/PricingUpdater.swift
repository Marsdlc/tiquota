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

    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let endpoints: [(PriceTable.Source, URL)] = [
        (.liteLLM, URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!),
        (.modelsDev, URL(string: "https://models.dev/api.json")!),
    ]
    static let maximumAge: TimeInterval = 24 * 60 * 60

    private let directory: URL
    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private var tables: [PriceTable.Source: PriceTable] = [:]
    private var lastCheck: [PriceTable.Source: Date] = [:]

    public init(directory: URL, environment: CommandEnvironment = .shared) {
        self.init(directory: directory, now: { Date() }, fetch: { request in
            // URLSession 不读取代理环境变量，这里按登录 shell 的设置配置，与各家 CLI 保持一致
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForResource = 60
            configuration.connectionProxyDictionary = ProxySettings.dictionary(
                from: await environment.proxies(), for: request.url?.host() ?? "")
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, response)
        })
    }

    init(directory: URL, now: @escaping @Sendable () -> Date, fetch: @escaping Fetch) {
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

enum ProxySettings {
    /// 把 `https_proxy` 这类变量转换成 URLSession 访问 `target` 时的代理设置。
    /// 没有代理时返回 nil，使用系统设置；`target` 在 `no_proxy` 中时返回空字典，直接连接。
    static func dictionary(from variables: [String: String], for target: String) -> [AnyHashable: Any]? {
        func value(_ names: String...) -> URL? {
            names.lazy.compactMap { variables[$0] }.first.flatMap {
                URL(string: $0.contains("://") ? $0 : "http://" + $0)
            }
        }
        guard let proxy = value("https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"),
              let host = proxy.host(), !host.isEmpty else { return nil }
        if bypasses(target.lowercased(), list: variables["no_proxy"] ?? variables["NO_PROXY"] ?? "") { return [:] }
        if proxy.scheme?.hasPrefix("socks") == true {
            return [
                kCFNetworkProxiesSOCKSEnable: 1, kCFNetworkProxiesSOCKSProxy: host,
                kCFNetworkProxiesSOCKSPort: proxy.port ?? 1080,
            ]
        }
        return [
            kCFNetworkProxiesHTTPSEnable: 1, kCFNetworkProxiesHTTPSProxy: host,
            kCFNetworkProxiesHTTPSPort: proxy.port ?? 80,
        ]
    }

    /// 条目可以是 `*`、完整域名，或 `.example.com`、`*.example.com` 这样的后缀；`example.com` 也包含其子域名。
    private static func bypasses(_ target: String, list: String) -> Bool {
        list.lowercased().split(whereSeparator: { $0 == "," || $0.isWhitespace }).contains { entry in
            if entry == "*" { return true }
            let host = entry.split(separator: ":").first ?? entry
            let domain = host.drop { $0 == "*" || $0 == "." }
            return !domain.isEmpty && (target == domain || target.hasSuffix("." + domain))
        }
    }
}
