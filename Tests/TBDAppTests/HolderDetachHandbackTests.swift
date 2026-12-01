import AppKit
import Clocks
import Darwin
import Foundation
import SwiftTerm
import TBDShared
import TBDTerminalSerialization
import Testing

@testable import TBDApp
import TestSupport

/// The viewer's half of the handback: closing the descriptor, serializing the
/// screen, and only then telling the daemon.
///
/// **The ordering is the point, and it is asserted as an ordering rather than
/// as two facts.** The daemon puts a drain back on the pty the moment
/// `pane.detach` arrives, so a detach sent before this process was off the fd
/// would mean two readers on one pty — silent byte theft, which nothing
/// reports. Every test here that touches the order therefore observes the
/// descriptor's state *at the instant the detach call is made*, from inside the
/// stub that receives it: the panel is handed one end of a `socketpair`, and the
/// test holds the other, where a `read` returning 0 means every copy of the
/// peer end in this process is closed. A `read` that would block instead means
/// the panel is still on it.
///
/// Tier 2: a real `TBDTerminalView`, the real reader thread, the real
/// serialization — no daemon, no tmux, no pty.
///
/// The suite limit is a hang guard, nothing more: a handback that never happens
/// leaves the test parked on its socketpair read rather than failing. It
/// therefore takes the shared dial rather than a number of its own — see
/// `.fastPassBounded` in `Tests/TestSupport/ClockTestSupport.swift`.
@Suite("A holder panel hands its session back when it detaches", .fastPassBounded)
struct HolderDetachHandbackTests {

    private static let generation: UInt64 = 11

    /// What the panel had done to its descriptor at the moment it notified.
    private enum DescriptorState: Equatable, Sendable {
        /// A `read` on the far end returned 0: every copy of the near end in
        /// this process is closed.
        case closed
        /// A `read` on the far end would have blocked: the panel is still on it.
        case stillOpen
        /// Neither — recorded rather than asserted away, so a fixture failure
        /// cannot masquerade as a passing ordering check.
        case unreadable(errno: Int32)
    }

    private struct DetachCall: Sendable {
        let worktreeID: UUID
        let paneID: String
        let terminalID: UUID
        let generation: UInt64
        let preamble: Data
        let descriptorState: DescriptorState
    }

    /// Every holder RPC the panel sent, in order, across however many stubs
    /// share it — so a successor's attach can be ordered against its
    /// predecessor's release.
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        var events: [String] { lock.withLock { storage } }

