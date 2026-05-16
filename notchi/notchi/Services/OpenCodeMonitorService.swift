import Foundation
import os.log

private let logger = Logger(subsystem: "com.ruban.notchi", category: "OpenCodeMonitorService")

/// Monitors the OpenCode SQLite database for session activity and synthesizes
/// HookEvents for the Notchi state machine.
///
/// WHY: OpenCode does not emit shell-script hooks like Claude Code / Codex.
/// Instead it writes all state to ~/.local/share/opencode/opencode.db.
/// We poll that DB and generate events so the notch companion reacts.
@MainActor
final class OpenCodeMonitorService {
    static let shared = OpenCodeMonitorService()

    private var pollTask: Task<Void, Never>?
    private var trackedSessions: [String: OpenCodeSessionState] = [:]
    private let dbPath: String
    private let pollInterval: Duration = .seconds(2)
    private let sessionTimeout: TimeInterval = 300 // 5 minutes

    /// Latest known token usage per session (input, output, reasoning, cacheRead, cacheWrite)
    private(set) var sessionTokenUsage: [String: OpenCodeTokenUsage] = [:]

    private struct OpenCodeSessionState {
        let sessionId: String
        var lastTimeUpdated: Int64
        var lastUserMessageId: String?
        var lastAssistantMessageId: String?
        var latestMessageWasUser: Bool
        var hasEmittedSessionStart: Bool
        var cwd: String
    }

    struct OpenCodeTokenUsage: Sendable {
        let input: Int
        let output: Int
        let reasoning: Int
        let cacheRead: Int
        let cacheWrite: Int
        let total: Int

        var displayText: String {
            let parts: [String] = [
                "Input: \(input.formatted())",
                "Output: \(output.formatted())",
                reasoning > 0 ? "Reasoning: \(reasoning.formatted())" : nil,
                cacheRead > 0 ? "Cache: \(cacheRead.formatted())" : nil,
            ].compactMap { $0 }
            return parts.joined(separator: "  ·  ")
        }
    }

