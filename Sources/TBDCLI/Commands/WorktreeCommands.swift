import ArgumentParser
import Foundation
import TBDShared

// Shared by `worktree auto-archive` and `config` commands.
enum OnOffArgument: String, ExpressibleByArgument {
    case on
    case off
    var boolValue: Bool { self == .on }
}

struct WorktreeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "worktree",
        abstract: "Manage worktrees",
        subcommands: [
            WorktreeCreate.self,
            WorktreeList.self,
            WorktreeAdopt.self,
            WorktreeArchive.self,
            WorktreeAutoArchive.self,
            WorktreeForget.self,
            WorktreeRevive.self,
            WorktreeRename.self,
            WorktreeReparent.self,
        ]
    )
}

// MARK: - worktree create

struct WorktreeCreate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create a new worktree (waits for git setup to complete)"
    )

    @Option(name: .long, help: "Directory name for the worktree (default: auto-generated)")
    var folder: String?

    @Option(name: .long, help: "Full git branch name (default: tbd/<folder>)")
    var branch: String?

    @Option(name: .long, help: "Display name shown in TBD UI (default: same as folder)")
    var name: String?

    @Option(name: .long, help: "Repository path or ID")
    var repo: String?

    @Option(name: .long, help: "Initial prompt for the auto-created primary agent session")
    var prompt: String?

    @Option(name: .long, help: "Read initial prompt from a file (use - for stdin)")
    var promptFile: String?

    @Option(name: .long, help: "Extra Claude Code settings as a JSON object, deep-merged into TBD's per-session --settings overlay for the spawned agent (Claude only). Example: '{\"skillOverrides\":{\"some-skill\":\"off\"}}'")
    var claudeSettings: String?

    @Option(name: .long, help: "Codex model for the primary terminal when it is Codex, passed as -c model=<id>. Ignored for Claude and shell primaries.")
    var codexModel: String?

    @Option(name: .long, help: "Model profile (account) for the first tab: a name, a UUID, or \"caller\" for the profile this tab runs on. Makes the first tab Claude. See tbd profile list.")
    var profile: String?

    @Option(name: .customLong("claude-model"), help: "Claude model for the first tab, such as opus or an exact model ID. Makes the first tab Claude. Kept for every later start of that tab.")
    var claudeModel: String?

    @Option(name: .customLong("plugin-dir"), help: "A Claude Code plugin folder (or folder of plugins, or .zip) for the primary Claude terminal to load on every start. Repeatable. Relative paths resolve against the current folder. Ignored when the primary is Codex.")
    var pluginDirs: [String] = []

    @Option(
        name: .customLong("position"),
        help: ArgumentHelp(
            "Position of the new worktree in the tree, relative to the caller (TBD_WORKTREE_ID).",
            discussion: """
                child   (default) New worktree is a child of the caller.
                sibling          New worktree is a peer of the caller (same parent).
                root             New worktree has no parent (top-level).
                """
        )
    )
    var position: WorktreePosition = .child

    @Flag(name: .long, help: "Return before git runs, without waiting for the worktree to become active. A creation that then fails is not reported here.")
    var noWait = false

    @Flag(name: .long, help: "Output JSON")
    var json = false

    @Flag(name: .long, help: "Auto-archive this worktree when its PR merges (arms the per-worktree override; overrides the global default off).")
    var archiveOnMerge = false

    /// The `pluginDirs` param this invocation sends: each `--plugin-dir` made
    /// absolute against `cwd`, or none when the flag was not given.
    func pluginDirsParam(cwd: String) -> [String]? {
        pluginDirs.isEmpty ? nil : CLIPluginDirs.absolute(pluginDirs, cwd: cwd)
    }

    /// The params this invocation sends. `profileID` is `--profile` already
    /// resolved to an ID, `callerEnvID` is the caller's `TBD_WORKTREE_ID`, and
    /// each `--plugin-dir` is made absolute against `cwd`.
    ///
    /// `--profile` or `--claude-model` asks for a Claude first tab, so either
    /// one sends `primaryAgentPreference: claude`, as the app's account picker
    /// does. Without them no preference is sent and the daemon picks the agent.
    func createParams(
        repoID: UUID, prompt: String?, cwd: String,
        callerEnvID: UUID?, profileID: UUID? = nil
    ) -> WorktreeCreateParams {
        let parentingFields = position.rpcFields(callerEnvID: callerEnvID)
        return WorktreeCreateParams(
            repoID: repoID,
            folder: folder,
            branch: branch,
            displayName: name,
            prompt: prompt,
            parentWorktreeID: nil,
            siblingOfWorktreeID: parentingFields.siblingOfWorktreeID,
            callerWorktreeID: parentingFields.callerWorktreeID,
            suppressAutoParent: parentingFields.suppressAutoParent,
            profileID: profileID,
            model: claudeModel,
            primaryAgentPreference: (profile != nil || claudeModel != nil) ? .claude : nil,
            claudeSettingsOverlay: claudeSettings,
            autoArchiveOnMerge: archiveOnMerge ? true : nil,
            codexModel: codexModel,
            pluginDirs: pluginDirsParam(cwd: cwd)
        )
    }

    mutating func validate() throws {
        if let codexModel,
           codexModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--codex-model must not be empty.")
        }
        if let claudeModel,
           claudeModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--claude-model must not be empty.")
        }
        if codexModel != nil, profile != nil || claudeModel != nil {
            throw ValidationError(
                "--profile and --claude-model ask for a Claude first tab, and --codex-model asks for Codex. Use one or the other.")
        }
        // No agent check: the primary's agent is settled by the daemon (a
        // configured preference may make it Codex), which ignores plugin
        // folders for a Codex primary.
        try CLIPluginDirs.validateNotBlank(pluginDirs)
        if let folder = folder {
            if folder.isEmpty {
                throw ValidationError("Folder name must not be empty.")
            }
            if folder == "." || folder == ".." {
                throw ValidationError("Folder name cannot be '.' or '..'.")
            }
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            if folder.unicodeScalars.contains(where: { !allowed.contains($0) }) {
                throw ValidationError(
                    "Invalid folder name '\(folder)'. Use only letters, digits, hyphens, underscores, or dots."
                )
            }
        }
    }

    mutating func run() async throws {
        let client = SocketClient()
        let repoID: UUID

        if let repo = repo {
            if let id = UUID(uuidString: repo) {
                repoID = id
            } else {
                let resolver = PathResolver(client: client)
                repoID = try resolver.resolveRepoID(path: repo, context: .explicitRepoOption)
            }
        } else {
            let resolver = PathResolver(client: client)
            repoID = try resolver.resolveRepoID()
        }

        // Resolved before anything is created, so a bad name is refused with
        // nothing left behind.
        let profileChoice = try profile.map { try CreateProfileOption.resolve($0, client: client) }

        let resolvedPrompt = try resolvePrompt(inline: prompt, file: promptFile)

        let callerEnvID = ProcessInfo.processInfo.environment["TBD_WORKTREE_ID"]
            .flatMap { UUID(uuidString: $0) }
        if let warning = position.unmetIntentWarning(callerEnvID: callerEnvID) {
            FileHandle.standardError.write(Data("\(warning)\n".utf8))
        }

        let pending: Worktree = try client.call(
            method: RPCMethod.worktreeCreate,
            params: createParams(
                repoID: repoID,
                prompt: resolvedPrompt,
                cwd: FileManager.default.currentDirectoryPath,
                callerEnvID: callerEnvID,
                profileID: profileChoice?.id
            ),
            resultType: Worktree.self
        )

        let worktree: Worktree
        if noWait {
            worktree = pending
        } else {
            worktree = try waitForActive(pending: pending, client: client)
        }

        if json {
            printJSON(worktree)
        } else {
            for line in Self.textOutput(worktree, waited: !noWait, profileName: profileChoice?.name) {
                print(line)
            }
        }
    }

    /// The text `create` prints. After waiting, the worktree is active and
    /// the first line says it was created. Under `--no-wait` the command
    /// returned before git ran, so it says the worktree is being created and
    /// that a failure will not be reported here: the creation can still fail
    /// and be rolled back, and nothing would tell the caller.
    static func textOutput(_ worktree: Worktree, waited: Bool, profileName: String? = nil) -> [String] {
        var lines = [
            "\(waited ? "Created" : "Creating") worktree: \(worktree.displayName)",
            "  ID:     \(worktree.id)",
            "  Branch: \(worktree.branch)",
            "  Path:   \(worktree.localPath)",
        ]
        if let profileName {
            lines.append("  Profile: \(profileName)")
        }
        if !waited {
            lines.append(
                "--no-wait returned before git ran, so a failure will not be reported here. "
                    + "Check `tbd worktree list`: a creation that fails is rolled back and drops out of it.")
        }
        return lines
    }

    /// The error `create` reports when the worktree's row disappears while it
    /// waits: the daemon's background create failed and rolled it back.
    ///
    /// `reason` is what `worktree.createFailure` answered — git's verdict, with
    /// a hint where one applies. It is nil when the daemon has none on record
    /// or predates the method, and the message then names where the daemon
    /// logged the reason instead.
    static func rolledBackMessage(reason: String?) -> String {
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            return "Worktree creation failed and was rolled back:\n\n\(reason)"
        }
        // The old "(see daemon logs)" named nothing, and the two obvious
        // guesses are both wrong: ~/Library/Logs/TBD/exceptions.log is the
        // app's crash log, and predicating on TBDApp searches the wrong
        // process entirely.
        //
        // The absolute path is load-bearing: `log` is a zsh builtin that
        // consumes the arguments and prints nothing, so a bare `log show`
        // reads as "the daemon logged nothing".
        return """
            Worktree creation failed and was rolled back. The daemon logged why:

              /usr/bin/log show --predicate 'subsystem == "com.tbd.daemon"' --last 5m --info

            (Common cause: the branch already exists and is checked out in \
            another worktree — git's error names that directory.)
            """
    }

    private func waitForActive(pending: Worktree, client: SocketClient) throws -> Worktree {
        let start = Date()
        let deadline = start.addingTimeInterval(180)
        var nextHeartbeat: TimeInterval = 2
        while Date() < deadline {
            let worktrees: [Worktree] = try client.call(
                method: RPCMethod.worktreeList,
                params: WorktreeListParams(repoID: pending.repoID),
                resultType: [Worktree].self
            )
            if let updated = worktrees.first(where: { $0.id == pending.id }) {
                if updated.status == .active || updated.status == .main {
                    return updated
                }
            } else {
                // The row vanished, so the daemon's background create failed and
                // rolled it back. `worktree.create` returned the pending row and
                // ran git in a detached lane, so the reason never came down that
                // RPC; the daemon records it before deleting the row, and
                // `worktree.createFailure` hands it over. `try?`: a daemon that
                // predates the method answers "Unknown method", and the message
                // then names where the daemon logged the reason instead.
                let failure = try? client.call(
                    method: RPCMethod.worktreeCreateFailure,
                    params: WorktreeCreateFailureParams(worktreeID: pending.id),
                    resultType: WorktreeCreateFailureResult.self
                )
                throw CLIError.invalidArgument(Self.rolledBackMessage(reason: failure?.reason))
            }
            let elapsed = Date().timeIntervalSince(start)
            if elapsed >= nextHeartbeat {
                let secs = Int(elapsed)
                // Emit a fresh line each tick — Claude Code's Bash tool captures
                // stderr line-by-line, so \r overwrites would be invisible to it.
                FileHandle.standardError.write(Data("waiting for worktree to become active… \(secs)s\n".utf8))
                nextHeartbeat += 2
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        throw CLIError.invalidArgument("Timed out waiting for worktree to become active")
    }
}

// MARK: - worktree list

struct WorktreeList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List worktrees"
    )

    @Option(name: .long, help: "Filter by repository path or ID")
    var repo: String?

    @Option(name: .long, help: "Filter by status (active or archived)")
    var status: String?

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let client = SocketClient()

        var repoID: UUID?
        if let repo = repo {
            if let id = UUID(uuidString: repo) {
                repoID = id
            } else {
                let resolver = PathResolver(client: client)
                repoID = try resolver.resolveRepoID(path: repo, context: .explicitRepoOption)
            }
        }

        var worktreeStatus: WorktreeStatus?
        if let status = status {
            worktreeStatus = WorktreeStatus(rawValue: status)
            guard worktreeStatus != nil else {
                throw CLIError.invalidArgument("Invalid status '\(status)'. Use 'active' or 'archived'.")
            }
        }

        let worktrees: [Worktree] = try client.call(
            method: RPCMethod.worktreeList,
            params: WorktreeListParams(repoID: repoID, status: worktreeStatus),
            resultType: [Worktree].self
        )

        if json {
            printJSON(worktrees)
        } else {
            if worktrees.isEmpty {
                print("No worktrees found.")
                return
            }
            let repos: [Repo] = try client.call(method: RPCMethod.repoList, resultType: [Repo].self)
            let missingRepoIDs = Set(repos.filter { $0.status == .missing }.map { $0.id })
            let header = tableRow([("ID", 36), ("NAME", 24), ("STATUS", 8), ("BRANCH", 0)])
            print(header)
            print(String(repeating: "-", count: 100))
            for wt in worktrees {
                let line = tableRow([
                    (wt.id.uuidString, 36),
                    (wt.displayName, 24),
                    (wt.status.rawValue, 8),
                    (wt.branch, 0)
                ])
                // Scratch spaces (repoID == nil) have no repo to be missing.
                let tag = (wt.repoID.map(missingRepoIDs.contains) ?? false) ? "  [missing]" : ""
                print(line + tag)
            }
        }
    }
}

