import Darwin
import Foundation
// Scoped: a headless viewer to replay a preamble into.
import class TBDGhosttyCore.GhosttyTerminal
import struct TBDGhosttyCore.GhosttyTerminalCallbacks
import Testing
@testable import TBDDaemonLib
@testable import TBDShared

/// The size a holder session's attach snapshot is written at.
///
/// A snapshot replays the history one row per line and ends with an absolute
/// cursor position, so it rebuilds the screen only in a receiver of the
/// emulator's own size. The emulator sits at its previous viewer's size. When
/// the next viewer is taller, the history fills it to the bottom while the
/// cursor lands at the old height, rows above its line, and what the user
/// types next overwrites older output. So an attach names its viewer's grid,
/// and the daemon reshapes the session to it, emulator and tty both, before it
/// writes the snapshot.
///
/// Each test runs once per emulator the daemon can build.
///
/// **Tier 3.** A real `TBDHolder`, a real pty, and a real job.
@Suite(.serialized)
struct HolderAttachViewerGridTests {

    /// Prints one hundred numbered lines, more than either height holds, then
    /// answers lines and is otherwise silent: a job writing on its own would
    /// fill the terminal queue while the vended descriptor sits unread.
    private static let numberedJob =
        "i=0; while [ $i -lt 100 ]; do echo \"line $i\"; i=$((i+1)); done; "
        + "while IFS= read -r line; do printf 'GOT:%s\\n' \"$line\"; done"
    private static let lastLine = "line 99"

    /// The size every fixture starts at, from `HolderProcessFixture.launch`.
    private static let launched = (columns: 80, rows: 24)
    /// A taller viewer at the same width, so nothing rewraps.
    private static let viewer = (columns: 80, rows: 40)

    @Test(arguments: HolderEmulatorKind.allCases)
    func anAttachNamingItsViewersGridIsSnapshottedAtThatSize(emulator: HolderEmulatorKind) async throws {
        let fixture = try await GridFixture.start(command: Self.numberedJob, emulator: emulator)
        defer { fixture.tearDown() }
        try await fixture.waitForTheLastLine(Self.lastLine)

        let vend = try await fixture.registry.beginAttach(
            terminalID: fixture.terminalID, viewerGrid: Self.viewer)
        defer { close(vend.ptyFD) }

        let grid = await fixture.reader.gridSize
        #expect(grid == Self.viewer, "the emulator was left at \(grid.columns)x\(grid.rows)")
        let onTheTTY = try #require(await fixture.reader.ptyWindowSize)
        #expect(
            onTheTTY == Self.viewer,
            """
            no viewer holds the pty yet, so the daemon is the one to size it — the child is \
            still laying itself out at \(onTheTTY.columns)x\(onTheTTY.rows)
            """)

        let replay = try CursorReplay(columns: Self.viewer.columns, rows: Self.viewer.rows)
        replay.ingestSnapshot(vend.snapshotPreamble)
        let cursor = replay.cursorRow
        let lineAbove = replay.line(cursor - 1)
        #expect(cursor == Self.viewer.rows - 1, "the replayed cursor is on row \(cursor)")
        #expect(
            lineAbove == Self.lastLine,
            "the replayed cursor is on row \(cursor), under \(lineAbove.debugDescription)")
    }

    /// The control that makes the test above discriminate: with no grid named,
    /// the session keeps its size and its snapshot misplaces the cursor in a
    /// taller viewer, which is the defect: the cursor lands at the old height,
    /// under some line other than the last. Where the history lands in the
    /// taller viewer is the libghostty writer's formatter's to decide, so the
    /// control asserts only on the cursor.
    @Test(arguments: HolderEmulatorKind.allCases)
    func anAttachNamingNoGridLeavesTheSessionAtItsSize(emulator: HolderEmulatorKind) async throws {
        let fixture = try await GridFixture.start(command: Self.numberedJob, emulator: emulator)
        defer { fixture.tearDown() }
        try await fixture.waitForTheLastLine(Self.lastLine)

        let vend = try await fixture.registry.beginAttach(terminalID: fixture.terminalID)
        defer { close(vend.ptyFD) }

        let grid = await fixture.reader.gridSize
        #expect(grid == Self.launched, "the emulator moved to \(grid.columns)x\(grid.rows)")
        let onTheTTY = try #require(await fixture.reader.ptyWindowSize)
        #expect(onTheTTY == Self.launched, "the tty moved to \(onTheTTY.columns)x\(onTheTTY.rows)")

        let replay = try CursorReplay(columns: Self.viewer.columns, rows: Self.viewer.rows)
        replay.ingestSnapshot(vend.snapshotPreamble)
        let cursor = replay.cursorRow
        #expect(
            cursor == Self.launched.rows - 1,
            "a snapshot written at \(Self.launched.rows) rows put the cursor on row \(cursor)")
        let lineAbove = replay.line(cursor - 1)
        #expect(
            lineAbove != Self.lastLine,
            "the cursor sits under the last line, so this control shows no defect: \(lineAbove.debugDescription)")
    }
}

