import Foundation

/// Read-only projections for Freebuff Desktop's local usage receipts.
enum FreebuffDesktopUsageSQL {
    // Current Desktop can clear threads.model during migration while keeping the selected model in
    // world_snapshot. Project just that scalar; never fetch the rest of the thread snapshot.
    private static let selectedModel = """
    COALESCE(NULLIF(t.model, ''), CASE WHEN json_valid(t.world_snapshot)
      THEN json_extract(t.world_snapshot, '$.model') END, '')
    """
    /// The accounting rows both queries project, in scan order. The full read wraps this in
    /// `json_group_array`; the fingerprint probe wraps the identical rows in `sha3_agg`, so the
    /// probe covers exactly the fields and order the derivation consumes.
    private static func innerRows(includeManagers: Bool, includeSnapshot: Bool) -> String {
        let model = includeSnapshot ? selectedModel : "COALESCE(t.model, '')"
        let messages = """
          SELECT
            COALESCE(CASE WHEN m.request_id LIKE 'cloud:%' THEN m.request_id
              ELSE m.thread_id || ':' || m.seq END, '') AS id,
            COALESCE(CAST(m.ts AS TEXT), '') AS timestamp,
            COALESCE(NULLIF(m.metrics_json, ''), '{}') AS metrics,
            \(model) AS selectedModel
          FROM messages m JOIN threads t ON t.id = m.thread_id
          WHERE t.harness_id = 'codebuff' AND m.role = 'assistant'
        """
        guard includeManagers else { return messages }
        // SQLite's JSON functions error on malformed JSON instead of returning NULL, and the
        // planner does not honor written term order, so every extract is CASE-guarded: one
        // corrupt receipt drops out (NULL never matches the filters below) instead of failing
        // the whole projection and taking the measured history with it.
        func managerJSON(_ expression: String) -> String {
            "CASE WHEN json_valid(r.manager_json) THEN \(expression) END"
        }
        return messages + """

          UNION ALL

          SELECT
            COALESCE('mission-manager:' || r.thread_id || ':' || CAST(r.id AS TEXT), '') AS id,
            COALESCE(
              CAST(\(managerJSON("json_extract(r.manager_json, '$.startedAt')")) AS TEXT),
              CAST(r.created_at AS TEXT), ''
            ) AS timestamp,
            json_object(
              'usage', json(json_set(
                \(managerJSON("json_extract(r.manager_json, '$.usage')")),
                '$.model', \(managerJSON("json_extract(r.manager_json, '$.model')"))
              )),
              'usageIncomplete', COALESCE(\(managerJSON("json_extract(r.manager_json, '$.usageIncomplete')")), 0)
            ) || '' AS metrics,
            \(model) AS selectedModel
          FROM auto_run_decision_receipts r JOIN threads t ON t.id = r.thread_id
          WHERE t.harness_id = 'codebuff'
            AND \(managerJSON("json_extract(r.manager_json, '$.harnessId')")) = 'codebuff'
            AND \(managerJSON("json_type(r.manager_json, '$.usage')")) = 'object'
        """
    }

    private static func fullReadSQL(includeManagers: Bool, includeSnapshot: Bool) -> String {
        """
        SELECT COALESCE(json_group_array(json_object(
          'id', id,
          'timestamp', timestamp,
          'metrics', metrics,
          'selectedModel', selectedModel
        )), '[]') FROM (\(innerRows(includeManagers: includeManagers, includeSnapshot: includeSnapshot)))
        """
    }

    /// One digest per projection column, hashed over each column's values in scan order by the
    /// in-process engine. Equal digests mean the row sequence is unchanged (up to SHA3-256
    /// collision), so edits, deletes, inserts, and reorders are all detected; the result is a
    /// few fixed-width hex fields instead of the whole history. Zero rows keep the `|` separators
    /// so an empty projection still returns a non-empty answer.
    private static func fingerprintSQL(includeManagers: Bool, includeSnapshot: Bool) -> String {
        """
        SELECT COALESCE(hex(sha3_agg(id)), '') || '|' || COALESCE(hex(sha3_agg(timestamp)), '') || '|'
          || COALESCE(hex(sha3_agg(metrics)), '') || '|' || COALESCE(hex(sha3_agg(selectedModel)), '')
          FROM (\(innerRows(includeManagers: includeManagers, includeSnapshot: includeSnapshot)))
        """
    }

    /// Includes assistant usage and the separate auto-run manager call. The outcome receipt is
    /// deliberately excluded because it repeats the completed assistant turn's usage.
    static let messagesAndMissionManagers = fullReadSQL(includeManagers: true, includeSnapshot: true)

