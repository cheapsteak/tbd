import Darwin
import Foundation
import Testing
@testable import TBDDaemonLib
@testable import TBDShared
import TBDKernel

/// The session-ended step dev servers save their last output through
/// (plan decision D2): called once per finished session, with the
/// established status, while the reader is still published and holds the
/// final screen — and the release still follows.
///
/// The suite pins its own one-minute limit, as tier-3 suites do, rather than
/// taking `.fastPassBounded`, whose five minutes are sized for the fast
/// parallel pass (Tests/CLAUDE.md, "tier 3 opts out"). It is a hang guard. A
/// regression that made a second reclaim wait for the first, whose observer
/// call the test holds open, would otherwise wedge the quiet pass with
/// nothing going red. One minute affords the first `pollUntil` deadline
/// (20 s) and the rest of a test, so the first named diagnostic lands inside
/// it.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HolderSessionEndedObserverTests {
    private struct Call: Sendable {
        let terminalID: UUID
        let status: HolderChildStatus
        let screen: String
        let readerStillPublished: Bool
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [Call] = []
        func append(_ call: Call) { lock.lock(); calls.append(call); lock.unlock() }
        var all: [Call] { lock.lock(); defer { lock.unlock() }; return calls }
    }

    @Test func theObserverSeesTheStatusAndTheScreenBeforeTheRelease() async throws {
        let fixture = try await HolderProcessFixture.start(command: "printf 'BOOM\\n'; exit 3")
        defer { fixture.tearDown() }
        await fixture.client.close()

        let registry = HolderRegistry(
            owner: fixture.owner,
            environment: HolderProcessFixture.environment(home: fixture.home),
            listTerminals: { [] })
        defer { Task.detached { await registry.releaseAll() } }
        let calls = Calls()
        await registry.setSessionEndedObserver { terminalID, status, reader in
            let screen = await reader.renderScreen()
            let published = await registry.reader(for: terminalID) === reader
            calls.append(Call(terminalID: terminalID, status: status, screen: screen,
                              readerStillPublished: published))
        }

        _ = try await registry.adopt(terminal: Terminal(
            id: fixture.sessionID, worktreeID: UUID(), tmuxWindowID: "", tmuxPaneID: "", transport: .holder))
        let released = await pollUntil("the registry to release the finished session's reader") {
            await registry.reader(for: fixture.sessionID) == nil
        }
        #expect(released, "the observer must not prevent the release")

        let seen = calls.all
        #expect(seen.count == 1)
        let call = try #require(seen.first)
        #expect(call.terminalID == fixture.sessionID)
        #expect(call.status == .exited(code: 3))
        #expect(call.screen.contains("BOOM"), "the observer ran after the screen was lost: \(call.screen.debugDescription)")
        #expect(call.readerStillPublished, "the observer ran after the release")
    }

    /// Two reclaims of one ended session — each drain loop announces its own
    /// end, so a viewer's attach and detach around the exit start two — act
    /// once. The first tells the observer and releases the reader; the
    /// second, arriving while the first's observer is still running, does
    /// neither. Were it to release, the observer would lose the reader and
    /// the job's pids mid-run: the holder-exit park would find no job to park
    /// and no screen to keep.
    ///
    /// Only the first observer call is held, so a second one, if the registry
    /// made it, would return at once and let its reclaim go on to the release.
    @Test func aSecondReclaimLeavesTheObserverAndTheReleaseToTheFirst() async throws {
        let fixture = try await HolderProcessFixture.start(command: "printf 'BOOM\\n'; exit 3")
        defer { fixture.tearDown() }
        await fixture.client.close()
        let sessionID = fixture.sessionID

        let registry = HolderRegistry(
            owner: fixture.owner,
            environment: HolderProcessFixture.environment(home: fixture.home),
            listTerminals: { [] })
        defer { Task.detached { await registry.releaseAll() } }
        let hold = FirstObserverHold()
        // Opened on every exit, so a failure below cannot leave the first
        // reclaim suspended for the rest of the run.
        defer { Task.detached { await hold.open() } }
        await registry.setSessionEndedObserver { _, _, reader in
            await hold.observe(reader)
        }

        // The drain's own end starts the first reclaim, and its observer call
        // parks on the hold.
        _ = try await registry.adopt(terminal: Terminal(
            id: sessionID, worktreeID: UUID(), tmuxWindowID: "", tmuxPaneID: "", transport: .holder))
        let firstHeld = await pollUntil("the first reclaim's observer call to be held") {
            await hold.isHolding
        }
        try #require(firstHeld)
        let reader = try #require(
            await registry.reader(for: sessionID),
            "the first reclaim released the reader before its observer returned")

        // A second reclaim of the same ended session, as a second drain loop's
        // end would start. Its output is drained and its job's exit recorded,
        // so it gets as far as the first did. Should it wait for the first
        // instead of returning, the suite's time limit cancels the test, and
        // the hold opens on that cancellation, so the first reclaim finishes,
        // this call returns and the test fails rather than hangs.
        await withTaskCancellationHandler {
            await registry.reclaimIfSessionEnded(sessionID)
        } onCancel: {
            Task.detached { await hold.open() }
        }

        #expect(await hold.calls == 1, "the second reclaim called the observer again")
        #expect(await registry.reader(for: sessionID) === reader,
                "the second reclaim released the reader while the first's observer was running")

        await hold.open()
        let released = await pollUntil("the first reclaim to release the reader once its observer returned") {
            await registry.reader(for: sessionID) == nil
        }
        #expect(released, "the first reclaim did not release the reader after its observer returned")
        #expect(await hold.calls == 1)
    }

    /// A newer reader's reclaim is not turned away by an older reader's reclaim
    /// of the same session, and the older one, once it resumes, releases
    /// nothing it no longer owns.
    ///
    /// The first reader's job ends and its reclaim is held inside the
    /// observer. Meanwhile that reader is released and a newer one is
    /// published for the same session, as a re-adoption or a respawn does, and
    /// the newer reader's job ends. Its drain announces that end once and
    /// nothing retries it, so its reclaim must act while the first is still
    /// held: call the observer for the newer reader, then release it. A guard
    /// keyed by the session turns it away instead, and the first wait after
    /// the cue times out: the newer reader is never observed, and never
    /// released.
    ///
    /// The newer readers come from holders the registry spawns for the same
    /// session in the same home, each once the one before it has exited and
    /// freed the creation lock. The second job exits only on a cue the test
    /// gives after the spawn has published its reader, so its reclaim cannot
    /// start before the reader is there to reclaim. The third job outlives
    /// the test, so its reader is in the slot when the first reclaim resumes.
    @Test func aNewerReadersReclaimIsNotTurnedAwayByAnOlderOnes() async throws {
        let fixture = try await HolderProcessFixture.start(command: "printf 'FIRST\\n'; exit 3")
        defer { fixture.tearDown() }
        await fixture.client.close()
        let sessionID = fixture.sessionID
        let executable = try #require(
            HolderProcessFixture.locateExecutable(), "TBDHolder must be built beside the test bundle")
        let cueDirectory = HolderProcessFixture.scratchHome()
        try FileManager.default.createDirectory(
            atPath: cueDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: cueDirectory) }

        let registry = HolderRegistry(
            owner: fixture.owner,
            environment: HolderProcessFixture.environment(home: fixture.home),
            listTerminals: { [] },
            spawner: HolderSpawner(executableURL: executable))
        // Declared after the fixture, so it runs before the fixture removes
        // the home these holders bound their sockets in.
        let spawned = SpawnedHolders()
        defer { spawned.tearDown(registry: registry) }
        let hold = FirstObserverHold()
        // Opened on every exit, so a failure below cannot leave the first
        // reclaim suspended for the rest of the run.
        defer { Task.detached { await hold.open() } }
        await registry.setSessionEndedObserver { _, _, reader in
            await hold.observe(reader)
        }

        // The first reader's end starts the first reclaim, held in the
        // observer.
        _ = try await registry.adopt(terminal: Terminal(
            id: sessionID, worktreeID: UUID(), tmuxWindowID: "", tmuxPaneID: "", transport: .holder))
        let firstHeld = await pollUntil("the first reader's reclaim to be held in the observer") {
            await hold.isHolding
        }
        try #require(firstHeld)
        let first = try #require(
            await registry.reader(for: sessionID),
            "the first reclaim released its reader before its observer returned")
        #expect(await hold.callCount(for: first) == 1)

        // The first holder has handed its status over and wound down. It is
        // collected here because it is this process's child, and because a
        // holder still alive would keep the creation lock a respawn needs.
        let firstHolderGone = await pollUntil("the first holder to wind down") {
            collectIfExited(fixture.handle.holderPID)
        }
        try #require(firstHolderGone)
        fixture.noteHolderReaped()

        // The first reader is released from under its held reclaim, and a
        // newer reader is published for the same session.
        await registry.release(terminalID: sessionID)
        let secondCue = cueDirectory + "/second"
        let secondHandle = try await registry.spawn(
            terminalID: sessionID,
            launch: HolderProcessFixture.launch(command: cueJob(waitingFor: secondCue, exitCode: 4)))
        spawned.add(secondHandle)
        let second = try #require(
            await registry.reader(for: sessionID), "the second spawn published no reader")
        #expect(second !== first)

        // The newer job ends, and its reclaim must act while the first is
        // still held. With the guard keyed by session, this wait times out.
        #expect(
            FileManager.default.createFile(atPath: secondCue, contents: nil),
            "could not give the second job its cue at \(secondCue)")
        let secondObserved = await pollUntil(
            "the newer reader's reclaim to call the observer while the first is held"
        ) {
            await hold.callCount(for: second) == 1
        }
        try #require(
            secondObserved,
            "the newer reader's reclaim was turned away while the older reader's was in flight")
        let secondReleased = await pollUntil("the newer reader's reclaim to release it") {
            await registry.reader(for: sessionID) !== second
        }
        #expect(secondReleased, "the newer reader was never released, so it leaked")
        #expect(await hold.isHolding, "the first reclaim's observer call returned before the hold opened")

        // A third reader for the session, whose job outlives the test, so the
        // slot holds a reader the first reclaim knows nothing about when it
        // resumes. The respawn waits for the second holder to free the
        // creation lock, and the release settles the second reader's release
        // if it is still in flight.
        let secondHolderGone = await pollUntil("the second holder to wind down") {
            spawned.collectIfExited(secondHandle)
        }
        try #require(secondHolderGone)
        await registry.release(terminalID: sessionID)
        let thirdHandle = try await registry.spawn(
            terminalID: sessionID,
            launch: HolderProcessFixture.launch(
                command: cueJob(waitingFor: cueDirectory + "/never", exitCode: 5)))
        spawned.add(thirdHandle)
        let third = try #require(
            await registry.reader(for: sessionID), "the third spawn published no reader")

        await hold.open()
        let firstReturned = await pollUntil("the first reclaim's observer call to return") {
            await hold.firstReturned
        }
        try #require(firstReturned)
        // After its observer returns, the first reclaim's only remaining step
        // is the release, so a wrong one would land within moments. A
        // negative window, so the window is the assertion.
        let thirdKept = await holdsThroughout(seconds: 1.0) {
            await registry.reader(for: sessionID) === third
        }
        #expect(thirdKept, "the first reclaim released a reader it no longer owned")
        #expect(await hold.calls == 2, "the observer was called for a reader other than the two that ended")
    }
}