// MARK: - Fixture

/// A live holder, the registry that adopted it, and its reader.
///
/// Its own copy, as `HolderResizeRoutingTests`' fixture is: the attach suites'
/// fixtures are `private` to their files.
private struct GridFixture {
    let process: HolderProcessFixture
    let registry: HolderRegistry
    let reader: HolderReader

    var terminalID: UUID { process.sessionID }

    static func start(command: String, emulator: HolderEmulatorKind) async throws -> GridFixture {
        let process = try await HolderProcessFixture.start(
            launch: HolderProcessFixture.launch(command: command))
        // The spawner's handshake connection has to go first: a holder serves
        // one client at a time and the adoption below opens its own.
        await process.client.close()
        let registry = HolderRegistry(
            owner: process.owner,
            environment: HolderProcessFixture.environment(home: process.home),
            listTerminals: { [] })
        let fixture = GridFixture(
            process: process,
            registry: registry,
            reader: try await registry.adopt(
                terminal: TBDShared.Terminal(
                    id: process.sessionID, worktreeID: UUID(), tmuxWindowID: "",
                    tmuxPaneID: "", transport: .holder)))
        // The registry builds every reader with the daemon's one emulator, the
        // kind the test runs against.
        #expect(fixture.reader.emulatorKind == emulator, "the adopted reader runs \(fixture.reader.emulatorKind)")
        return fixture
    }

    /// Waits for the job's last line to reach the daemon's screen, so the
    /// attach snapshots all of it.
    func waitForTheLastLine(_ line: String) async throws {
        let reader = self.reader
        let arrived = await pollUntil("the job's last line on the daemon's screen") {
            await reader.renderScreen().contains(line)
        }
        try #require(arrived)
    }

    /// Releases the registry's readers and kills the holder AND its job, by
    /// pid. Holder death is not child death, so both need naming. The release
    /// is waited for, bounded, because the thing being released is a drain
    /// thread and a pty descriptor.
    func tearDown() {
        let registry = self.registry
        let released = DispatchSemaphore(value: 0)
        Task.detached {
            await registry.releaseAll()
            released.signal()
        }
        if released.wait(timeout: .now() + 10) == .timedOut {
            Issue.record("the registry's readers were still releasing 10s after the test ended")
        }
        process.tearDown()
    }
}

// MARK: - Replaying a preamble

/// A headless libghostty terminal that has never seen the session, standing in
/// for the viewer. It has no callbacks, so it answers nothing: a replay must
/// never write back.
private final class CursorReplay {
    private let terminal: GhosttyTerminal

    init(columns: Int, rows: Int) throws {
        terminal = try GhosttyTerminal(
            cols: columns, rows: rows, scrollbackLines: 500, callbacks: GhosttyTerminalCallbacks())
    }

    /// The preamble, fed muted, as the app's engine ingests a snapshot: after its CAN and full reset.
    func ingestSnapshot(_ data: Data) {
        terminal.isMuted = true
        // The engine's `prepareForPreamble`: CAN ends any sequence in progress, then a full reset.
        terminal.feed([UInt8]([0x18])[...])
        terminal.reset()
        terminal.feed([UInt8](data)[...])
        terminal.isMuted = false
    }

    /// The cursor's row, counted from the top of the viewport.
    var cursorRow: Int {
        terminal.withLocked { $0.cursor.row }
    }

    /// The text of viewport row `row`, trailing blanks trimmed; nil off the
    /// screen.
    func line(_ row: Int) -> String? {
        terminal.withLocked { state in
            (0..<state.rows).contains(row) ? state.lineText(row) : nil
        }
    }
}
