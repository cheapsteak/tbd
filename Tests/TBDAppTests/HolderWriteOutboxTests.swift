import AppKit
import Darwin
import Foundation
import struct SwiftTerm.EscapeSequences
import TBDShared
import Testing

@testable import TBDApp
import TestSupport

/// The panel's write step end to end, against a **real pty** whose slave is in
/// raw mode and unread — the fixture that makes the 1,022-byte refusal
/// deterministic.
///
/// A socket pair, which the sibling `HolderInjectionDelivery` suite uses, has
/// no `TTYHOG`, no line discipline and no `ptcwrite`, so it can never produce
/// the short write this whole subsystem exists for. Everything here needs the
/// real refusal.
@Suite("HolderWriteOutbox")
struct HolderWriteOutboxTests {

    // MARK: - The payload arrives whole

    @MainActor
    @Test("a paste larger than the pty's queue is delivered whole, markers and all",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func largePasteIsDeliveredWhole() async throws {
        let panel = try await makeHolderPanel()
        defer { panel.tearDown() }
        let start = Data(EscapeSequences.bracketedPasteStart)
        let body = Data(repeating: 0x61, count: 8 * 1024)
        let end = Data(EscapeSequences.bracketedPasteEnd)

        // The production path: four chunks through the coordinator's
        // `engine(_:send:)`, in one main-actor turn, exactly as a bracketed
        // paste emits the first three.
        panel.coordinator.engine(panel.engine, send: [UInt8](start)[...])
        panel.coordinator.engine(panel.engine, send: [UInt8](body)[...])
        panel.coordinator.engine(panel.engine, send: [UInt8](end)[...])
        panel.coordinator.engine(panel.engine, send: [UInt8]("Z".utf8)[...])

        var expected = Data()
        expected.append(start)
        expected.append(body)
        expected.append(end)
        expected.append(Data("Z".utf8))
        let delivered = try await panel.pty.drainUntil(byteCount: expected.count)

        #expect(delivered == expected, """
            every byte exactly once and in order: a truncated payload, a lost \
            end marker or a keystroke ahead of the marker all fail here
            """)
    }

    @MainActor
    @Test("a keystroke typed during a stall is held, not dropped, and lands in order",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func keystrokeDuringAStallIsHeld() async throws {
        let panel = try await makeHolderPanel()
        defer { panel.tearDown() }
        // Learn this kernel's ceiling rather than hard-coding 1,022, then put
        // the queue back into the full state: the very first byte of what is
        // typed next is refused, which is a stall rather than a partial.
        panel.pty.fillPTY()
        let ceiling = panel.pty.drainAll()
        #expect(ceiling > 0, "the fixture must have actually filled the queue")
        let refilled = panel.pty.fillPTY()

        panel.coordinator.engine(panel.engine, send: [UInt8]("first".utf8)[...])
        panel.coordinator.engine(panel.engine, send: [UInt8]("second".utf8)[...])

        #expect(panel.coordinator.outgoingQueueForTesting.pendingByteCountForTesting == 11,
                "both keystrokes are held; a dropped one is the regression this replaces")

        let delivered = try await panel.pty.drainUntil(byteCount: refilled + 11)

        #expect(delivered.suffix(11) == Data("firstsecond".utf8),
                "held keystrokes are written in the order they were typed")
    }

    // MARK: - The interim ack, all four rows

    @MainActor
    @Test("a partial injection is acked accepted, not failed",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func partialInjectionIsAckedAccepted() async throws {
        let panel = try await makeHolderPanel()
        defer { panel.tearDown() }
        let handler = try #require(
            panel.state.terminalInjections.registeredHandlerForTesting(
                terminalID: panel.terminalID))

        // 4 KiB into an empty raw-mode queue: a kilobyte goes, the rest is
        // refused and becomes the panel's to finish.
        let acked = await handler(panel.terminalID, Data(repeating: 0x62, count: 4_096))

        #expect(panel.coordinator.outgoingQueueForTesting.pendingByteCountForTesting > 0,
                "the fixture must actually produce a remainder, or this row is vacuous")
        #expect(acked == true, """
            `true` means accepted by a writer that will complete — the daemon \
            must NOT fall back and write the payload a second time on top of a \
            prefix this panel is still finishing
            """)
    }

    @MainActor
    @Test("an injection into a queue that takes nothing at all is still acked accepted",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func fullQueueInjectionIsAckedAccepted() async throws {
        let panel = try await makeHolderPanel()
        defer { panel.tearDown() }
        panel.pty.fillPTY()
        let handler = try #require(
            panel.state.terminalInjections.registeredHandlerForTesting(
                terminalID: panel.terminalID))

        #expect(await handler(panel.terminalID, Data("hi\r".utf8)) == true,
                "zero bytes taken by a live pty is a refusal to hold, not a failure")
    }

    /// The matrix's negative control, and it is honest about being one: this
    /// row passed before the outbox too, because an unwritable descriptor was
    /// already the one thing reported unwritten. It is here so the three rows
    /// above cannot be satisfied by a seam that simply answers `true` always.
    @MainActor
    @Test("an injection into a dead descriptor is acked unwritten",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func injectionIntoADeadDescriptorIsAckedUnwritten() async throws {
        // A live, read-only descriptor, never a number this test just closed:
        // suites run in parallel in one process and a closed number can be
        // reissued to a stranger's file before the write below runs. It is not
        // closed here either — the panel's reader owns it and closes it on the
        // way out, exactly as it owns the vended pty in the other rows. Its
        // write end is held until after the panel's teardown, which this
        // `defer`, declared first, runs after.
        let session = try makeUnwritableSessionPipe()
        defer { Darwin.close(session.heldOpen) }
        let panel = try await makeHolderPanel(vending: session.vended)
        defer { panel.tearDown() }
        let handler = try #require(
            panel.state.terminalInjections.registeredHandlerForTesting(
                terminalID: panel.terminalID))

        #expect(await handler(panel.terminalID, Data("hi\r".utf8)) == false,
                "nothing will land through this descriptor, and the daemon must fall back")
    }

    @MainActor
    @Test("a prefix followed by EIO is acked unwritten and drops what was held",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func prefixThenEIOIsAckedUnwritten() async throws {
        let panel = try await makeHolderPanel()
        defer { panel.tearDown() }
        let queue = panel.coordinator.outgoingQueueForTesting
        let handler = try #require(
            panel.state.terminalInjections.registeredHandlerForTesting(
                terminalID: panel.terminalID))
        // A prefix goes, a remainder is held.
        #expect(await handler(panel.terminalID, Data(repeating: 0x62, count: 4_096)) == true)
        #expect(queue.pendingByteCountForTesting > 0)

        // The last slave closes: every further write to the master is EIO,
        // which is the child having exited. Required rather than assumed —
        // "dead" and "merely full" are one answer from the panel's side, and
        // only the first is what the three assertions below are about.
        panel.pty.closeSessionEnd()
        try #require(panel.pty.ptyRejectsWrites(), """
            the fixture must actually have produced EIO, or this row is about a \
            pty that is only full: a session end this process closed stays open \
            in any child that inherited the descriptor
            """)
        queue.drain()

        #expect(queue.pendingByteCountForTesting == 0)
        #expect(queue.outboxDropLogsForTesting == 1)
        #expect(await handler(panel.terminalID, Data("hi\r".utf8)) == false, """
            once the child is gone, the honest answer to "was it written" is no \
            — even though a prefix did reach the pty
            """)
    }

    // MARK: - Teardown with a remainder outstanding

    // What this test cannot reach: that a readiness callback is *impossible*
    // after cancellation. That is a property of one serial queue, not of this
    // code — a test could only observe that it did not happen on this run,
    // which is true of a racy implementation too. Driving `drain()` by hand
    // after the teardown is the closest observable: it proves the queue is
    // inert, which is the half that is ours.
    @MainActor
    @Test("a teardown with a remainder outstanding drops it, logs the count, and cannot fire after",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func teardownWithARemainderDropsAndLogs() async throws {
        let panel = try await makeHolderPanel()
        // `tearDown()` is still deferred: `cleanup()` and `close()` are both
        // idempotent, and the deferred call is what removes the isolated
        // defaults suite whatever this test does to the panel.
        defer { panel.tearDown() }
        let queue = panel.coordinator.outgoingQueueForTesting
        panel.pty.fillPTY()
        panel.coordinator.engine(
            panel.engine, send: [UInt8](Data(repeating: 0x61, count: 4_096))[...])
        #expect(queue.pendingByteCountForTesting > 0,
                "the fixture must actually produce a remainder, or this test is vacuous")

        panel.coordinator.cleanup()

        #expect(queue.pendingByteCountForTesting == 0)
        #expect(queue.outboxDropLogsForTesting == 1,
                "a person who closes a tab mid-stall loses the tail of their paste — logged, never silent")
        // The descriptor is closed; a drain that ran now would write to a
        // reissued fd number. Drive one deliberately and require it to be inert.
        queue.drain()
        #expect(queue.pendingByteCountForTesting == 0)
    }

    // MARK: - The fixture

    /// A live descriptor no write can land on, to vend in place of the pty:
    /// the read end of a pipe, which `write(2)` refuses with `EBADF`.
    /// `heldOpen` is the write end, kept only so the vended end never reaches
    /// the end of its output. Close it after the panel's teardown, never
    /// before.
    ///
    /// Not `/dev/null`: a read there ends at once, and a panel whose output
    /// ends hands its session back, withdrawing the injection claim this row
    /// drives at a moment that races the test.
    private func makeUnwritableSessionPipe() throws -> (vended: Int32, heldOpen: Int32) {
        var fds: [Int32] = [-1, -1]
        try #require(pipe(&fds) == 0)
        // Close-on-exec at creation, so no sibling suite's child inherits
        // either end.
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return (vended: fds[0], heldOpen: fds[1])
    }

    /// The panel wired the way production wires one, attached to a real pty
    /// master. `startHolderClient` is the production attach path, so the drain
    /// notifier under test is the one it builds — nothing here injects a fake.
    @MainActor
    private func makeHolderPanel(vending: Int32? = nil) async throws -> HolderPanel {
        let pty = try RawPTYPair()
        let vended = vending ?? Darwin.dup(pty.ptyFD)
        try #require(vended >= 0)
        // The real vend is a `dup` of a pty the daemon opened `O_NONBLOCK`, and
        // the flag rides the dup; a blocking descriptor here would park the
        // main actor rather than refuse.
        _ = fcntl(vended, F_SETFL, fcntl(vended, F_GETFL, 0) | O_NONBLOCK)

        let worktreeID = UUID()
        let terminalID = UUID()
        let state = AppState()
        // A holder row carries empty tmux coordinates by construction.
        state.terminals[worktreeID] = [TBDShared.Terminal(
            id: terminalID,
            worktreeID: worktreeID,
            tmuxWindowID: "",
            tmuxPaneID: "",
            label: "Shell",
            kind: .shell,
            transport: .holder
        )]

        // Isolated defaults: `AppearanceSettings` must never read or write the
        // developer's real TBDApp.plist.
        let suite = TestDefaultsSuite("TBDAppTests.HolderWriteOutbox")
        let defaults = suite.defaults
        let engine: GhosttyEngine
        do {
            engine = try EngineTestSupport.makeGhosttyEngine(
                appearance: AppearanceSettings(defaults: defaults), frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        } catch {
            suite.tearDown()
            throw error
        }

        let coordinator = TerminalPanelRepresentable.Coordinator()
        coordinator.appState = state
        coordinator.panelID = terminalID
        coordinator.holderAttachClient = StubAttach(
            attachment: HolderAttachment(
                ptyFD: vended, generation: 7, snapshotPreamble: Data()))

        await coordinator.startHolderClient(engine: engine)

        return HolderPanel(
            state: state, coordinator: coordinator, engine: engine,
            terminalID: terminalID, pty: pty, defaults: defaults, suite: suite)
    }

    /// Stands in for the daemon's two attach RPCs, handing over a descriptor
    /// the test can read. A copy of `HolderInjectionDeliveryTests`'s stub
    /// rather than a shared one: it is nine lines, and making it internal to
    /// share it couples two suites for nothing.
    private struct StubAttach: HolderAttaching {
        let attachment: HolderAttachment

        func attach(
            worktreeID: UUID, paneID: String, terminalID: UUID, attachSeq: UInt64,
            grid: (cols: Int, rows: Int)?
        ) async throws -> HolderAttachment { attachment }

        func ready(
            worktreeID: UUID, paneID: String, terminalID: UUID, generation: UInt64
        ) async throws {}

        func detach(
            worktreeID: UUID, paneID: String, terminalID: UUID, generation: UInt64,
            snapshotPreamble: Data
        ) async throws {}
    }

    @MainActor
    private struct HolderPanel {
        let state: AppState
        let coordinator: TerminalPanelRepresentable.Coordinator
        let engine: GhosttyEngine
        let terminalID: UUID
        /// The session's side. The reader closes the descriptor it was handed;
        /// this fixture owns the rest, and `close()` is idempotent over a
        /// session end a test closed early.
        let pty: RawPTYPair
        let defaults: UserDefaults
        let suite: TestDefaultsSuite

        func tearDown() {
            coordinator.cleanup()
            pty.close()
            suite.tearDown()
        }
    }
}
