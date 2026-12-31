import Foundation
import TiquotaCore

/// 从 `session_index.jsonl` 读取标题。改名时会追加一行，以最后一行为准。
public actor CodexTitleSource: SessionTitleSource {
    private struct Line: Decodable {
        let id: String
        let thread_name: String?
    }

    private let index: URL
    private var titles: [String: String] = [:]
    private var reader = TailReader()

    public init(home: URL) { index = home.appending(path: "session_index.jsonl") }

    public func title(of sessionID: String, log: URL?) -> String? {
        var titles = titles
        let decoder = JSONDecoder()
        let change = reader.read(index, onRestart: { titles = [:] }) { line in
            guard let value = try? decoder.decode(Line.self, from: line.data) else { return }
            let title = value.thread_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            titles[value.id] = title.isEmpty ? nil : title
        }
        if change != .unchanged { self.titles = titles }
        return titles[sessionID]
    }
}
