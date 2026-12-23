import Foundation
import SQLite3

/// 只读取 Responses 的目标和状态。计数代表日志观察值，不推算费用或账号。
nonisolated struct RouteObservation: Equatable, Sendable {
    var direct = 0
    var bridge = 0
    var official = 0
    var other = 0
    var failed = 0
    var available = false
    var previous = 0
    var localGateway = 0

    static func read(dbURL: URL, since: Date, direct: URL, bridge: URL) -> Self {
        readSample(dbURL: dbURL, since: since, direct: direct, bridge: bridge).counts
    }

    static func readSample(dbURL: URL, since: Date, direct: URL, bridge: URL, previous: URL? = nil) -> (counts: Self, latestStatus: Int?, timestamp: Date) {
        var latest: Int?
        var timestamp = Date.distantPast
        var result = Self()
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return (result, nil, timestamp) }
        let sql = """
        SELECT substr(feedback_log_body, instr(feedback_log_body,'method=POST url=') + 16, 2048), ts
        FROM logs WHERE ts >= ? AND target = 'codex_http_client::client'
        AND instr(feedback_log_body,'method=POST url=') > 0 AND instr(feedback_log_body, '/responses') > 0
        ORDER BY ts DESC, rowid DESC LIMIT 300
        """
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return (result, nil, timestamp) }
        defer { sqlite3_finalize(query) }
        sqlite3_bind_int64(query, 1, Int64(ceil(since.timeIntervalSince1970)))
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { result.available = true; return (result, latest, timestamp) }
            guard step == SQLITE_ROW else { return (Self(), nil, timestamp) }
            guard let raw = sqlite3_column_text(query, 0) else { continue }
            let parts = String(cString: raw).split(separator: " ", maxSplits: 2)
            guard parts.count > 1, let url = URL(string: String(parts[0])),
                  url.path.hasSuffix("/responses") || url.path.hasSuffix("/responses/compact") else { continue }
            // Other endpoints count in the summary but must never disable this account.
            if latest == nil, parts[1].hasPrefix("status="),
               matches(url, base: bridge) || matches(url, base: direct) {
                timestamp = Date(timeIntervalSince1970: sqlite3_column_double(query, 1))
                latest = Int(parts[1].dropFirst(7).prefix(3))
            }
            guard parts[1].hasPrefix("status=2") else { result.failed += 1; continue }
            if url.host == "127.0.0.1", [1456, 1457, 1458].contains(url.port ?? 0), previous != nil {
                result.localGateway += 1
            }
            else if matches(url, base: bridge) { result.bridge += 1 }
            else if matches(url, base: direct) { result.direct += 1 }
            else if let previous, matches(url, base: previous) { result.previous += 1 }
            else if ["chatgpt.com", "api.openai.com"].contains(url.host?.lowercased() ?? "") ||
                    (url.host == "127.0.0.1" && url.port == 1456) { result.official += 1 }
            else { result.other += 1 }
        }
    }

    private static func matches(_ url: URL, base: URL) -> Bool {
        let root = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let path = (root.isEmpty ? "" : "/" + root) + "/responses"
        return url.scheme == base.scheme && url.host?.lowercased() == base.host?.lowercased() &&
            url.port == base.port && (url.path == path || url.path == path + "/compact")
    }
}
