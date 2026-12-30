import Foundation
import TiquotaCore

enum LiveCommand {
    static func run(providers: [ProviderDescriptor]) async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let isTerminal = isatty(STDOUT_FILENO) == 1
        let store = try DataDirectory.openStore()
        let ingestor = LogIngestor(
            sources: providers.compactMap(\.logs), store: store, catalog: await DataDirectory.pricing().catalog)
        let monitor = LiveMonitor()
        let watching = Task {
            await ingestor.watch(onLive: { await monitor.apply($0) }, onScan: { result in
                if case .failure(let error) = result { UsageCommand.note("写入失败：\(error)") }
            })
        }
        defer { watching.cancel() }

        let names = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.displayName) })
        if !isTerminal {
            // 输出到文件或管道时，每次变化写一段
            for await snapshot in await monitor.updates() { print(text(snapshot, names: names)) }
            return
        }
        // 终端里原地刷新；有会话在活动时每秒更新一次计时
        let latest = LatestSnapshot()
        let ticking = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if let snapshot = await latest.value, snapshot.sessions.contains(where: { $0.phase != .idle }) {
                    redraw(snapshot, names: names)
                }
            }
        }
        defer { ticking.cancel() }
        for await snapshot in await monitor.updates() {
            await latest.set(snapshot)
            redraw(snapshot, names: names)
        }
    }

    private actor LatestSnapshot {
        private(set) var value: LiveSnapshot?
        func set(_ snapshot: LiveSnapshot) { value = snapshot }
    }

    private static func redraw(_ snapshot: LiveSnapshot, names: [ProviderID: String]) {
        print("\u{1B}[H\u{1B}[2J" + text(snapshot, names: names) + "\n\nCtrl-C 结束")
    }

    private static func text(_ snapshot: LiveSnapshot, names: [ProviderID: String]) -> String {
        let time = Date().formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
        var lines = ["\(time)  合并速率 \(text(snapshot.rate))"]
        for session in snapshot.sessions {
            let seconds = max(0, Int(Date().timeIntervalSince(session.since)))
            let phase = switch session.phase {
            case .generating: "生成中，已 \(seconds) 秒"
            case .runningTool: "执行工具，已 \(seconds) 秒"
            case .idle: "空闲"
            }
            let project = session.projectPath.map { URL(filePath: $0).lastPathComponent } ?? "未知项目"
            lines.append("  \(names[session.id.provider] ?? session.id.provider.rawValue)  \(project)  "
                + "\(session.model ?? "未知模型")  \(phase)  \(text(session.rate))")
        }
        if snapshot.sessions.isEmpty { lines.append("  没有活跃会话") }
        return lines.joined(separator: "\n")
    }

    private static func text(_ rate: LiveRate?) -> String {
        guard let rate else { return "—" }
        let minute = rate.tokensPerMinute >= 10_000
            ? String(format: "%.0fK", rate.tokensPerMinute / 1000) : String(format: "%.0f", rate.tokensPerMinute)
        return String(format: "%.0f tok/s · ", rate.outputPerSecond) + "\(minute) tok/min" + (rate.isActive ? "" : "（已过期）")
    }
}
