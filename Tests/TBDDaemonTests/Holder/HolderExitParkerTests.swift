import DaemonTestSupport
import Foundation
import Testing
import TBDKernel
@testable import TBDDaemonLib
@testable import TBDShared

/// The end-edge park of a holder session whose job ended while the daemon ran
/// (`docs/specs/2026-11-30-holder-exit-park-design.md`).
///
/// Tier 2: an in-memory database and a real actuation log in a temp
/// directory. No holder, pty or process: the registry is bare, its adopted
/// process is recorded through `recordAdoptedProcessForTesting`, the
/// coordinator's screen comes from its test oracle, and its process table is
/// a `FakeProcessSignaller`, so no test asks the real kernel or `ps` about a
/// pid. The parker is called directly, as the registry's observer would call
/// it.
@Suite("HolderExitParker")
struct HolderExitParkerTests {

    // MARK: - Fixture

    /// Whole seconds, so the stamp survives the database's text encoding.
    private static let parkedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private static let holderPID: Int32 = 4001
    private static let childPID: Int32 = 4002
    /// The row's `holder_child_started_at`: the anchor the job's identity is
    /// measured against.
    private static let childStartedAt = parkedAt.addingTimeInterval(-600)

    /// A process table in which the session's holder and job name nothing:
    /// the job ended, as every park here assumes unless it says otherwise.
    private static func jobGone() -> FakeProcessSignaller {
        let signaller = FakeProcessSignaller()
        signaller.behaviors[holderPID] = .init(aliveInitially: false)
        signaller.behaviors[childPID] = .init(aliveInitially: false)
        return signaller
    }

    /// A process table in which the holder is gone and the row's job pid is
    /// still running an agent, started at `startedAt`, or at a time `ps`
    /// cannot read when nil.
    private static func jobRunning(startedAt: Date?) -> FakeProcessSignaller {
        let signaller = FakeProcessSignaller()
        signaller.behaviors[holderPID] = .init(aliveInitially: false)
        signaller.behaviors[childPID] = .init(aliveInitially: true)
        if let startedAt { signaller.startTimes[childPID] = startedAt }
        signaller.cmdlines[childPID] = "claude --resume s-1"
        return signaller
    }

    private struct UnreadableScreen: Error {}

    /// The screen the oracle answers: a live daemon screen, so the park
    /// freezes it verbatim.
    private static func lastScreen() throws -> TerminalScreen {
        try TerminalScreen(
            lines: ["LAST SCREEN"],
            viewportStart: 0,
            cursor: TerminalScreen.Cursor(row: 0, column: 0, visible: true),
            size: TerminalScreen.Size(columns: 80, rows: 24),
            modes: TerminalScreen.ChildModes(
                bracketedPaste: true, applicationCursor: false, alternateScreen: false),
            modesObserved: true,
            contentObserved: true,
            source: .daemon,
            ageMilliseconds: 0)
    }

    private struct Fixture {
        let db: TBDDatabase
        let coordinator: HibernationCoordinator
        let registry: HolderRegistry
        let pendingQuestions: PendingPromptStore
        let deltas: ExitParkDeltas
        let parker: HolderExitParker
        let logPath: String
        let terminalID: UUID
        /// The row as the parker will first read it.
        let before: TBDShared.Terminal
    }

