import Foundation
import TiquotaCore
import TiquotaProviders

/// 用 Claude 日志里 `cost-state` 记录的官方数据做检验，只输出汇总数字。
///
/// 分成两项，因为官方成本还包含后台请求，这些请求不会写进日志：
/// 1. 价格：官方 token 数按我们的价格计算，应与官方成本相等；
/// 2. 覆盖率：日志里的响应占官方成本的比例，不应超过 100%。
enum ReconcileCommand {
    private struct CostState: Decodable {
        struct Model: Decodable {
            let inputTokens, outputTokens, cacheReadInputTokens: Int?
            let cacheCreationEphemeral5mInputTokens, cacheCreationEphemeral1hInputTokens: Int?
            let webSearchRequests: Int?
            let costUSD: Double?

            var tokens: TokenCounts {
                TokenCounts(
                    input: inputTokens ?? 0, cacheRead: cacheReadInputTokens ?? 0,
                    cacheWrite: cacheCreationEphemeral5mInputTokens ?? 0,
                    cacheWrite1h: cacheCreationEphemeral1hInputTokens ?? 0, output: outputTokens ?? 0)
            }
        }
        let sessionId: String
        let modelUsage: [String: Model]?
    }

    static func run(providers: [ProviderDescriptor]) async throws {
        guard let claude = providers.first(where: { $0.id == .claude }), let logs = claude.logs else { return }
        let store = try await UsageCommand.ingest(providers: [claude])
        let catalog = await DataDirectory.pricing().catalog
        let official = try readCostStates(in: logs.roots)

        var priceErrors: [Double] = []
        var officialTotal = 0.0, loggedTotal = 0.0, exceeded = 0
        for (session, state) in official {
            var sessionOfficial = 0.0
            for (model, usage) in state.modelUsage ?? [:] {
                guard let expected = usage.costUSD, expected > 0 else { continue }
                sessionOfficial += expected
                // 联网搜索另外收费；分档价要按单次请求判断，合计值无法验证
                guard usage.webSearchRequests ?? 0 == 0,
                      let price = catalog.match(model: model, vendors: logs.priceVendors)?.price,
                      price.standard.tiers.isEmpty, let own = price.cost(of: usage.tokens, tags: []) else { continue }
                priceErrors.append(abs(own / expected - 1) * 100)
            }
            let logged = try await store.summarize(by: .session, providers: [.claude], session: session)
                .reduce(0) { $0 + $1.usd }
            officialTotal += sessionOfficial
            loggedTotal += logged
            if logged > sessionOfficial * 1.001 { exceeded += 1 }
        }
        guard officialTotal > 0, !priceErrors.isEmpty else { return print("没有可以对账的会话") }
        print("对账 \(official.count) 个会话")
        print(String(format: "  价格：检查 %d 组，最大误差 %.4f%%", priceErrors.count, priceErrors.max() ?? 0))
        print(String(format: "  覆盖率：官方 $%.2f，日志 $%.2f，占 %.1f%%，其余是日志没有记录的后台请求",
                     officialTotal, loggedTotal, loggedTotal / officialTotal * 100))
        print("  日志成本高于官方的会话：\(exceeded) 个（应为 0）")
    }

    /// 每个会话取最后一条 `cost-state`。之后又有新响应的会话，官方数据已经过时，不参与对账。
    private static func readCostStates(in roots: [URL]) throws -> [String: CostState] {
        var result: [String: CostState] = [:]
        for root in roots {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "jsonl" else { continue }
                var latest: CostState?
                _ = try LogReader.forEachLine(in: file, from: 0) { line in
                    if line.contains("\"type\":\"cost-state\"", limit: 200) {
                        latest = try? JSONDecoder().decode(CostState.self, from: Data(line))
                    } else if line.contains("\"type\":\"assistant\"") {
                        latest = nil
                    }
                }
                if let latest { result[latest.sessionId] = latest }
            }
        }
        return result
    }
}
