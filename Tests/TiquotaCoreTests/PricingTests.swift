import Foundation
import Testing
@testable import TiquotaCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private let liteLLM = Data("""
    {
      "sample_spec": {"mode": "说明"},
      "claude-x": {"litellm_provider": "anthropic", "mode": "chat", "input_cost_per_token": 4e-06,
        "output_cost_per_token": 2e-05, "cache_read_input_token_cost": 2e-07,
        "cache_creation_input_token_cost": 5e-06, "cache_creation_input_token_cost_above_1hr": 8e-06,
        "provider_specific_entry": {"us": 1.1, "fast": 2}},
      "gpt-x": {"litellm_provider": "openai", "mode": "responses", "input_cost_per_token": 2e-06,
        "output_cost_per_token": 1e-05, "cache_read_input_token_cost": 1e-07,
        "input_cost_per_token_above_272k_tokens": 4e-06, "output_cost_per_token_above_272k_tokens": 1.5e-05,
        "input_cost_per_token_priority": 4e-06, "output_cost_per_token_priority": 2e-05,
        "input_cost_per_token_above_272k_tokens_priority": 8e-06},
      "gemini/gemini-x": {"litellm_provider": "gemini", "mode": "chat", "input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06},
      "azure/gpt-x": {"litellm_provider": "azure", "mode": "chat", "input_cost_per_token": 1, "output_cost_per_token": 1},
      "high/gpt-image": {"litellm_provider": "openai", "mode": "chat", "input_cost_per_token": 1, "output_cost_per_token": 1},
      "embed": {"litellm_provider": "openai", "mode": "embedding", "input_cost_per_token": 1, "output_cost_per_token": 0}
    }
    """.utf8)

private let modelsDev = Data("""
    {"anthropic": {"models": {
        "claude-x": {"cost": {"input": 99, "output": 99}},
        "claude-new": {"cost": {"input": 3, "output": 15, "cache_read": 0.3, "cache_write": 3.75,
            "tiers": [{"input": 6, "output": 30, "tier": {"type": "context", "size": 200000}}]}}}},
     "openai": {"models": {"gpt-new": {"cost": {"input": 1, "output": 2}}, "free": {}}},
     "google": {"models": {"gemini-new": {"cost": {"input": 1, "output": 2}}}}}
    """.utf8)

@Suite struct PriceTableTests {
    private func table() throws -> PriceTable { try PriceTable.parseLiteLLM(liteLLM, fetchedAt: now) }
    private func model(_ name: String) throws -> ModelPrice {
        try #require(try table().models.first { $0.model == name })
    }

    @Test func 只保留官方对话模型() throws {
        #expect(try table().models.map(\.model) == ["claude-x", "gemini-x", "gpt-x"])
        #expect(try model("claude-x").standard.base
            == PriceRates(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5, cacheWrite1h: 8))
    }

    @Test func 各类token分别计价() throws {
        let tokens = TokenCounts(
            input: 1_000_000, cacheRead: 1_000_000, cacheWrite: 1_000_000, cacheWrite1h: 1_000_000,
            output: 1_000_000, reasoning: 500_000)
        let price = try model("claude-x")
        // 推理是输出的一部分，不重复计费
        #expect(price.cost(of: tokens, tags: []) == 4 + 0.2 + 5 + 8 + 20)
        #expect(try #require(price.cost(of: tokens, tags: ["us"])) ≈ 37.2 * 1.1)
        #expect(try #require(price.cost(of: tokens, tags: ["fast", "us"])) ≈ 37.2 * 2.2)
    }

    @Test func 长上下文按整单分档() throws {
        let price = try model("gpt-x")
        let atLimit = TokenCounts(input: 72_000, cacheRead: 200_000, output: 1000)
        #expect(try #require(price.cost(of: atLimit, tags: [])) ≈ (72_000 * 2 + 200_000 * 0.1 + 1000 * 10) / 1e6)
        // 缓存也计入上下文长度；没有单独列出的分档价沿用基础价
        let above = TokenCounts(input: 72_001, cacheRead: 200_000, output: 1000)
        #expect(try #require(price.cost(of: above, tags: [])) ≈ (72_001 * 4 + 200_000 * 0.1 + 1000 * 15) / 1e6)
        #expect(try #require(price.cost(of: above, tags: ["priority"])) ≈ (72_001 * 8 + 200_000 * 8 + 1000 * 20) / 1e6)
    }

    @Test func 无法识别的标记视为未定价() throws {
        #expect(try model("gpt-x").cost(of: TokenCounts(output: 1), tags: ["unknown"]) == nil)
    }

    @Test func 解析modelsDev() throws {
        let table = try PriceTable.parseModelsDev(modelsDev, fetchedAt: now)
        let price = try #require(table.models.first { $0.model == "claude-new" })
        #expect(price.standard.base == PriceRates(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75, cacheWrite1h: 6))
        #expect(price.standard.tiers == [.init(
            above: 200_000, rates: PriceRates(input: 6, output: 30, cacheRead: 0.3, cacheWrite: 3.75, cacheWrite1h: 12))])
        #expect(!table.models.contains { $0.model == "free" })
    }

    @Test func 校验失败的数据() throws {
        #expect(throws: PriceTableError.invalid("缺少 anthropic 的模型")) {
            try PriceTable(source: .liteLLM, fetchedAt: now, models: []).validate()
        }
        for vendor in ["anthropic", "openai", "gemini"] {
            let partial = try table().models.filter { $0.vendor != vendor }
            #expect(throws: PriceTableError.invalid("缺少 \(vendor) 的模型")) {
                try PriceTable(source: .liteLLM, fetchedAt: now, models: partial).validate()
            }
        }
        let bad = String(decoding: liteLLM, as: UTF8.self).replacing("4e-06,", with: "-1,")
        #expect(throws: PriceTableError.self) {
            try PriceTable.parseLiteLLM(Data(bad.utf8), fetchedAt: now).validate()
        }
    }

    @Test func 来源优先级和模型名() throws {
        let catalog = PricingCatalog(tables: [try table(), try PriceTable.parseModelsDev(modelsDev, fetchedAt: now)])
        func find(_ name: String, _ vendors: [String] = ["anthropic", "openai"]) -> PricingCatalog.Match? {
            catalog.match(model: name, vendors: vendors)
        }
        #expect(find("claude-x")?.price.standard.base.input == 4)
        #expect(find("claude-x")?.revision == "litellm@2027-01-15")
        #expect(find("claude-new")?.revision == "models.dev@2027-01-15")
        #expect(find("claude-x[1m]")?.price.model == "claude-x")
        #expect(find("claude-x-20260101")?.price.model == "claude-x")
        #expect(find("claude-x-2026-01-01")?.price.model == "claude-x")
        // 不做模糊匹配，也不跨供应商
        #expect(find("claude-x-mini") == nil)
        #expect(find("gpt-x", ["anthropic"]) == nil)
    }

    @Test func 内置价格可用() throws {
        try PricingCatalog.bundledTable.validate()
        #expect(PricingCatalog.bundledTable.source == .bundled)
        #expect(PricingCatalog.bundledTable.models.count > 50)
    }
}