    private init() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.dbPath = "\(home)/.local/share/opencode/opencode.db"
    }

    func start() {
        guard FileManager.default.fileExists(atPath: dbPath) else {
            logger.info("OpenCode database not found at \(self.dbPath, privacy: .public); monitor will not start")
            return
        }

        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: self?.pollInterval ?? .seconds(2))
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func poll() async {
        guard let sessions = await fetchActiveSessions() else { return }

        let now = Int64(Date().timeIntervalSince1970 * 1000)

        for session in sessions {
            let sessionId = session.id
            let timeUpdated = session.timeUpdated

            if var tracked = trackedSessions[sessionId] {
                // Existing session
                let wasUpdated = timeUpdated > tracked.lastTimeUpdated
                tracked.lastTimeUpdated = timeUpdated

                if wasUpdated {
                    // Fetch latest messages to determine what happened
                    if let latest = await fetchLatestMessage(sessionId: sessionId) {
                        if latest.role == "user" {
                            if latest.id != tracked.lastUserMessageId {
                                tracked.lastUserMessageId = latest.id
                                tracked.latestMessageWasUser = true
                                emitUserPrompt(sessionId: sessionId, cwd: tracked.cwd, prompt: latest.text)
                            }
                        } else if latest.role == "assistant" {
                            tracked.lastAssistantMessageId = latest.id
                            tracked.latestMessageWasUser = false
                            if latest.finish != nil {
                                // Assistant finished (tool-calls or stop)
                                emitStop(sessionId: sessionId, cwd: tracked.cwd)
                            } else {
                                // Assistant is actively generating
                                emitWorking(sessionId: sessionId, cwd: tracked.cwd)
                            }
                        }
                    }
                } else {
                    // No update; if it has been a long time, end the session
                    let elapsedMs = now - timeUpdated
                    if elapsedMs > Int64(sessionTimeout * 1000) {
                        emitSessionEnd(sessionId: sessionId, cwd: tracked.cwd)
                        trackedSessions.removeValue(forKey: sessionId)
                        continue
                    }
                }

                // Refresh token usage for this session
                if let usage = await fetchTokenUsage(sessionId: sessionId) {
                    sessionTokenUsage[sessionId] = usage
                }

                trackedSessions[sessionId] = tracked
            } else {
                // New session
                emitSessionStart(sessionId: sessionId, cwd: session.directory)

                var state = OpenCodeSessionState(
                    sessionId: sessionId,
                    lastTimeUpdated: timeUpdated,
                    lastUserMessageId: nil,
                    lastAssistantMessageId: nil,
                    latestMessageWasUser: false,
                    hasEmittedSessionStart: true,
                    cwd: session.directory
                )

                if let latest = await fetchLatestMessage(sessionId: sessionId) {
                    if latest.role == "user" {
                        state.lastUserMessageId = latest.id
                        state.latestMessageWasUser = true
                        emitUserPrompt(sessionId: sessionId, cwd: session.directory, prompt: latest.text)
                    } else if latest.role == "assistant" {
                        state.lastAssistantMessageId = latest.id
                        if latest.finish != nil {
                            emitStop(sessionId: sessionId, cwd: session.directory)
                        } else {
                            emitWorking(sessionId: sessionId, cwd: session.directory)
                        }
                    }
                }

                if let usage = await fetchTokenUsage(sessionId: sessionId) {
                    sessionTokenUsage[sessionId] = usage
                }

                trackedSessions[sessionId] = state
            }
        }

        // Remove stale sessions that no longer appear in DB
        let activeIds = Set(sessions.map(\.id))
        for (id, tracked) in trackedSessions where !activeIds.contains(id) {
            emitSessionEnd(sessionId: id, cwd: tracked.cwd)
        }
        trackedSessions = trackedSessions.filter { activeIds.contains($0.key) }
    }

    // MARK: - Event Emitters

    private func emitSessionStart(sessionId: String, cwd: String) {
        let event = HookEvent(
            provider: .opencode,
            rawSessionId: sessionId,
            transcriptPath: nil,
            cwd: cwd,
            event: .sessionStarted,
            status: "waiting_for_input",
            interactive: true
        )
        NotchiStateMachine.shared.handleEvent(event)
    }

    private func emitUserPrompt(sessionId: String, cwd: String, prompt: String?) {
        let event = HookEvent(
            provider: .opencode,
            rawSessionId: sessionId,
            transcriptPath: nil,
            cwd: cwd,
            event: .userPromptSubmitted,
            status: "processing",
            userPrompt: prompt,
            interactive: true
        )
        NotchiStateMachine.shared.handleEvent(event)
    }

    private func emitWorking(sessionId: String, cwd: String) {
        let event = HookEvent(
            provider: .opencode,
            rawSessionId: sessionId,
            transcriptPath: nil,
            cwd: cwd,
            event: .preToolUse,
            status: "running_tool",
            interactive: true
        )
        NotchiStateMachine.shared.handleEvent(event)
    }

    private func emitStop(sessionId: String, cwd: String) {
        let event = HookEvent(
            provider: .opencode,
            rawSessionId: sessionId,
            transcriptPath: nil,
            cwd: cwd,
            event: .stop,
            status: "waiting_for_input",
            interactive: true
        )
        NotchiStateMachine.shared.handleEvent(event)
    }

    private func emitSessionEnd(sessionId: String, cwd: String) {
        let event = HookEvent(
            provider: .opencode,
            rawSessionId: sessionId,
            transcriptPath: nil,
            cwd: cwd,
            event: .sessionEnded,
            status: "ended",
            interactive: true
        )
        NotchiStateMachine.shared.handleEvent(event)
    }

    // MARK: - Database Queries

    private func fetchActiveSessions() async -> [OpenCodeSessionRow]? {
        let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - Int64(sessionTimeout * 1000)
        let sql = """
            SELECT id, directory, title, time_created, time_updated, agent, permission
            FROM session
            WHERE time_updated > \(cutoff)
            ORDER BY time_updated DESC;
            """

        guard let data = await runSQLiteQuery(sql) else { return nil }
        return parseSessionRows(data)
    }

    private func fetchLatestMessage(sessionId: String) async -> OpenCodeMessage? {
        let sql = """
            SELECT id, time_created, time_updated, data
            FROM message
            WHERE session_id = '\(sessionId)'
            ORDER BY time_created DESC
            LIMIT 1;
            """

        guard let data = await runSQLiteQuery(sql),
              let messages = parseMessageRows(data),
              let first = messages.first else { return nil }
        return first
    }

    private func fetchTokenUsage(sessionId: String) async -> OpenCodeTokenUsage? {
        let sql = """
            SELECT data FROM message WHERE session_id = '\(sessionId)';
            """

        guard let data = await runSQLiteQuery(sql),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }

        var input = 0, output = 0, reasoning = 0, cacheRead = 0, cacheWrite = 0

        for row in rows {
            guard let dataStr = row["data"] as? String,
                  let dataJson = try? JSONSerialization.jsonObject(
                    with: dataStr.data(using: .utf8) ?? Data()
                  ) as? [String: Any],
                  let tokens = dataJson["tokens"] as? [String: Any] else { continue }

            if let v = tokens["input"] as? Int { input += v }
            if let v = tokens["output"] as? Int { output += v }
            if let v = tokens["reasoning"] as? Int { reasoning += v }

            if let cache = tokens["cache"] as? [String: Any] {
                if let v = cache["read"] as? Int { cacheRead += v }
                if let v = cache["write"] as? Int { cacheWrite += v }
            }
        }

        let total = input + output + reasoning + cacheRead + cacheWrite
        guard total > 0 else { return nil }

        return OpenCodeTokenUsage(
            input: input,
            output: output,
            reasoning: reasoning,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            total: total
        )
    }

    private func runSQLiteQuery(_ sql: String) async -> Data? {
        await withCheckedContinuation { continuation in
            Task.detached(priority: .utility) { [dbPath] in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
                process.arguments = [dbPath, ".mode json", sql]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                    process.waitUntilExit()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: data.isEmpty ? nil : data)
            }
        }
    }

    private func parseSessionRows(_ data: Data) -> [OpenCodeSessionRow]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return json.compactMap { dict in
            guard let id = dict["id"] as? String,
                  let directory = dict["directory"] as? String else { return nil }
            return OpenCodeSessionRow(
                id: id,
                directory: directory,
                title: dict["title"] as? String,
                timeCreated: (dict["time_created"] as? NSNumber)?.int64Value ?? 0,
                timeUpdated: (dict["time_updated"] as? NSNumber)?.int64Value ?? 0,
                agent: dict["agent"] as? String,
                permission: dict["permission"] as? String
            )
        }
    }

    private func parseMessageRows(_ data: Data) -> [OpenCodeMessage]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return json.compactMap { dict in
            guard let id = dict["id"] as? String,
                  let dataStr = dict["data"] as? String,
                  let dataJson = try? JSONSerialization.jsonObject(with: dataStr.data(using: .utf8) ?? Data()) as? [String: Any],
                  let role = dataJson["role"] as? String else { return nil }

            let finish = dataJson["finish"] as? String
            let text = dataJson["text"] as? String
            let path = dataJson["path"] as? [String: Any]
            let cwd = path?["cwd"] as? String

            return OpenCodeMessage(
                id: id,
                role: role,
                finish: finish,
                text: text,
                cwd: cwd
            )
        }
    }
}

private struct OpenCodeSessionRow {
    let id: String
    let directory: String
    let title: String?
    let timeCreated: Int64
    let timeUpdated: Int64
    let agent: String?
    let permission: String?
}

private struct OpenCodeMessage {
    let id: String
    let role: String
    let finish: String?
    let text: String?
    let cwd: String?
}
