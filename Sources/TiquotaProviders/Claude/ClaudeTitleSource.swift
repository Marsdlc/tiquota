import Foundation
import TiquotaCore

/// 从会话日志里读取标题。标题会反复写入，以最后一条为准；读过的部分不再重复读取。
public actor ClaudeTitleSource: SessionTitleSource {
    private struct Entry {
        var reader = TailReader()
        /// 按 `kinds` 的顺序保存
        var titles: [String?] = [nil, nil, nil]
        var usedAt = 0
    }

    private struct Line: Decodable {
        let type: String
        let agentName: String?
        let customTitle: String?
        let aiTitle: String?

        /// 优先级从高到低：会话名称、用户指定的标题、自动生成的标题
        var title: (index: Int, text: String?)? {
            switch type {
            case "agent-name": (0, agentName)
            case "custom-title": (1, customTitle)
            case "ai-title": (2, aiTitle)
            default: nil
            }
        }
    }

    private static let maximumEntries = 64
    private var entries: [String: Entry] = [:]
    private var clock = 0

    public init() {}

    public func title(of sessionID: String, log: URL?) -> String? {
        guard let file = log.map({ Self.mainLog(of: sessionID, from: $0) }) else { return nil }
        var entry = entries[file.path] ?? Entry()
        var titles = entry.titles
        let decoder = JSONDecoder()
        let change = entry.reader.read(file, onRestart: { titles = [nil, nil, nil] }) { line in
            // 标题记录都很短。先粗略筛选，再用解码后的类型确认，正文里可能出现同样的字样
            guard line.count < 4096,
                  line.contains("\"agent-name\"") || line.contains("\"custom-title\"") || line.contains("\"ai-title\""),
                  let (index, text) = (try? decoder.decode(Line.self, from: line.data))?.title else { return }
            let title = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            titles[index] = title.isEmpty ? nil : title
        }
        guard change != .missing else {
            entries[file.path] = nil
            return nil
        }
        clock += 1
        entry.titles = titles
        entry.usedAt = clock
        entries[file.path] = entry
        if entries.count > Self.maximumEntries, let oldest = entries.min(by: { $0.value.usedAt < $1.value.usedAt }) {
            entries[oldest.key] = nil
        }
        return titles.compactMap { $0 }.first
    }

    /// 子任务的日志在 `<会话 ID>/subagents/` 里，标题只写在主会话的日志中。
    private static func mainLog(of sessionID: String, from log: URL) -> URL {
        let parts = log.pathComponents
        guard let index = parts.lastIndex(of: "subagents"), index > 1 else { return log }
        return URL(filePath: NSString.path(withComponents: Array(parts[..<(index - 1)])))
            .appending(path: sessionID + ".jsonl")
    }
}
