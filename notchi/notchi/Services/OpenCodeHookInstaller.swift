import Foundation
import os.log

nonisolated private let openCodeHookLogger = Logger(subsystem: "com.ruban.notchi", category: "OpenCodeHookInstaller")

struct OpenCodeHookInstaller {
    nonisolated static let hookCommand = "\"${OPENCODE_CONFIG_DIR:-$HOME/.opencode}/hooks/notchi-opencode-hook.sh\""

    @discardableResult
    nonisolated static func installIfNeeded() -> Bool {
        let openCodeConfig = OpenCodeConfigDirectoryResolver.resolve()
        let openCodeDir = openCodeConfig.directoryURL

        guard openCodeConfigDirectoryExists(resolution: openCodeConfig) else {
            openCodeHookLogger.warning("OpenCode not installed (config dir not found at \(openCodeDir.path, privacy: .public))")
            return false
        }

        let hooksDir = openCodeConfig.hooksDirectoryURL
        let hookScript = openCodeConfig.hookScriptURL
        let settings = openCodeConfig.settingsURL

        do {
            try FileManager.default.createDirectory(
                at: hooksDir,
                withIntermediateDirectories: true
            )
        } catch {
            openCodeHookLogger.error("Failed to create hooks directory: \(error.localizedDescription)")
            return false
        }

        if let bundled = Bundle.main.url(forResource: "notchi-opencode-hook", withExtension: "sh") {
            do {
                let bundledData = try Data(contentsOf: bundled)
                try bundledData.write(to: hookScript, options: .atomic)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: hookScript.path
                )
            } catch {
                openCodeHookLogger.error("Failed to install hook script: \(error.localizedDescription)")
                return false
            }
        } else {
            openCodeHookLogger.error("Hook script not found in bundle")
            return false
        }

