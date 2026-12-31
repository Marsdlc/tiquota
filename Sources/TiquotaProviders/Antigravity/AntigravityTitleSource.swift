import Foundation
import TiquotaCore

/// 读取 Antigravity 会话的标题。
///
/// Antigravity 只在会话开始时生成一次标题，保存在会话目录旁边的 `conversation_summaries.db`。
/// 通过 T3 Code 使用时，第一条消息是 T3 Code 的初始化内容，标题会变成“Initialize T3 Code interaction mode”之类，
/// 所以优先使用 T3 Code 里对应线程的标题，它会随对话内容或用户改名更新。
public actor AntigravityTitleSource: SessionTitleSource {
    public init() {}

    public func title(of sessionID: String, log: URL?) -> String? {
        guard let log else { return nil }
        let profile = log.deletingLastPathComponent().deletingLastPathComponent()
        return threadTitle(sessionID, profile: profile) ?? summaryTitle(sessionID, profile: profile)
    }

    /// 目录结构：`<userdata>/providers/antigravity/<账号>/antigravity-acp`，数据库在 `<userdata>` 下。
    private func threadTitle(_ sessionID: String, profile: URL) -> String? {
        let providers = profile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard providers.lastPathComponent == "providers" else { return nil }
        let threads = "orchestration_v2_projection_threads", sessions = "orchestration_v2_projection_provider_threads"
        return Self.read(
            providers.deletingLastPathComponent().appending(path: "statev2.sqlite"), tables: [threads, sessions], """
                SELECT thread.title FROM \(sessions) AS session JOIN \(threads) AS thread USING (thread_id)
                WHERE session.driver = 'antigravity' AND CASE WHEN json_valid(session.payload_json)
                    THEN json_extract(session.payload_json, '$.nativeThreadRef.nativeId') END = ?
                ORDER BY session.updated_at DESC LIMIT 1
                """, sessionID)
    }

    private func summaryTitle(_ sessionID: String, profile: URL) -> String? {
        Self.read(
            profile.appending(path: "conversation_summaries.db"), tables: ["conversation_summaries"],
            "SELECT title FROM conversation_summaries WHERE conversation_id = ?", sessionID)
    }

    /// 结构变化或读取失败时返回 nil，由调用方改用其他来源。
    private static func read(_ file: URL, tables: [String], _ sql: String, _ sessionID: String) -> String? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let title = try? SQLiteSnapshot.read(file, empty: String?.none) { database in
            guard try database.hasTables(tables) else { return nil }
            return try database.query(sql, [.text(sessionID)]) {
                $0.text(0).trimmingCharacters(in: .whitespacesAndNewlines)
            }.first
        }
        return title.flatMap { $0.isEmpty ? nil : $0 }
    }
}
