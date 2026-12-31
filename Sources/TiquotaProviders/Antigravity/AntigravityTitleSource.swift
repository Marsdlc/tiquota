import Foundation
import TiquotaCore

/// 从会话目录旁边的 `conversation_summaries.db` 读取标题。
public actor AntigravityTitleSource: SessionTitleSource {
    public init() {}

    public func title(of sessionID: String, log: URL?) -> String? {
        guard let log else { return nil }
        let file = log.deletingLastPathComponent().deletingLastPathComponent().appending(path: "conversation_summaries.db")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let title = try? SQLiteSnapshot.read(file, empty: String?.none) { database in
            guard try database.hasTables(["conversation_summaries"]) else { return nil }
            return try database.query(
                "SELECT title FROM conversation_summaries WHERE conversation_id = ?", [.text(sessionID)]
            ) { $0.text(0).trimmingCharacters(in: .whitespacesAndNewlines) }.first
        }
        return title.flatMap { $0.isEmpty ? nil : $0 }
    }
}
