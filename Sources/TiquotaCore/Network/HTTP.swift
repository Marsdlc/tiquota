import Foundation

public enum HTTP {
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    /// - Parameter timeout: 整个请求最长的时间，包括下载内容
    public static func fetch(
        _ request: URLRequest, timeout: TimeInterval = 60, environment: CommandEnvironment = .shared
    ) async throws -> (Data, HTTPURLResponse) {
        // URLSession 不读取代理环境变量，这里按登录 shell 的设置配置，与各家 CLI 保持一致
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = timeout
        configuration.connectionProxyDictionary = ProxySettings.dictionary(
            from: await environment.proxies(), for: request.url?.host() ?? "")
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, response)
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
