import Foundation

/// A particular local Codex terminal, verified against Orca's selected workspace and tab.
struct OrcaCodexTerminal: Equatable {
    let executable: URL
    private let session: Terminal.Session
    private let paneRuntimeId: Int
    private let rendererGraphEpoch: Int

    @MainActor
    static func focused(executable: URL) async throws -> Self {
        let list: TerminalList = try await command(
            executable, ["terminal", "list", "--worktree", "active", "--limit", "64", "--include-visual-layouts"]
        )
        guard !list.truncated, list.hostScope.hostIds.contains("local"),
              list.visualLayouts.count == 1,
              let layout = list.visualLayouts.first, layout.root.type == "group",
              let tabId = layout.root.activeTabId,
              let tab = layout.root.tabs?.first(where: { $0.tabId == tabId }),
              let leafId = tab.activeLeafId else { throw ClearInputError.codexUnavailable }

        let matches = list.terminals.filter {
            $0.worktreeId == layout.worktreeId && $0.tabId == tabId && $0.leafId == leafId
        }
        guard matches.count == 1, let selected = matches.first, selected.isLocalCodex,
              let session = selected.session else { throw ClearInputError.codexUnavailable }

        let show: TerminalShow = try await command(executable, ["terminal", "show", "--terminal", session.handle])
        let detail = show.terminal
        guard detail.summary.isLocalCodex, detail.summary.session == session,
              let paneRuntimeId = detail.paneRuntimeId, let epoch = detail.rendererGraphEpoch else {
            throw ClearInputError.codexUnavailable
        }
        guard detail.agentWaitIsNull else { throw ClearInputError.codexBusy }
        try checkForKeymapOverrides(at: layout.worktreePath)

        let idle: TerminalWait = try await command(
            executable, ["terminal", "wait", "--terminal", session.handle, "--for", "tui-idle", "--timeout-ms", "180"]
        )
        guard idle.wait.satisfied, idle.wait.handle == session.handle, idle.wait.status == "running" else {
            throw ClearInputError.codexBusy
        }

        return Self(executable: executable, session: session, paneRuntimeId: paneRuntimeId, rendererGraphEpoch: epoch)
    }

    @MainActor
    func clear() async throws {
        // Default Codex editor bindings. Delete to the start/end of the logical line, then
        // across the adjacent newline on the next key. Extra edits on an empty draft are no-ops.
        // This covers up to 256 lines from any caret position without retrieving the draft.
        let keys = String(repeating: "\u{15}", count: 512) + String(repeating: "\u{0B}", count: 512)
        let result: TerminalSend = try await Self.command(
            executable, ["terminal", "send", "--terminal", session.handle, "--text", keys]
        )
        guard result.send.accepted, result.send.handle == session.handle, result.send.bytesWritten == keys.utf8.count else {
            throw ClearInputError.unavailable
        }
    }

    private static func checkForKeymapOverrides(at worktreePath: String) throws {
        guard worktreePath.hasPrefix("/") else { throw ClearInputError.codexUnavailable }
        let files = FileManager.default
        let defaultHome = files.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        var configDirectories: Set<URL> = [defaultHome, URL(fileURLWithPath: "/etc/codex", isDirectory: true)]
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], codexHome.hasPrefix("/") {
            configDirectories.insert(URL(fileURLWithPath: codexHome, isDirectory: true))
        }
        var directory = URL(fileURLWithPath: worktreePath, isDirectory: true).standardizedFileURL
        while directory.path != "/" {
            configDirectories.insert(directory.appendingPathComponent(".codex", isDirectory: true))
            directory.deleteLastPathComponent()
        }
        for directory in configDirectories {
            let config = directory.appendingPathComponent("config.toml")
            guard files.fileExists(atPath: config.path) else { continue }
            guard let contents = try? String(contentsOf: config, encoding: .utf8) else { throw ClearInputError.codexKeymap }
            for line in contents.split(whereSeparator: \.isNewline) {
                let declaration = line.prefix { $0 != "=" && $0 != "#" }
                if declaration.range(of: #"\b(?:keymap|vim_mode|vim_mode_default)\b"#, options: .regularExpression) != nil {
                    throw ClearInputError.codexKeymap
                }
            }
        }
    }

    @MainActor
    private static func command<T: Decodable>(_ executable: URL, _ arguments: [String]) async throws -> T {
        try Task.checkCancellation()
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.arguments = arguments + ["--environment", "local", "--json"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(2), execute: timeout)
        defer { timeout.cancel() }
        let data = await Task.detached(priority: .userInitiated) {
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }.value
        try Task.checkCancellation()
        guard process.terminationStatus == 0, data.count <= 1_048_576,
              let reply = try? JSONDecoder().decode(Reply<T>.self, from: data), reply.ok else {
            throw ClearInputError.unavailable
        }
        return reply.result
    }

    private struct Reply<T: Decodable>: Decodable {
        let ok: Bool
        let result: T
    }

    private struct Terminal: Decodable {
        struct Session: Equatable {
            let handle, ptyId, incarnationId, worktreeId, tabId, leafId: String
        }

        let handle, worktreeId, tabId, leafId: String
        let ptyId, incarnationId, executionHostId, agentIdentity: String?
        let connected, writable: Bool
        let orphaned: Bool?

        var isLocalCodex: Bool {
            agentIdentity == "codex" && executionHostId == "local" && connected && writable && orphaned == false
        }

        var session: Session? {
            guard !handle.isEmpty, let ptyId, !ptyId.isEmpty, let incarnationId, !incarnationId.isEmpty else { return nil }
            return Session(handle: handle, ptyId: ptyId, incarnationId: incarnationId, worktreeId: worktreeId,
                           tabId: tabId, leafId: leafId)
        }
    }

    private struct TerminalList: Decodable {
        struct HostScope: Decodable { let hostIds: [String] }
        struct Layout: Decodable {
            struct Root: Decodable {
                struct Tab: Decodable {
                    let tabId: String
                    let activeLeafId: String?
                }

                let type: String
                let activeTabId: String?
                let tabs: [Tab]?
            }

            let worktreeId, worktreePath: String
            let root: Root
        }

        let truncated: Bool
        let hostScope: HostScope
        let visualLayouts: [Layout]
        let terminals: [Terminal]
    }

    private struct TerminalShow: Decodable {
        struct Detail: Decodable {
            let summary: Terminal
            let paneRuntimeId, rendererGraphEpoch: Int?
            let agentWaitIsNull: Bool

            private enum CodingKeys: String, CodingKey { case paneRuntimeId, rendererGraphEpoch, agentWait }

            init(from decoder: Decoder) throws {
                summary = try Terminal(from: decoder)
                let values = try decoder.container(keyedBy: CodingKeys.self)
                paneRuntimeId = try values.decodeIfPresent(Int.self, forKey: .paneRuntimeId)
                rendererGraphEpoch = try values.decodeIfPresent(Int.self, forKey: .rendererGraphEpoch)
                agentWaitIsNull = values.contains(.agentWait) ? try values.decodeNil(forKey: .agentWait) : false
            }
        }

        let terminal: Detail
    }

    private struct TerminalWait: Decodable {
        struct Status: Decodable {
            let handle, status: String
            let satisfied: Bool
        }

        let wait: Status
    }

    private struct TerminalSend: Decodable {
        struct Receipt: Decodable {
            let handle: String
            let accepted: Bool
            let bytesWritten: Int
        }

        let send: Receipt
    }
}
