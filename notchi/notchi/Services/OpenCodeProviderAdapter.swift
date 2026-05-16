import Foundation

struct OpenCodeProviderAdapter: AgentProviderAdapter {
    nonisolated let provider: AgentProvider = .opencode
    nonisolated init() {}

    @discardableResult
    nonisolated func installIfNeeded() -> Bool {
        OpenCodeHookInstaller.installIfNeeded()
    }

    nonisolated func isProviderAvailable() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dbPath = "\(home)/.local/share/opencode/opencode.db"
        return OpenCodeHookInstaller.openCodeConfigDirectoryExists()
            || FileManager.default.fileExists(atPath: dbPath)
    }

    nonisolated func isInstalled() -> Bool {
        // WHY: OpenCode does not support shell hooks. We use DB polling instead,
        // but we keep the installer check so the settings UI shows "Installed"
        // once the user has installed the (no-op) hooks.
        OpenCodeHookInstaller.isInstalled()
    }

    nonisolated func configureForLaunch() {}

    nonisolated func normalize(_ envelope: AgentHookEnvelope) -> HookEvent? {
        guard let event = NormalizedAgentEvent.opencodeEvent(named: envelope.event) else {
            return nil
        }

        return HookEvent(
            provider: provider,
            rawSessionId: envelope.sessionId,
            transcriptPath: envelope.transcriptPath,
            cwd: envelope.cwd,
            event: event,
            status: envelope.status,
            tool: envelope.tool,
            toolInput: envelope.toolInput,
            toolUseId: envelope.toolUseId,
            userPrompt: envelope.userPrompt,
            permissionMode: envelope.permissionMode,
            interactive: envelope.interactive
        )
    }
}