        func append(_ event: String) { lock.withLock { storage.append(event) } }
    }

    /// Stands in for the daemon's three holder RPCs, and probes the panel's
    /// descriptor at the instant the detach arrives.
    private final class StubHolderAttach: HolderAttaching, @unchecked Sendable {
        private let lock = NSLock()
        private var detachStorage: [DetachCall] = []
        private var readyGenerationStorage: [UInt64] = []
        private let attachment: HolderAttachment
        private let readyOutcome: @Sendable () throws -> Void
        private let attachFails: Bool
        /// Where this stub records each call, as `<label><rpc>`.
        let log: EventLog
        private let label: String
        /// Reads the far end of the panel's descriptor. Set by the fixture.
        var descriptorProbe: (@Sendable () -> DescriptorState)?
        /// Runs inside `attach` before it answers — the window between the
        /// daemon vending a descriptor and the panel receiving it.
        var beforeAttachReturns: (@Sendable () async -> Void)?
        /// Runs inside `ready` before it answers — the window in which the
        /// daemon has confirmed the attach and the panel has not heard yet.
        var beforeReadyReturns: (@Sendable () async -> Void)?

        init(
            attachment: HolderAttachment,
            ready: @escaping @Sendable () throws -> Void = {},
            attachFails: Bool = false,
            log: EventLog = EventLog(),
            label: String = ""
        ) {
            self.attachment = attachment
            self.readyOutcome = ready
            self.attachFails = attachFails
            self.log = log
            self.label = label
        }

        var detaches: [DetachCall] { lock.withLock { detachStorage } }
        var readyCalls: Int { lock.withLock { readyGenerationStorage.count } }
        var readyGenerations: [UInt64] { lock.withLock { readyGenerationStorage } }

        func attach(
            worktreeID: UUID, paneID: String, terminalID: UUID, attachSeq: UInt64,
            grid: (cols: Int, rows: Int)?
        ) async throws -> HolderAttachment {
            log.append("\(label)attach")
            await beforeAttachReturns?()
            if attachFails {
                throw DaemonClientError.rpcError("attached to a viewer", code: nil)
            }
            return attachment
        }

        func ready(
            worktreeID: UUID, paneID: String, terminalID: UUID, generation: UInt64
        ) async throws {
            lock.withLock { readyGenerationStorage.append(generation) }
            log.append("\(label)ready")
            await beforeReadyReturns?()
            try readyOutcome()
        }

        func detach(
            worktreeID: UUID, paneID: String, terminalID: UUID, generation: UInt64,
            snapshotPreamble: Data
        ) async throws {
            let state = descriptorProbe?() ?? .unreadable(errno: 0)
            lock.withLock {
                detachStorage.append(
                    DetachCall(
                        worktreeID: worktreeID, paneID: paneID, terminalID: terminalID,
                        generation: generation, preamble: snapshotPreamble,
                        descriptorState: state))
            }
            log.append("\(label)detach")
        }
    }

    /// The session's end of the fixture's `socketpair`, which every read,
    /// write and close of it goes through.
    ///
    /// **Nothing may touch the number once it is closed.** The kernel hands
    /// a closed number to the next descriptor anyone in the process opens, and
    /// every test target runs in this one process with its suites in
    /// parallel, so a late read takes bytes off another suite's socket. Two
    /// users of this end can run late: the stub's descriptor probe, which
    /// runs inside the panel's detach, and the reader's `beforeClose` hook.
    /// A test that ends with its handback still in flight — the attach left
    /// live, or a `cleanup()` whose detach it does not wait for — closes this
    /// end in `tearDown()` before either has run. If the number has gone to a
    /// `DaemonClient` socket waiting for its reply, the probe's one-byte read
    /// takes the reply's leading `{` (measured on darwin: the owner's `recv`
    /// then gets the rest), and the client fails to decode it — an RPC that
    /// throws for no reason of its own, in whichever suite holds the number.
    /// So each use holds the lock across its system call, and the close holds
    /// it too: a use either finishes before the close or finds the end closed.
    private final class FarEnd: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32

        init(_ fd: Int32) { self.fd = fd }

        /// Runs `body` on the descriptor if it is still open, under the lock.
        /// Nil once the end is closed.
        func ifOpen<Value>(_ body: (Int32) -> Value) -> Value? {
            lock.withLock { () -> Value? in
                guard fd >= 0 else { return nil }
                return body(fd)
            }
        }

        /// Idempotent.
        func close() {
            lock.withLock {
                guard fd >= 0 else { return }
                Darwin.close(fd)
                fd = -1
            }
        }
    }

    /// A panel attached to one end of a `socketpair`, with the other end kept
    /// here to play the session — and, at detach time, to answer whether the
    /// panel is still on its descriptor.
    ///
    /// A `socketpair` rather than the pipe the neighbouring suites use, for one
    /// reason: the far end must report the near end's *close* without raising
    /// `SIGPIPE`, and a `read` returning 0 does exactly that. Asking whether an
    /// fd number is still open would be the same question answered by a number
    /// the kernel is free to reissue.
    @MainActor
    private final class Fixture {
        let state: AppState
        let coordinator: TerminalPanelRepresentable.Coordinator
        let engine: SwiftTermEngine
        let view: TBDTerminalView
        let stub: StubHolderAttach
        let worktreeID: UUID
        let terminalID: UUID
        /// The session's end. Closed by `sessionEnds()` or `tearDown()`.
        private let sessionEnd: FarEnd
        /// The end handed to the panel. Kept so a test can read the flags the
        /// attach set on it; the panel's reader still owns the close.
        let vendedEnd: Int32
        private let defaults: UserDefaults
        private let suite: TestDefaultsSuite

        /// - Parameters:
        ///   - tab: the row the panel shows. A shell tab unless a test needs
        ///     the daemon to park the row, which only a tab with a session to
        ///     resume is (`Terminal.hasRecoverableAgentSession`).
        ///   - clock: the coordinator's, which its holder reader bounds a wait
        ///     for an open sequence on. A test whose verdict needs that wait to
        ///     end by the sequence, not by the bound, passes one that does not
        ///     move.
        init(
            preamble: String = "", readyFails: Bool = false, tab: Tab = .shell,
            clock: any Clock<Duration> = ContinuousClock()
        ) throws {
            var pair: [Int32] = [-1, -1]
            #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
            let vended = pair[0]
            let far = pair[1]
            let session = FarEnd(far)
            vendedEnd = vended
            sessionEnd = session
            // **Close-on-exec on both ends, at creation.** Every test target in
            // this package links into one process and Swift Testing runs their
            // suites in parallel, and a suite in this very target keeps
            // `/bin/sleep 120` children alive for the rest of the run
            // (`TerminalTeardownReapTests`). A `socketpair`
            // is inheritable, `startProcess` is a `forkpty` that closes nothing,
            // and the attach's own `fcntl` cannot run until this initializer has
            // returned and the attach has been scheduled — so a fixture that
            // left the flag to the attach leaves a window in which any sibling
            // spawn inherits the vended end and holds it for the rest of the
            // run. `descriptorState` then reads `.stillOpen` after a panel that
            // closed both of its own copies in the right order, which is a
            // false failure about somebody else's child. Measured on CI.
            _ = fcntl(vended, F_SETFD, FD_CLOEXEC)
            _ = fcntl(far, F_SETFD, FD_CLOEXEC)
            // The real vend is a `dup` of a pty the daemon opened `O_NONBLOCK`,
            // and the flag rides the dup; a reader that blocks would spin.
            _ = fcntl(vended, F_SETFL, fcntl(vended, F_GETFL, 0) | O_NONBLOCK)
            _ = fcntl(far, F_SETFL, fcntl(far, F_GETFL, 0) | O_NONBLOCK)

            worktreeID = UUID()
            terminalID = UUID()
            state = AppState()
            state.terminals[worktreeID] = [tab.row(id: terminalID, worktreeID: worktreeID)]

            suite = TestDefaultsSuite("TBDAppTests.HolderDetachHandback")
            defaults = suite.defaults
            view = TBDTerminalView(
                frame: CGRect(x: 0, y: 0, width: 600, height: 300),
                font: TBDTerminalView.defaultMonospaceFont,
                appearance: AppearanceSettings(defaults: defaults))
            engine = SwiftTermEngine(view: view)

            stub = StubHolderAttach(
                attachment: HolderAttachment(
                    ptyFD: vended,
                    generation: HolderDetachHandbackTests.generation,
                    snapshotPreamble: Data(preamble.utf8)),
                ready: {
                    if readyFails {
                        throw DaemonClientError.rpcError("attach.ready refused", code: nil)
                    }
                })
            // Through `session`, never the bare number: a detach can arrive
            // after `tearDown()` has closed this end (see `FarEnd`), and it then
            // records `.unreadable(errno: 0)`, as one after `sessionEnds()` does.
            stub.descriptorProbe = {
                session.ifOpen { fd -> DescriptorState in
                    var byte: UInt8 = 0
                    let read = Darwin.read(fd, &byte, 1)
                    let readErrno = errno
                    if read == 0 { return .closed }
                    if read < 0 && (readErrno == EAGAIN || readErrno == EWOULDBLOCK) { return .stillOpen }
                    return .unreadable(errno: read < 0 ? readErrno : -1)
                } ?? .unreadable(errno: 0)
            }

            coordinator = TerminalPanelRepresentable.Coordinator(clock: clock)
            coordinator.appState = state
            coordinator.panelID = terminalID
            coordinator.holderAttachClient = stub
            // One attempt per attach: these tests are about what a single
            // attempt hands back, and the stub vends the same descriptor every
            // time it is asked, so a retry would reuse one its reader closed.
            coordinator.holderAttachRetryDelays = []
            // Both halves of what `makeNSView` wires, and both are
            // load-bearing here: the coordinator serializes through the engine
            // it holds, and the engine, the view's delegate, routes its
            // terminal's replies on to the coordinator — the handback's DECRQM
            // answers are caught on that path, in the engine.
            coordinator.engine = engine
            engine.delegate = coordinator
        }

        func attach() async {
            await coordinator.startHolderClient(engine: engine)
        }

        /// Clears `FD_CLOEXEC` on the vended end, for the one test whose
        /// subject is the flag itself.
        ///
        /// The fixture sets it at creation so no sibling suite's child can
        /// inherit this session (see `init`), but an assertion that *the attach*
        /// sets it is worth nothing against a descriptor that already had it.
        /// A real hand-over arrives without it — darwin has no
        /// `MSG_CMSG_CLOEXEC`, so nothing can be asked of `recvmsg` — and this
        /// reproduces that starting state for the length of one attach.
        func makeVendedEndInheritable() {
            _ = fcntl(vendedEnd, F_SETFD, 0)
        }

        /// Plays the session: bytes the child would have written.
        func sessionWrites(_ text: String) {
            let bytes = [UInt8](text.utf8)
            _ = sessionEnd.ifOpen { fd in
                bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            }
        }

        /// Plays the session's job exiting: the far end closes, so the panel's
        /// reader reads the end of its output, as a pty master's reader does
        /// once the last slave is gone. A detach after this records
        /// `.unreadable(errno: 0)`: the probe finds the end closed.
        func sessionEnds() {
            sessionEnd.close()
        }

        /// Plays the session writing `text` the moment the panel's reader has
        /// left its loop, through the reader's `beforeClose` hook: bytes that
        /// only a reader which reads on after its stop can see. Call it before
        /// `attach()`, which hands the hook to the reader it builds.
        ///
        /// - Returns: where the hook records the reader it ran for.
        @discardableResult
        func sessionWritesOnceTheReaderStops(_ text: String) -> StoppedReader {
            let session = sessionEnd
            let bytes = [UInt8](text.utf8)
            let stopped = StoppedReader()
            coordinator.holderReaderBeforeClose = { reader in
                stopped.record(reader)
                _ = session.ifOpen { fd in
                    bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                }
            }
            return stopped
        }

        /// Everything the panel has written to the session and nobody has
        /// read yet. The far end is non-blocking, so this stops at the first
        /// read that finds nothing, or at the end once the panel has closed.
        func sessionReads() -> String {
            let collected = sessionEnd.ifOpen { fd -> [UInt8] in
                var unread: [UInt8] = []
                var buffer = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = buffer.withUnsafeMutableBytes {
                        Darwin.read(fd, $0.baseAddress, $0.count)
                    }
                    guard count > 0 else { break }
                    unread.append(contentsOf: buffer[0..<count])
                }
                return unread
            } ?? []
            return String(bytes: collected, encoding: .utf8) ?? "<not UTF-8: \(collected)>"
        }

        /// One viewport row, read through the production locked accessor.
        func rowText(_ row: Int) -> String {
            view.withTerminal { $0.getLine(row: row)?.translateToString(trimRight: true) ?? "" }
        }

        /// The handback `cleanup()` starts can still be in flight when this
        /// closes the session's end; `FarEnd` keeps its late probe off the
        /// closed number.
        func tearDown() {
            coordinator.cleanup()
            sessionEnd.close()
            suite.tearDown()
        }
    }

    /// The row behind the fixture's panel.
    private enum Tab {
        /// A shell tab, with no session to resume.
        case shell
        /// A Claude tab carrying a captured session, which the daemon parks
        /// when its job exits.
        case claudeWithSession

        func row(id: UUID, worktreeID: UUID) -> TBDShared.Terminal {
            switch self {
            case .shell:
                return TBDShared.Terminal(
                    id: id, worktreeID: worktreeID, tmuxWindowID: "", tmuxPaneID: "",
                    label: "Shell", kind: .shell, transport: .holder)
            case .claudeWithSession:
                return TBDShared.Terminal(
                    id: id, worktreeID: worktreeID, tmuxWindowID: "", tmuxPaneID: "",
                    label: "Claude", claudeSessionID: "session-to-resume", kind: .claude,
                    transport: .holder)
            }
        }
    }

    /// The panel's holder reader, as its `beforeClose` hook saw it.
    private final class StoppedReader: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: HolderStreamReader?

        var reader: HolderStreamReader? { lock.withLock { stored } }

        func record(_ reader: HolderStreamReader) { lock.withLock { stored = reader } }
    }

    /// Replays a handback preamble into a terminal that has never seen the
    /// session — the only honest test of one, because it asserts on what the
    /// receiver would paint rather than on the bytes that were emitted.
    private final class HeadlessReplay {
        private let terminal: SwiftTerm.Terminal
        private let delegate = CollectingDelegate()

        init(columns: Int = 80, rows: Int = 24) {
            terminal = SwiftTerm.Terminal(
                delegate: delegate, options: TerminalOptions(cols: columns, rows: rows))
            delegate.terminal = terminal
        }

        func feed(_ data: Data) {
            terminal.terminalLock.withLock { terminal.feed(byteArray: [UInt8](data)) }
        }

        func screenText() -> String {
            terminal.terminalLock.withLock {
                var lines: [String] = []
                for row in 0..<terminal.rows {
                    lines.append(terminal.getLine(row: row)?.translateToString(trimRight: true) ?? "")
                }
                while let last = lines.last, last.isEmpty { lines.removeLast() }
                return lines.joined(separator: "\n")
            }
        }

        /// The receiver's mode state, read the way the daemon reads its own —
        /// synchronously, because a headless terminal calls its delegate
        /// straight out of the parser.
        func capturedState() -> CapturedTerminalState {
            terminal.terminalLock.withLock {
                TerminalModeCapture.capture(from: terminal, reply: delegate)
            }
        }
    }

    /// Collects replies and answers `DECRQM` synchronously. Retained by
    /// `HeadlessReplay` because `Terminal.tdel` is weak.
    private final class CollectingDelegate: TerminalDelegate, ModeReplyReader {
        weak var terminal: SwiftTerm.Terminal?
        private var bytes: [UInt8] = []

        func send(source: SwiftTerm.Terminal, data: ArraySlice<UInt8>) {
            bytes.append(contentsOf: data)
        }

        func requestMode(_ mode: Int, decPrivate: Bool) -> Int? {
            guard let terminal else { return nil }
            bytes.removeAll()
            let prefix = decPrivate ? "?" : ""
            terminal.feed(text: "\u{1b}[\(prefix)\(mode)$p")
            let reply = String(bytes: bytes, encoding: .utf8) ?? ""
            guard let head = reply.range(of: "\u{1b}[\(prefix)\(mode);"),
                  let tail = reply[head.upperBound...].range(of: "$y") else { return nil }
            return Int(reply[head.upperBound..<tail.lowerBound])
        }
    }

    @MainActor
    private func waitForDetach(_ fixture: Fixture) async throws {
        try await waitFor(
            "the panel's detach to reach the daemon",
            observed: { "\(fixture.stub.detaches.count) detaches" }
        ) {
            await MainActor.run { !fixture.stub.detaches.isEmpty }
        }
    }

    // MARK: - The order

    @MainActor
    @Test("the panel is off its descriptor before it tells the daemon it detached")
    func theDescriptorIsClosedBeforeTheDetachIsSent() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        await fixture.attach()
        #expect(fixture.stub.readyCalls == 1, "the attach must have completed for a detach to mean anything")

        fixture.coordinator.cleanup()
        try await waitForDetach(fixture)

        let detach = try #require(fixture.stub.detaches.first)
        #expect(detach.descriptorState == .closed, """
            the detach was sent while this process still held the pty: the daemon resumes its \
            drain on receipt, so the app's last read() would have raced it — two readers on one \
            pty, which nothing reports
            """)
        #expect(detach.generation == Self.generation)
        #expect(detach.terminalID == fixture.terminalID)
        #expect(detach.worktreeID == fixture.worktreeID)
    }

    /// A session descriptor must not survive an `exec`, and the reason is the
    /// same one the row above asserts from the other side: a child that
    /// inherited a copy holds the session open after the handback, so the far
    /// end never sees the close no matter how carefully this process orders
    /// its own. That failure is invisible until some sibling suite happens to
    /// spawn a long-lived child inside the attach window — it reached CI as
    /// `.stillOpen` — so the flag is asserted directly rather than left to
    /// whichever test the timing happens to redden.
    @MainActor
    @Test("the attach leaves nothing about the session inheritable across an exec")
    func theVendedDescriptorIsCloseOnExec() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        // Inheritable when it arrives — a descriptor received over `SCM_RIGHTS`
        // is, because darwin has no `MSG_CMSG_CLOEXEC` to ask otherwise — which
        // is what makes the attach's own `fcntl` the thing under test rather
        // than a tautology. Asked for deliberately, and only here: the fixture
        // creates its pair close-on-exec so no sibling suite's child can inherit
        // a test's session, and this is the one row for which that starting
        // state would be the wrong one.
        fixture.makeVendedEndInheritable()
        #expect(fcntl(fixture.vendedEnd, F_GETFD) & FD_CLOEXEC == 0,
                "the fixture must hand over an inheritable descriptor, or this test is vacuous")

        await fixture.attach()

        #expect(fcntl(fixture.vendedEnd, F_GETFD) & FD_CLOEXEC != 0,
                "the panel must not leave a session's pty inheritable by every child it spawns")
    }

    // MARK: - The screen, out and back

    @MainActor
    @Test("the handback carries the screen the panel was showing")
    func theHandbackCarriesTheScreen() async throws {
        // The screen goes out as an attach preamble and comes back as a detach
        // one, through the same writer in both directions.
        let fixture = try Fixture(preamble: "FROM-THE-DAEMON\r\n")
        defer { fixture.tearDown() }
        await fixture.attach()

        fixture.sessionWrites("WHILE-ATTACHED\r\n")
        try await waitFor(
            "the session's live output to paint",
            observed: { await MainActor.run { fixture.rowText(1) } }
        ) {
            await MainActor.run { fixture.rowText(1) == "WHILE-ATTACHED" }
        }

        fixture.coordinator.cleanup()
        try await waitForDetach(fixture)

        let detach = try #require(fixture.stub.detaches.first)
        #expect(!detach.preamble.isEmpty, "a detach with no screen leaves the daemon frozen")
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        let painted = replay.screenText()
        #expect(painted.contains("FROM-THE-DAEMON"), """
            the screen the daemon handed over did not come back: \(painted)
            """)
        #expect(painted.contains("WHILE-ATTACHED"), """
            what the session wrote while the viewer owned it did not come back: \(painted)
            """)
        // The other direction of the same probe, and the one that corrupts a
        // screen rather than losing an option: this panel changed no modes, so
        // the two whose default is ON must come back ON. A handback whose
        // DECRQM answers never arrived reports every mode "reset", which hands
        // the daemon autowrap off and the cursor hidden — and no assertion on a
        // mode the test itself turned *off* can see that.
        let state = replay.capturedState()
        #expect(state.wraparound, "the handback turned autowrap off on a session that had it on")
        #expect(state.cursorVisible, "the handback hid the cursor on a session that had it visible")
    }

    /// The last chunk, which nobody else will ever see again.
    ///
    /// A byte read off the pty is gone from it, so output the reader takes
    /// *after* a stop has been raised is lost outright unless it reaches this
    /// terminal — the daemon cannot re-read what this process already
    /// consumed. The session therefore writes **after** the teardown, into the
    /// window where the reader is still parked in `poll` with its stop flag up:
    /// it wakes, reads, and the two properties under test are that it feeds
    /// what it read rather than discarding it, and that the sink is still
    /// there to receive it.
    ///
    /// The window is one poll interval wide (200 ms) and the write lands
    /// microseconds after `cleanup()` returns, so the reader is essentially
    /// always still in it. A run that lost that race would read nothing at all
    /// and fail; it does not pass for the wrong reason.
    @MainActor
    @Test("output taken off the pty as the panel closes still reaches the handback")
    func theLastChunkIsNotDropped() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        await fixture.attach()

        fixture.coordinator.cleanup()
        fixture.sessionWrites("LAST-GASP\r\n")
        try await waitForDetach(fixture)

        let detach = try #require(fixture.stub.detaches.first)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        #expect(replay.screenText().contains("LAST-GASP"), """
            output the reader had already taken off the pty was dropped on the way out — no other \
            reader can ever see those bytes: \(replay.screenText())
            """)
    }

    /// The handback feeds its `DECRQM` probe into this terminal's parser, so
    /// the panel must not close part-way through one of the session's
    /// sequences: the probe's first `ESC` would end it early here, and the
    /// rest, left on the pty, would print as text in the daemon's emulator,
    /// whose parser starts in the ground state. The rest is written just after
    /// the reader has left its loop, so only a reader that reads on until the
    /// sequence ends can put it in the handback. On a clock that never moves,
    /// so the wait can end only by the sequence ending, however long a loaded
    /// machine keeps the reader thread from its first look.
    @MainActor
    @Test("the handback waits for a sequence the session is part-way through")
    func theHandbackWaitsForAnOpenSequence() async throws {
        let fixture = try Fixture(clock: ImmediateClock<Duration>())
        defer { fixture.tearDown() }
        fixture.sessionWritesOnceTheReaderStops("TITLE-PAYLOAD\u{07}AFTER\r\n")
        await fixture.attach()

        fixture.sessionWrites("BEFORE\r\n\u{1b}]0;HALF-OF-A-")
        try await waitFor(
            "the session's half-written title to reach the panel",
            observed: {
                await MainActor.run {
                    "row0=\(fixture.rowText(0)) between sequences=\(fixture.view.isAtSequenceBoundary)"
                }
            }
        ) {
            await MainActor.run { fixture.rowText(0) == "BEFORE" && !fixture.view.isAtSequenceBoundary }
        }

        fixture.coordinator.cleanup()
        try await waitForDetach(fixture)

        let detach = try #require(fixture.stub.detaches.first)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        let painted = replay.screenText()
        #expect(painted.contains("AFTER"), """
            the panel closed part-way through the session's title, so the rest stayed on the pty \
            for the daemon to print as text: \(painted)
            """)
        #expect(!painted.contains("PAYLOAD"), "the title's rest painted as text: \(painted)")
    }

    /// The child can finish its sequence and ask something in the same write,
    /// and the reader reads that question while it waits. Its reply has to
    /// reach the child, which would otherwise wait for an answer that never
    /// comes, so the panel's write side stays open until the reader closes.
    @MainActor
    @Test("a query the session sends as it finishes its sequence is answered")
    func aQueryReadDuringTheWaitIsAnswered() async throws {
        let fixture = try Fixture(clock: ImmediateClock<Duration>())
        defer { fixture.tearDown() }
        // The reply is read below. The stub's probe would take its first byte.
        fixture.stub.descriptorProbe = nil
        fixture.sessionWritesOnceTheReaderStops("TITLE\u{07}\u{1b}[6n")
        await fixture.attach()

        fixture.sessionWrites("BEFORE\r\n\u{1b}]0;HALF-OF-A-")
        try await waitFor(
            "the session's half-written title to reach the panel",
            observed: { await MainActor.run { "row0=\(fixture.rowText(0))" } }
        ) {
            await MainActor.run { fixture.rowText(0) == "BEFORE" && !fixture.view.isAtSequenceBoundary }
        }

        fixture.coordinator.cleanup()
        try await waitForDetach(fixture)

        // The cursor is at the start of the second row.
        let answered = fixture.sessionReads()
        #expect(answered.contains("\u{1b}[2;1R"), """
            the session asked where the cursor was as the panel closed, and no answer reached it: \
            \(answered.debugDescription)
            """)
    }

    /// A teardown while `attach.ready` is in flight still hands the attach
    /// back with its screen once the ack is answered, so it waits for an open
    /// sequence like any other handback.
    @MainActor
    @Test("a panel torn down while its ack is in flight finishes the session's sequence first")
    func aTeardownDuringTheAckWaitsForTheSequence() async throws {
        let fixture = try Fixture(clock: ImmediateClock<Duration>())
        defer { fixture.tearDown() }
        let coordinator = fixture.coordinator
        fixture.sessionWritesOnceTheReaderStops("TITLE-PAYLOAD\u{07}AFTER\r\n")
        fixture.stub.beforeReadyReturns = {
            await MainActor.run { fixture.sessionWrites("BEFORE\r\n\u{1b}]0;HALF-OF-A-") }
            _ = try? await waitFor("the session's half-written title to reach the panel") {
                await MainActor.run { fixture.rowText(0) == "BEFORE" && !fixture.view.isAtSequenceBoundary }
            }
            await MainActor.run { coordinator.cleanup() }
        }

        await fixture.attach()
        try await waitForDetach(fixture)

        let detach = try #require(fixture.stub.detaches.first)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        let painted = replay.screenText()
        #expect(painted.contains("AFTER"), """
            a panel torn down during its ack closed part-way through the session's title, so the \
            rest stayed on the pty for the daemon to print as text: \(painted)
            """)
        #expect(!painted.contains("PAYLOAD"), "the title's rest painted as text: \(painted)")
    }

    /// No handback follows a refused ack, so the reader does not read on for
    /// one: the holder is cleared before the stop, and bytes the reader took
    /// would reach no view and be lost to the daemon, whose they are. Each
    /// reading of the clock is 100 ms later than the last, so a reader that
    /// did wait would give up within three looks and say so.
    @MainActor
    @Test("a panel whose ack was refused closes without waiting for an open sequence")
    func aRefusedAckDoesNotWait() async throws {
        let fixture = try Fixture(readyFails: true, clock: SteppingClock(step: .milliseconds(100)))
        defer { fixture.tearDown() }
        let stopped = fixture.sessionWritesOnceTheReaderStops("TITLE-PAYLOAD\u{07}AFTER\r\n")
        fixture.stub.beforeReadyReturns = {
            await MainActor.run { fixture.sessionWrites("BEFORE\r\n\u{1b}]0;HALF-OF-A-") }
            _ = try? await waitFor("the session's half-written title to reach the panel") {
                await MainActor.run { fixture.rowText(0) == "BEFORE" && !fixture.view.isAtSequenceBoundary }
            }
        }

        await fixture.attach()
        try await waitForDetach(fixture)

        let reader = try #require(stopped.reader, "the panel's reader never reached its close")
        #expect(!reader.closedMidSequence, """
            the reader waited for a sequence with no handback to follow, reading bytes that reached \
            no view
            """)
        let rows = (0..<6).map { fixture.rowText($0) }
        let fedTheRest = rows.contains { $0.contains("AFTER") }
        #expect(!fedTheRest, """
            the reader read on after a refused ack and fed the view: \(rows)
            """)
    }

    @MainActor
    @Test("the handback carries the modes the viewer's terminal was in")
    func theHandbackCarriesTheModes() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        await fixture.attach()

        // A state no default terminal is in, and deliberately including two
        // modes whose default is ON: an unanswered DECRQM reads as "reset", so
        // wraparound and cursor-visible are where a probe that returns nothing
        // corrupts the screen rather than merely losing an option.
        //
        // The scroll region is kept well inside the grid — the view's row count
        // comes from its frame and its font metrics, and DECSTBM whose bottom
        // exceeds the grid is ignored outright, which would make this fixture
        // assert nothing while looking correct.
        //
        // **Written repeatedly until it sticks**, which is a property of the
        // view rather than a timing fudge: SwiftTerm defers a frame-driven
        // resize to a later turn, and `Buffer.resize` rebuilds the scroll
        // region from the new geometry — `scrollTop = 0`, `scrollBottom =
        // rows - 1` — so a resize landing after the session's DECSTBM wipes
        // exactly the state the settle condition below checks for. The loop is
        // bounded and the assertion below is on the state that was actually
        // observed.
        var settled = false
        for _ in 0..<40 where !settled {
            fixture.sessionWrites(
                "\u{1b}[?7l\u{1b}[?25l\u{1b}[?1004h\u{1b}[?1006h\u{1b}[4h\u{1b}[3;10rMODES-SET")
            try? await Task.sleep(for: .milliseconds(50))
            settled = fixture.view.withTerminal { $0.buffer.scrollTop } == 2
                && fixture.rowText(0).contains("MODES-SET")
        }
        #expect(settled, """
            the session's mode changes never reached the panel's terminal, so the handback below \
            would assert nothing: row0=\(fixture.rowText(0)) \
            scrollTop=\(fixture.view.withTerminal { $0.buffer.scrollTop })
            """)

        fixture.coordinator.cleanup()
        try await waitForDetach(fixture)

        let detach = try #require(fixture.stub.detaches.first)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        let state = replay.capturedState()
        #expect(state.wraparound == false, "autowrap off did not survive the handback")
        #expect(state.cursorVisible == false, "a hidden cursor did not survive the handback")
        #expect(state.focusReporting == true, "focus reporting did not survive the handback")
        #expect(state.sgrMouseEncoding == true, "SGR mouse encoding did not survive the handback")
        #expect(state.insertMode == true, "insert mode did not survive the handback")
        #expect(state.scrollTop == 2 && state.scrollBottom == 9,
                "the scroll region did not survive the handback: \(state.scrollTop)-\(state.scrollBottom)")
    }

    /// The mode probe is a batch, so every answer arrives concatenated with
    /// every other one. Anchoring on the CSI introducer is what keeps mode 7
    /// from being read out of mode 1007's answer — asserted directly, because
    /// the whole-panel test above would still pass if two modes happened to
    /// agree.
    @Test("a batched mode reply is read per mode, not by substring")
    func recordedRepliesAreAnchoredOnTheIntroducer() {
        let replies = RecordedModeReplies(
            bytes: [UInt8]("\u{1b}[?1007;1$y\u{1b}[?7;2$y\u{1b}[?25;1$y\u{1b}[4;1$y".utf8))
        #expect(replies.requestMode(7, decPrivate: true) == 2)
        #expect(replies.requestMode(1007, decPrivate: true) == 1)
        #expect(replies.requestMode(25, decPrivate: true) == 1)
        #expect(replies.requestMode(4, decPrivate: false) == 1)
        #expect(replies.requestMode(69, decPrivate: true) == nil)
    }

    // MARK: - The viewer state a detach must release

    /// A paste lease outliving its panel is not a leak of memory but of
    /// *meaning*: the daemon waits for a paste that can never close, and every
    /// injection it holds waits with it.
    @MainActor
    @Test("a detach releases the paste lease and every injection held behind it")
    func aDetachReleasesThePasteLease() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        await fixture.attach()

        // Opened through the production classifier — the marker goes in as its
        // own chunk, exactly as SwiftTerm delivers it — rather than by calling
        // `beginUserPaste()`, which would bypass the detection entirely.
        fixture.engine.send(source: fixture.view, data: EscapeSequences.bracketedPasteStart[...])
        #expect(fixture.coordinator.outgoingQueueForTesting.isPasteOpenForTesting,
                "the fixture never opened a paste, so the release below would prove nothing")

        // Routed the way the daemon routes one: through this panel's claim on
        // the session, which is itself part of what a detach releases.
        let injections = fixture.state.terminalInjections
        let terminalID = fixture.terminalID
        let held = Task.detached {
            await injections.deliver(terminalID: terminalID, bytes: Data("prompt\r".utf8))
        }
        try await waitFor(
            "the injection to be parked behind the open paste",
            observed: {
                await MainActor.run {
                    "\(fixture.coordinator.outgoingQueueForTesting.pendingInjectionCountForTesting)"
                }
            }
        ) {
            await MainActor.run {
                fixture.coordinator.outgoingQueueForTesting.pendingInjectionCountForTesting == 1
            }
        }

        fixture.coordinator.cleanup()

        #expect(await held.value == false, """
            an injection released by the detach must report unwritten — nothing was written for it, \
            and an ack here would lose the prompt invisibly
            """)
        #expect(fixture.coordinator.outgoingQueueForTesting.isPasteOpenForTesting == false,
                "the paste lease outlived the panel that could have closed it")
        #expect(fixture.coordinator.outgoingQueueForTesting.pendingInjectionCountForTesting == 0)
    }

    /// The placement, discriminated: the release is tied to **losing the pty**,
    /// not to the view being torn down. A refused `attach.ready` ends this
    /// panel's ownership with the panel still very much alive and `cleanup()`
    /// never called — so a lease released only in teardown would still be open
    /// here, on a panel that can no longer write a byte.
    @MainActor
    @Test("a panel that loses the pty releases the paste lease without a teardown")
    func losingThePtyReleasesThePasteLease() async throws {
        let fixture = try Fixture(readyFails: true)
        defer { fixture.tearDown() }

        fixture.engine.send(source: fixture.view, data: EscapeSequences.bracketedPasteStart[...])
        #expect(fixture.coordinator.outgoingQueueForTesting.isPasteOpenForTesting,
                "the fixture never opened a paste, so the release below would prove nothing")

        await fixture.attach()

        // At least one: the refusal also queues a release that re-sends the
        // ack, and that one may already have gone out.
        #expect(fixture.stub.readyCalls >= 1, "the attach must have been refused for this to mean anything")
        #expect(fixture.coordinator.outgoingQueueForTesting.isPasteOpenForTesting == false, """
            the paste lease outlived this panel's ownership of the pty: it is released only on \
            teardown, so a refused attach leaves the daemon waiting on a paste nobody can close
            """)
    }

    // MARK: - An abandoned attach still releases the daemon's claim

    // Every exit after the daemon vended a descriptor can leave a viewer claim
    // standing under that attach's generation, and while the app lives
    // nothing but the panel's own detach clears one. A claim that leaks
    // refuses every later attach to the session: the placard on every reopen,
    // until the daemon restarts. Each row below drives one exit and asserts
    // the detach that clears it — sent only once the panel is off the
    // descriptor, because the daemon resumes its drain on receipt.

    /// Holds the successor panel's attach so the test can await it.
    @MainActor
    private final class SuccessorBox {
        var attach: Task<Void, Never>?
    }

    /// Holds the panel's holder reader at its close, on the reader's own
    /// thread, and records the close in the shared event log when it lets go.
    ///
    /// In production the close lands within one poll interval of the stop, so
    /// a handback that never waited for it still usually detaches *after* it —
    /// the fast pass's scheduling delays alone outlast 200 ms — and a probe of
    /// the descriptor at detach time passes with or without the wait. Holding
    /// the close removes that luck: while it is held, a detach can only arrive
    /// by not waiting, and it then lands in the log ahead of "pty closed".
    ///
    /// Blocks a dedicated reader `Thread`, never a cooperative-pool one, and
    /// the wait is bounded by `TestGate.deadline`.
    private final class ReaderCloseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var heldReader: HolderStreamReader?
        private let gate = DispatchSemaphore(value: 0)
        private let log: EventLog

        init(log: EventLog) { self.log = log }

        /// The reader parked at its close, once it has reached it.
        var reader: HolderStreamReader? { lock.withLock { heldReader } }

        /// The reader's `beforeClose` hook.
        func hold(_ reader: HolderStreamReader) {
            lock.withLock { heldReader = reader }
            gate.waitForGate("the panel's holder reader, held just before its close")
            log.append("pty closed")
        }

        func release() { gate.signal() }
    }

    /// The daemon has confirmed — its claim is recorded — and the panel is
    /// torn down before it hears so: the ack's answer resumes a panel that
    /// never set the state `cleanup()`'s detach reads. The attach is live by
    /// then, so it is handed back the way a live one is, with the screen the
    /// panel was showing: a release with an empty preamble would leave the
    /// daemon resuming from the screen it vended, dropping everything the
    /// panel painted since.
    ///
    /// By the time the ack's answer resumes the panel, `cleanup()` has already
    /// stopped the reader and dropped the coordinator's reference to it, so
    /// the handback has to be handed the reader to wait on — asked of the
    /// coordinator, it would find none and detach with the pty still open.
    /// The reader's close is held (see `ReaderCloseGate`) and let go only once
    /// the handback is parked on it, or once a detach has arrived without
    /// waiting; the log then says which happened.
    @MainActor
    @Test("a panel torn down while its ack is in flight hands back the attach with its screen")
    func teardownDuringTheAckReleasesTheClaim() async throws {
        let fixture = try Fixture(preamble: "SHOWN-BEFORE-THE-ACK\r\n")
        defer { fixture.tearDown() }
        let coordinator = fixture.coordinator
        let stub = fixture.stub
        let closeGate = ReaderCloseGate(log: stub.log)
        // Released on every exit, so a failing run cannot leave the reader
        // thread parked for the gate's full deadline.
        defer { closeGate.release() }
        coordinator.holderReaderBeforeClose = { reader in closeGate.hold(reader) }
        stub.beforeReadyReturns = {
            await MainActor.run { coordinator.cleanup() }
        }

        await fixture.attach()
        try await waitFor(
            "the handback to park on the reader's close, or to detach without it",
            observed: {
                "close awaited: \(closeGate.reader?.hasCloseWaiters ?? false), detaches: \(stub.detaches.count)"
            }
        ) {
            closeGate.reader?.hasCloseWaiters == true || !stub.detaches.isEmpty
        }
        closeGate.release()
        try await waitForDetach(fixture)
        // Every handback and release registered for this terminal has sent
        // its RPCs once this returns, so the counts below are final.
        await fixture.state.holderHandbackLedger.awaitSettled(terminalID: fixture.terminalID)

        #expect(stub.log.events == ["attach", "ready", "pty closed", "detach"], """
            the handback must reach the daemon only after the panel's reader has closed the pty: \
            the daemon resumes its drain on receipt, so a detach ahead of the close puts two \
            readers on one pty: \(stub.log.events)
            """)
        #expect(stub.readyCalls == 1, "a confirmed attach must not be acked twice")
        let detach = try #require(stub.detaches.first)
        #expect(detach.generation == Self.generation, """
            the release named a different attach, so the daemon's claim under \
            \(Self.generation) still stands and every later attach is refused
            """)
        #expect(detach.descriptorState == .closed, """
            the release was sent while this process still held the pty: the daemon resumes its \
            drain on receipt, so two readers were on one pty
            """)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        #expect(replay.screenText().contains("SHOWN-BEFORE-THE-ACK"), """
            a confirmed attach was handed back without the screen its panel was showing: \
            \(detach.preamble.count) preamble bytes, replaying to \(replay.screenText())
            """)
        #expect(stub.detaches.count == 1, """
            a confirmed attach was handed back \(stub.detaches.count) times
            """)
    }

    @MainActor
    @Test("a panel torn down before it acks acknowledges and then detaches, off the descriptor")
    func teardownBeforeTheAckAcknowledgesThenDetaches() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        // Torn down while the vend is on its way: the panel receives a
        // descriptor it will never read. The daemon holds the attach as
        // pending, and its ready timeout turns that into a claim on its own.
        let coordinator = fixture.coordinator
        fixture.stub.beforeAttachReturns = {
            await MainActor.run { coordinator.cleanup() }
        }

        await fixture.attach()
        try await waitForDetach(fixture)

        #expect(fixture.stub.log.events == ["attach", "ready", "detach"], """
            a pending attach is released by acking it and then detaching it — a detach alone is \
            refused while the attach is pending: \(fixture.stub.log.events)
            """)
        #expect(fixture.stub.readyGenerations == [Self.generation])
        let detach = try #require(fixture.stub.detaches.first)
        #expect(detach.generation == Self.generation)
        #expect(detach.preamble.isEmpty, "a panel that never painted has no screen to hand back")
        #expect(detach.descriptorState == .closed, """
            the panel released the attach while still holding the vended descriptor
            """)
    }

    /// A failed ack proves nothing about the daemon's state. It may never have
    /// arrived — every RPC opens a fresh socket, and a refused connect fails
    /// with the attach still pending, where a detach alone clears nothing and
    /// the daemon's ready timeout later records a claim. Or it arrived after
    /// that timeout and was refused as superseded, with the timeout's claim
    /// standing under this generation. Re-sending the ack and then detaching
    /// releases the claim on both branches: a pending attach is confirmed by
    /// the second ack, a timed-out one refuses it with the claim intact, and
    /// the detach hands back whichever claim resulted.
    @MainActor
    @Test("a panel whose attach.ready failed acknowledges again and then detaches")
    func aRefusedAckStillReleasesTheClaim() async throws {
        let fixture = try Fixture(readyFails: true)
        defer { fixture.tearDown() }

        await fixture.attach()
        try await waitForDetach(fixture)

        #expect(fixture.stub.log.events == ["attach", "ready", "ready", "detach"], """
            a failed ack must be re-sent before the detach — an ack that never reached the daemon \
            leaves the attach pending, and a detach alone does not clear a pending attach: \
            \(fixture.stub.log.events)
            """)
        #expect(fixture.stub.readyGenerations == [Self.generation, Self.generation])
        let detach = try #require(fixture.stub.detaches.first)
        #expect(detach.generation == Self.generation)
        #expect(detach.descriptorState == .closed, """
            the release was sent while the panel's reader was still on the pty
            """)
    }

    @MainActor
    @Test("a successor panel waits for an abandoned attach's release before it asks")
    func aSuccessorWaitsForTheRelease() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        // A second panel for the same terminal, on the same AppState and so
        // the same ledger — the one SwiftUI builds in the update that tore the
        // first down. Its attach is refused outright: only *when* it asks is
        // under test.
        let successor = TerminalPanelRepresentable.Coordinator()
        successor.appState = fixture.state
        successor.panelID = fixture.terminalID
        let successorStub = StubHolderAttach(
            attachment: HolderAttachment(ptyFD: -1, generation: 99, snapshotPreamble: Data()),
            attachFails: true, log: fixture.stub.log, label: "successor ")
        successor.holderAttachClient = successorStub
        // Refused once and done: a retry's backoff would only delay the end.
        successor.holderAttachRetryDelays = []
        defer { successor.cleanup() }

        // The predecessor is torn down mid-vend, and the successor starts
        // right then — before the predecessor has its descriptor, let alone a
        // release registered.
        let box = SuccessorBox()
        fixture.stub.beforeAttachReturns = {
            await MainActor.run {
                fixture.coordinator.cleanup()
                box.attach = Task { @MainActor in
                    await successor.startHolderClient(engine: fixture.engine)
                }
            }
        }

        await fixture.attach()
        let successorAttach = try #require(box.attach)
        await successorAttach.value

        #expect(fixture.stub.log.events == ["attach", "ready", "detach", "successor attach"], """
            the successor asked the daemon before its predecessor's attach was released, and the \
            daemon refuses an attach while that one is pending or claimed: \
            \(fixture.stub.log.events)
            """)
    }

    /// The release is for abandoned attaches only. A live panel owns the pty
    /// until it is torn down, and a detach before then would put the daemon's
    /// drain on a descriptor this panel is still reading.
    ///
    /// Asserted structurally rather than over a window: every release a panel
    /// can send is registered with the handback ledger before the attach
    /// returns, so a live attach that leaves the ledger empty has nothing
    /// queued that could detach it.
    @MainActor
    @Test("a live attach sends no detach until its panel is torn down")
    func aLiveAttachSendsNoDetachUntilCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }
        let ledger = fixture.state.holderHandbackLedger
        await fixture.attach()

        #expect(fixture.stub.readyCalls == 1)
        #expect(!ledger.isInFlight(terminalID: fixture.terminalID), """
            a live attach left work registered for its terminal — a release queued against a \
            panel that is still reading the pty
            """)
        #expect(fixture.stub.detaches.isEmpty, """
            a live panel detached its own attach while still reading the pty
            """)

        fixture.coordinator.cleanup()
        try await waitForDetach(fixture)
        // Every handback and release registered for this terminal has sent
        // its RPCs once this returns, so the count below is final.
        await ledger.awaitSettled(terminalID: fixture.terminalID)
        #expect(fixture.stub.detaches.count == 1, """
            a torn-down live panel handed its session back more than once: \
            \(fixture.stub.detaches.count) detaches
            """)
    }

    // MARK: - A session whose output ends

    // While a panel reads the pty, the daemon's own reader is suspended, and a
    // suspended reader never reaches the end of the output. The end edge, where
    // the daemon confirms the job has exited and parks the row, is therefore
    // the panel's to pass on: it hands the session back, the daemon's resumed
    // reader drains the rest and reaches the end itself. A panel that kept the
    // session would leave the tab frozen and every send to it failing until
    // the tab closed.
    //
    // Only a row the daemon parks is handed back: one with a session to
    // resume. A row with none is deleted once it is handed back and its
    // holder is gone, so a shell tab keeps its last screen until it closes.

    @MainActor
    @Test("a session whose output ends is handed back without a teardown")
    func aSessionWhoseOutputEndsIsHandedBack() async throws {
        let fixture = try Fixture(tab: .claudeWithSession)
        defer { fixture.tearDown() }
        await fixture.attach()
        #expect(fixture.stub.readyCalls == 1, "the attach must have gone live for its end to mean anything")

        fixture.sessionWrites("LAST-SCREEN\r\n")
        fixture.sessionEnds()
        try await waitForDetach(fixture)
        // Every handback registered for this terminal has sent its RPCs once
        // this returns, so the count below is final.
        await fixture.state.holderHandbackLedger.awaitSettled(terminalID: fixture.terminalID)

        #expect(fixture.stub.detaches.count == 1, """
            a session whose output ended was handed back \(fixture.stub.detaches.count) times
            """)
        let detach = try #require(fixture.stub.detaches.first)
        #expect(detach.generation == Self.generation, """
            the handback named a different attach, so the daemon's claim under \
            \(Self.generation) still stands and its reader stays suspended
            """)
        #expect(detach.terminalID == fixture.terminalID)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        #expect(replay.screenText().contains("LAST-SCREEN"), """
            the handback dropped the session's last output, which is the screen its parked tab \
            shows: \(replay.screenText())
            """)
    }

    /// Before `attach.ready` is answered the panel has no attach it could hand
    /// back, so an end of output in that window is held for the answer, and a
    /// confirmed ack hands the session back at once rather than going live on
    /// output that has already ended. The ack is held until the panel has
    /// heard the end, so the end lands inside the window on every run.
    @MainActor
    @Test("output that ends while the ack is in flight is handed back once the ack lands")
    func outputThatEndsDuringTheAckIsHandedBackAfterIt() async throws {
        let fixture = try Fixture(preamble: "SHOWN-BEFORE-THE-END\r\n", tab: .claudeWithSession)
        defer { fixture.tearDown() }
        let coordinator = fixture.coordinator
        fixture.stub.beforeReadyReturns = {
            await MainActor.run { fixture.sessionEnds() }
            _ = try? await waitFor(
                "the panel to hear that the output ended while its ack was in flight",
                observed: {
                    await MainActor.run {
                        "ended during the ack: \(coordinator.holderOutputEndedDuringAckForTesting)"
                    }
                }
            ) {
                await MainActor.run { coordinator.holderOutputEndedDuringAckForTesting }
            }
        }

        await fixture.attach()
        try await waitForDetach(fixture)
        await fixture.state.holderHandbackLedger.awaitSettled(terminalID: fixture.terminalID)

        #expect(fixture.stub.log.events == ["attach", "ready", "detach"], """
            output that ended during the ack must be handed back once, after the ack lands: \
            \(fixture.stub.log.events)
            """)
        let detach = try #require(fixture.stub.detaches.first)
        #expect(detach.generation == Self.generation, """
            the handback named a different attach, so the daemon's claim under \
            \(Self.generation) still stands and its reader stays suspended
            """)
        let replay = HeadlessReplay()
        replay.feed(detach.preamble)
        #expect(replay.screenText().contains("SHOWN-BEFORE-THE-END"), """
            the handback after the ack dropped the screen the panel was showing: \
            \(replay.screenText())
            """)
        #expect(!coordinator.holderOutputEndedDuringAckForTesting,
                "the held end outlived the ack that answered it")
    }

    /// The other branch: a shell tab has no session to resume, so the daemon
    /// would delete its row once it was handed back and its holder gone,
    /// taking away a tab the person is looking at. Its panel keeps the session
    /// and its last screen when the output ends, and hands it back only when
    /// the tab closes.
    ///
    /// The panel's own count of the ends it has decided on is what makes the
    /// "no detach" below a verdict rather than a sample taken too early: once
    /// it reads 1, a handback would already be registered with the ledger,
    /// which `detachHolderSession` does in the same main-actor turn, or would
    /// have sent its detach.
    @MainActor
    @Test("a shell tab whose output ends keeps its screen until it closes")
    func aShellTabWhoseOutputEndsKeepsItsScreen() async throws {
        let fixture = try Fixture(tab: .shell)
        defer { fixture.tearDown() }
        let coordinator = fixture.coordinator
        let ledger = fixture.state.holderHandbackLedger
        await fixture.attach()
        #expect(fixture.stub.readyCalls == 1, "the attach must have gone live for its end to mean anything")

        fixture.sessionWrites("LAST-SCREEN\r\n")
        fixture.sessionEnds()
        try await waitFor(
            "the panel to decide on the end of its output",
            observed: {
                await MainActor.run { "\(coordinator.holderOutputEndsHeardForTesting) ends decided" }
            }
        ) {
            await MainActor.run { coordinator.holderOutputEndsHeardForTesting == 1 }
        }

        #expect(fixture.stub.detaches.isEmpty && !ledger.isInFlight(terminalID: fixture.terminalID), """
            a shell tab handed its session back when its output ended, so the daemon would delete \
            its row under the person: \(fixture.stub.detaches.count) detaches
            """)

        coordinator.cleanup()
        try await waitForDetach(fixture)
        await ledger.awaitSettled(terminalID: fixture.terminalID)
        #expect(fixture.stub.detaches.count == 1, """
            closing the tab must hand back the session it kept: \(fixture.stub.detaches.count) detaches
            """)
    }
}
