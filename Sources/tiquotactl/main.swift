import Foundation
import TiquotaCore
import TiquotaProviders

// 命令行工具：在没有界面时查看和验证数据层。

let usage = """
    用法：
      tiquotactl quota [工具…] [--json]          查询一次额度
      tiquotactl watch [工具…] [--every 分钟]    按频率持续查询额度，Ctrl-C 结束
      tiquotactl usage [工具…] [--by 维度] [--days 天数]
                                                 读取本地日志并统计用量和成本
      tiquotactl live [工具…]                    实时显示活跃会话和 token 速率，Ctrl-C 结束
      tiquotactl prices [模型…]                  查看价格
      tiquotactl prices --update                 立即更新价格表
      tiquotactl reconcile                       与 Claude 日志里的官方成本对账

    工具：claude、codex、antigravity，不写表示全部
    分钟：1、2、5、15、30，默认 5
    维度：day、provider、model、project、session，默认 provider
    天数：从今天往前算，默认 1（只看今天），0 表示全部
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard !arguments.isEmpty else { fail(usage) }
let command = arguments.removeFirst()

var asJSON = false
var interval = RefreshInterval.fiveMinutes
var selected: [ProviderID] = []
var grouping = UsageGrouping.provider
var days = 1
var modelNames: [String] = []
var updatesPrices = false
var fallbackPath: String?
let registered = await ProviderRegistry.all()

while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--json" where command == "quota":
        asJSON = true
    case "--every" where command == "watch":
        guard !arguments.isEmpty, let minutes = Int(arguments.removeFirst()), minutes > 0,
              let value = RefreshInterval(rawValue: minutes)
        else { fail("--every 只支持 1、2、5、15、30") }
        interval = value
    case "--by" where command == "usage":
        guard !arguments.isEmpty, let value = UsageGrouping(rawValue: arguments.removeFirst())
        else { fail("--by 只支持 day、provider、model、project、session") }
        grouping = value
    case "--days" where command == "usage":
        guard !arguments.isEmpty, let value = Int(arguments.removeFirst()), (0...36500).contains(value)
        else { fail("--days 需要 0 或正整数") }
        days = value
    case "--update" where command == "prices":
        updatesPrices = true
    case "--write-fallback" where command == "prices":
        // 供 scripts/update-pricing.sh 使用
        guard !arguments.isEmpty else { fail("--write-fallback 需要文件路径") }
        fallbackPath = arguments.removeFirst()
    case _ where command == "prices" && !argument.hasPrefix("-"):
        modelNames.append(argument)
    default:
        guard registered.contains(where: { $0.id.rawValue == argument }) else { fail("无法识别：\(argument)\n\n\(usage)") }
        selected.append(ProviderID(rawValue: argument))
    }
}
let providers = selected.isEmpty ? registered : registered.filter { selected.contains($0.id) }

do {
    switch command {
    case "quota":
        let scheduler = QuotaScheduler(providers: providers, policy: RefreshPolicy(global: .manual))
        await scheduler.refreshAll()
        let states = await scheduler.allStates
        if asJSON {
            try Report.printJSON(states)
        } else {
            for state in states { print(Report.text(state, name: name(of: state.provider)), terminator: "\n\n") }
        }
        exit(states.contains { $0.error != nil } ? 1 : 0)

    case "watch":
        setvbuf(stdout, nil, _IOLBF, 0)
        let scheduler = QuotaScheduler(providers: providers, policy: RefreshPolicy(global: interval))
        let updates = await scheduler.updates()
        await scheduler.start()
        for await state in updates where !state.isRefreshing && state.lastAttemptAt != nil && state.nextRefreshAt != nil {
            print(Report.text(state, name: name(of: state.provider)), terminator: "\n\n")
        }

    case "usage":
        try await UsageCommand.run(providers: providers, grouping: grouping, days: days)

    case "live":
        try await LiveCommand.run(providers: providers)

    case "prices":
        try await PricesCommand.run(names: modelNames, update: updatesPrices, fallbackPath: fallbackPath)

    case "reconcile":
        try await ReconcileCommand.run(providers: registered)

    default:
        fail(usage)
    }
} catch {
    fail("运行失败：\(error)")
}

func name(of id: ProviderID) -> String {
    registered.first { $0.id == id }?.displayName ?? id.rawValue
}
