import Foundation
import os
import Security
import TBDShared
import TBDKernel

private let logger = Logger(subsystem: "com.tbd.daemon", category: "gc")

/// Errors thrown by `OrphanGC.restore(recordID:)`.
public enum OrphanGCError: LocalizedError, CustomStringConvertible, Equatable {
    /// No `ReapRecord` exists with the given id.
    case recordNotFound(UUID)
    /// `restore(recordID:)` only supports `.agentWorktree` records — scratchpads
    /// have no restore path (there's nothing to recreate a bare tmp dir from),
    /// and an `.orphanProcess` record describes a kill, which nothing can undo.
    case unsupportedKind(ReapKind)
    /// The record was already restored once; restoring twice would attempt to
    /// recreate a worktree that (probably) already exists on disk.
    case alreadyRestored(UUID)

    public var description: String {
        switch self {
        case .recordNotFound(let id):
            return "OrphanGC: no reap record with id \(id)"
        case .unsupportedKind(let kind):
            return "OrphanGC: restore is only supported for .agentWorktree records, got .\(kind.rawValue)"
        case .alreadyRestored(let id):
            return "OrphanGC: reap record \(id) was already restored"
        }
    }

    public var errorDescription: String? { description }
}

// `OrphanGC.sweep` returns `TBDShared.GCSweepResult` (the Codable RPC wire
// type, RPCProtocol.swift) directly — a same-shaped local mirror type used to
// live here and silently module-shadow the shared one; it was consolidated
// away so the RPC handler needs no conversion.