    /// Compatibility query for stores created before mission-manager receipts existed.
    static let assistantMessages = fullReadSQL(includeManagers: false, includeSnapshot: true)

    static func isMissingMissionReceiptTable(_ error: SQLiteError) -> Bool {
        guard case .queryFailed(let message) = error else { return false }
        return message.localizedCaseInsensitiveContains("no such table: auto_run_decision_receipts")
    }

    /// Older stores may predate either column/table. Retry only a proven missing-schema error;
    /// invalid databases and other query failures still reach the provider's visible history error.
    static func readRows(sqlite: any SQLiteAccessing, path: String) throws -> String? {
        try queryWithSchemaVariants(sqlite: sqlite, path: path, build: fullReadSQL)
    }

    /// The accounting rows' fingerprint (see `fingerprintSQL`), or `nil` when the SQLite build has
    /// no `sha3_agg` — the caller then falls back to the full read exactly as before. Schema
    /// variants resolve through the same missing-table/column retries as `readRows`, so a probe
    /// and a full read of the same store always project the same rows.
    static func readFingerprint(sqlite: any SQLiteAccessing, path: String) throws -> String? {
        do {
            return try queryWithSchemaVariants(sqlite: sqlite, path: path, build: fingerprintSQL)
        } catch let error as SQLiteError where isSHA3Unavailable(error) {
            return nil
        }
    }

    private static func isSHA3Unavailable(_ error: SQLiteError) -> Bool {
        guard case .queryFailed(let message) = error else { return false }
        return message.localizedCaseInsensitiveContains("no such function: sha3")
    }

    private static func queryWithSchemaVariants(
        sqlite: any SQLiteAccessing, path: String,
        build: (_ includeManagers: Bool, _ includeSnapshot: Bool) -> String
    ) throws -> String? {
        var includeManagers = true
        var includeSnapshot = true
        while true {
            do { return try sqlite.queryValue(path: path, sql: build(includeManagers, includeSnapshot)) }
            catch let error as SQLiteError {
                if includeManagers && isMissingMissionReceiptTable(error) { includeManagers = false }
                else if includeSnapshot, case .queryFailed(let message) = error,
                        message.localizedCaseInsensitiveContains("no such column: t.world_snapshot") {
                    includeSnapshot = false
                } else { throw error }
            }
        }
    }

    static func activeSessionChatsQuery(instanceIDs: [String], threadIDs: [String]) -> String {
        let escapedInstances = instanceIDs.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ", ")
        let escapedThreads = threadIDs.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ", ")
        var conditions: [String] = []
        if !escapedInstances.isEmpty {
            conditions.append("freebuff_instance_id IN (\(escapedInstances))")
        }
        if !escapedThreads.isEmpty {
            conditions.append("id IN (\(escapedThreads))")
        }
        let whereClause = conditions.isEmpty ? "1=0" : conditions.joined(separator: " OR ")
        return """
        SELECT COALESCE(json_group_array(json_object(
          'instanceId', COALESCE(freebuff_instance_id, ''),
          'threadId', COALESCE(id, ''),
          'title', COALESCE(title, ''),
          'projectPath', COALESCE(project_path, '')
        )), '[]') FROM threads
        WHERE \(whereClause)
        """
    }

    static func readActiveSessionChats(
        sqlite: any SQLiteAccessing,
        path: String,
        instanceIDs: [String],
        threadIDs: [String]
    ) throws -> String? {
        guard !instanceIDs.isEmpty || !threadIDs.isEmpty else { return "[]" }
        let sql = activeSessionChatsQuery(instanceIDs: instanceIDs, threadIDs: threadIDs)
        do {
            return try sqlite.queryValue(path: path, sql: sql)
        } catch let error as SQLiteError {
            if case .queryFailed(let message) = error,
               message.localizedCaseInsensitiveContains("no such column: freebuff_instance_id"),
               !threadIDs.isEmpty {
                let escapedThreads = threadIDs.map { "'\($0.replacingOccurrences(of: "'", with: "''"))'" }.joined(separator: ", ")
                let fallbackSQL = """
                SELECT COALESCE(json_group_array(json_object(
                  'instanceId', '',
                  'threadId', COALESCE(id, ''),
                  'title', COALESCE(title, ''),
                  'projectPath', COALESCE(project_path, '')
                )), '[]') FROM threads
                WHERE id IN (\(escapedThreads))
                """
                return try sqlite.queryValue(path: path, sql: fallbackSQL)
            }
            throw error
        }
    }
}
