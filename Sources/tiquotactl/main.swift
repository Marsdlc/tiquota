import Foundation
import TiquotaCore
import TiquotaProviders

// 命令行工具：在没有界面时查看和验证数据层。

let usage = """
    用法：
      tiquotactl quota [工具…] [--json]          查询一次额度
      tiquotactl watch [工具…] [--every 分钟]    按频率持续查询，Ctrl-C 结束

    工具：claude、codex、antigravity，不写表示全部
    分钟：1、2、5、15、30，默认 5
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
let registered = ProviderRegistry.all()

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
    default:
        guard registered.contains(where: { $0.id.rawValue == argument }) else { fail("无法识别：\(argument)\n\n\(usage)") }
        selected.append(ProviderID(rawValue: argument))
    }
}
let providers = selected.isEmpty ? registered : registered.filter { selected.contains($0.id) }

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

default:
    fail(usage)
}

func name(of id: ProviderID) -> String {
    registered.first { $0.id == id }?.displayName ?? id.rawValue
}