    private func makeLogPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-actuation-exit-park-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("actuations.jsonl").path
    }

    /// A path that can never be opened: its parent is a regular file.
    private func makeUnwritableLogPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-actuation-exit-park-blocked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        return blocker.appendingPathComponent("actuations.jsonl").path
    }

    /// A working agent row on `transport`, its holder and job recorded on the
    /// row and, unless `recordProcess` is false, in the registry as the job
    /// whose reader just ended.
    private func makeFixture(
        kind: TerminalKind = .claude,
        sessionID: String? = "s-1",
        transport: TerminalTransport = .holder,
        rowChildPID: Int32? = HolderExitParkerTests.childPID,
        recordProcess: Bool = true,
        screenIsReadable: Bool = true,
        logPath: String? = nil,
        signaller: FakeProcessSignaller = HolderExitParkerTests.jobGone()
    ) async throws -> Fixture {
        let db = try TBDDatabase(inMemory: true)
        let repo = try await db.repos.create(
            path: "/tmp/exit-park-repo-\(UUID().uuidString)",
            displayName: "ExitPark", defaultBranch: "main")
        let worktree = try await db.worktrees.create(
            repoID: repo.id, name: "exit-park", branch: "exit-park",
            path: "/tmp/exit-park-wt-\(UUID().uuidString)", tmuxServer: "tbd-exit-park")
        let onHolder = transport == .holder
        let created = try await db.terminals.create(
            worktreeID: worktree.id,
            tmuxWindowID: onHolder ? "" : "@1",
            tmuxPaneID: onHolder ? "" : "%1",
            label: kind.rawValue,
            claudeSessionID: sessionID,
            kind: kind,
            transport: transport,
            holderPID: Self.holderPID,
            childPID: rowChildPID,
            holderChildStartedAt: Self.childStartedAt)
        try await db.terminals.setActivityState(
            id: created.id, activityState: .working, source: .derived)

        let deltas = ExitParkDeltas()
        let subscriptions = deltas.subscriptions()
        let coordinator = HibernationCoordinator(
            db: db,
            subscriptions: subscriptions,
            configDirManager: makeIsolatedConfigDirManager(tag: "exit-park"),
            signaller: signaller,
            sessionTitles: ClaudeSessionTitleStore(),
            actuationLog: makeTestActuationLog(tag: "exit-park-coordinator"),
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        let registry = HolderRegistry(
            owner: HolderOwnerToken(rawValue: "acme"), listTerminals: { [] })
        await coordinator.setHolderRegistry(registry)
        let readable = screenIsReadable
        await coordinator.setHolderScreenOracle({ _ in
            guard readable else { throw UnreadableScreen() }
            return try Self.lastScreen()
        })
        if recordProcess {
            await registry.recordAdoptedProcessForTesting(
                .init(holderPID: Self.holderPID, childPID: Self.childPID), for: created.id)
        }

        let pendingQuestions = PendingPromptStore()
        let path = try logPath ?? makeLogPath()
        let parker = HolderExitParker(
            db: db,
            hibernation: coordinator,
            registry: registry,
            actuationLog: ActuationLog(path: path),
            pendingQuestions: pendingQuestions,
            subscriptions: subscriptions,
            now: { HolderExitParkerTests.parkedAt })
        let before = try #require(try await db.terminals.get(id: created.id))
        return Fixture(
            db: db, coordinator: coordinator, registry: registry,
            pendingQuestions: pendingQuestions, deltas: deltas, parker: parker,
            logPath: path, terminalID: created.id, before: before)
    }

    private func rows(at path: String) throws -> [[String: Any]] {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return try contents
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                try #require(
                    try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            }
    }

    private func requests(at path: String) throws -> [[String: Any]] {
        try rows(at: path).filter { $0["kind"] as? String != "outcome" }
    }

    private func outcomes(at path: String) throws -> [[String: Any]] {
        try rows(at: path).filter { $0["kind"] as? String == "outcome" }
    }

    /// Asserts a skip left everything as it was: the row, the deltas and the
    /// record.
    private func expectUntouched(
        _ f: Fixture, _ outcome: HolderExitParkOutcome,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        guard case .skipped = outcome else {
            Issue.record("expected a skip, got \(outcome)", sourceLocation: sourceLocation)
            return
        }
        let after = try await f.db.terminals.get(id: f.terminalID)
        #expect(after == f.before, "a skipped park changed the row", sourceLocation: sourceLocation)
        #expect(f.deltas.hibernation().isEmpty,
                "a skipped park broadcast a hibernation delta", sourceLocation: sourceLocation)
        #expect(try requests(at: f.logPath).isEmpty,
                "a skipped park wrote an actuation request", sourceLocation: sourceLocation)
    }

    // MARK: - The park

    @Test func parksAClaudeRowAndBroadcastsOnce() async throws {
        let f = try await makeFixture()

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        let parked = try #require(try await f.db.terminals.get(id: f.terminalID))
        #expect(parked.hibernatedAt == Self.parkedAt)
        #expect(parked.hibernateReason == .exited)
        #expect(parked.suspendedSnapshot == "LAST SCREEN")
        #expect(parked.holderPID == nil)
        #expect(parked.childPID == nil)
        #expect(parked.holderChildStartedAt == nil)
        #expect(parked.activityState == .idle)
        #expect(parked.sessionIncarnationID != f.before.sessionIncarnationID)
        #expect(parked.claudeSessionID == "s-1")

        let deltas = f.deltas.hibernation()
        #expect(deltas.count == 1)
        let delta = try #require(deltas.first)
        #expect(delta.terminalID == f.terminalID)
        #expect(delta.hibernated)
        #expect(delta.hibernateReason == .exited)
        #expect(delta.suspendedSnapshot == "LAST SCREEN")
        #expect(delta.sessionIncarnationID == parked.sessionIncarnationID)

        let written = try requests(at: f.logPath)
        #expect(written.count == 1)
        let request = try #require(written.first)
        #expect(request["kind"] as? String == "hibernate")
        #expect((request["actor"] as? [String: Any])?["rail"] as? String == "holder-exit")
        #expect((request["actor"] as? [String: Any])?["kind"] as? String == "daemon")
        #expect((request["target"] as? [String: Any])?["terminal"] as? String
            == f.terminalID.uuidString)
        let confirmed = try outcomes(at: f.logPath)
        #expect(confirmed.count == 1)
        #expect(confirmed.first?["result"] as? String == "dispatched")
        #expect(confirmed.first?["confirms"] as? String == request["id"] as? String)
    }

    @Test func parksACodexRowWithASessionID() async throws {
        let f = try await makeFixture(kind: .codex, sessionID: "thread-1")

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        let parked = try #require(try await f.db.terminals.get(id: f.terminalID))
        #expect(parked.hibernateReason == .exited)
        #expect(parked.claudeSessionID == "thread-1")
        #expect(parked.childPID == nil)
        #expect(f.deltas.hibernation().count == 1)
    }

    /// A call that comes after the park — a later end edge for the same
    /// session — finds the row parked and writes, records and announces
    /// nothing.
    @Test func aSecondCallForTheSameSessionDoesNothing() async throws {
        let f = try await makeFixture()

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)
        let parked = try #require(try await f.db.terminals.get(id: f.terminalID))
        let second = await f.parker.sessionEnded(terminalID: f.terminalID)

        guard case .skipped = second else {
            Issue.record("the second call was not skipped: \(second)")
            return
        }
        #expect(try await f.db.terminals.get(id: f.terminalID) == parked)
        #expect(f.deltas.hibernation().count == 1)
        #expect(try requests(at: f.logPath).count == 1)
    }

    // MARK: - Skips

    @Test func skipsWhenATransitionIsInFlight() async throws {
        let f = try await makeFixture()
        // An in-place profile swap's claim: one of the three a wake and a
        // hibernate share through `transitionInFlight`.
        #expect(await f.coordinator.claimSwap(terminalID: f.terminalID))

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)
        await f.coordinator.releaseSwap(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    @Test func skipsATeardownLetGo() async throws {
        let f = try await makeFixture()
        await f.registry.markLetGoForTesting(f.terminalID, reason: .teardown)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    @Test func skipsAParkLetGo() async throws {
        let f = try await makeFixture()
        await f.registry.markLetGoForTesting(f.terminalID, reason: .park)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    @Test func skipsAnAlreadyParkedRow() async throws {
        let seeded = try await makeFixture()
        try await seeded.db.terminals.setHibernated(
            id: seeded.terminalID, sessionID: "s-1", reason: .manual)
        let parked = try #require(try await seeded.db.terminals.get(id: seeded.terminalID))
        let f = Fixture(
            db: seeded.db, coordinator: seeded.coordinator, registry: seeded.registry,
            pendingQuestions: seeded.pendingQuestions, deltas: seeded.deltas,
            parker: seeded.parker, logPath: seeded.logPath, terminalID: seeded.terminalID,
            before: parked)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
        #expect(try await f.db.terminals.get(id: f.terminalID)?.hibernateReason == .manual)
    }

    @Test func skipsADeletedRow() async throws {
        let f = try await makeFixture()
        try await f.db.terminals.delete(id: f.terminalID)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        guard case .skipped = outcome else {
            Issue.record("expected a skip, got \(outcome)")
            return
        }
        #expect(try await f.db.terminals.get(id: f.terminalID) == nil,
                "the park recreated a deleted row")
        #expect(f.deltas.hibernation().isEmpty)
        #expect(try requests(at: f.logPath).isEmpty)
    }

    @Test func skipsATmuxRow() async throws {
        let f = try await makeFixture(transport: .tmux)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    /// A shell has nothing to resume, so there is nothing to park. Its row is
    /// reconcile's to delete once the reaper hands it back; this park leaves
    /// it as it is.
    @Test func skipsAShellRowWithNoSession() async throws {
        let f = try await makeFixture(kind: .shell, sessionID: nil)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    /// A respawn that raced the exit wrote a new job's pid. That job is
    /// running, so the row stays live.
    @Test func skipsWhenTheRowNamesAnotherChild() async throws {
        let f = try await makeFixture(rowChildPID: 5555)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    @Test func skipsWhenTheRegistryNamesNoProcess() async throws {
        let f = try await makeFixture(recordProcess: false)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
    }

    // MARK: - A job that outlived its holder

    /// The status that ends a reader can be `exitedStatusUnknown` from an
    /// absent rendezvous: the holder is dead, but nothing proves the job is.
    /// A job still running under the row's pid, born at the row's start time,
    /// keeps its row: the row's pid is the reaper's only handle on it, and a
    /// park would clear it.
    @Test func aJobStillRunningUnderItsOwnStartTimeKeepsItsRow() async throws {
        let f = try await makeFixture(signaller: Self.jobRunning(startedAt: Self.childStartedAt))

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
        if case .skipped(let reason) = outcome {
            #expect(reason.contains("job-still-running"), "skipped for another reason: \(reason)")
        }
    }

    /// The reverse, with only the liveness changed: the job is gone, so the
    /// row parks.
    @Test func aJobThatIsGoneLetsTheRowPark() async throws {
        let signaller = Self.jobRunning(startedAt: Self.childStartedAt)
        signaller.behaviors[Self.childPID] = .init(aliveInitially: false)
        let f = try await makeFixture(signaller: signaller)

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        let parked = try #require(try await f.db.terminals.get(id: f.terminalID))
        #expect(parked.hibernateReason == .exited)
        #expect(parked.childPID == nil)
        #expect(parked.holderChildStartedAt == nil)
    }

    /// A live pid born outside the row's start window is a stranger that was
    /// handed the job's number. Nothing of this session runs there, so the
    /// row parks.
    @Test func aStrangerOnTheJobsPidLetsTheRowPark() async throws {
        let stranger = Self.childStartedAt.addingTimeInterval(HolderChildIdentity.startWindow + 60)
        let f = try await makeFixture(signaller: Self.jobRunning(startedAt: stranger))

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)
    }

    /// A live pid whose start time cannot be read is not proven a stranger,
    /// so its row is kept, as every holder identity check keeps when
    /// uncertain.
    @Test func aLiveJobWhoseStartTimeIsUnreadableKeepsItsRow() async throws {
        let f = try await makeFixture(signaller: Self.jobRunning(startedAt: nil))

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        try await expectUntouched(f, outcome)
        if case .skipped(let reason) = outcome {
            #expect(reason.contains("job-still-running"), "skipped for another reason: \(reason)")
        }
    }

    // MARK: - The park claim

    /// A claim that leaked would leave the row unwakeable until the daemon
    /// restarted.
    @Test func theClaimIsReleasedAfterAPark() async throws {
        let f = try await makeFixture()

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        #expect(await f.coordinator.transitionInFlight(terminalID: f.terminalID) == false,
                "the exit park kept its claim after parking")
    }

    /// The skips after the claim return through the same release as the
    /// park does.
    @Test func theClaimIsReleasedAfterASkip() async throws {
        let f = try await makeFixture(kind: .shell, sessionID: nil)

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        guard case .skipped = outcome else {
            Issue.record("expected a skip, got \(outcome)")
            return
        }
        #expect(await f.coordinator.transitionInFlight(terminalID: f.terminalID) == false,
                "the exit park kept its claim after a skip")
    }

    /// While the exit park holds the row, a wake cannot start: so none can
    /// land between the park's write and its broadcast. A second exit park of
    /// the same session, which the registry starts while the first runs only
    /// for a newer reader, is turned away before it reads or records anything,
    /// and does not release the claim it was refused.
    @Test func aWakeIsRefusedWhileTheExitParkHoldsTheRow() async throws {
        let f = try await makeFixture()
        #expect(await f.coordinator.claimExitPark(terminalID: f.terminalID))

        let second = await f.parker.sessionEnded(terminalID: f.terminalID)
        try await expectUntouched(f, second)

        #expect(await f.coordinator.wake(terminalID: f.terminalID) == .inFlight,
                "a wake started while the exit park held the row")
        #expect(await f.coordinator.claimSwap(terminalID: f.terminalID) == false,
                "a profile swap claimed a row the exit park holds")
        #expect(await f.coordinator.claimExitPark(terminalID: f.terminalID) == false)

        await f.coordinator.releaseExitPark(terminalID: f.terminalID)
        #expect(await f.coordinator.transitionInFlight(terminalID: f.terminalID) == false)
    }

    // MARK: - Failure handling

    /// A screen that cannot be read costs the snapshot, never the park.
    @Test func anUnreadableScreenStillParks() async throws {
        let f = try await makeFixture(screenIsReadable: false)

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        let parked = try #require(try await f.db.terminals.get(id: f.terminalID))
        #expect(parked.hibernateReason == .exited)
        #expect(parked.suspendedSnapshot == nil)
        #expect(f.deltas.hibernation().first?.suspendedSnapshot == nil)
    }

    /// An unreadable screen writes no snapshot, so the row keeps the one it
    /// stored, here from an earlier park that a wake undid (a wake leaves the
    /// snapshot in place). The delta must carry that one: the app applies
    /// it in place, and a nil there would drop the backdrop the row holds.
    @Test func anUnreadableScreenBroadcastsTheSnapshotTheRowKeeps() async throws {
        let seeded = try await makeFixture(screenIsReadable: false)
        try await seeded.db.terminals.setHibernated(
            id: seeded.terminalID, sessionID: "s-1", snapshot: "OLD", reason: .manual)
        try await seeded.db.terminals.clearHibernated(id: seeded.terminalID)
        let live = try #require(try await seeded.db.terminals.get(id: seeded.terminalID))
        try #require(!live.isParked)
        try #require(live.suspendedSnapshot == "OLD")

        #expect(await seeded.parker.sessionEnded(terminalID: seeded.terminalID) == .parked)

        let parked = try #require(try await seeded.db.terminals.get(id: seeded.terminalID))
        #expect(parked.suspendedSnapshot == "OLD")
        let deltas = seeded.deltas.hibernation()
        #expect(deltas.count == 1)
        #expect(deltas.first?.suspendedSnapshot == "OLD",
                "the delta dropped the snapshot the parked row keeps")
    }

    /// Fail closed, as the reconcile park does: no park goes unrecorded.
    @Test func anUnwritableActuationLogSkipsThePark() async throws {
        let f = try await makeFixture(logPath: try makeUnwritableLogPath())

        let outcome = await f.parker.sessionEnded(terminalID: f.terminalID)

        guard case .skipped = outcome else {
            Issue.record("expected a skip, got \(outcome)")
            return
        }
        #expect(try await f.db.terminals.get(id: f.terminalID) == f.before,
                "a park the record could not cover changed the row")
        #expect(f.deltas.hibernation().isEmpty)
    }

    @Test func clearsPendingQuestions() async throws {
        let f = try await makeFixture()
        await f.pendingQuestions.set(terminalID: f.terminalID, PendingAskUserQuestion(
            toolUseID: "toolu-1", inputJSON: "{}", timestamp: Self.parkedAt))
        #expect(await f.pendingQuestions.entries(forTerminal: f.terminalID).count == 1)

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        #expect(await f.pendingQuestions.entries(forTerminal: f.terminalID).isEmpty)
        #expect(f.deltas.pendingPromptTerminals().contains(f.terminalID),
                "the cleared set was not announced to the app")
    }

    /// The fact that sends the phone's `message.send`, the composer and
    /// `tbd terminal send` to the wake path instead of the courier.
    @Test func theParkedRowResolvesToNotRunningExited() async throws {
        let f = try await makeFixture()
        #expect(ComposerState.resolve(terminal: f.before, isRemoteWorktree: false) == .running)

        #expect(await f.parker.sessionEnded(terminalID: f.terminalID) == .parked)

        let parked = try #require(try await f.db.terminals.get(id: f.terminalID))
        #expect(ComposerState.resolve(terminal: parked, isRemoteWorktree: false)
            == .notRunning(exited: true))
    }
}

/// Every delta published through a real `StateSubscriptionManager`, decoded
/// from the bytes a subscriber receives.
private final class ExitParkDeltas: @unchecked Sendable {
    private let lock = NSLock()
    private var deltas: [StateDelta] = []

    func subscriptions() -> StateSubscriptionManager {
        let manager = StateSubscriptionManager()
        manager.addSubscriber { [weak self] data in
            if let decoded = try? JSONDecoder().decode(StateDelta.self, from: data) {
                self?.record(decoded)
            }
            return true
        }
        return manager
    }

    private func record(_ delta: StateDelta) {
        lock.lock(); defer { lock.unlock() }
        deltas.append(delta)
    }

    private func snapshot() -> [StateDelta] {
        lock.lock(); defer { lock.unlock() }
        return deltas
    }

    func hibernation() -> [TerminalHibernationDelta] {
        snapshot().compactMap {
            if case .terminalHibernationChanged(let delta) = $0 { return delta }
            return nil
        }
    }

    func pendingPromptTerminals() -> Set<UUID> {
        Set(snapshot().compactMap {
            if case .terminalPendingPromptsChanged(let delta) = $0 { return delta.terminalID }
            return nil
        })
    }
}