        return updateSettings(
            at: settings,
            command: hookCommand
        )
    }

    nonisolated static func upsertHookSettings(from existingData: Data?, command: String) -> Data? {
        var json: [String: Any] = [:]
        if let existingData,
           let existing = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
            json = existing
        }

        let hookEntry: [[String: Any]] = [["type": "command", "command": command]]
        let withMatcher: [[String: Any]] = [["matcher": "*", "hooks": hookEntry]]
        let withoutMatcher: [[String: Any]] = [["hooks": hookEntry]]
        let preCompactConfig: [[String: Any]] = [
            ["matcher": "auto", "hooks": hookEntry],
            ["matcher": "manual", "hooks": hookEntry]
        ]

        var hooks = json["hooks"] as? [String: Any] ?? [:]

        let hookEvents: [(String, [[String: Any]])] = [
            ("UserPromptSubmit", withoutMatcher),
            ("SessionStart", withoutMatcher),
            ("PreToolUse", withMatcher),
            ("PostToolUse", withMatcher),
            ("PermissionRequest", withMatcher),
            ("PreCompact", preCompactConfig),
            ("Stop", withoutMatcher),
            ("SubagentStop", withoutMatcher),
            ("SessionEnd", withoutMatcher),
        ]

        for (event, config) in hookEvents {
            if var existingEvent = hooks[event] as? [[String: Any]] {
                var foundExistingHook = false

                for index in existingEvent.indices {
                    guard var entryHooks = existingEvent[index]["hooks"] as? [[String: Any]] else { continue }

                    var didUpdateEntry = false
                    for hookIndex in entryHooks.indices {
                        let cmd = entryHooks[hookIndex]["command"] as? String ?? ""
                        guard cmd.contains("notchi-opencode-hook.sh") else { continue }

                        foundExistingHook = true
                        didUpdateEntry = true

                        if cmd != command {
                            entryHooks[hookIndex]["command"] = command
                        }
                    }

                    if didUpdateEntry {
                        existingEvent[index]["hooks"] = entryHooks
                    }
                }

                if !foundExistingHook {
                    existingEvent.append(contentsOf: config)
                }

                hooks[event] = existingEvent
            } else {
                hooks[event] = config
            }
        }

        json["hooks"] = hooks

        return try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    nonisolated private static func updateSettings(at settingsURL: URL, command: String) -> Bool {
        let existingData = try? Data(contentsOf: settingsURL)

        guard let data = upsertHookSettings(from: existingData, command: command) else {
            openCodeHookLogger.error("Failed to serialize settings JSON")
            return false
        }

        do {
            try data.write(to: settingsURL)
            return true
        } catch {
            openCodeHookLogger.error("Failed to write settings.json: \(error.localizedDescription)")
            return false
        }
    }

    nonisolated static func isHookInstalled(in settingsData: Data?) -> Bool {
        guard let settingsData,
              let json = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
              let hooks = json["hooks"] as? [String: Any] else {
            return false
        }

        return hooks.values.contains { value in
            guard let entries = value as? [[String: Any]] else { return false }
            return entries.contains { entry in
                guard let entryHooks = entry["hooks"] as? [[String: Any]] else { return false }
                return entryHooks.contains { hook in
                    (hook["command"] as? String)?.contains("notchi-opencode-hook.sh") == true
                }
            }
        }
    }

    nonisolated static func isInstalled() -> Bool {
        let settings = OpenCodeConfigDirectoryResolver.resolve().settingsURL

        return isHookInstalled(in: try? Data(contentsOf: settings))
    }

    nonisolated static func openCodeConfigDirectoryExists(
        resolution: OpenCodeConfigDirectoryResolution = OpenCodeConfigDirectoryResolver.resolve(),
        fileManager: FileManager = .default
    ) -> Bool {
        fileManager.fileExists(atPath: resolution.directoryURL.path)
    }

    static func uninstall() {
        let openCodeConfig = OpenCodeConfigDirectoryResolver.resolve()
        let hookScript = openCodeConfig.hookScriptURL
        let settings = openCodeConfig.settingsURL

        try? FileManager.default.removeItem(at: hookScript)

        guard let data = try? Data(contentsOf: settings),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var hooks = json["hooks"] as? [String: Any] else {
            return
        }

        for (event, value) in hooks {
            if var entries = value as? [[String: Any]] {
                entries.removeAll { entry in
                    if let entryHooks = entry["hooks"] as? [[String: Any]] {
                        return entryHooks.contains { hook in
                            let cmd = hook["command"] as? String ?? ""
                            return cmd.contains("notchi-opencode-hook.sh")
                        }
                    }
                    return false
                }

                if entries.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = entries
                }
            }
        }

        if hooks.isEmpty {
            json.removeValue(forKey: "hooks")
        } else {
            json["hooks"] = hooks
        }

        if let data = try? JSONSerialization.data(
            withJSONObject: json,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: settings)
        }
    }
}

struct OpenCodeConfigDirectoryResolution: Sendable {
    let path: String

    nonisolated var directoryURL: URL {
        URL(fileURLWithPath: path, isDirectory: true)
    }

    nonisolated var settingsURL: URL {
        directoryURL.appendingPathComponent("settings.json")
    }

    nonisolated var hooksDirectoryURL: URL {
        directoryURL.appendingPathComponent("hooks", isDirectory: true)
    }

    nonisolated var hookScriptURL: URL {
        hooksDirectoryURL.appendingPathComponent("notchi-opencode-hook.sh")
    }

    nonisolated var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard path.hasPrefix(home) else { return path }
        return "~" + String(path.dropFirst(home.count))
    }
}

enum OpenCodeConfigDirectoryResolver {
    nonisolated static func resolve() -> OpenCodeConfigDirectoryResolution {
        let environment = ProcessInfo.processInfo.environment
        let path: String

        if let configDir = environment["OPENCODE_CONFIG_DIR"],
           !configDir.isEmpty {
            path = configDir
        } else {
            path = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".opencode", isDirectory: true)
                .path
        }

        return OpenCodeConfigDirectoryResolution(path: path)
    }
}