// MARK: - worktree adopt

struct WorktreeAdopt: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "adopt",
        abstract: "Register an existing git worktree directory into TBD"
    )

    @Argument(help: "Absolute path to the existing git worktree directory")
    var path: String

    @Option(name: .long, help: "Repository path or ID (default: auto-detected from the worktree's git common-dir)")
    var repo: String?

    @Option(name: .long, help: "Display name shown in TBD UI (default: last path component)")
    var name: String?

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let absolute = try canonicalizePath(path)
        guard FileManager.default.fileExists(atPath: absolute) else {
            throw CLIError.invalidArgument("Path does not exist: \(absolute)")
        }

        let client = SocketClient()
        let repoID: UUID
        if let repo = repo {
            if let id = UUID(uuidString: repo) {
                repoID = id
            } else {
                let resolver = PathResolver(client: client)
                repoID = try resolver.resolveRepoID(path: repo, context: .explicitRepoOption)
            }
        } else {
            // Auto-detect: run `git rev-parse --git-common-dir` from the worktree
            // path, then walk to the repo root and resolve via PathResolver.
            let repoRoot = try detectRepoRoot(forWorktreePath: absolute)
            let resolver = PathResolver(client: client)
            repoID = try resolver.resolveRepoID(path: repoRoot)
        }

        let worktree: Worktree = try client.call(
            method: RPCMethod.worktreeAdopt,
            params: WorktreeAdoptParams(repoID: repoID, path: absolute, displayName: name),
            resultType: Worktree.self
        )

        if json {
            printJSON(worktree)
        } else {
            print("Adopted worktree: \(worktree.displayName)")
            print("  ID:     \(worktree.id)")
            print("  Branch: \(worktree.branch)")
            print("  Path:   \(worktree.localPath)")
        }
    }

    /// Canonicalizes a user-supplied path: expands `~`, resolves to absolute,
    /// AND follows symlinks via `realpath(3)`. The symlink-following step is
    /// required because git's `worktree list --porcelain` always reports
    /// `realpath()`-canonicalized paths, so a user passing `/tmp/foo` (which
    /// macOS symlinks to `/private/tmp/foo`) wouldn't match the list entry
    /// otherwise. Foundation's `URL.resolvingSymlinksInPath()` does NOT
    /// follow `/var → /private/var` on macOS, so we use C's `realpath`.
    private func canonicalizePath(_ input: String) throws -> String {
        let absolute = resolvePath(input)
        var buf = [Int8](repeating: 0, count: Int(PATH_MAX))
        guard realpath(absolute, &buf) != nil else {
            // realpath fails when any component along the path doesn't exist.
            // Let the caller's fileExists check surface that as a clearer error.
            return absolute
        }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// Resolves the main-repo root for a given worktree path by shelling out
    /// to `git rev-parse --git-common-dir` and walking up one level from the
    /// resulting `.git` directory.
    private func detectRepoRoot(forWorktreePath path: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", path, "rev-parse", "--git-common-dir"]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let stderrData = err.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: stderrData, encoding: .utf8) ?? "git rev-parse failed"
            throw CLIError.invalidArgument("Not a git worktree (\(path)): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let rawGitDir = (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // rawGitDir may be relative — resolve against the worktree path.
        let gitDir: String
        if rawGitDir.hasPrefix("/") {
            gitDir = rawGitDir
        } else {
            gitDir = (path as NSString).appendingPathComponent(rawGitDir)
        }
        // gitDir typically ends in "/.git" — the repo root is its parent.
        let resolved = URL(fileURLWithPath: gitDir).standardized.path
        let repoRoot = (resolved as NSString).deletingLastPathComponent
        return repoRoot
    }
}

// MARK: - worktree archive

struct WorktreeArchive: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "archive",
        abstract: "Archive a worktree"
    )

    @Argument(help: "Worktree name or ID")
    var nameOrID: String

    @Flag(name: .long, help: "Force archive even with uncommitted changes, or past a remote lane's safety checks")
    var force = false

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let client = SocketClient()
        let worktreeID = try resolveWorktreeNameOrID(nameOrID, client: client)

        let response = try client.send(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: worktreeID, force: force)
        ))
        if let refusal = Self.guardedRefusalMessage(for: response) {
            throw CLIError.rpcError(refusal)
        }
        try SocketClient.requireSuccess(response)

        if json {
            printJSON(["status": "archived", "id": worktreeID.uuidString])
        } else {
            print("Worktree archived.")
        }
    }

    /// The remedy this surface names for a remote lane's guard refusal.
    static let forceHint = "Re-run with --force to retire it anyway."

    /// The remedy this surface names for a local worktree's uncommitted-changes
    /// refusal.
    static let uncommittedForceHint = "Pass --force to archive anyway."

    /// The message for an archive refused by a guard `--force` lifts, with
    /// the flag that gets past it appended to the daemon's sentence, which
    /// states the fact alone:
    ///
    /// - `remoteLaneArchiveGuarded` – a remote lane with a working agent, a
    ///   provider-reported dirty checkout or a stale inventory.
    /// - `worktreeArchiveUncommitted` – a local worktree whose folder holds
    ///   uncommitted changes, or whose `git status` could not be read. The
    ///   daemon checks this for every client, so the CLI runs no check of its
    ///   own.
    ///
    /// `nil` for a success and for every other refusal, which keeps its plain
    /// error. Branches on the code, never the prose.
    static func guardedRefusalMessage(for response: RPCResponse) -> String? {
        guard !response.success else { return nil }
        let hint: String
        if response.errorCode == RPCErrorCode.remoteLaneArchiveGuarded.rawValue {
            hint = forceHint
        } else if response.errorCode == RPCErrorCode.worktreeArchiveUncommitted.rawValue {
            hint = uncommittedForceHint
        } else {
            return nil
        }
        return "\(response.error ?? "The archive was refused.") \(hint)"
    }
}

