import Foundation

/// 正式版本号，只有三段数字，例如 `0.3.0`。
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    private let parts: [Int]

    public init?(_ text: String) {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        parts = fields.compactMap { $0.allSatisfy(\.isASCIIDigit) ? Int($0) : nil }
        guard fields.count == 3, parts.count == 3 else { return nil }
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }

    public static func < (a: AppVersion, b: AppVersion) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// GitHub Releases 上的一个版本。
public struct AppRelease: Equatable, Sendable {
    public let version: AppVersion
    /// 发布页，可以查看更新内容和手动下载
    public let page: URL
    /// 更新时下载的压缩包 `Tiquota-<版本>.zip`
    public let package: URL

    public init(version: AppVersion, page: URL, package: URL) {
        self.version = version
        self.page = page
        self.package = package
    }

    /// 解析 GitHub 的 `releases/latest`。它不包含草稿和预发布版本。
    static func parse(_ data: Data) throws(UpdateError) -> AppRelease {
        struct Response: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL
            }
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data), response.tag_name.hasPrefix("v"),
              let version = AppVersion(String(response.tag_name.dropFirst())),
              let package = response.assets.first(where: { $0.name == "Tiquota-\(version).zip" }) else { throw .badResponse }
        return AppRelease(version: version, page: response.html_url, package: package.browser_download_url)
    }

    public static func latest(from feed: URL, fetch: HTTP.Fetch) async throws(UpdateError) -> AppRelease {
        var request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return try parse(await load(request, fetch: fetch))
    }

    public func download(fetch: HTTP.Fetch) async throws(UpdateError) -> Data {
        try await Self.load(
            URLRequest(url: package, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60), fetch: fetch)
    }

    private static func load(_ request: URLRequest, fetch: HTTP.Fetch) async throws(UpdateError) -> Data {
        var request = request
        // 使用通用名称，不向外部服务暴露用户的系统信息
        request.setValue("update-client/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await fetch(request)
            guard response.statusCode == 200 else { throw UpdateError.http(response.statusCode) }
            return data
        } catch let error as UpdateError {
            throw error
        } catch {
            throw .network((error as? URLError)?.code.rawValue)
        }
    }
}

public enum UpdateError: LocalizedError, Equatable {
    case network(Int?)
    case http(Int)
    case badResponse
    case notReplaceable
    case badPackage
    case differentSignature
    case unexpectedVersion
    case requiresSystem(String)
    case alreadyReplaced
    case replaceFailed(Int32)
    case launchFailed

    public var errorDescription: String? {
        switch self {
        case .network(let code): "无法连接 GitHub" + (code.map { "（\($0)）" } ?? "")
        case .http(403), .http(429): "GitHub 限制了请求次数，请稍后再试"
        case .http(let status): "GitHub 返回错误 \(status)"
        case .badResponse: "无法识别版本信息"
        case .notReplaceable: "请先把 Tiquota 移到“应用程序”文件夹，再重新打开"
        case .badPackage: "安装包不完整，请重试"
        case .differentSignature: "新版本的签名与当前应用不一致，没有安装。请从下载页手动安装"
        case .unexpectedVersion: "安装包的版本不正确，没有安装"
        case .requiresSystem(let version): "新版本需要 macOS \(version) 或更高版本"
        case .alreadyReplaced: "Tiquota 已经被替换，请重新打开后再检查更新"
        case .launchFailed: "新版本无法启动，已恢复原来的版本"
        case .replaceFailed(let code): "无法替换应用（\(String(cString: strerror(code)))），请从下载页手动安装"
        }
    }
}