infix operator ≈: ComparisonPrecedence
private func ≈ (a: Double, b: Double) -> Bool { abs(a - b) < 1e-9 }

@Suite struct PricingUpdaterTests {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        private var reply: (URL) -> (Int, Data)
        init(_ reply: @escaping (URL) -> (Int, Data)) { self.reply = reply }

        var seen: [URLRequest] { lock.withLock { requests } }
        func change(_ newReply: @escaping (URL) -> (Int, Data)) { lock.withLock { reply = newReply } }
        func respond(_ request: URLRequest) -> (Data, HTTPURLResponse) {
            lock.withLock {
                requests.append(request)
                let (status, data) = reply(request.url!)
                return (data, HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["ETag": "v1"])!)
            }
        }
    }

    private static func normal(_ url: URL) -> (Int, Data) { (200, url.host() == "models.dev" ? modelsDev : liteLLM) }

    private func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tiquota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory)
    }

    @Test func 更新缓存和失败时保留旧数据() async throws {
        try await withDirectory { directory in
            let server = Server(Self.normal)
            let updater = PricingUpdater(directory: directory, now: { Date() }) { server.respond($0) }
            #expect(await updater.refresh().map(\.result) == [.updated, .updated])
            // 24 小时内不重复下载
            #expect(await updater.refresh().isEmpty)
            #expect(server.seen.count == 2)
            #expect(server.seen.allSatisfy { $0.value(forHTTPHeaderField: "User-Agent") == "pricing-client/1.0" })

            // 重新启动后使用缓存，并带上 ETag
            let restarted = PricingUpdater(directory: directory, now: { Date() }) { server.respond($0) }
            #expect(await restarted.refresh().isEmpty)
            server.change { _ in (304, Data()) }
            #expect(await restarted.refresh(force: true).map(\.result) == [.unchanged, .unchanged])
            #expect(server.seen.last?.value(forHTTPHeaderField: "If-None-Match") == "v1")

            // 上游返回错误或坏数据
            server.change { $0.host() == "models.dev" ? (500, Data()) : (200, Data("{}".utf8)) }
            #expect(await restarted.refresh(force: true).map(\.result)
                == [.failed("缺少 anthropic 的模型"), .failed("HTTP 500")])
            #expect(await restarted.catalog.match(model: "claude-x", vendors: ["anthropic"])?.price.standard.base.input == 4)
        }
    }

    @Test func 超过一天后自动更新() async throws {
        try await withDirectory { directory in
            let server = Server(Self.normal)
            let updater = PricingUpdater(directory: directory, now: { Date() }) { server.respond($0) }
            await updater.refresh()
            let later = PricingUpdater(directory: directory, now: { Date() + 25 * 3600 }) { server.respond($0) }
            #expect(await later.refresh().count == 2)
        }
    }

    private func proxy(_ variables: [String: String], for host: String = "models.dev") -> [AnyHashable: Any]? {
        ProxySettings.dictionary(from: variables, for: host)
    }

    @Test func 代理设置() {
        let http = proxy(["https_proxy": "http://127.0.0.1:8888", "all_proxy": "socks5://a:1"])
        #expect(http?[kCFNetworkProxiesHTTPSProxy] as? String == "127.0.0.1")
        #expect(http?[kCFNetworkProxiesHTTPSPort] as? Int == 8888)
        #expect(proxy(["ALL_PROXY": "socks5://127.0.0.1:1080"])?[kCFNetworkProxiesSOCKSPort] as? Int == 1080)
        #expect(proxy(["HTTPS_PROXY": "proxy.local:8080"])?[kCFNetworkProxiesHTTPSPort] as? Int == 8080)
        #expect(proxy([:]) == nil)
    }

    @Test(arguments: [
        ("localhost,127.0.0.1", false), ("models.dev", true), ("a.com, MODELS.dev:443", true), ("*", true),
        (".dev", true), ("*.models.dev", true), ("dels.dev", false), ("api.models.dev", false), ("", false),
    ])
    func 代理例外(list: String, isDirect: Bool) {
        for key in ["no_proxy", "NO_PROXY"] {
            #expect(proxy(["https_proxy": "http://127.0.0.1:1", key: list])?.isEmpty == isDirect)
        }
    }
}