// MARK: - worktree auto-archive

struct WorktreeAutoArchive: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auto-archive",
        abstract: "Set whether a worktree auto-archives when its PR merges"
    )

    @Argument(help: "Worktree name or ID")
    var nameOrID: String

    @Argument(help: "on or off")
    var state: OnOffArgument

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let client = SocketClient()
        let worktreeID = try resolveWorktreeNameOrID(nameOrID, client: client)
        try client.callVoid(
            method: RPCMethod.worktreeSetAutoArchive,
            params: WorktreeSetAutoArchiveParams(worktreeID: worktreeID, enabled: state.boolValue)
        )
        if json {
            struct Result: Encodable { let status: String; let id: String; let enabled: Bool }
            printJSON(Result(status: "auto-archive", id: worktreeID.uuidString, enabled: state.boolValue))
        } else {
            print("Auto-archive \(state.rawValue) for worktree.")
        }
    }
}

// MARK: - worktree forget

struct WorktreeForget: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "forget",
        abstract: "Stop tracking a worktree WITHOUT deleting its directory from disk",
        discussion: """
            Unlike `archive`, `forget` does not run `git worktree remove`, so the
            worktree directory and all its files (including uncommitted and
            gitignored content) stay exactly in place. The worktree is removed
            from TBD entirely — it will not appear in either the active or
            archived listings.

            A forgotten worktree stays untracked: TBD does not adopt a git
            worktree on its own, even under one of its own worktree
            directories. Run `tbd worktree adopt <path>` to track it again.
            """
    )

    @Argument(help: "Worktree name or ID")
    var nameOrID: String

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let client = SocketClient()
        let worktreeID = try resolveWorktreeNameOrID(nameOrID, client: client)

        let result: WorktreeForgetResult = try client.call(
            method: RPCMethod.worktreeForget,
            params: WorktreeForgetParams(worktreeID: worktreeID),
            resultType: WorktreeForgetResult.self
        )

        if json {
            printJSON(result)
        } else {
            print("Worktree forgotten (directory left in place).")
            if !result.path.isEmpty {
                print("  Path: \(result.path)")
            }
        }
    }
}