/// A job that exits with `exitCode` once `path` exists. Counted, so a job the
/// test can no longer cue ends by itself after about thirty seconds.
private func cueJob(waitingFor path: String, exitCode: Int) -> String {
    "i=0; while [ ! -e '\(path)' ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done; exit \(exitCode)"
}

/// Collects `pid` if it has exited. Only for a holder this process spawned:
/// `kill(pid, 0)` answers for a corpse nobody collected, so `waitpid` is the
/// only way to see it gone, and collecting it is owed here anyway.
private func collectIfExited(_ pid: Int32) -> Bool {
    var status: Int32 = 0
    return waitpid(pid, &status, WNOHANG) == pid
}

/// Whether `condition` holds at every look for `seconds`. For a negative
/// window, where the window is the assertion.
private func holdsThroughout(seconds: TimeInterval, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        guard await condition() else { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// The holders a test's registry spawned, torn down when the test ends: the
/// readers released, then each holder the test did not already collect
/// killed and collected, and its job killed. A holder the test collected is
/// skipped along with its job, because their pids are free for the next
/// process to take.
private final class SpawnedHolders: @unchecked Sendable {
    private let lock = NSLock()
    private var handles: [HolderHandle] = []
    private var collected: Set<Int32> = []

    func add(_ handle: HolderHandle) {
        lock.withLock { handles.append(handle) }
    }

    func collectIfExited(_ handle: HolderHandle) -> Bool {
        var status: Int32 = 0
        guard waitpid(handle.holderPID, &status, WNOHANG) == handle.holderPID else { return false }
        lock.withLock { _ = collected.insert(handle.holderPID) }
        return true
    }

    func tearDown(registry: HolderRegistry) {
        let released = DispatchSemaphore(value: 0)
        Task.detached {
            await registry.releaseAll()
            released.signal()
        }
        if released.wait(timeout: .now() + 10) == .timedOut {
            Issue.record("the registry's readers were still releasing 10s after the test ended")
        }
        let live = lock.withLock { handles.filter { !collected.contains($0.holderPID) } }
        for handle in live {
            kill(handle.holderPID, SIGKILL)
            var ignored: Int32 = 0
            _ = waitpid(handle.holderPID, &ignored, 0)
            if holderProcessIsAlive(handle.childPID) { kill(handle.childPID, SIGKILL) }
            let deadline = Date().addingTimeInterval(5.0)
            while Date() < deadline, holderProcessIsAlive(handle.childPID) {
                usleep(20_000)
            }
        }
    }
}

/// Holds the first session-ended observer call until the test opens the hold,
/// and records the reader of every call; later calls pass straight through.
/// Suspends rather than blocking a thread.
private actor FirstObserverHold {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var readers: [HolderReader] = []
    private(set) var isHolding = false
    /// Raised once the held first call has returned to its reclaim.
    private(set) var firstReturned = false

    var calls: Int { readers.count }

    func callCount(for reader: HolderReader) -> Int {
        readers.filter { $0 === reader }.count
    }

    func observe(_ reader: HolderReader) async {
        readers.append(reader)
        guard readers.count == 1, !opened else { return }
        isHolding = true
        await withCheckedContinuation { waiters.append($0) }
        isHolding = false
        firstReturned = true
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