/// Orchestrates one orphan-GC sweep: enumerates agent-worktree and scratchpad
/// candidates via the Task 5/6 collectors, gates them through the
/// `gcEnabled` master switch, reaps what's eligible, persists a `ReapRecord`
/// per reap, deletes expired snapshot refs whose branch anchor still exists,
/// and broadcasts `.reapRecordsChanged` whenever anything actually changed.
///
/// Every failure direction here is toward keeping/no-op: a DB read failure
/// short-circuits the whole sweep, an `lsof` timeout skips every leg but the
/// database-only notification prune and remote-session retention (never
/// treated as "no live processes"),
/// and `dryRun` never touches disk or the DB regardless of `gcEnabled`.
public actor OrphanGC {
    private let db: TBDDatabase
    private let git: GitManager
    private let broadcast: @Sendable (StateDelta) -> Void
    /// Optional-returning live-cwd provider. The provider returning `nil`
    /// means "live cwds could not be determined" and makes `sweep` skip every
    /// leg but the two database-only ones (notifications and remote-session
    /// retention); the property itself being `nil` means
    /// "use the real lsof".
    private let liveCWDsProvider: (@Sendable () async -> [String]?)?
    private let scratchpadBase: URL
    private let now: @Sendable () -> Date

    private let snapshot: ReapSnapshot
    private let agentCollector: AgentWorktreeCollector
    private let scratchpadCollector: ScratchpadCollector
    private let deletionQueueCollector: DeletionQueueCollector
    private let profileDirCollector: ProfileDirCollector
    private let holderRendezvousCollector: HolderRendezvousCollector
    private let attachmentsCollector: AttachmentsCollector
    /// The attachments root both halves of the reconciler pair read — the hourly
    /// sweep through `attachmentsCollector`, and `removedWorktreeCleanup`
    /// directly. Cached at init from the injected seam, so ONE seam governs
    /// both: re-resolving `TBDConstants.attachmentsDir` per call would let an
    /// injected base steer the sweep while the event-driven half kept walking
    /// the process-global one.
    private let attachmentsBase: URL
    private let rowlessHolderCollector: RowlessHolderCollector
    /// Resolves the remote-transcript cache root AND each row's cache path
    /// through `TBDConstants`, so the walk and the reference set cannot
    /// disagree on where a session's directory is. The process environment in
    /// production; tests pass a temp `TBD_HOME`.
    private let remoteTranscriptsEnvironment: [String: String]
    /// The `~/tbd/repos` root the unsent-prompt leg walks. `TBDConstants` in
    /// production; tests pass a temp directory.
    private let unsentPromptsReposBase: URL
    /// The `~/tbd/sessions` root the session-directory leg walks.
    /// `TBDConstants.sessionsDir()` in production; tests pass a temp directory.
    private let sessionsBase: URL
    /// The shared dev-server running-file directory the stale-file leg
    /// walks. `TBDConstants.devServersDir()` in production (honors
    /// `DEV_SERVERS_DIR`); tests pass a temp directory.
    private let devServersStore: DevServerRunningFileStore
    /// Liveness read for that leg. `.live` in production.
    private let devServerProbe: DevServerProcessProbe
    /// The `~/tbd/transcripts` root the retained-transcript leg walks, and the
    /// root it names every receipt's file under, so the walk and the reference
    /// set cannot disagree. `TBDConstants.retainedTranscriptsDir` in
    /// production; tests pass a temp directory.
    private let retainedTranscriptsBase: URL
    /// The scratch-space pool, `~/tbd/scratch`. The deletion-queue leg drains
    /// its `.deleting/` queue whatever the database holds and takes it as an
    /// archived scratch row's only allowed prefix; the orphan-process leg
    /// classifies against it. `TBDConstants.scratchDir` in production; tests
    /// pass a temp directory.
    private let scratchSpacesBase: URL
    /// Where each repo row's canonical worktree pool lives, read by the same
    /// two legs: the deletion-queue leg drains every pool's `.deleting/` queue.
    /// `WorktreeLayout()` in production, which reads `TBDConstants.worktreesDir`;
    /// tests pass a temp directory as `worktreesBase`.
    private let worktreeLayout: WorktreeLayout
    private let hangStackCollector: HangStackCollector
    /// Deletes the path-keyed Claude Code credentials item belonging to a
    /// quarantined profile dir. Injected so tests never reach the real login
    /// keychain, which `scripts/test.sh` cannot fence.
    private let credentialsKeychain: any ClaudeCredentialsKeychainDeleting
    /// Test-only injection seam: awaited once inside `reclaimDeletionQueue`,
    /// after the interrupted-archive candidate list has been computed and
    /// before any candidate is reaped. That is the exact window the pre-reap
    /// row re-read closes, and nothing else in the sweep is slow or
    /// interruptible enough to land a concurrent `forgetWorktree` in it
    /// deterministically. `nil` in production (both public inits omit it), so
    /// the sweep is unchanged there.
    private let beforeInterruptedArchiveReap: (@Sendable () async -> Void)?
    /// Test-only injection seam, the profile-dir twin of
    /// `beforeInterruptedArchiveReap`: awaited once inside
    /// `reapOrphanProfileDirs`, after the candidate list and the row snapshot have
    /// been taken and before any candidate is reaped. That is the exact window
    /// the pre-reap row re-read closes, and nothing else in that phase is slow
    /// or interruptible enough to land a concurrent profile creation in it
    /// deterministically. `nil` in production (both public inits omit it), so
    /// the sweep is unchanged there.
    private let beforeProfileDirReap: (@Sendable () async -> Void)?
    /// Test seam for the pid-to-cwd half of the sweep's `lsof` pass. `nil` in
    /// production, where the map comes from the same single pass that produces
    /// `liveCWDsProvider`'s path list — no second subprocess, no per-pid
    /// syscall.
    private let processCWDsProvider: (@Sendable () async -> [Int32: String]?)?
    /// The `ps` snapshot reader. Returning `nil` means "the process graph
    /// could not be determined", which skips the orphan-process phase — never
    /// "there are no orphans". Injected in tests; the real `/bin/ps` reader in
    /// production. The same closure is handed to `OrphanProcessCollector`,
    /// which re-reads through it immediately before each signal volley.
    private let processSnapshotProvider: @Sendable () async -> [ProcessSnapshotEntry]?
    /// One read of the kernel's process table, taken right after the `ps`
    /// snapshot: the start times each environment read is checked against.
    /// Returning `nil` means the table could not be read, which hides every
    /// environment for that sweep — the cwd rule then decides alone — rather
    /// than skipping the phase. `ProcessTableSnapshot.read()` in production;
    /// injected so a test can hand the sweep a scripted table, or none.
    private let processTableReader: @Sendable () -> ProcessTableSnapshot?
    private let orphanProcessCollector: OrphanProcessCollector
    /// The orphan-process phase's keep-list file,
    /// `TBDConstants.gcKeepProcessesPath` in production (so it follows
    /// `TBD_HOME`); tests pass a path inside their sandbox. Read once per
    /// phase, so an edit takes effect on the next sweep.
    private let gcKeepListPath: String
    /// The reconciler for TBD Server's launch residue and stale helper
    /// versions. Its job arm runs only when a `launchctl` runner was injected.
    /// `Daemon.swift` passes the real one; tests pass a fake or none, so no
    /// test reaches real launchd.
    private let launchHelperCollector: LaunchHelperCollector

    /// Production seam: an injected `lsofProvider` returns a non-optional
    /// `[String]` — by definition authoritative, it can't signal
    /// "unavailable". Wraps into the internal optional-returning provider.
    public init(
        db: TBDDatabase,
        git: GitManager,
        broadcast: @escaping @Sendable (StateDelta) -> Void,
        lsofProvider: (@Sendable () async -> [String])? = nil,
        scratchpadBase: URL? = nil,
        now: (@Sendable () -> Date)? = nil,
        profileDirBase: URL? = nil,
        hangStackBase: URL? = nil,
        credentialsKeychain: any ClaudeCredentialsKeychainDeleting = SecItemClaudeCredentialsKeychain(),
        signaller: any ProcessSignaller = ProductionProcessSignaller(),
        holdersBase: URL? = nil,
        launchctl: (any TBDKernel.LaunchctlRunning)? = nil,
        launchServices: (any LaunchServicesUnregistering)? = nil
    ) {
        var wrapped: (@Sendable () async -> [String]?)?
        if let lsofProvider {
            wrapped = { await lsofProvider() }
        }
        self.init(
            db: db, git: git, broadcast: broadcast, liveCWDsProvider: wrapped,
            scratchpadBase: scratchpadBase, now: now,
            profileDirBase: profileDirBase, hangStackBase: hangStackBase,
            credentialsKeychain: credentialsKeychain,
            signaller: signaller, holdersBase: holdersBase,
            launchctl: launchctl, launchServices: launchServices
        )
    }

    /// Internal seam (tests): the provider may return `nil` to simulate the
    /// real lsof path's "unavailable" sentinel (timeout / spawn failure /
    /// non-zero exit), which must make `sweep` skip every leg but the
    /// database-only notification prune and remote-session retention rather
    /// than be treated as "no live processes". `liveCWDsProvider` has no default so
    /// this never collides with the public init's defaulted overload.
    init(
        db: TBDDatabase,
        git: GitManager,
        broadcast: @escaping @Sendable (StateDelta) -> Void,
        liveCWDsProvider: (@Sendable () async -> [String]?)?,
        scratchpadBase: URL? = nil,
        now: (@Sendable () -> Date)? = nil,
        beforeInterruptedArchiveReap: (@Sendable () async -> Void)? = nil,
        profileDirBase: URL? = nil,
        hangStackBase: URL? = nil,
        credentialsKeychain: any ClaudeCredentialsKeychainDeleting = SecItemClaudeCredentialsKeychain(),
        beforeProfileDirReap: (@Sendable () async -> Void)? = nil,
        processCWDsProvider: (@Sendable () async -> [Int32: String]?)? = nil,
        processSnapshotProvider: (@Sendable () async -> [ProcessSnapshotEntry]?)? = nil,
        signaller: any ProcessSignaller = ProductionProcessSignaller(),
        orphanProcessGraceAttempts: Int = 30,
        orphanProcessPollInterval: Duration = .milliseconds(100),
        clock: any Clock<Duration> = ContinuousClock(),
        holdersBase: URL? = nil,
        attachmentsBase: URL? = nil,
        remoteTranscriptsEnvironment: [String: String]? = nil,
        reposBase: URL? = nil,
        sessionsBase: URL? = nil,
        devServersBase: URL? = nil,
        devServerProbe: DevServerProcessProbe? = nil,
        holderListenerProbe: (@Sendable (String) async -> Bool)? = nil,
        rowlessHolderHandshake: (@Sendable (String) async -> RowlessHolderHandshake)? = nil,
        rowlessHolderReclaimer: (any RowlessHolderReclaiming)? = nil,
        retainedTranscriptsBase: URL? = nil,
        scratchSpacesBase: URL? = nil,
        worktreesBase: URL? = nil,
        processEnvironmentReader: (@Sendable (Int32) -> ProcessEnvironmentMarkers)? = nil,
        processStartTimeReader: (@Sendable (Int32) -> Date?)? = nil,
        processTableReader: (@Sendable () -> ProcessTableSnapshot?)? = nil,
        gcKeepListPath: String? = nil,
        helperBase: URL? = nil,
        currentHelperVersion: Int = HelperVersion.current,
        launchctl: (any TBDKernel.LaunchctlRunning)? = nil,
        launchServices: (any LaunchServicesUnregistering)? = nil,
        helperProcessUse: (@Sendable () -> HelperProcessUse)? = nil,
        launchUserID: uid_t? = nil
    ) {
        let resolvedNow = now ?? Date.init
        let resolvedScratchpadBase = scratchpadBase ?? TBDConstants.claudeScratchpadBase
        // `ClaudeProfileConfigDirManager` owns where profile dirs live (and
        // honors `TBD_HOME` through `TBDConstants`), so the collector's base is
        // read from it rather than rebuilt here.
        let resolvedProfileDirBase = profileDirBase
            ?? ClaudeProfileConfigDirManager().baseDirectory
        // `HangStackRetention` owns where the app writes hang stacks, so the
        // collector's base is read from it rather than rebuilt here — that is
        // what keeps the writer's cap and this sweep pointed at one directory.
        let resolvedHangStackBase = hangStackBase ?? HangStackRetention.defaultBaseDirectory
        let snap = ReapSnapshot(git: git)

        self.db = db
        self.git = git
        self.broadcast = broadcast
        self.liveCWDsProvider = liveCWDsProvider
        self.scratchpadBase = resolvedScratchpadBase
        self.now = resolvedNow
        self.snapshot = snap
        self.beforeInterruptedArchiveReap = beforeInterruptedArchiveReap
        self.beforeProfileDirReap = beforeProfileDirReap
        self.credentialsKeychain = credentialsKeychain
        self.agentCollector = AgentWorktreeCollector(git: git, snapshot: snap, now: resolvedNow)
        self.scratchpadCollector = ScratchpadCollector(base: resolvedScratchpadBase)
        self.deletionQueueCollector = DeletionQueueCollector(git: git, now: resolvedNow)
        self.profileDirCollector = ProfileDirCollector(
            base: resolvedProfileDirBase, now: resolvedNow)
        let resolvedHoldersBase = holdersBase ?? TBDConstants.holdersDir()
        self.holderRendezvousCollector = HolderRendezvousCollector(
            base: resolvedHoldersBase,
            now: resolvedNow,
            isListening: holderListenerProbe ?? HolderRendezvousCollector.probeForListener)
        self.rowlessHolderCollector = RowlessHolderCollector(
            base: resolvedHoldersBase,
            now: resolvedNow,
            handshake: rowlessHolderHandshake,
            reclaimer: rowlessHolderReclaimer)
        let resolvedAttachmentsBase = attachmentsBase ?? TBDConstants.attachmentsDir
        self.attachmentsBase = resolvedAttachmentsBase
        self.attachmentsCollector = AttachmentsCollector(
            base: resolvedAttachmentsBase, now: resolvedNow)
        self.hangStackCollector = HangStackCollector(base: resolvedHangStackBase)
        self.remoteTranscriptsEnvironment = remoteTranscriptsEnvironment
            ?? ProcessInfo.processInfo.environment
        self.unsentPromptsReposBase = reposBase ?? TBDConstants.reposDir
        self.sessionsBase = sessionsBase ?? TBDConstants.sessionsDir()
        self.devServersStore = DevServerRunningFileStore(
            directory: devServersBase ?? TBDConstants.devServersDir())
        self.devServerProbe = devServerProbe ?? .live
        self.retainedTranscriptsBase = retainedTranscriptsBase
            ?? TBDConstants.retainedTranscriptsDir
        self.scratchSpacesBase = scratchSpacesBase ?? TBDConstants.scratchDir
        self.worktreeLayout = worktreesBase.map { WorktreeLayout(worktreesBase: $0) }
            ?? WorktreeLayout()
        self.processCWDsProvider = processCWDsProvider
        let resolvedSnapshotProvider: @Sendable () async -> [ProcessSnapshotEntry]? =
            processSnapshotProvider ?? { await OrphanProcessCollector.realProcessSnapshot() }
        self.processSnapshotProvider = resolvedSnapshotProvider
        // Both per-pid kernel reads, and the process-table read each start-time
        // read is checked against, are seams so no test ever reads a real
        // process's environment or start time.
        let resolvedTableReader: @Sendable () -> ProcessTableSnapshot? =
            processTableReader ?? { ProcessTableSnapshot.read() }
        self.processTableReader = resolvedTableReader
        let resolvedEnvironmentReader: @Sendable (Int32) -> ProcessEnvironmentMarkers =
            processEnvironmentReader ?? { ProcessEnvironmentReader.markers(pid: $0) }
        let resolvedStartTimeReader: @Sendable (Int32) -> Date? =
            processStartTimeReader ?? { ProcessStartTime.startTime(pid: $0) }
        self.orphanProcessCollector = OrphanProcessCollector(
            signaller: signaller, snapshotProvider: resolvedSnapshotProvider, now: resolvedNow,
            environmentReader: resolvedEnvironmentReader,
            startTimeReader: resolvedStartTimeReader,
            graceAttempts: orphanProcessGraceAttempts,
            pollInterval: orphanProcessPollInterval,
            clock: clock)
        self.gcKeepListPath = gcKeepListPath ?? TBDConstants.gcKeepProcessesPath
        self.launchHelperCollector = LaunchHelperCollector(
            helperBase: helperBase
                ?? KernelPaths.helperDir(environment: ProcessInfo.processInfo.environment),
            launchctl: launchctl,
            launchServices: launchServices,
            userID: launchUserID ?? getuid(),
            processUse: helperProcessUse ?? { HelperProcessUse.read() },
            now: resolvedNow,
            currentVersion: currentHelperVersion)
    }

    // MARK: - Sweep

    /// Runs one full orphan-GC pass. `dryRun` computes and returns `planned`
    /// without touching disk or the DB, regardless of `gcEnabled`. When
    /// `gcEnabled` is `false` and `dryRun` is also `false`, the sweep does
    /// nothing at all — not even the `lsof` pass. When `lsof` fails, only the
    /// legs that run before it take effect: the notification prune,
    /// remote-session retention, and TBD Server's launch residue and helper
    /// versions.
    public func sweep(dryRun: Bool = false) async -> GCSweepResult {
        var planned: [String] = []
        var reaped = 0
        // Counted separately from `reaped` on purpose: hang-stack files produce
        // no `ReapRecord`, so they must NOT arm the `.reapRecordsChanged`
        // broadcast below, which stays keyed to the record-producing phases.
        // They are still added to the returned total so `tbd gc sweep` reports
        // honestly.
        var hangStacksReaped = 0
        // Same reasoning as `hangStacksReaped`: unsent-prompt files produce no
        // `ReapRecord`.
        var unsentPromptsReaped = 0
        var sessionDirectoriesReaped = 0
        var devServerFilesReaped = 0
        // Same reasoning again: a checkout template produces no `ReapRecord`.
        var checkoutTemplatesReaped = 0
        // And again: a notification row produces no `ReapRecord`.
        var notificationsReaped = 0
        // And a remote-session row, deleted or dismissed, produces none either;
        // the leg broadcasts `.remoteSessionsChanged` itself.
        var remoteSessionsReaped = 0

        guard let config = try? await db.config.get() else { return .init(planned: [], reaped: 0) }
        guard config.gcEnabled || dryRun else { return .init(planned: ["gc disabled"], reaped: 0) }

        // Before the lsof gate, deliberately: this leg reads and writes only
        // the database, so an lsof outage is no reason to skip it.
        await reclaimNotifications(dryRun: dryRun, planned: &planned, reaped: &notificationsReaped)

        // Also database-only, so also before the lsof gate; and before the
        // remote-transcript leg, which then sees the rows this one dismissed
        // or deleted in the same sweep.
        await reclaimRemoteSessions(dryRun: dryRun, planned: &planned, reaped: &remoteSessionsReaped)

        // Before the lsof gate too: whether a launch job runs comes from
        // launchd, and whether a helper version is in use from the process
        // table, so no live cwd bears on either. Counted apart from `reaped`
        // for the same reason as `hangStacksReaped`: it writes no `ReapRecord`.
        let launchHelperReaped = await launchHelperCollector.reclaim(
            graceSeconds: config.gcGraceSeconds, dryRun: dryRun, planned: &planned)

        guard let live = await liveCWDs() else {
            logger.error("gc: lsof unavailable this sweep (timeout or spawn failure) — skipping the rest")
            return .init(
                planned: planned + ["lsof unavailable - sweep skipped"],
                reaped: notificationsReaped + remoteSessionsReaped + launchHelperReaped)
        }

        // nil when the read failed: the template leg must tell that apart
        // from a successful read that found no repos.
        let reposRead = try? await db.repos.list()
        let repos = reposRead ?? []
        for repo in repos {
            let candidates = await agentCollector.candidates(repoPath: repo.path)
            for candidate in candidates {
                switch await agentCollector.decide(
                    candidate, liveCWDs: live.paths, graceSeconds: config.gcGraceSeconds) {
                case .keep(let reason):
                    planned.append("KEEP \(reason) \(candidate.path)")
                    logger.debug("gc: keep \(reason, privacy: .public) \(candidate.path, privacy: .public)")
                case .reap:
                    planned.append("REAP agent-worktree \(candidate.path)")
                    // The outer `gcEnabled || dryRun` guard means a non-dry
                    // run here always has gcEnabled == true.
                    guard !dryRun else { continue }
                    if let record = await agentCollector.reap(
                        candidate, freshLiveCWDs: { await self.liveCWDs()?.paths }) {
                        await insertReapRecord(record)
                        reaped += 1
                        logger.info("""
                        gc: reaped agent worktree \(candidate.path, privacy: .public) \
                        snapshot=\(record.snapshotRef ?? "none", privacy: .public)
                        """)
                        // The reaped worktree may have had its own Claude Code
                        // scratchpad; clean that up too.
                        if let scratchRecord = await scratchpadCollector.cleanUp(
                            forRemovedWorktreePath: candidate.path, repoPath: candidate.repoPath, now: now()
                        ) {
                            await insertReapRecord(scratchRecord)
                            reaped += 1
                            planned.append("REAP scratchpad \(scratchRecord.worktreePath)")
                        }
                    } else {
                        planned.append("KEEP snapshot-failed \(candidate.path)")
                        logger.warning("gc: reap refused (late gate) for \(candidate.path, privacy: .public)")
                    }
                }
            }
        }

        // One read of the archived rows for both consumers below: the deletion
        // queue wants the ones whose directory survives, scratchpad
        // reconciliation the ones whose directory is gone.
        let archived = (try? await db.worktrees.list(status: .archived)) ?? []

        await reclaimDeletionQueue(
            repos: repos, archived: archived, live: live.paths,
            graceSeconds: config.gcGraceSeconds, dryRun: dryRun,
            planned: &planned, reaped: &reaped
        )

        await reconcileScratchpads(
            repos: repos, archived: archived, dryRun: dryRun,
            planned: &planned, reaped: &reaped
        )

        await reclaimProfileDirs(
            config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        await reclaimOrphanProcesses(
            config: config, repos: repos, live: live,
            dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        // Before the rendezvous file sweep, deliberately. A holder this phase
        // kills leaves a socket behind that nothing else will ever unlink, and
        // running the file sweep next means one pass reclaims both the process
        // and its residue.
        await reclaimRowlessHolders(
            config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        await reclaimHolderRendezvous(
            config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        // After the socket arm, deliberately: anything that arm reclaimed took
        // its lock and log with it, so this one only ever sees residue the
        // socket arm structurally cannot reach.
        await reclaimHolderRendezvousOrphanPairs(
            config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        await reclaimRetainedTranscripts(
            config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        await reclaimRemoteTranscriptCaches(
            config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
        )

        await reclaimAttachments(dryRun: dryRun, planned: &planned, reaped: &reaped)

        reclaimUnsentPrompts(dryRun: dryRun, planned: &planned, reaped: &unsentPromptsReaped)

        await reclaimSessionDirectories(
            config: config, dryRun: dryRun, planned: &planned, reaped: &sessionDirectoriesReaped
        )

        reclaimStaleDevServerFiles(
            config: config, dryRun: dryRun, planned: &planned, reaped: &devServerFilesReaped)
        reclaimCheckoutTemplates(
            config: config, repos: reposRead, dryRun: dryRun,
            planned: &planned, reaped: &checkoutTemplatesReaped
        )

        await reclaimHangStacks(
            config: config, dryRun: dryRun, planned: &planned, reaped: &hangStacksReaped
        )

        // Snapshot retention never runs in dryRun; the outer guard already
        // establishes gcEnabled for any non-dry run.
        if !dryRun {
            await gcOldSnapshots(retentionDays: config.gcSnapshotRetentionDays)
        }

        if reaped > 0 { broadcast(.reapRecordsChanged) }
        return .init(
            planned: planned,
            reaped: reaped + hangStacksReaped + unsentPromptsReaped + devServerFilesReaped
                + checkoutTemplatesReaped
                + sessionDirectoriesReaped
                + notificationsReaped
                + remoteSessionsReaped
                + launchHelperReaped)
    }

    // MARK: - Notifications

    /// How long a read notification is kept. Nothing reads a notification
    /// back once it is marked read — the only production reader is the
    /// per-worktree unread summary — so this is a short history, not a
    /// contract anything depends on.
    static let notificationReadRetention: TimeInterval = 7 * 24 * 60 * 60

    /// Prunes the `notification` table, which otherwise only grows: one row
    /// per turn end of every session, each holding that turn's final message
    /// (`docs/specs/2026-10-25-state-db-retention-design.md`).
    ///
    /// Removes read rows older than `notificationReadRetention` and every row,
    /// read or unread, on an archived worktree, whose badges nobody can see.
    /// Unread rows on any other worktree are never removed. Runs under
    /// `gcEnabled` alone, with no flag of its own: it removes data nothing
    /// reads.
    ///
    /// A dry run counts what a real run would remove and deletes nothing. No
    /// `ReapRecord` is written: there is no worktree directory involved and
    /// nothing a `tbd gc restore` could put back.
    private func reclaimNotifications(
        dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        // Through the date seam: the cutoff is compared against a persisted
        // timestamp, which is data rather than behavior.
        let cutoff = now().addingTimeInterval(-Self.notificationReadRetention)

        if dryRun {
            do {
                let count = try await db.notifications.countExpired(readBefore: cutoff)
                if count > 0 { planned.append("REAP notifications \(count)") }
            } catch {
                planned.append("KEEP rows-unreadable notifications")
                logger.error("""
                gc: notification rows unreadable this sweep \
                (\(error.localizedDescription, privacy: .public)) — skipping the phase
                """)
            }
            return
        }

        do {
            let removed = try await db.notifications.deleteExpired(readBefore: cutoff)
            guard removed > 0 else { return }
            planned.append("REAP notifications \(removed)")
            reaped += removed
            logger.info("""
            gc: dropped \(removed, privacy: .public) notification row(s): read and created \
            before \(cutoff.description, privacy: .public), or on archived worktrees
            """)
        } catch {
            planned.append("KEEP row-delete-failed notifications")
            logger.warning("""
            gc: could not drop expired notification rows \
            (\(error.localizedDescription, privacy: .public))
            """)
        }
    }

    // MARK: - Remote sessions

    /// How long the remote-session leg waits on both of its rules: a gone row
    /// is deleted this long after TBD last saw it, and a still-listed row is
    /// dismissed once it has been reported exited for this long. One constant
    /// for both, as the retention rule the remote-backends design set.
    static let remoteSessionRetention: TimeInterval = 7 * 24 * 60 * 60

    /// Clears the `remote_session` mirror, which otherwise only grows: a gone
    /// row stays until someone dismisses it, and a dismissed row stays for
    /// good (`docs/specs/2026-12-03-remote-session-auto-clear-design.md`).
    ///
    /// Deletes gone rows last seen more than `remoteSessionRetention` ago and
    /// dismisses still-listed rows reported exited for that long, measured to
    /// their last sighting; pinned rows and rows with an open lane are exempt.
    /// `RemoteSessionStore.applyRetention` holds both rules and runs them in
    /// one write transaction. Runs under `gcEnabled` alone, with no flag of its
    /// own: it removes only rows the user could dismiss by hand or the
    /// provider has already stopped listing. Never calls a provider verb.
    ///
    /// Broadcasts `.remoteSessionsChanged` when a row changed, so the sidebar
    /// and the phone refresh as they do after a manual Dismiss. A dry run
    /// counts what each rule would change and changes nothing. No
    /// `ReapRecord`: there is no worktree directory involved and nothing a
    /// `tbd gc restore` could put back.
    private func reclaimRemoteSessions(
        dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        // Through the date seam: the rules compare persisted timestamps,
        // which is data rather than behavior.
        let asOf = now()

        if dryRun {
            do {
                let counts = try await db.remoteSessions.countRetention(
                    now: asOf, retention: Self.remoteSessionRetention)
                Self.planRemoteSessionRetention(counts, planned: &planned)
            } catch {
                planned.append("KEEP rows-unreadable remote-sessions")
                logger.error("""
                gc: remote-session rows unreadable this sweep \
                (\(error.localizedDescription, privacy: .public)) — skipping the phase
                """)
            }
            return
        }

        do {
            let outcome = try await db.remoteSessions.applyRetention(
                now: asOf, retention: Self.remoteSessionRetention)
            guard outcome.deleted > 0 || outcome.dismissed > 0 else { return }
            Self.planRemoteSessionRetention(outcome, planned: &planned)
            reaped += outcome.deleted + outcome.dismissed
            logger.info("""
            gc: deleted \(outcome.deleted, privacy: .public) gone remote-session row(s) and \
            dismissed \(outcome.dismissed, privacy: .public) long-exited one(s)
            """)
            broadcast(.remoteSessionsChanged)
        } catch {
            planned.append("KEEP row-update-failed remote-sessions")
            logger.warning("""
            gc: could not apply remote-session retention \
            (\(error.localizedDescription, privacy: .public))
            """)
        }
    }

    /// The plan lines for one retention outcome: one per rule that changed,
    /// or would change, a row.
    private static func planRemoteSessionRetention(
        _ outcome: RemoteSessionRetentionOutcome, planned: inout [String]
    ) {
        if outcome.deleted > 0 { planned.append("REAP remote-sessions \(outcome.deleted)") }
        if outcome.dismissed > 0 { planned.append("DISMISS remote-sessions \(outcome.dismissed)") }
    }

    // MARK: - Checkout templates

    /// Reclaims `~/tbd/repos/<repoID>/checkout-template/` — the named
    /// reconciler for the template `CheckoutTemplateStore` keeps per repo —
    /// when no repo row has that ID, or for every repo while
    /// `clone_checkout_enabled` is off, so turning the feature off returns the
    /// space within one sweep.
    ///
    /// Under `gcEnabled` alone, with no flag of its own: a template is a cache
    /// TBD wrote and rebuilds on demand, holding nothing a person made. A
    /// removal that races a create costs that create a full checkout, never
    /// correctness — the create falls back whenever its clone is incomplete.
    ///
    /// `repos` is nil when the sweep could not read the repo list. A failed
    /// read never counts as "this repo is gone"; a successful empty list does,
    /// so removing the last repo still returns its template's space.
    ///
    /// No `ReapRecord`: there is no worktree to key one by.
    private func reclaimCheckoutTemplates(
        config: Config, repos: [Repo]?, dryRun: Bool,
        planned: inout [String], reaped: inout Int
    ) {
        let fm = FileManager.default
        guard let repoDirs = try? fm.contentsOfDirectory(atPath: unsentPromptsReposBase.path) else {
            return
        }
        let liveRepoIDs = repos.map { Set($0.map(\.id.uuidString)) }
        for repoDir in repoDirs.sorted() where !repoDir.hasPrefix(".") {
            let template = unsentPromptsReposBase
                .appendingPathComponent(repoDir)
                .appendingPathComponent(TBDConstants.checkoutTemplateDirName)
            guard fm.fileExists(atPath: template.path) else { continue }
            let reason: String
            if let liveRepoIDs, !liveRepoIDs.contains(repoDir) {
                reason = "repo-removed"
            } else if !config.cloneCheckoutEnabled {
                reason = "clone-checkout-off"
            } else {
                continue
            }
            planned.append("REAP checkout-template \(reason) \(template.path)")
            // The outer `gcEnabled || dryRun` guard means every line below
            // runs only with gcEnabled == true.
            guard !dryRun else { continue }
            do {
                try fm.removeItem(at: template)
                reaped += 1
                logger.info("gc: reclaimed checkout template \(template.path, privacy: .public)")
            } catch {
                planned.append("KEEP remove-failed \(template.path)")
                logger.warning("""
                gc: could not remove \(template.path, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    // MARK: - Unsent first messages

    /// How long an unsent first message is kept before the sweep reclaims it:
    /// 30 days. The root `CLAUDE.md` OrphanGC entry states the same figure.
    static let unsentPromptRetention: TimeInterval = 30 * 24 * 60 * 60

    /// Reclaims files under `~/tbd/repos/<repoID>/unsent-prompts/` older than
    /// `unsentPromptRetention` (30 days) by modification date — the named reconciler for
    /// the first messages written there when a worktree creation fails: by the
    /// daemon for a message parked in the row it deletes, by the app for a
    /// composer draft or a refused park.
    ///
    /// Under `gcEnabled` alone, with no flag of its own: each file is a copy
    /// the operator was told about (alert, path, pasteboard) when it was
    /// written, and a month is long enough to have acted on it. `dryRun` plans
    /// without touching disk, as everywhere in `sweep`.
    ///
    /// Only regular files directly inside an `unsent-prompts` directory are
    /// candidates; anything else there is left alone, and an unreadable date
    /// keeps. Repo directories are walked whether or not a repo row still
    /// exists, since a removed repo's drafts age out the same way.
    ///
    /// No `ReapRecord`: there is no worktree to key one by.
    private func reclaimUnsentPrompts(dryRun: Bool, planned: inout [String], reaped: inout Int) {
        let fm = FileManager.default
        guard let repoDirs = try? fm.contentsOfDirectory(atPath: unsentPromptsReposBase.path) else {
            return
        }
        let asOf = now()
        for repoDir in repoDirs.sorted() where !repoDir.hasPrefix(".") {
            let dir = unsentPromptsReposBase
                .appendingPathComponent(repoDir)
                .appendingPathComponent(TBDConstants.unsentPromptsDirName)
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names.sorted() {
                let path = dir.appendingPathComponent(name).path
                guard let attributes = try? fm.attributesOfItem(atPath: path),
                      attributes[.type] as? FileAttributeType == .typeRegular
                else { continue }
                guard let modified = attributes[.modificationDate] as? Date else {
                    planned.append("KEEP unknown-age \(path)")
                    continue
                }
                guard asOf.timeIntervalSince(modified) >= Self.unsentPromptRetention else {
                    planned.append("KEEP retention \(path)")
                    continue
                }
                planned.append("REAP unsent-prompt \(path)")
                // The outer `gcEnabled || dryRun` guard means every line below
                // runs only with gcEnabled == true.
                guard !dryRun else { continue }
                do {
                    try fm.removeItem(atPath: path)
                    reaped += 1
                    logger.info("gc: reclaimed unsent first message \(path, privacy: .public)")
                } catch {
                    planned.append("KEEP remove-failed \(path)")
                    logger.warning("""
                    gc: could not remove \(path, privacy: .public): \
                    \(error.localizedDescription, privacy: .public)
                    """)
                }
            }
        }
    }

    // MARK: - Session directories

    /// How long a `composer-draft.unrestored` file is kept after its last
    /// write: 30 days. The root `CLAUDE.md` OrphanGC entry states the same figure.
    static let unrestoredDraftRetention: TimeInterval = 30 * 24 * 60 * 60

    /// Reclaims `~/tbd/sessions/<claudeSessionID>/` — the named reconciler for
    /// the per-session files the session mod and the daemon share
    /// (`docs/specs/2026-10-19-tbd-session-mod-design.md`, "Reclaiming files").
    ///
    /// A directory stays while a terminal row, or a closed-terminal history
    /// row in a worktree that is not archived, names its session ID: both are
    /// ways a person can still resume the session. An unreferenced directory
    /// goes once nothing in it was created or modified within `gcGraceSeconds`.
    /// Inside a kept directory, a `composer-draft.unrestored` goes 30 days
    /// after its last write, since nothing else ever clears it.
    ///
    /// Under `gcEnabled` alone. If either reference query throws, the whole
    /// arm is skipped: an unread table must never read as "nothing refers to
    /// it". No `ReapRecord`: there is no worktree to key one by. `dryRun`
    /// plans without touching disk.
    private func reclaimSessionDirectories(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        let candidates = Self.sessionDirectoryNames(base: sessionsBase.path)
        guard !candidates.isEmpty else { return }

        let referenced: Set<String>
        do {
            let terminals = try await db.terminals.claudeSessionReferences()
            let history = try await db.terminalHistory.claudeSessionReferencesInUnarchivedWorktrees()
            referenced = terminals.union(history)
        } catch {
            logger.error("""
            gc: rows unreadable this sweep (\(error.localizedDescription, privacy: .public)) \
            — skipping the session-directory phase
            """)
            planned.append("KEEP rows-unreadable session-directories")
            return
        }

        let asOf = now()
        for name in candidates {
            let directory = sessionsBase.appendingPathComponent(name).path
            if referenced.contains(name) {
                planned.append("KEEP referenced \(directory)")
                reclaimStaleUnrestoredDraft(
                    directory: directory, asOf: asOf, dryRun: dryRun, planned: &planned,
                    reaped: &reaped)
                continue
            }
            if let reason = Self.youngRemoteTranscriptCacheKeepReason(
                directory: directory, asOf: asOf, graceSeconds: config.gcGraceSeconds) {
                planned.append("KEEP \(reason) \(directory)")
                continue
            }
            planned.append("REAP session-directory \(directory)")
            guard !dryRun else { continue }
            do {
                try FileManager.default.removeItem(atPath: directory)
                reaped += 1
                logger.info("gc: reclaimed session directory \(directory, privacy: .public)")
            } catch {
                planned.append("KEEP remove-failed \(directory)")
                logger.warning("""
                gc: could not remove \(directory, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    /// Names of the non-hidden subdirectories of the sessions root, sorted. A
    /// synchronous helper so the async arm never holds a `FileManager` across
    /// an `await`. An unreadable or absent root yields nothing.
    private static func sessionDirectoryNames(base: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: base) else { return [] }
        return names.sorted().filter { name in
            guard !name.hasPrefix(".") else { return false }
            var isDirectory: ObjCBool = false
            return fm.fileExists(atPath: "\(base)/\(name)", isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
    }

    /// The 30-day rule for one kept session directory's `composer-draft.unrestored`.
    private func reclaimStaleUnrestoredDraft(
        directory: String, asOf: Date, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) {
        let fm = FileManager.default
        let path = "\(directory)/\(SessionModFiles.composerDraftUnrestoredFileName)"
        guard let attributes = try? fm.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular
        else { return }
        guard let modified = attributes[.modificationDate] as? Date else {
            planned.append("KEEP unknown-age \(path)")
            return
        }
        guard asOf.timeIntervalSince(modified) >= Self.unrestoredDraftRetention else {
            planned.append("KEEP retention \(path)")
            return
        }
        planned.append("REAP unrestored-draft \(path)")
        guard !dryRun else { return }
        do {
            try fm.removeItem(atPath: path)
            reaped += 1
            logger.info("gc: reclaimed unrestored draft \(path, privacy: .public)")
        } catch {
            planned.append("KEEP remove-failed \(path)")
            logger.warning("""
            gc: could not remove \(path, privacy: .public): \
            \(error.localizedDescription, privacy: .public)
            """)
        }
    }

    // MARK: - Dev server running files

    /// Deletes running files in the shared dev-server directory whose
    /// process is definitely gone (`DevServerRunningFileStore.liveness`
    /// reads stale; a probe that fails reads unknown and keeps the file) and whose
    /// modification date is at least `gcGraceSeconds` old
    /// (docs/specs/2026-10-11-dev-servers-design.md, "Who reclaims what").
    ///
    /// Under `gcEnabled` alone. Reads and deletes files only; it never
    /// signals a process. Malformed and newer-version files are kept: another
    /// tool may own them. No `ReapRecord`.
    private func reclaimStaleDevServerFiles(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) {
        let asOf = now()
        for entry in devServersStore.scan().entries {
            switch DevServerRunningFileStore.liveness(of: entry.file, probe: devServerProbe) {
            case .stale:
                break
            case .live:
                planned.append("KEEP live \(entry.path)")
                continue
            case .unknown:
                // A failed probe is not a dead process: keep the file.
                planned.append("KEEP unknown \(entry.path)")
                continue
            }
            guard let modified = entry.modifiedAt,
                  asOf.timeIntervalSince(modified) >= TimeInterval(config.gcGraceSeconds) else {
                planned.append("KEEP grace \(entry.path)")
                continue
            }
            planned.append("REAP dev-server-file \(entry.path)")
            // The outer `gcEnabled || dryRun` guard means every line below
            // runs only with gcEnabled == true.
            guard !dryRun else { continue }
            do {
                try FileManager.default.removeItem(atPath: entry.path)
                reaped += 1
                logger.info("gc: reclaimed stale dev server file \(entry.path, privacy: .public)")
            } catch {
                planned.append("KEEP remove-failed \(entry.path)")
                logger.warning("""
                gc: could not remove \(entry.path, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    /// Reclaims hang-stack diagnostic files under
    /// `~/Library/Logs/TBD/hang-stacks/` that are past the retention policy —
    /// older than `HangStackRetention.maxAge`, or outside the newest
    /// `HangStackRetention.maxFiles`
    /// (`docs/specs/2026-08-29-hang-stack-reclaimer-design.md`).
    ///
    /// Gated by `gcHangStacksEnabled` on top of `gcEnabled`, the same shape
    /// `reclaimProfileDirs` uses and for the same reason: this phase deletes
    /// persisted state from a background sweep, which the house rule puts
    /// behind a default-off flag until it has soaked. `dryRun` bypasses the
    /// flag exactly as `sweep` lets it bypass `gcEnabled` — someone deciding
    /// whether to enable a default-off flag needs to see what enabling it would
    /// reclaim first — and touches nothing either way.
    ///
    /// **Reports in aggregate, and persists no `ReapRecord`.** A hang stack is
    /// not restorable and belongs to no repo, so a record would never surface
    /// anywhere; and one row per file would write tens of thousands of rows
    /// into `reap_records` on a first sweep — a new unbounded table to record
    /// the end of an unbounded directory. For the same reason the plan gets one
    /// line rather than one per file: 25,000 lines in an RPC response is not a
    /// plan anyone reads.
    private func reclaimHangStacks(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        guard config.gcHangStacksEnabled || dryRun else { return }

        let selected = hangStackCollector.candidates(
            now: now(), graceSeconds: config.gcGraceSeconds)
        guard !selected.isEmpty else { return }

        let plannedBytes = selected.reduce(Int64(0)) { $0 + $1.sizeBytes }
        // The COLLECTOR's base, never the one that was injected: it resolves
        // its base at construction, so with a symlinked base the two spell
        // different directories — and a plan line that names a directory the
        // reap does not touch is the exact mismatch `resolvedDirectory` exists
        // to kill.
        planned.append("""
        REAP hang-stacks \(hangStackCollector.base.path) files=\(selected.count) \
        bytes=\(plannedBytes)
        """)
        // This phase's guard is `gcHangStacksEnabled || dryRun`, so every line
        // below runs only with the flag actually on.
        guard !dryRun else { return }

        let result = hangStackCollector.reap(selected)
        guard result.files > 0 else { return }
        reaped += result.files
        logger.info("""
        gc: reaped \(result.files, privacy: .public) hang-stack file(s) \
        (\(result.bytes, privacy: .public) bytes) from \
        \(self.hangStackCollector.base.path, privacy: .public)
        """)
    }

    /// Reclaims worktree directories that outlived their archive: entries
    /// already queued in a pool's `.deleting/`, archives that a pre-queue
    /// release failed to remove, and git registrations that outlived the
    /// directory they point at.
    ///
    /// The archived-row scan is deliberately the mirror of
    /// `reconcileScratchpads`, which reads the same rows and keeps the ones
    /// whose directory is *gone*. The ones that remain are exactly this
    /// method's step-2 input; the ones it keeps are step 3's.
    private func reclaimDeletionQueue(
        repos: [Repo], archived: [Worktree], live: [String], graceSeconds: Int, dryRun: Bool,
        planned: inout [String], reaped: inout Int
    ) async {
        let layout = worktreeLayout
        let scratchPrefix = scratchSpacesBase.path
        var repoPathByID: [UUID: String] = [:]
        var prefixesByRepoID: [UUID: [String]] = [:]
        var pools: Set<String> = []
        for repo in repos {
            repoPathByID[repo.id] = repo.path
            let prefixes = layout.legacyAndCanonicalPrefixes(for: repo)
            prefixesByRepoID[repo.id] = prefixes
            pools.formUnion(prefixes)
        }
        pools.insert(scratchPrefix)
        // `WorktreeDeletionQueue.enqueue` derives the pool from the worktree's
        // own parent directory, and an adopted worktree can live anywhere — so
        // archiving one creates a `.deleting/` queue outside every layout
        // prefix, which an interrupted drain would otherwise leave in the
        // user's own directory forever. Every archived row's parent is
        // therefore a pool worth draining. This widens only what gets
        // DRAINED, never what step 2 may reclaim: an entry sitting in
        // `.deleting/<uuid>` is there because TBD renamed it there, so it
        // needs no provenance gate.
        for row in archived {
            let parent = (row.localPath as NSString).deletingLastPathComponent
            guard parent.hasPrefix("/"), parent != "/" else { continue }
            pools.insert(parent)
        }

        // 1. Entries already queued — unconditionally reclaimable.
        for entry in deletionQueueCollector.pendingEntries(pools: Array(pools)) {
            planned.append("REAP queued-deletion \(entry.path)")
            guard !dryRun else { continue }
            if await deletionQueueCollector.drain(entry) {
                reaped += 1
                logger.info("gc: drained queued deletion \(entry.path, privacy: .public)")
            }
        }

        // 2. Archives that never finished.
        let candidates = await deletionQueueCollector.interruptedArchives(
            worktrees: archived,
            repoPathByID: repoPathByID,
            prefixesByRepoID: prefixesByRepoID,
            scratchPrefix: scratchPrefix
        )
        await beforeInterruptedArchiveReap?()
        for candidate in candidates {
            switch await deletionQueueCollector.decide(
                candidate, liveCWDs: live, graceSeconds: graceSeconds
            ) {
            case .keep(let reason):
                planned.append("KEEP \(reason) \(candidate.path)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(candidate.path, privacy: .public)
                """)
            case .reap:
                planned.append("REAP archived-worktree \(candidate.path)")
                guard !dryRun else { continue }
                // Measure BEFORE the reap, the same order
                // `ScratchpadCollector.cleanUp` and
                // `AgentWorktreeCollector.reap` use: `reap` renames the
                // directory into the queue and the drain below unlinks it, so
                // this is the last moment its size can be read. A `nil` here
                // (du failed or timed out) is the unmeasured record we would
                // have written anyway.
                let bytes = await GCDiskUsage.apparentBytes(path: candidate.path)
                // Re-read the row immediately before acting on it. The
                // candidate list above is a snapshot, and `forgetWorktree`
                // hard-deletes a row while promising the directory stays
                // put — so a forget landing between the snapshot and here
                // would otherwise still get its directory reaped, silently
                // breaking that promise. A revive (status back to `.active`)
                // is the same hazard through a different door. The check
                // lives here rather than in `DeletionQueueCollector`
                // deliberately: that type has no database access, and
                // keeping it that way is worth a round trip per reap. A read
                // failure reads as "skip", the keep-favoring direction every
                // other gate in this sweep takes.
                let refreshed = (try? await db.worktrees.get(id: candidate.worktreeID)) ?? nil
                guard refreshed?.status == .archived else {
                    planned.append("KEEP row-changed \(candidate.path)")
                    logger.info("""
                    gc: keep row-changed \(candidate.path, privacy: .public) — \
                    its row was deleted or left .archived after this sweep listed it
                    """)
                    continue
                }
                guard let entry = await deletionQueueCollector.reap(candidate) else {
                    planned.append("KEEP enqueue-failed \(candidate.path)")
                    continue
                }
                // The count and the record reflect the commit point (queued +
                // pruned from git), not confirmed byte removal — `drain`'s
                // result is intentionally not gating either one. If this
                // immediate drain doesn't finish, the entry stays in
                // `.deleting/` and step 1 above reclaims it on a later sweep.
                await deletionQueueCollector.drain(entry)
                await insertReapRecord(ReapRecord(
                    kind: .archivedWorktree,
                    repoPath: candidate.repoPath ?? "",
                    worktreePath: candidate.path,
                    apparentBytes: bytes,
                    reapedAt: now()
                ))
                reaped += 1
                logger.info("""
                gc: reclaimed archived worktree \(candidate.path, privacy: .public)
                """)
            }
        }

        // 3. Registrations that outlived their directory.
        await pruneStaleRegistrations(
            repoPathByID: repoPathByID, archived: archived,
            dryRun: dryRun, planned: &planned
        )
    }

    /// Prunes repos where an archived row's directory is gone but git still
    /// lists a worktree at that path.
    ///
    /// This is the exact failure the deletion queue exists to end, arriving
    /// through a narrower door: the archive renames the directory and then
    /// prunes, so a prune that throws — or a daemon killed between the two —
    /// leaves a registration with no directory. Nothing else recovers it.
    /// Step 1 only drains bytes, step 2 only sees candidates whose directory
    /// still *exists*, and revive's preflight throws `worktreeAlreadyRegistered`
    /// forever, so the worktree is permanently unrevivable until someone
    /// prunes by hand.
    ///
    /// `git worktree prune` is **repo-wide**, and there is no way to scope it
    /// to one worktree — git offers no such flag. So an archived row with a
    /// missing directory is only the *trigger*: the prune that follows drops
    /// every registration in that repo whose directory git finds missing,
    /// including ones this sweep never looked at. What bounds the blast radius
    /// is not the trigger but git itself. It re-checks directory existence at
    /// prune time rather than trusting this sweep's stale listing, it skips
    /// locked worktrees outright, and it removes only the administrative entry
    /// — never a directory. So the collateral entries it drops are ones whose
    /// directory is genuinely gone at that instant, which is the same
    /// wreckage this method exists to clear.
    ///
    /// The residual case is a worktree on a temporarily unmounted volume:
    /// git sees the directory as missing and prunes a registration the user
    /// still wants. `git worktree lock` is git's own designated mitigation for
    /// exactly that, and prune honors it.
    ///
    /// Repo selection is still narrow: a repo with no archived row whose
    /// directory is gone is never pruned at all.
    private func pruneStaleRegistrations(
        repoPathByID: [UUID: String], archived: [Worktree],
        dryRun: Bool, planned: inout [String]
    ) async {
        var goneByRepo: [String: [String]] = [:]
        for row in archived where !FileManager.default.fileExists(atPath: row.localPath) {
            guard let repoID = row.repoID, let repoPath = repoPathByID[repoID] else { continue }
            goneByRepo[repoPath, default: []].append(row.localPath)
        }

        for (repoPath, paths) in goneByRepo.sorted(by: { $0.key < $1.key }) {
            guard let entries = try? await git.worktreeListDetailed(repoPath: repoPath) else {
                logger.warning("""
                gc: worktree listing failed for \(repoPath, privacy: .public) — \
                cannot check for stale registrations this sweep
                """)
                continue
            }
            // Both sides through `resolvedPath`: git's listing is canonical,
            // while the row's path names a directory that no longer exists,
            // so a plain `realpath` on it would resolve nothing.
            let registered = Set(entries.map { deletionQueueCollector.resolvedPath($0.path) })
            let stale = paths.filter { registered.contains(deletionQueueCollector.resolvedPath($0)) }
            guard !stale.isEmpty else { continue }

            for path in stale {
                planned.append("PRUNE stale-registration \(path)")
            }
            guard !dryRun else { continue }
            do {
                try await git.worktreePrune(repoPath: repoPath)
                logger.info("""
                gc: pruned \(stale.count, privacy: .public) stale registration(s) \
                in \(repoPath, privacy: .public)
                """)
            } catch {
                logger.error("""
                gc: prune failed for \(repoPath, privacy: .public): \(error, privacy: .public)
                """)
            }
        }
    }

    /// Scratchpad reconciliation: archived TBD worktrees whose directory is
    /// already gone but whose Claude Code scratchpad survives. Mirrors the
    /// same keep-biased `dryRun`/`gcEnabled` gate as the agent-worktree loop.
    /// `archived` is the sweep's single read of the archived rows, shared with
    /// `reclaimDeletionQueue`, which wants the complementary half of the same
    /// list. `repos` is the sweep's own already-loaded repo list, reused here to
    /// resolve each archived row's `repoID` to a `repo.path` without a second
    /// DB round trip; a row with no resolvable repo (deleted repo, no
    /// `repoID`) stamps `""` — fails toward the previous behavior rather than
    /// dropping the record.
    ///
    /// The mutating work is delegated to `ScratchpadCollector.reconcile` (the
    /// same entry point `reconcileScratchpadsBeforeRepoRemoval` uses) so
    /// there is exactly one implementation of "delete a scratchpad whose
    /// worktree is gone". `dryRun` short-circuits before calling it —
    /// `reconcile` always mutates, so dry-run planning recomputes the
    /// candidate list read-only instead.
    private func reconcileScratchpads(
        repos: [Repo], archived: [Worktree], dryRun: Bool,
        planned: inout [String], reaped: inout Int
    ) async {
        let repoPathByID = Dictionary(uniqueKeysWithValues: repos.map { ($0.id, $0.path) })
        // Narrowed to local rows, and that is load-bearing rather than
        // tidiness: "its directory is already gone" is the whole reap
        // criterion, and a remote row's path — the synthetic `remote://` URI —
        // is absent from disk by construction, so every archived remote lane
        // would otherwise be a standing reap candidate on every sweep. The
        // narrowing happens here rather than at the caller's shared read
        // because `reclaimDeletionQueue` consumes that same list and asks a
        // different question of it.
        let gone = archived
            .compactMap(LocalWorktree.init)
            .filter { !FileManager.default.fileExists(atPath: $0.path) }
            .map { (worktreePath: $0.path, repoPath: $0.repoID.flatMap { repoPathByID[$0] } ?? "") }

        guard !dryRun else {
            for entry in gone {
                let slug = ScratchpadCollector.slug(forWorktreePath: entry.worktreePath)
                let dir = scratchpadBase.appendingPathComponent(slug)
                guard FileManager.default.fileExists(atPath: dir.path) else { continue }
                planned.append("REAP scratchpad \(dir.path)")
            }
            return
        }

        // The outer `gcEnabled || dryRun` guard means a non-dry run here
        // always has gcEnabled == true.
        let records = await scratchpadCollector.reconcile(knownPaths: gone, now: now())
        for record in records {
            await insertReapRecord(record)
            reaped += 1
            planned.append("REAP scratchpad \(record.worktreePath)")
            logger.info("gc: reaped scratchpad \(record.worktreePath, privacy: .public)")
        }
    }

    /// Reclaims per-profile config directories under `~/tbd/profiles/` whose
    /// `model_profiles` row is gone, and purges quarantine entries past the
    /// retention window.
    ///
    /// The two halves answer to different switches, and that split is
    /// deliberate. **Classifying** an orphan is gated by
    /// `gcProfileDirsEnabled` on top of `gcEnabled`: unlike the other
    /// collectors' targets, these directories hold per-profile credentials and
    /// user content with no other copy, so reaping quarantines rather than
    /// deletes and the classifier soaks behind its own switch before
    /// graduating. **Purging** the quarantine is not classification of a user
    /// resource at all — it is cleanup of GC's own artifacts, of data this
    /// sweep already moved aside — so it runs whenever the sweep runs, i.e.
    /// under `gcEnabled` alone. Turning the classifier off ends a soak; it must
    /// never strand credentials in `.reaped/` indefinitely, since "the same
    /// sweep expires the quarantine" is the whole basis on which quarantining
    /// was preferred to deleting outright.
    ///
    /// `dryRun` bypasses the flag exactly as `sweep` lets it bypass
    /// `gcEnabled`: planning is read-only, and someone deciding whether to
    /// enable a default-off flag needs to see what enabling it would reclaim
    /// before flipping it. A NON-dry run still requires the flag.
    private func reclaimProfileDirs(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        if config.gcProfileDirsEnabled || dryRun {
            await reapOrphanProfileDirs(
                config: config, dryRun: dryRun, planned: &planned, reaped: &reaped
            )
        }

        // Quarantine expiry — the second half of the bargain. Without it the
        // quarantine grows unboundedly, which is the disease this phase treats.
        for path in profileDirCollector.expiredQuarantineEntries(
            retentionDays: config.gcSnapshotRetentionDays
        ) {
            planned.append("PURGE quarantine \(path)")
            guard !dryRun else { continue }
            _ = profileDirCollector.purge(quarantinePath: path)
        }
    }

    /// The classifier arm of the profile-dir phase: enumerate candidates, gate
    /// them, and quarantine what is eligible. Runs only with
    /// `gcProfileDirsEnabled` on (or in a dry run, which plans without acting).
    ///
    /// Every DB read lives here rather than in the collector (the same division
    /// as `DeletionQueueCollector`), and a failed read skips the whole arm —
    /// the keep-favoring direction every other gate in this sweep takes.
    /// Directories are enumerated BEFORE the rows are read, so a profile
    /// created mid-sweep is always in the row set and can never be classified
    /// as an orphan.
    private func reapOrphanProfileDirs(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        let candidates = profileDirCollector.candidates()
        guard let profiles = try? await db.modelProfiles.list(),
              let terminals = try? await db.terminals.list() else {
            logger.warning("gc: profile-dir phase skipped — DB read failed")
            return
        }
        let known = Set(profiles.map(\.id))
        // A terminal row keeps its `profile_id` after the profile is deleted,
        // so a live (or hibernated, resumable) session can still be pointing
        // `CLAUDE_CONFIG_DIR` at this directory. Deliberately stricter than the
        // interactive delete path: a background sweep yanking credentials out
        // from under a running session is worse than a user doing it knowingly.
        let referenced = Set(terminals.compactMap(\.profileID))

        for candidate in candidates {
            switch profileDirCollector.decide(
                candidate, knownProfileIDs: known, referencedProfileIDs: referenced,
                graceSeconds: config.gcGraceSeconds
            ) {
            case .keep(let reason):
                planned.append("KEEP \(reason) \(candidate.path)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(candidate.path, privacy: .public)
                """)
            case .reap:
                planned.append("REAP profile-dir \(candidate.path)")
                // This arm's guard is `gcProfileDirsEnabled || dryRun`, so every
                // line below this point runs only with the flag actually on.
                guard !dryRun else { continue }
                await beforeProfileDirReap?()
                // Re-read immediately before acting: the candidate list and the
                // row snapshot above are exactly that, and a profile recreated
                // with this UUID in between must not have its directory pulled
                // out from under it. Both non-reap outcomes keep the directory,
                // and they are kept distinct on purpose — a row that exists
                // again, and a read that never answered. Collapsing a thrown
                // read into "no row" would reap on exactly the evidence that
                // says nothing, inverting this sweep's fail-toward-keeping
                // direction.
                do {
                    if try await db.modelProfiles.get(id: candidate.profileID) != nil {
                        planned.append("KEEP row-appeared \(candidate.path)")
                        logger.info("""
                        gc: keep row-appeared \(candidate.path, privacy: .public) — \
                        a profile row with this id exists again since this sweep listed it
                        """)
                        continue
                    }
                } catch {
                    planned.append("KEEP row-read-failed \(candidate.path)")
                    logger.warning("""
                    gc: keep row-read-failed \(candidate.path, privacy: .public) — \
                    the pre-reap profile-row re-read failed: \
                    \(String(describing: error), privacy: .public)
                    """)
                    continue
                }
                guard let record = await profileDirCollector.reap(candidate) else {
                    planned.append("KEEP quarantine-failed \(candidate.path)")
                    continue
                }
                // The Claude Code credentials item is keyed on the ORIGINAL
                // config dir path, which the rename just invalidated — delete it
                // now or it is unreachable garbage forever. `errSecItemNotFound`
                // is success: there was nothing to clean.
                let configDirPath = candidate.path + "/claude"
                let status = credentialsKeychain.deleteCredentials(forConfigDirPath: configDirPath)
                if status != errSecSuccess && status != errSecItemNotFound {
                    logger.warning("""
                    gc: failed to delete Claude credentials for \
                    \(configDirPath, privacy: .public): OSStatus \(status, privacy: .public)
                    """)
                }
                await insertReapRecord(record)
                reaped += 1
            }
        }
    }

    // MARK: - Holder rendezvous files

    /// Unlinks the socket, lock and log a dead pty holder left in
    /// `~/tbd/holders` — the named reconciler for that resource class
    /// (`docs/specs/2026-08-30-pty-holder-session-transport-design.md`,
    /// "Reconciliation").
    ///
    /// Runs under `gcEnabled`, the same keep-biased gate as the agent-worktree
    /// loop: holder-ness is a transport property, not a separate opt-in, so a
    /// machine that collects orphans collects these too. A machine that has
    /// never spawned a holder has an empty `~/tbd/holders` and this phase
    /// finds nothing to be right or wrong about.
    ///
    /// `dryRun` bypasses `gcEnabled` here exactly as `sweep` lets it: planning
    /// is read-only, and someone deciding whether to enable GC needs to see
    /// what enabling it would reclaim before flipping it.
    ///
    /// This phase deliberately reads no rows. It reclaims files whose *process*
    /// is gone, which the socket and the lock answer directly; the
    /// holder-versus-database check the design also describes is a separate
    /// leg, and folding it in here would make a filesystem sweep depend on
    /// intent it does not need.
    private func reclaimHolderRendezvous(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        for candidate in holderRendezvousCollector.candidates() {
            switch await holderRendezvousCollector.decide(
                candidate, graceSeconds: config.gcGraceSeconds
            ) {
            case .keep(let reason):
                planned.append("KEEP \(reason) \(candidate.socketPath)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(candidate.socketPath, privacy: .public)
                """)
            case .reap:
                planned.append("REAP holder-rendezvous \(candidate.socketPath)")
                // The outer `gcEnabled || dryRun` guard means every line below
                // runs only with gcEnabled == true.
                guard !dryRun else { continue }
                let removed = holderRendezvousCollector.reap(candidate)
                if removed.isEmpty {
                    planned.append("KEEP unlink-failed \(candidate.socketPath)")
                    continue
                }
                // Counted once per session, not once per file: the triple is
                // one holder's residue, and `reaped` is what the sweep reports
                // as things reclaimed. No `ReapRecord` is written — these files
                // are unlinked, not quarantined, and there is nothing a
                // `tbd gc restore` could put back.
                reaped += 1
            }
        }
    }

    /// Unlinks the `<uuid>.lock` and `<uuid>.log` a holder left behind with no
    /// `<uuid>.sock` beside them — the socket-less arm of the same reconciler
    /// (`docs/specs/2026-08-30-pty-holder-session-transport-design.md`,
    /// "Reconciliation").
    ///
    /// A holder that exits cleanly unlinks its own socket, and a sweep that
    /// reaped a socket for it already did. Either way the pair that is left has
    /// no socket for the phase above to decide on, so without this one it
    /// survives every sweep forever: measured on a development machine, 557
    /// such pairs against 53 live sockets.
    ///
    /// Runs under `gcEnabled`, with no flag of its own, exactly like the socket
    /// arm and for the same reason — holder-ness is a transport property, not a
    /// separate opt-in (`docs/specs/2026-09-07-holder-flag-consolidation-design.md`).
    /// `dryRun` bypasses `gcEnabled` as it does everywhere in `sweep`.
    ///
    /// **This phase reads rows, where the socket arm deliberately does not.**
    /// The socket arm anchors every unlink to a socket it has proven dead; this
    /// one has no such anchor, so it asks whether TBD still knows the session
    /// at all. A failed read skips the phase rather than proceeding on an empty
    /// set, which would read as "nothing is claimed".
    ///
    /// The row is not what makes the arm safe against a spawn in flight — a
    /// fresh spawn's row is written *after* its holder — and the collector's
    /// own doc comment carries that argument, which rests on the creation lock.
    /// Rows are read once, before any gate; a row that commits during the phase
    /// belongs to a session whose lock is held for the whole spawn, which the
    /// collector's last gate reads.
    private func reclaimHolderRendezvousOrphanPairs(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        let candidates = holderRendezvousCollector.orphanPairCandidates()
        guard !candidates.isEmpty else { return }

        guard let terminals = try? await db.terminals.list() else {
            logger.error("""
            gc: session rows unreadable this sweep — skipping the holder-rendezvous-pair phase
            """)
            planned.append("KEEP rows-unreadable holder-rendezvous-pair phase")
            return
        }
        let claimed = Set(terminals.map(\.id))

        for pair in candidates {
            switch holderRendezvousCollector.decideOrphanPair(
                pair, graceSeconds: config.gcGraceSeconds, claimedSessionIDs: claimed
            ) {
            case .keep(let reason):
                planned.append("KEEP \(reason) \(pair.lockPath)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(pair.lockPath, privacy: .public)
                """)
            case .reap:
                planned.append("REAP holder-rendezvous-pair \(pair.lockPath)")
                // The outer `gcEnabled || dryRun` guard means every line below
                // runs only with gcEnabled == true.
                guard !dryRun else { continue }
                let removed = holderRendezvousCollector.reapOrphanPair(pair)
                if removed.isEmpty {
                    planned.append("KEEP unlink-failed \(pair.lockPath)")
                    continue
                }
                // Counted once per session, as the socket arm counts its
                // triple: the files are one holder's residue. No `ReapRecord` —
                // these are unlinked, not quarantined, and there is nothing a
                // `tbd gc restore` could put back.
                reaped += 1
            }
        }
    }

    // MARK: - Retained transcripts

    /// Reclaims the local half of the retained-transcript exchange — the JSONL
    /// files under `~/tbd/transcripts/` that no `retained_transcript` row
    /// references, and the rows whose provider-stated expiry has passed. The
    /// named reconciler for that resource class
    /// (`docs/specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md`,
    /// "Reclamation").
    ///
    /// **Load-bearing, not tidiness.** The teleport flow calls `import` and
    /// then `create`: a `create` that fails after a successful `import` leaves
    /// a retained blob on the provider and a row here that nothing will ever
    /// use, because the session it was going to seed was never made. No
    /// creation path can close that window — the provider commits its side
    /// before TBD learns whether the second call will succeed — so the standing
    /// guarantee is this sweep rather than any rollback, which is precisely
    /// what the named-reconciler doctrine exists for.
    ///
    /// Gated by `gcRetainedTranscriptsEnabled` on top of `gcEnabled`, both
    /// because every new background sweep that unlinks files and deletes rows
    /// soaks behind its own switch, and because the exchange whose residue it
    /// reclaims only exists on a provider declaring `transcript.retain`,
    /// `transcript.import` or `transcript.recall` — a machine with no such provider has nothing here for this leg
    /// to be right or wrong about.
    ///
    /// `dryRun` bypasses the flag exactly as `sweep` lets it bypass `gcEnabled`:
    /// planning is read-only, and someone deciding whether to enable a
    /// default-off flag needs to see what enabling it would reclaim before
    /// flipping it. A NON-dry run still requires the flag.
    ///
    /// Three directions all fail toward keeping:
    ///
    ///   - **A row with no stated expiry is never dropped.** An absent
    ///     `expires_at` means the provider made no claim, not that the claim
    ///     lapsed, and the key lives in that row and nowhere else — the
    ///     contract gives no way to enumerate a provider's keys, so a dropped
    ///     row is a blob nobody can ever recall again.
    ///   - **A file younger than `gcGraceSeconds` is kept**, and so is one
    ///     whose age cannot be read. `recall` writes the file before it records
    ///     the path on the row, so a sweep landing inside that window would
    ///     otherwise unlink a transcript that was arriving as it looked.
    ///   - **An unreadable row list skips the whole leg**, rather than reading
    ///     an empty list as "no file is referenced" and unlinking the lot.
    ///
    /// Only `<base>/<provider>/<key>.jsonl` is a candidate — a whitelist, so
    /// anything else a human or a future feature puts in that tree is left
    /// alone rather than classified by a rule that never considered it. Emptied
    /// provider directories are left behind too: there is one per provider ever
    /// used, which is bounded by hand-registered providers, and removing a
    /// directory a concurrent `recall` is writing into buys nothing.
    ///
    /// No `ReapRecord` is written. The record type is directory-shaped and
    /// keyed by the worktree a reap removed, and neither half here has one;
    /// there is nothing a `tbd gc restore` could put back, since the transcript
    /// this file held still lives on the provider until its own expiry.
    private func reclaimRetainedTranscripts(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        guard config.gcRetainedTranscriptsEnabled || dryRun else { return }

        let rows: [RetainedTranscript]
        do {
            rows = try await db.retainedTranscripts.all()
        } catch {
            logger.error("""
            gc: retained-transcript rows unreadable this sweep \
            (\(error.localizedDescription, privacy: .public)) — skipping the phase
            """)
            planned.append("KEEP rows-unreadable retained-transcripts")
            return
        }

        // One reading of now for both halves, through the date seam: expiry is
        // a persisted timestamp compared against a time, which is data rather
        // than behavior, so it never comes from a clock read inside here.
        let asOf = now()
        // `hasExpired(asOf:)` rather than an inline comparison, so this leg and
        // `RetainedTranscriptStore.deleteExpired(asOf:)` cannot drift on what
        // "expired" means — and so the no-claim reading above has one home.
        let expired = rows.filter { $0.hasExpired(asOf: asOf) }
        for row in expired {
            planned.append("REAP retained-transcript-row \(row.provider)/\(row.key)")
        }

        // Whether those rows actually went is what decides if their files count
        // as referenced below. A dry run deletes nothing and a failed delete
        // leaves them in place; in both cases the files stay referenced, so a
        // row and its file are never split apart by a half-completed pass.
        var expiredRowsRemoved = false
        if !dryRun && !expired.isEmpty {
            do {
                let removed = try await db.retainedTranscripts.deleteExpired(asOf: asOf)
                expiredRowsRemoved = true
                reaped += removed
                logger.info("""
                gc: dropped \(removed, privacy: .public) expired retained-transcript row(s)
                """)
            } catch {
                planned.append("KEEP row-delete-failed retained-transcripts")
                logger.warning("""
                gc: could not drop expired retained-transcript rows \
                (\(error.localizedDescription, privacy: .public)) — their files are kept too
                """)
            }
        }

        let expiredIdentities = Set(expired.map { Self.transcriptIdentity($0) })
        let liveRows = expiredRowsRemoved
            ? rows.filter { !expiredIdentities.contains(Self.transcriptIdentity($0)) }
            : rows

        // Both the canonical path a `recall` writes to AND whatever path the
        // row actually records. They are the same today, and a row written by
        // another build (or a file moved by hand and re-recorded) would make
        // them differ — in which case both are referenced, never one.
        var referenced = Set<String>()
        for row in liveRows {
            referenced.insert(deletionQueueCollector.resolvedPath(
                TBDConstants.retainedTranscriptPath(
                    provider: row.provider, key: row.key, directory: retainedTranscriptsBase
                ).path))
            if let localPath = row.localPath {
                referenced.insert(deletionQueueCollector.resolvedPath(localPath))
            }
        }

        for file in Self.retainedTranscriptFiles(in: retainedTranscriptsBase) {
            guard !referenced.contains(deletionQueueCollector.resolvedPath(file.path)) else {
                continue
            }
            if let reason = Self.youngTranscriptKeepReason(
                path: file.path, asOf: asOf, graceSeconds: config.gcGraceSeconds
            ) {
                planned.append("KEEP \(reason) \(file.path)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(file.path, privacy: .public)
                """)
                continue
            }
            planned.append("REAP retained-transcript \(file.path)")
            // This leg's guard is `gcRetainedTranscriptsEnabled || dryRun`, so
            // every line below runs only with the flag actually on.
            guard !dryRun else { continue }
            do {
                try FileManager.default.removeItem(at: file)
                reaped += 1
                logger.info("""
                gc: unlinked unreferenced retained transcript \(file.path, privacy: .public)
                """)
            } catch {
                planned.append("KEEP unlink-failed \(file.path)")
                logger.warning("""
                gc: could not unlink \(file.path, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    // MARK: - Remote transcript caches

    /// Reclaims `~/tbd/remote-transcripts/<provider>/<sessionID>/` directories
    /// whose session TBD no longer tracks — the named reconciler for the
    /// remote transcript cache (`docs/specs/2026-09-25-remote-session-transcript-design.md`,
    /// "Reclaiming the cache"). Its event-driven sibling is the eager removal a
    /// successful `remote.delete` or `remote.dismiss` performs
    /// (`RemoteTranscriptSync.discard`); that is prompt cleanup, and this is
    /// the guarantee behind it.
    ///
    /// A session is tracked while a `remote_session` row for it has
    /// `dismissed = 0` or a `worktree` row for it has a status other than
    /// `archived`. Row absence alone would not do: dismissing keeps the row
    /// with `dismissed = 1`, and archiving keeps the worktree row, so a sweep
    /// that waited for rows to disappear would never reclaim a dismissed or
    /// archived session's cache. An undismissed `gone` row is still tracked:
    /// the session is still listed, and its transcript may come back.
    ///
    /// Under `gcEnabled` alone, with no soak flag of its own: the cache is a
    /// rebuildable copy of the provider's transcript, so a session un-dismissed
    /// or unarchived after its cache was reclaimed simply refetches. `dryRun`
    /// plans without touching disk, as everywhere in `sweep`.
    ///
    /// A directory is reclaimed only when all three hold, and every doubt
    /// keeps:
    ///
    ///   - **No unarchived `worktree` row refers to it** by `providerName` /
    ///     `providerSessionID`.
    ///   - **No undismissed `remote_session` row refers to it.**
    ///   - **Nothing in it was written within `gcGraceSeconds`**, the grace
    ///     window every other leg uses, measured by the date seam against the
    ///     newest creation or modification date of the directory and its
    ///     entries. The window keeps a sync that raced a dismiss from losing
    ///     its file mid-write. An unreadable date keeps.
    ///
    /// Either row list failing to read skips the whole leg, rather than
    /// reading an empty list as "nothing is referenced".
    ///
    /// Directory names are the escaped components `TBDConstants` writes, so
    /// rows are compared by the path `TBDConstants.remoteTranscriptDir` gives
    /// them under the same root the walk reads — never by unescaping a name
    /// found on disk. Only `<root>/<provider>/<session>` directories are
    /// candidates; stray files and emptied provider directories are left alone
    /// (one per provider ever used, bounded by hand-registered providers).
    ///
    /// No `ReapRecord`: nothing here could be restored that a sync would not
    /// rebuild.
    private func reclaimRemoteTranscriptCaches(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        let environment = remoteTranscriptsEnvironment
        let root = TBDConstants.remoteTranscriptsDir(environment: environment).path
        let candidates = Self.remoteTranscriptCacheDirectories(root: root)
        guard !candidates.isEmpty else { return }

        let referenced: Set<String>
        do {
            let lanes = try await db.worktrees.remoteSessionReferences()
            let sessions = try await db.remoteSessions.list()
                .filter { !$0.dismissed }
            let references = lanes + sessions.map {
                RemoteSessionReference(provider: $0.provider, sessionID: $0.sessionID)
            }
            referenced = Set(references.map {
                TBDConstants.remoteTranscriptDir(
                    provider: $0.provider, sessionID: $0.sessionID, environment: environment).path
            })
        } catch {
            logger.error("""
            gc: rows unreadable this sweep (\(error.localizedDescription, privacy: .public)) \
            — skipping the remote-transcript cache phase
            """)
            planned.append("KEEP rows-unreadable remote-transcript-caches")
            return
        }

        let asOf = now()
        for directory in candidates {
            guard !referenced.contains(directory) else {
                planned.append("KEEP tracked-session \(directory)")
                continue
            }
            if let reason = Self.youngRemoteTranscriptCacheKeepReason(
                directory: directory, asOf: asOf, graceSeconds: config.gcGraceSeconds) {
                planned.append("KEEP \(reason) \(directory)")
                logger.debug("gc: keep \(reason, privacy: .public) \(directory, privacy: .public)")
                continue
            }
            planned.append("REAP remote-transcript-cache \(directory)")
            // The outer `gcEnabled || dryRun` guard means every line below
            // runs only with gcEnabled == true.
            guard !dryRun else { continue }
            do {
                try FileManager.default.removeItem(atPath: directory)
                reaped += 1
                logger.info("gc: reclaimed remote transcript cache \(directory, privacy: .public)")
            } catch {
                planned.append("KEEP remove-failed \(directory)")
                logger.warning("""
                gc: could not remove \(directory, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
    }

    /// Every `<root>/<provider>/<session>` directory, as a path string composed
    /// from the root exactly as `TBDConstants.remoteTranscriptDir` composes
    /// one, so the two compare as strings. An unreadable or absent root yields
    /// nothing, which classifies nothing.
    private static func remoteTranscriptCacheDirectories(root: String) -> [String] {
        let fm = FileManager.default
        func isDirectory(_ path: String) -> Bool {
            var flag: ObjCBool = false
            return fm.fileExists(atPath: path, isDirectory: &flag) && flag.boolValue
        }
        guard let providers = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var directories: [String] = []
        for provider in providers where !provider.hasPrefix(".") {
            let providerPath = "\(root)/\(provider)"
            guard isDirectory(providerPath),
                  let sessions = try? fm.contentsOfDirectory(atPath: providerPath)
            else { continue }
            for session in sessions where !session.hasPrefix(".") {
                let sessionPath = "\(providerPath)/\(session)"
                if isDirectory(sessionPath) { directories.append(sessionPath) }
            }
        }
        return directories.sorted()
    }

    /// A keep reason when anything in the directory — the directory itself or
    /// one of its entries — was created or modified within the grace window, or
    /// when a date cannot be read; `nil` when it is old enough to reclaim.
    /// The directory's own dates move when a reset renames a file into it, and
    /// an entry's move when a page is appended, so together they cover every
    /// write the cache makes.
    private static func youngRemoteTranscriptCacheKeepReason(
        directory: String, asOf: Date, graceSeconds: Int
    ) -> String? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else {
            return "unknown-age"
        }
        var newest: Date?
        for path in [directory] + entries.map({ "\(directory)/\($0)" }) {
            guard let attributes = try? fm.attributesOfItem(atPath: path) else {
                return "unknown-age"
            }
            let dates = [
                attributes[.creationDate] as? Date,
                attributes[.modificationDate] as? Date,
            ].compactMap { $0 }
            guard let latest = dates.max() else { return "unknown-age" }
            newest = max(newest ?? latest, latest)
        }
        guard let newest else { return "unknown-age" }
        return asOf.timeIntervalSince(newest) < Double(graceSeconds) ? "grace" : nil
    }

    // MARK: - Composer attachments

    /// Reclaims `~/tbd/attachments/<worktreeID>/` directories whose worktree is
    /// gone — the named periodic reconciler for the composer's attachment files
    /// (`docs/specs/2026-09-05-transcript-composer-design.md`, "Reclaim").
    ///
    /// Its event-driven sibling is `removedWorktreeCleanup`, which unlinks a
    /// worktree's directory the moment the worktree is archived. That path is
    /// best effort by construction — a crash between the archive's commit point
    /// and the callback, or a worktree removed outside TBD, leaves a directory
    /// nobody unlinked — and this is the standing guarantee behind it. That
    /// division is the doctrine the whole codebase uses: creation against the
    /// filesystem cannot be transactional, so the sweep is the mechanism and
    /// create-time cleanup is the optimisation.
    ///
    /// Gated by `gcEnabled` alone, like the agent-worktree loop: the composer
    /// that writes these files has no gate of its own.
    ///
    /// **An unreadable worktree list skips the whole leg**, rather than reading
    /// an empty list as "no worktree is live" and reaping every directory.
    ///
    /// The row read is unfiltered on purpose: an archived row is still a row, and
    /// the archive path's own unlink is what handles its directory. Filtering to
    /// `.active` here would let this leg reap out from under a worktree somebody
    /// can still revive.
    ///
    /// A directory whose row still exists is never removed, but the files in it
    /// age individually: a staged image is read at paste time, or at resume time
    /// on the wake path, so one the floor has passed is spent and goes on its
    /// own.
    ///
    /// No `ReapRecord` is written. The record type is keyed by the worktree a
    /// reap removed and carries a restorability pointer; there is nothing a
    /// `tbd gc restore` could put back here, because the image was staged for a
    /// message in a worktree that no longer exists — or, for a per-file reap,
    /// for one nobody sent in two weeks.
    private func reclaimAttachments(
        dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        let live: Set<UUID>
        do {
            live = Set(try await db.worktrees.list().map(\.id))
        } catch {
            logger.error("""
            gc: worktree rows unreadable this sweep \
            (\(error.localizedDescription, privacy: .public)) — skipping the attachments phase
            """)
            planned.append("KEEP rows-unreadable attachments")
            return
        }

        for candidate in attachmentsCollector.candidates() {
            switch attachmentsCollector.decide(
                candidate, liveWorktreeIDs: live,
                floorDays: AttachmentsCollector.defaultFloorDays
            ) {
            case .keep(let reason):
                planned.append("KEEP \(reason) \(candidate.path)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(candidate.path, privacy: .public)
                """)
            case .reap:
                planned.append("REAP attachments \(candidate.path)")
                guard !dryRun else { continue }
                guard attachmentsCollector.reap(candidate) else {
                    planned.append("KEEP unlink-failed \(candidate.path)")
                    logger.warning("""
                    gc: could not unlink \(candidate.path, privacy: .public)
                    """)
                    continue
                }
                reaped += 1
                logger.info("""
                gc: reclaimed composer attachments \(candidate.path, privacy: .public)
                """)
            case .reapFiles(let stale, let kept):
                // The directory belongs to a row that still exists, so it stays
                // whatever happens to the files inside it — including when the
                // last one goes and it is left empty.
                planned.append("KEEP live-worktree \(candidate.path)")
                for keptFile in kept {
                    planned.append("KEEP \(keptFile.reason) \(keptFile.file.path)")
                }
                for file in stale {
                    planned.append(
                        "REAP attachments \(file.path) live-worktree-file-past-floor")
                    guard !dryRun else { continue }
                    guard attachmentsCollector.reap(file) else {
                        planned.append("KEEP unlink-failed \(file.path)")
                        logger.warning("""
                        gc: could not unlink \(file.path, privacy: .public)
                        """)
                        continue
                    }
                    reaped += 1
                    logger.info("""
                    gc: reclaimed staged attachment \(file.path, privacy: .public)
                    """)
                }
            }
        }
    }

    /// `(provider, key)` as one comparable value — the identity a receipt has,
    /// with a separator no path component can contain.
    private static func transcriptIdentity(_ row: RetainedTranscript) -> String {
        "\(row.provider)\u{0}\(row.key)"
    }

    /// Every `<base>/<provider>/<key>.jsonl` file, and nothing else in the
    /// tree: not a stray file at the top level, not a deeper nesting, not a
    /// file with another extension. An unreadable (or absent) directory yields
    /// nothing, which classifies nothing.
    private static func retainedTranscriptFiles(in base: URL) -> [URL] {
        let fm = FileManager.default
        guard let providerDirectories = try? fm.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }

        var files: [URL] = []
        for directory in providerDirectories {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  let entries = try? fm.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { continue }
            for entry in entries where entry.pathExtension == "jsonl" {
                var entryIsDirectory: ObjCBool = false
                guard fm.fileExists(atPath: entry.path, isDirectory: &entryIsDirectory),
                      !entryIsDirectory.boolValue
                else { continue }
                files.append(entry)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    /// A keep reason when the file is too young to judge, `nil` when it is old
    /// enough to reclaim. The newer of creation and modification is used, which
    /// is the reading that keeps longest; a file whose dates cannot be read at
    /// all keeps as `unknown-age` rather than being guessed at.
    private static func youngTranscriptKeepReason(
        path: String, asOf: Date, graceSeconds: Int
    ) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return "unknown-age"
        }
        let dates = [
            attributes[.creationDate] as? Date,
            attributes[.modificationDate] as? Date,
        ].compactMap { $0 }
        guard let newest = dates.max() else { return "unknown-age" }
        return asOf.timeIntervalSince(newest) < Double(graceSeconds) ? "grace" : nil
    }

    // MARK: - Row-less holders

    /// Kills a pty holder this installation owns which no session row claims —
    /// the holder-versus-database half of
    /// `docs/specs/2026-08-30-pty-holder-session-transport-design.md`,
    /// "Reconciliation". The child first, then the holder.
    ///
    /// Runs under `gcEnabled`, the same keep-biased gate as the agent-worktree
    /// loop: holder-ness is a transport property, not a separate opt-in.
    ///
    /// `dryRun` bypasses `gcEnabled` here exactly as `sweep` lets it: planning
    /// is read-only, and somebody deciding whether to enable a sweep that kills
    /// processes needs to see what enabling it would kill.
    ///
    /// Two reads bound what this may do, and both fail toward keeping:
    ///
    ///   - **The owner token is read, never minted.** `HolderRegistry` mints on
    ///     the spawn path; a sweep that minted one would hand itself an identity
    ///     no holder on disk was ever stamped with. A NULL token means this
    ///     installation has never spawned a holder, so nothing out there can be
    ///     ours and every candidate is kept.
    ///   - **The session rows are read here**, not handed down from `sweep`,
    ///     and a failed read skips the phase entirely rather than proceeding on
    ///     an empty list — which would read as "nothing is claimed" and license
    ///     killing the whole fleet.
    ///
    /// The row is then **re-read immediately before the kill**, the same
    /// pre-reap re-read `reapOrphanProfileDirs` keeps. The gates above run
    /// against one snapshot, and the handshake round trip in between is the
    /// window a session's row can commit in.
    private func reclaimRowlessHolders(
        config: Config, dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        let candidates = rowlessHolderCollector.candidates()
        guard !candidates.isEmpty else { return }

        guard let terminals = try? await db.terminals.list() else {
            logger.error("gc: session rows unreadable this sweep — skipping the row-less holder phase")
            planned.append("KEEP rows-unreadable rowless-holder phase")
            return
        }
        let claimed = Set(terminals.map(\.id))
        let owner = config.holderOwnerToken.map(HolderOwnerToken.init(rawValue:))

        for candidate in candidates {
            switch await rowlessHolderCollector.decide(
                candidate, graceSeconds: config.gcGraceSeconds,
                owner: owner, claimedSessionIDs: claimed
            ) {
            case .keep(let reason):
                planned.append("KEEP \(reason) \(candidate.socketPath)")
                logger.debug("""
                gc: keep \(reason, privacy: .public) \(candidate.socketPath, privacy: .public)
                """)
            case .kill(let childPID, let holderPID):
                planned.append("REAP rowless-holder \(candidate.socketPath)")
                // The outer `gcEnabled || dryRun` guard means every line below
                // runs only with gcEnabled == true.
                guard !dryRun else { continue }
                // The late gate. A row that committed during the handshake makes
                // this holder somebody's live session after all.
                //
                // Spelled `do`/`catch` rather than `try?` deliberately: `try?`
                // on a throwing call that already returns an optional flattens
                // "the read failed" into "there is no row", which is the one
                // direction this gate must never fail in.
                do {
                    if try await db.terminals.get(id: candidate.sessionID) != nil {
                        planned.append("KEEP raced-row \(candidate.socketPath)")
                        logger.info("""
                        gc: row-less holder \(candidate.socketPath, privacy: .public) acquired a \
                        session row during the handshake — left alone
                        """)
                        continue
                    }
                } catch {
                    planned.append("KEEP row-reread-failed \(candidate.socketPath)")
                    logger.error("""
                    gc: could not re-read the session row for \
                    \(candidate.socketPath, privacy: .public) \
                    (\(error.localizedDescription, privacy: .public)) — left alone
                    """)
                    continue
                }
                guard await rowlessHolderCollector.reclaim(
                    candidate, childPID: childPID, holderPID: holderPID)
                else {
                    planned.append("KEEP reclaim-refused \(candidate.socketPath)")
                    continue
                }
                // Counted once per holder. No `ReapRecord` is written: the
                // record type is directory-shaped and keyed by the worktree a
                // reap removed, and a row-less holder has neither — no row means
                // no worktree to name. There is nothing a `tbd gc restore` could
                // put back either; a killed process is not restorable.
                reaped += 1
            }
        }
    }

    // MARK: - Orphaned processes

    /// Reclaims processes that outlived the worktree they were rooted in —
    /// `disown`ed and `nohup`ed jobs reparented to launchd, which no pane,
    /// tmux server or `AgentReaper` structure can reach
    /// (`docs/specs/2026-08-18-orphan-process-gc-design.md`).
    ///
    /// Gated by `gcOrphanProcessesEnabled` on top of `gcEnabled`, the same
    /// shape `reclaimProfileDirs` uses and for the same reason: this phase
    /// signals processes rather than moving bytes, and what it misjudges
    /// cannot be restored. (`reclaimRowlessHolders` signals too, but only
    /// holders this installation verifiably owns, under `gcEnabled` alone.) `dryRun` bypasses the flag exactly as
    /// `sweep` lets it bypass `gcEnabled` — someone deciding whether to enable
    /// a default-off flag needs to see what enabling it would reclaim first —
    /// and touches nothing either way.
    ///
    /// Each escaped root is judged on two kinds of evidence, both under that
    /// one flag, so the env route's kills soak behind the same default-off
    /// switch as the cwd route's
    /// (`docs/specs/2026-11-01-env-marker-attribution-design.md`; the per-root
    /// rules, in order, are on `OrphanProcessCollector.candidates`). Its cwd is
    /// one, as it always was. The other is the `TBD_WORKTREE_ID` and
    /// `TBD_TERMINAL_ID` its environment inherited from the TBD terminal that
    /// started it — which records where the process came from, not who owns it
    /// now, so it is used only behind guards:
    /// - **as a veto**: a marker naming a live worktree or an existing tab, or
    ///   a readable environment carrying no marker at all, keeps a root the cwd
    ///   rule would have killed. The second is what spares a repo's tmux server
    ///   when the worktree whose directory it happens to sit in is archived.
    /// - **as a second route**: a marker naming an archived worktree admits a
    ///   root whose cwd left it, once `gcGraceSeconds` have passed since that
    ///   row's `archivedAt`. The cwd rule cannot see a job that changed
    ///   directory or daemonized to `/`.
    /// - **under the cwd's own gates**: an unreadable cwd, a root younger than
    ///   the cwd reading, and a cwd in live work all keep on both routes.
    ///
    /// Two guards then apply to every planned tree, whichever route admitted
    /// its root. The **keep-list** joins the protected set beside the TBD
    /// binaries, so a user-wide daemon that inherited some tab's markers —
    /// GnuPG's, Claude Code's background host, Codex's app-server — is never a
    /// root and never a tree member, and the descendant walk stops beneath it.
    /// The **tree guard** reads every member's markers and keeps the whole tree
    /// when any of them names live work, because killing a host kills what it
    /// hosts. Both err only toward keeping. The record and the plan line say
    /// which route admitted each root (`via=`), so a soak can compare them.
    ///
    /// Every input skips the phase rather than proceeding on a partial
    /// picture: a keep-list file that exists but cannot be read, a `ps`
    /// snapshot that could not be taken, and any of the row reads. That is the
    /// keep-favoring direction every other gate in this sweep takes. The
    /// keep-list is no exception to it: falling back to the shipped defaults
    /// would quietly drop every protection the user wrote, so the sweep never
    /// guesses which list was meant. The kernel's process table is the one
    /// input that does not skip: without it no environment read can be
    /// verified, so every environment reads as hidden and the cwd rule decides
    /// alone, as it did before markers, and the plan records
    /// `KEEP process-table-unavailable env-evidence`.
    ///
    /// The row reads happen HERE rather than being handed down from `sweep`,
    /// and back to back, so the live list, the archived list and the terminal
    /// rows are one view of one instant. The sweep's own `archived` list is
    /// taken before the deletion-queue, scratchpad and profile-dir phases have
    /// run — `du` shells and Keychain calls, so a wide window — and a worktree
    /// archived inside that window would be missing from the old `archived`
    /// list while already excluded from the fresh live list, leaving the phase
    /// to judge it on two readings that disagree. Reading them together closes
    /// that, and reading the live list first means a worktree archived between
    /// the two reads appears in both, where a marker naming it keeps. A failure
    /// on any read skips the phase and says so, where `sweep`'s `try? … ?? []`
    /// would have read "no archived worktrees" and reported a clean sweep of a
    /// phase that never ran.
    private func reclaimOrphanProcesses(
        config: Config, repos: [Repo], live: LiveCWDs,
        dryRun: Bool, planned: inout [String], reaped: inout Int
    ) async {
        guard config.gcOrphanProcessesEnabled || dryRun else { return }

        let keepList: GCKeepList
        switch GCKeepList.load(path: gcKeepListPath) {
        case .list(let list, _):
            keepList = list
        case .unreadable(let reason):
            logger.warning("""
            gc: keep-list \(self.gcKeepListPath, privacy: .public) cannot be read \
            (\(reason, privacy: .public)) — skipping the orphan-process phase
            """)
            planned.append("KEEP keep-list-unreadable orphan-processes")
            return
        }

        // Stamped BEFORE the reading, so the start instants derived from it
        // (`plannedStarts` below) sit no later than the truth. They serve the
        // signal-time identity alone, which compares them with a fresh `ps`
        // reading; there that error reads as drift, and drift skips the
        // signal. An environment read is never checked against them: the same
        // error, with `etime`'s one-second resolution and a `ps` that may run
        // seconds after this stamp under load, would read as drift there too,
        // hide the environment, and drop the vetoes that keep a process alive.
        // Those reads use the kernel's process table, read next.
        let processesCapturedAt = now()
        guard let processes = await processSnapshot() else {
            logger.error("gc: ps unavailable this sweep — skipping the orphan-process phase")
            planned.append("KEEP ps-unavailable orphan-processes")
            return
        }
        // The start times environment reads are checked against, from the
        // kernel itself and read right after `ps`, so the table and the
        // snapshot are as close to one instant as two reads get. A failed
        // read does not skip the phase: every environment then reads as
        // hidden, which returns each root to the cwd rule — what decided
        // before markers existed — and the plan says so, because that also
        // drops the no-marker veto that spares TBD's own tmux servers.
        let envReadStarts: [Int32: Date]
        if let table = processTableReader() {
            envReadStarts = OrphanProcessCollector.envReadStarts(from: table)
        } else {
            logger.warning("""
            gc: process table unreadable this sweep — every environment reads as hidden, \
            so the cwd rule decides the orphan-process phase alone
            """)
            planned.append("KEEP process-table-unavailable env-evidence")
            envReadStarts = [:]
        }
        guard let liveWorktrees = try? await db.worktrees.list(excludeArchived: true),
              let archived = try? await db.worktrees.list(status: .archived),
              let terminals = try? await db.terminals.list() else {
            logger.warning("gc: orphan-process phase skipped — DB read failed")
            planned.append("KEEP db-unavailable orphan-processes")
            return
        }
        // The local rows are the ones with a directory to classify cwds
        // against; every live row, remote or still creating, counts for
        // markers, so a marker naming one keeps.
        let liveRows = liveWorktrees.compactMap(LocalWorktree.init)

        let (roots, repoPathByPool) = orphanProcessRoots(
            repos: repos, archived: archived, liveRows: liveRows)
        let markerRows = orphanProcessMarkerRows(
            liveWorktrees: liveWorktrees, archived: archived, terminals: terminals)
        // The start instant `ps` implies for every pid the snapshot holds,
        // for `reap` alone, which refuses to signal a pid whose start in a
        // fresh `ps` reading no longer matches — what keeps a pid the kernel
        // reissued mid-sweep, to a descendant slot or to a late candidate's
        // root, out of the volley. Environment reads never use these; they use
        // `envReadStarts`, from the kernel.
        let plannedStarts = OrphanProcessCollector.startInstants(
            processes, capturedAt: processesCapturedAt)
        let unexempted = orphanProcessCollector.candidates(
            processes: processes,
            cwdByPID: live.cwdByPID,
            cwdsCapturedAt: live.capturedAt,
            roots: roots,
            ourUID: getuid(),
            ourPID: getpid(),
            graceSeconds: config.gcGraceSeconds,
            markerRows: markerRows,
            envReadStarts: envReadStarts,
            keepList: keepList
        )
        guard !unexempted.isEmpty else { return }

        // Holders and their jobs serving any session whose worktree is not
        // positively archived are never this phase's to signal, whatever their
        // cwd says — see `liveHolderSessionPIDs`. Built only once there is a
        // candidate to spare, because the job identity check costs a `ps` per
        // session. Keyed on "not archived" rather than "in the live list", so a
        // row this phase cannot place (a remote or not-yet-listed worktree) is
        // spared, not exposed.
        let archivedIDs = Set(archived.map(\.id))
        let holderSessions = terminals
            .filter { $0.transport == .holder && !archivedIDs.contains($0.worktreeID) }
            .map(LiveHolderSession.init)
        let exempt = orphanProcessCollector.liveHolderSessionPIDs(
            holderSessions, processes: processes)
        // Equivalent to passing `exempt` to `candidates`, whose only use of the
        // protected set on a candidate root is membership.
        let candidates = unexempted.filter { !exempt.contains($0.pid) }
        guard !candidates.isEmpty else { return }

        let protected = orphanProcessCollector.protectedPIDs(
            processes: processes, ourPID: getpid(), ourUID: getuid(), exempt: exempt,
            keepList: keepList)
        // Every tree is planned from the ONE snapshot before anything is
        // signalled, so the plan is a single consistent reading of the process
        // graph rather than one that interleaves with its own destruction.
        // It does not by itself bound how stale a pid can be by the time it is
        // signalled — each reap below blocks for up to
        // `graceAttempts × pollInterval` before the next one starts — which is
        // why `reap` re-reads identities immediately before each volley.
        var plan: [(candidate: OrphanProcessCandidate, tree: [Int32])] = []
        for candidate in candidates {
            let tree = orphanProcessCollector.descendantClosure(
                of: candidate.pid, processes: processes, protected: protected)
            // The tree guard, for every route: one member naming live work
            // keeps the whole tree, root included.
            if orphanProcessCollector.treeNamesSomethingLive(
                tree, envReadStarts: envReadStarts, rows: markerRows) {
                planned.append("KEEP live-marker-in-tree pid=\(candidate.pid)")
                logger.info("""
                gc: orphan-process pid \(candidate.pid, privacy: .public) kept — a member of \
                its tree carries a marker naming live TBD work
                """)
                continue
            }
            plan.append((candidate, tree))
        }
        for (candidate, tree) in plan {
            let route = candidate.route.rawValue
            planned.append(
                "REAP orphan-process pid=\(candidate.pid) tree=\(tree.count) via=\(route) \(candidate.rootPath)")
        }
        // This phase's guard is `gcOrphanProcessesEnabled || dryRun`, so every
        // line below runs only with the flag actually on.
        guard !dryRun else { return }
        for (candidate, tree) in plan {
            guard let record = await orphanProcessCollector.reap(
                candidate, tree: tree, plannedStarts: plannedStarts,
                repoPath: Self.repoPath(forRoot: candidate.rootPath, in: repoPathByPool)
            ) else {
                planned.append("KEEP nothing-signalled \(candidate.rootPath)")
                continue
            }
            await insertReapRecord(record)
            reaped += 1
        }
    }

    /// The TBD-managed path universe this sweep classifies cwds against, plus
    /// a pool-to-repo map so a reap record can still name the owning repo.
    ///
    /// Every path goes through `DeletionQueueCollector.resolvedPath`, which
    /// walks up to the deepest ancestor that exists and canonicalizes that.
    /// Both sides have to be resolved because `lsof` reports fully resolved
    /// paths (`/private/var/...`), and a plain `realpath` would resolve nothing
    /// for an archived row whose directory is already gone.
    private func orphanProcessRoots(
        repos: [Repo], archived: [Worktree], liveRows: [LocalWorktree]
    ) -> (TBDProcessRoots, [String: String]) {
        let layout = worktreeLayout
        var pools: [String] = []
        var repoPathByPool: [String: String] = [:]
        var repoPathByID: [UUID: String] = [:]
        for repo in repos {
            repoPathByID[repo.id] = repo.path
            for prefix in layout.legacyAndCanonicalPrefixes(for: repo) {
                let resolved = deletionQueueCollector.resolvedPath(prefix)
                pools.append(resolved)
                repoPathByPool[resolved] = repo.path
            }
        }
        // The scratch-worktree pool is TBD's outright, and belongs to no repo —
        // hence no `repoPathByPool` entry, which stamps the record with `""`
        // the same way the scratchpad phase does.
        pools.append(deletionQueueCollector.resolvedPath(scratchSpacesBase.path))
        // The Claude scratchpad base is SHARED, not owned. Claude Code creates
        // one directory there per project it has ever run in, and TBD manages
        // almost none of them — a single census of one developer machine found
        // 86 entries, of which 9 named no worktree at all (plain checkouts, a
        // home directory, and loose files). A pool is where TBD's own
        // `.deleting/` queues live and the only place an entry carrying no row
        // is reclaimable at all; TBD queues no deletions here, so listing this
        // base as a pool would extend that claim over a tree that is mostly
        // other software's. `ScratchpadCollector.reconcile` already takes the
        // whitelist side here for a merely destructive operation ("Unrelated
        // directories in the base are untouched"); this phase kills processes,
        // so it takes the same side.
        var sharedRoots = [deletionQueueCollector.resolvedPath(scratchpadBase.path)]

        // `adoptWorktree` inserts a row at a path the user chose, so an adopted
        // worktree sits under no pool at all. `ownership(ofCWD:roots:)` gates on
        // pool-or-shared-root membership BEFORE it consults `dead`, so without
        // an entry here a process inside an archived adopted worktree would
        // classify `.outside` forever — the exact leak this phase exists to
        // close, for that whole class of worktree.
        //
        // The row's own path goes in as a SHARED root, never as a pool, and
        // never its parent directory. A pool means "TBD owns this tree
        // outright" — it is where TBD's own `.deleting/` queues live, and the
        // only place an entry carrying no row is reclaimable at all — and that
        // is false of a directory the user picked: its neighbours are a home
        // directory's, a projects folder's, someone else's checkouts. A shared
        // root classifies only what an explicit `live`/`dead` entry names,
        // which is precisely the adopted worktree itself and nothing beside
        // it, the same line the Claude scratchpad base above is drawn on.
        //
        // `reclaimDeletionQueue` widens its own set from adopted rows for the
        // same reason; it can take the parent because draining a `.deleting/`
        // entry TBD itself renamed needs no provenance gate, while killing a
        // process does.
        for row in liveRows + archived.compactMap(LocalWorktree.init) {
            let resolved = deletionQueueCollector.resolvedPath(row.path)
            guard !pools.contains(where: { Self.isUnder(resolved, prefix: $0) }) else { continue }
            sharedRoots.append(resolved)
            // No pool contains this path, so `repoPath(forRoot:in:)` would
            // stamp the reap record with `""`. The row names its repo directly,
            // so map the worktree path itself; longest-prefix lookup means the
            // entry answers for exactly this worktree and nothing above it.
            if let repoID = row.repoID, let repoPath = repoPathByID[repoID] {
                repoPathByPool[resolved] = repoPath
            }
        }

        // A worktree's Claude scratchpad answers to the same owner as the
        // worktree itself — `ScratchpadCollector`'s slug is derived from the
        // worktree path, so the owner is always recoverable. Classifying the
        // scratchpad alongside its worktree is what makes an archived
        // worktree's scratchpad reclaimable and a live one's explicitly not,
        // rather than leaving a directory the sweep can see go unjudged.
        func scratchpadPath(forWorktreePath path: String) -> String {
            deletionQueueCollector.resolvedPath(
                scratchpadBase.appendingPathComponent(
                    ScratchpadCollector.slug(forWorktreePath: path)).path)
        }
        let livePaths = liveRows.flatMap {
            [deletionQueueCollector.resolvedPath($0.path), scratchpadPath(forWorktreePath: $0.path)]
        }
        let deadRoots = archived
            .compactMap(LocalWorktree.init)
            .flatMap {
                [
                    DeadWorktreeRoot(
                        path: deletionQueueCollector.resolvedPath($0.path),
                        archivedAt: $0.archivedAt),
                    DeadWorktreeRoot(
                        path: scratchpadPath(forWorktreePath: $0.path),
                        archivedAt: $0.archivedAt),
                ]
            }
        return (
            TBDProcessRoots(
                pools: pools, sharedRoots: sharedRoots, live: livePaths, dead: deadRoots),
            repoPathByPool
        )
    }

    /// The rows a process's environment markers are judged against, from the
    /// same back-to-back reads `orphanProcessRoots` classifies cwds with.
    ///
    /// Live IDs come from every row that is not archived, remote and creating
    /// rows included, because a marker naming one keeps and keeping needs no
    /// directory. Archived worktrees come from local rows only, each resolved
    /// through `DeletionQueueCollector.resolvedPath` exactly as
    /// `orphanProcessRoots` resolves its dead roots, so an env admission names
    /// the same path in the record that a cwd admission would. A remote row has
    /// no directory on this machine to name, so a marker naming one is neutral.
    ///
    /// A promoted scratch space counts as live, though its row is archived.
    /// Promotion retires the row (`status = archived`, `archivedAt` set,
    /// `promotedToRepoID` set) while its folder and its sessions carry on as
    /// the new repo's main worktree, and every process started in one of its
    /// tabs before the promotion still carries its ID. Read as archived, that
    /// marker would admit those processes by env, and the tree guard would let
    /// a tree hosting them go. The cwd route is unchanged: it classifies by
    /// path, and the folder's new path is the main worktree's.
    private func orphanProcessMarkerRows(
        liveWorktrees: [Worktree], archived: [Worktree], terminals: [TBDShared.Terminal]
    ) -> MarkerRows {
        var liveWorktreeIDs = Set(liveWorktrees.map(\.id))
        var archivedWorktrees: [UUID: DeadWorktreeRoot] = [:]
        for row in archived {
            if row.promotedToRepoID != nil {
                liveWorktreeIDs.insert(row.id)
                continue
            }
            guard let local = LocalWorktree(row) else { continue }
            archivedWorktrees[local.id] = DeadWorktreeRoot(
                path: deletionQueueCollector.resolvedPath(local.path), archivedAt: local.archivedAt)
        }
        return MarkerRows(
            liveWorktreeIDs: liveWorktreeIDs,
            terminalIDs: Set(terminals.map(\.id)),
            archivedWorktrees: archivedWorktrees)
    }

    /// The repo whose pool owns `root`, or `""` when none does (a scratch
    /// worktree, a scratchpad, or a repo row that has since been removed).
    /// Longest matching pool wins, so nested pools resolve to the inner one.
    private static func repoPath(forRoot root: String, in repoPathByPool: [String: String]) -> String {
        var best: (pool: String, repo: String)?
        for (pool, repo) in repoPathByPool where root == pool || root.hasPrefix(pool + "/") {
            if best == nil || pool.count > best!.pool.count {
                best = (pool, repo)
            }
        }
        return best?.repo ?? ""
    }

    /// `path` is `prefix` itself or strictly below it. Component-wise, so
    /// `/a/pool-2` is never read as living under `/a/pool` — the same rule
    /// `OrphanProcessCollector` classifies with, so a row this method judges
    /// pool-covered is exactly one the collector would too.
    private static func isUnder(_ path: String, prefix: String) -> Bool {
        guard !prefix.isEmpty else { return false }
        return path == prefix || path.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
    }

    /// The sweep's planning `ps` snapshot, or `nil` when it could not be
    /// taken — which skips the orphan-process phase, never "there are no
    /// orphans".
    private func processSnapshot() async -> [ProcessSnapshotEntry]? {
        await processSnapshotProvider()
    }

    /// Entry point for `repo.remove` (review Medium 2): `db.worktrees.deleteForRepo`
    /// deletes EVERY worktree row for `repoID` — every status, including
    /// archived — with no further chance for the sweep's own reconciliation
    /// to catch up: once the rows are gone, nothing can resolve their paths
    /// to a scratchpad slug again. Fetches every row up front and runs them
    /// through the same `ScratchpadCollector.reconcile` the sweep's own
    /// reconciliation uses, stamped with `repoPath` (the caller already has
    /// the `Repo` in scope) so reclaimed scratchpads still surface in that
    /// repo's History UI even after the repo itself is gone. Call this
    /// BEFORE `db.worktrees.deleteForRepo`.
    ///
    /// Gated by `gcEnabled`, same as every other GC deletion path; a config
    /// read failure fails toward keeping (skip), and a worktree-list read
    /// failure likewise skips rather than risking a partial reconciliation.
    public func reconcileScratchpadsBeforeRepoRemoval(repoID: UUID, repoPath: String) async {
        guard let config = try? await db.config.get(), config.gcEnabled else {
            logger.debug("""
            gc: repo-removal scratchpad reconciliation skipped for \(repoPath, privacy: .public) — gc disabled
            """)
            return
        }
        // `listLocal` for the same reason the sweep's own reconciliation
        // narrows: a remote row's synthetic `remote://` path is absent from
        // disk by construction, which is exactly the shape `reconcile` reads
        // as "the worktree is gone, reap its scratchpad".
        guard let rows = try? await db.worktrees.listLocal(repoID: repoID) else { return }
        let pairs = rows.map { (worktreePath: $0.path, repoPath: repoPath) }
        let records = await scratchpadCollector.reconcile(knownPaths: pairs, now: now())
        for record in records {
            await insertReapRecord(record)
            logger.info("gc: reaped scratchpad (repo removal) \(record.worktreePath, privacy: .public)")
        }
        if !records.isEmpty {
            broadcast(.reapRecordsChanged)
        }
    }

    // MARK: - Snapshot retention

    /// Deletes expired snapshot refs — never-restored records reaped before
    /// the retention window — but ONLY when the record's branch still exists.
    /// A record whose branch is gone keeps its ref forever: the ref is the
    /// only thing anchoring that commit reachable, so deleting it would make
    /// the snapshot unrecoverable garbage-collectable by git itself. Never
    /// called in `dryRun`.
    private func gcOldSnapshots(retentionDays: Int) async {
        let cutoff = now().addingTimeInterval(-Double(retentionDays) * 86400)
        guard let records = try? await db.reapRecords.unrestoredOlderThan(cutoff) else { return }
        for record in records {
            guard let snapshotRef = record.snapshotRef else { continue }
            guard let branch = record.branch else {
                logger.debug("""
                gc: keeping snapshot \(snapshotRef, privacy: .public) — no branch on record, ref is sole guardian
                """)
                continue
            }
            guard await git.refExists(repoPath: record.repoPath, ref: "refs/heads/\(branch)") else {
                logger.debug("""
                gc: keeping snapshot \(snapshotRef, privacy: .public) — branch \(branch, privacy: .public) is gone
                """)
                continue
            }
            do {
                try await git.deleteRef(repoPath: record.repoPath, ref: snapshotRef)
                logger.info("gc: deleted expired snapshot ref \(snapshotRef, privacy: .public)")
            } catch {
                logger.warning("""
                gc: failed to delete expired snapshot ref \(snapshotRef, privacy: .public): \
                \(String(describing: error), privacy: .public)
                """)
            }
        }
    }

    // MARK: - Restore

    /// Restores a reaped agent worktree. Only valid for `.agentWorktree`
    /// records that haven't already been restored — scratchpads have no
    /// restore path, and restoring twice would try to recreate a worktree
    /// that (very likely) already exists on disk.
    public func restore(recordID: UUID) async throws {
        guard let record = try await db.reapRecords.get(id: recordID) else {
            throw OrphanGCError.recordNotFound(recordID)
        }
        // Exhaustive and default-less on purpose: a new `ReapKind` must not
        // silently inherit either answer — it has to be classified here.
        switch record.kind {
        case .agentWorktree:
            break
        case .scratchpad, .archivedWorktree, .profileDir:
            // Directory-shaped kinds with no way back: a bare tmp dir has
            // nothing to recreate it from, an archived worktree's directory was
            // drained, and a quarantined profile dir's row is already gone.
            throw OrphanGCError.unsupportedKind(record.kind)
        case .orphanProcess:
            // A killed process cannot be restored at all. The record is an
            // audit trail, not an undo.
            throw OrphanGCError.unsupportedKind(record.kind)
        }
        guard record.restoredAt == nil else {
            throw OrphanGCError.alreadyRestored(recordID)
        }

        try await snapshot.restore(record: record)
        try await db.reapRecords.markRestored(id: recordID, at: now())
        logger.info("gc: restored \(record.worktreePath, privacy: .public)")
        broadcast(.reapRecordsChanged)
    }

    // MARK: - Event-driven removed-worktree cleanup

    /// Event-driven reclaim for a worktree that has just been removed: its
    /// Claude Code scratchpad, and its composer attachments.
    ///
    /// Renamed from `scratchpadCleanup` when attachments joined it: the callback
    /// covers two resources now, and a name that promised one would send the next
    /// reader looking for a second callback that does not exist.
    ///
    /// `repoPath` is the owning repo's root (the archive caller has `repo` in
    /// scope), stamped onto the resulting scratchpad record; pass `""` when
    /// unknown.
    ///
    /// Verifies the worktree directory is actually gone before doing anything
    /// else. `completeArchiveWorktree` already fires this callback only once it
    /// has confirmed the path is gone — queued out of its pool slot on the
    /// success leg, or a verified `git.worktreeRemove` on the fallback leg — so
    /// this is defense in depth against a future caller that doesn't uphold that
    /// contract, not a workaround for a swallowed failure: a failed removal must
    /// never orphan-classify (and delete) resources that are still in active use.
    ///
    /// The `gcEnabled` master switch governs ALL GC deletion, including this
    /// event-driven path — one toggle covers every collector. A config read
    /// failure also skips (fail toward keeping).
    ///
    /// **Best effort, by design.** A revived worktree does not get its images
    /// back, and every path this misses — a crash between the rename and this
    /// call, a worktree removed outside TBD — is covered by the hourly
    /// attachments sweep. That division is the doctrine: creation against the
    /// filesystem cannot be transactional, so the sweep is the standing
    /// guarantee and this is the prompt best effort.
    public func removedWorktreeCleanup(
        worktreeID: UUID, worktreePath: String, repoPath: String
    ) async {
        guard !FileManager.default.fileExists(atPath: worktreePath) else {
            logger.debug("""
            gc: removed-worktree cleanup skipped for \(worktreePath, privacy: .public) \
            — worktree dir still exists
            """)
            return
        }
        guard let config = try? await db.config.get(), config.gcEnabled else {
            logger.debug("""
            gc: removed-worktree cleanup skipped for \(worktreePath, privacy: .public) \
            — gc disabled
            """)
            return
        }

        // Attachments first: it is one `removeItem` and cannot fail the
        // scratchpad reclaim below.
        let attachments = attachmentsBase.appendingPathComponent(worktreeID.uuidString)
        if FileManager.default.fileExists(atPath: attachments.path) {
            do {
                try FileManager.default.removeItem(at: attachments)
                logger.info("""
                gc: removed attachments for worktree \
                \(worktreeID.uuidString, privacy: .public)
                """)
            } catch {
                logger.warning("""
                gc: could not remove attachments for worktree \
                \(worktreeID.uuidString, privacy: .public): \
                \(error.localizedDescription, privacy: .public) — the hourly sweep will retry
                """)
            }
        }

        guard let record = await scratchpadCollector.cleanUp(
            forRemovedWorktreePath: worktreePath, repoPath: repoPath, now: now()
        ) else {
            return
        }
        await insertReapRecord(record)
        logger.info("gc: reaped scratchpad (event) \(record.worktreePath, privacy: .public)")
        broadcast(.reapRecordsChanged)
    }

    /// Persists a `ReapRecord`, never failing the caller: by the time this is
    /// called the disk reclaim already happened, so there is nothing left to
    /// roll back. A failure here only loses the *record* of what was
    /// reclaimed (and, for agent worktrees, the restorability pointer) — bad
    /// enough to log at `.error`, not bad enough to undo a deletion that
    /// already succeeded.
    private func insertReapRecord(_ record: ReapRecord) async {
        do {
            try await db.reapRecords.insert(record)
        } catch {
            logger.error("""
            gc: failed to persist reap record for \(record.worktreePath, privacy: .public) \
            (kind=\(record.kind.rawValue, privacy: .public)): \(String(describing: error), privacy: .public)
            """)
        }
    }

    // MARK: - Live cwds (one lsof pass per sweep)

    /// Returns the canonicalized cwds of every currently-running process, or
    /// `nil` when that can't be determined reliably (lsof timed out or failed
    /// to spawn) — callers MUST treat `nil` as "skip the sweep", never as
    /// "no live processes".
    private func liveCWDs() async -> LiveCWDs? {
        if let liveCWDsProvider {
            guard let paths = await liveCWDsProvider() else { return nil }
            // Two seams rather than one so every existing test keeps injecting
            // a plain `[String]`. An injected path list with no injected map
            // yields an EMPTY map, which makes the orphan-process phase find no
            // candidates — the keep-favoring reading. It is never read as "this
            // process is not in a worktree", because candidacy requires a cwd
            // that IS under a dead root; a missing entry can only subtract.
            guard let processCWDsProvider else {
                return LiveCWDs(paths: paths, cwdByPID: [:], capturedAt: now())
            }
            guard let map = await processCWDsProvider() else { return nil }
            return LiveCWDs(paths: paths, cwdByPID: map, capturedAt: now())
        }
        return await Self.realLiveCWDs(capturedAt: now())
    }

    /// Real `lsof`-backed live-cwd provider: runs `lsof -d cwd -Fn` under a
    /// 60s deadline and hands the outcome to `parseLiveCWDs`. A spawn failure
    /// is the same "unavailable" sentinel as a timeout: `nil`, skip the sweep.
    private static func realLiveCWDs(capturedAt: Date) async -> LiveCWDs? {
        let outcome: BoundedProcessOutcome
        do {
            outcome = try await runBoundedProcess(
                executable: "/usr/sbin/lsof",
                arguments: ["-d", "cwd", "-Fn"],
                currentDirectory: nil,
                timeout: .seconds(60)
            )
        } catch {
            logger.error("gc: lsof spawn failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        return parseLiveCWDs(outcome, capturedAt: capturedAt)
    }

    /// Pure parser for the lsof outcome — extracted so the safety-relevant
    /// "unavailable ⇒ skip sweep" direction is directly unit-testable.
    ///
    /// `lsof -d cwd -Fn` prints one `p<pid>` header line per process followed
    /// by an `n<path>` line for its cwd. Lines are filtered to the
    /// `n`-prefixed ones, the prefix is stripped, each path is canonicalized
    /// (so it compares equal to git's always-canonical worktree paths), and
    /// the result is deduped preserving first-seen order.
    ///
    /// Returns `nil` — the "skip the entire sweep" sentinel — for:
    /// - `.timedOut`: a partial listing must never read as "no live processes".
    /// - non-zero exit: lsof's output on failure is not a complete cwd
    ///   picture, so it gets the same keep-biased treatment as a timeout.
    /// - non-UTF-8 stdout: unparseable output is no picture at all.
    static func parseLiveCWDs(
        _ outcome: BoundedProcessOutcome, capturedAt: Date = Date()
    ) -> LiveCWDs? {
        switch outcome {
        case .timedOut:
            logger.error("gc: lsof timed out after 60s")
            return nil
        case .completed(let status, let stdout, _), .signaled(let status, let stdout, _):
            guard status == 0 else {
                logger.error("gc: lsof exited \(status, privacy: .public) — treating live cwds as unavailable")
                return nil
            }
            guard let text = String(data: stdout, encoding: .utf8) else {
                logger.error("gc: lsof output was not valid UTF-8")
                return nil
            }
            var seen = Set<String>()
            var result: [String] = []
            var cwdByPID: [Int32: String] = [:]
            // The `p<pid>` header the old parser discarded. Retaining it yields
            // a pid-to-cwd map for every process on the machine at no
            // additional cost, which is what the orphan-process phase runs on.
            var currentPID: Int32?
            for line in text.split(separator: "\n") {
                if line.hasPrefix("p") {
                    currentPID = Int32(line.dropFirst())
                    continue
                }
                guard line.hasPrefix("n") else { continue }
                let raw = String(line.dropFirst())
                guard !raw.isEmpty else { continue }
                let canonical = AgentWorktreeCollector.canon(raw)
                if let pid = currentPID {
                    cwdByPID[pid] = canonical
                }
                if seen.insert(canonical).inserted {
                    result.append(canonical)
                }
            }
            return LiveCWDs(paths: result, cwdByPID: cwdByPID, capturedAt: capturedAt)
        }
    }
}

/// One sweep's reading of `lsof -d cwd -Fn`, in both shapes its consumers
/// need: the deduped path list the directory collectors gate on, and the
/// pid-to-cwd map the orphan-process collector classifies against. Both come
/// from the SAME single pass — the pid header was always in the output and was
/// simply discarded.
///
/// The whole value being `nil` is the "unavailable" sentinel that skips the
/// sweep. It is never partially available: a timeout, a non-zero exit or
/// unparseable output invalidate both halves together.
struct LiveCWDs: Sendable, Equatable {
    /// Canonicalized cwds, deduped, in first-seen order.
    var paths: [String]
    /// Canonicalized cwd per pid.
    var cwdByPID: [Int32: String]
    /// When the pass was read. The orphan-process phase joins `cwdByPID` to a
    /// `ps` snapshot taken later in the same sweep, by pid alone, and macOS
    /// recycles pids — so it needs to know how stale this reading is before it
    /// trusts a pid to still mean the same process.
    var capturedAt: Date
}