// MARK: - worktree revive

struct WorktreeRevive: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "revive",
        abstract: "Revive an archived worktree"
    )

    @Argument(help: "Worktree name or ID")
    var nameOrID: String

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let client = SocketClient()
        let worktreeID = try resolveWorktreeNameOrID(nameOrID, client: client)

        let worktree: Worktree = try client.call(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: worktreeID),
            resultType: Worktree.self
        )

        if json {
            printJSON(worktree)
        } else {
            print("Worktree revived: \(worktree.displayName)")
            print("  Path: \(worktree.localPath)")
        }
    }
}

// MARK: - worktree rename

struct WorktreeRename: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Rename a worktree"
    )

    @Argument(help: "Worktree name or ID")
    var nameOrID: String

    @Argument(help: "New display name")
    var newName: String

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func run() async throws {
        let client = SocketClient()
        let worktreeID = try resolveWorktreeNameOrID(nameOrID, client: client)

        try client.callVoid(
            method: RPCMethod.worktreeRename,
            params: WorktreeRenameParams(worktreeID: worktreeID, displayName: newName)
        )

        print("Worktree renamed to: \(newName)")
    }
}

// MARK: - worktree reparent

struct WorktreeReparent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reparent",
        abstract: "Move a worktree under a new parent (or promote to top-level)"
    )

    @Argument(help: "Worktree name or ID")
    var nameOrID: String

    @Option(name: .long, help: "New parent worktree (name or ID). Mutually exclusive with --root.")
    var parent: String?

    @Flag(name: .long, help: "Promote the worktree to top-level (no parent). Mutually exclusive with --parent.")
    var root = false

    @Option(name: .long, help: "Sort order within the new sibling group (default: append to end).")
    var index: Int?

    @Flag(name: .long, help: "Output JSON")
    var json = false

    mutating func validate() throws {
        if parent == nil && !root {
            throw ValidationError("Specify either --parent <name-or-id> or --root.")
        }
        if parent != nil && root {
            throw ValidationError("--parent and --root are mutually exclusive.")
        }
    }

    mutating func run() async throws {
        let client = SocketClient()
        let worktreeID = try resolveWorktreeNameOrID(nameOrID, client: client)

        let newParentID: UUID?
        if let parent = parent {
            newParentID = try resolveWorktreeNameOrID(parent, client: client)
        } else {
            newParentID = nil
        }

        if let newParentID, newParentID == worktreeID {
            throw CLIError.invalidArgument("A worktree cannot be its own parent.")
        }

        // Every live row, for the sibling count; archived rows only when one of
        // the two named rows is archived.
        let allWorktrees = try WorktreeLookup(client: client)
            .rows(including: [worktreeID] + (newParentID.map { [$0] } ?? []))
        guard let moving = allWorktrees.first(where: { $0.id == worktreeID }) else {
            throw CLIError.invalidArgument("Worktree not found: \(nameOrID)")
        }

        let newSortOrder: Int
        if let idx = index {
            newSortOrder = idx
        } else {
            newSortOrder = allWorktrees.filter { wt in
                wt.repoID == moving.repoID
                    && wt.id != worktreeID
                    && wt.parentWorktreeID == newParentID
                    && (wt.status == .active || wt.status == .creating)
            }.count
        }

        try client.callVoid(
            method: RPCMethod.worktreeMove,
            params: WorktreeMoveParams(
                worktreeID: worktreeID,
                newParentID: newParentID,
                newSortOrder: newSortOrder
            )
        )

        if json {
            // Custom Encodable so `newParentID` serializes as explicit `null`
            // (rather than being omitted) when the worktree is promoted to root.
            struct ReparentJSON: Encodable {
                let worktreeID: String
                let newParentID: String?
                let newSortOrder: Int

                enum CodingKeys: String, CodingKey {
                    case worktreeID, newParentID, newSortOrder
                }

                func encode(to encoder: Encoder) throws {
                    var c = encoder.container(keyedBy: CodingKeys.self)
                    try c.encode(worktreeID, forKey: .worktreeID)
                    try c.encode(newSortOrder, forKey: .newSortOrder)
                    if let newParentID {
                        try c.encode(newParentID, forKey: .newParentID)
                    } else {
                        try c.encodeNil(forKey: .newParentID)
                    }
                }
            }
            printJSON(ReparentJSON(
                worktreeID: worktreeID.uuidString,
                newParentID: newParentID?.uuidString,
                newSortOrder: newSortOrder
            ))
        } else if let pid = newParentID {
            let parentName = allWorktrees.first(where: { $0.id == pid })?.displayName ?? pid.uuidString
            print("Reparented \(moving.displayName) under \(parentName)")
        } else {
            print("Reparented \(moving.displayName) to top level")
        }
    }
}

// MARK: - Helpers

/// Try to parse as UUID first; if that fails, look up by name using worktree.list.
func resolveWorktreeNameOrID(_ nameOrID: String, client: SocketClient) throws -> UUID {
    try resolveWorktreeNameOrID(nameOrID, lookup: WorktreeLookup(client: client))
}

/// Archived rows match too: `revive` takes a name, and a name shared by a live
/// and an archived row is ambiguous.
func resolveWorktreeNameOrID(_ nameOrID: String, lookup: WorktreeLookup) throws -> UUID {
    // Try UUID first
    if let id = UUID(uuidString: nameOrID) {
        return id
    }

    let matches = try lookup.rows(named: nameOrID)
    guard let match = matches.first else {
        throw CLIError.invalidArgument("No worktree found with name or ID: \(nameOrID)")
    }
    if matches.count > 1 {
        throw CLIError.invalidArgument("Multiple worktrees match '\(nameOrID)'. Use the full ID instead.")
    }
    return match.id
}
