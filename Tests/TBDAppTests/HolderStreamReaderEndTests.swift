import Darwin
import Foundation
import Testing

@testable import TBDApp
import TestSupport

/// A holder reader reports output that ended by itself, and only that.
///
/// While a viewer reads a session's pty, the daemon's own reader is
/// suspended, so the end of the output — the edge at which the daemon parks a
/// session whose job has exited — is seen only by this reader. Its owner hands
/// the session back on the report: a report that never comes leaves the tab
/// frozen on a dead session, and one that comes after a stop asks an owner
/// already letting go to hand back a second time.
///
/// Driven mostly over a `pipe` standing in for the vended pty: the reader owns
/// the read end and closes it, and the test plays the session on the write
/// end, whose close is the session's end. One test drives a real pty pair
/// instead, because a pty master announces the end in its own way.
@Suite("A holder reader reports output that ended by itself", .fastPassBounded)
struct HolderStreamReaderEndTests {

    @Test("a reader whose output ends reports it once, with everything it read already fed")
    func aReaderWhoseOutputEndsReportsIt() async throws {
        let session = try Session()
        defer { session.tearDown() }
        let fed = Fed()
        let reports = Reports()
        let reader = HolderStreamReader(
            label: "end-reports", fd: session.readEnd,
            onEndedByItself: { reports.record($0, fedSoFar: fed.text) },
            onChunk: { fed.append($0) })
        reader.start()
        session.write("LAST-WORDS")
        session.hangUp()

        try await waitFor(
            "the reader to report that its output ended",
            observed: { "\(reports.count) reports; fed \(fed.text.debugDescription)" }
        ) {
            reports.count > 0
        }
        await reader.awaitClosed()

        #expect(reports.count == 1, "the reader reported the end of its output \(reports.count) times")
        #expect(reports.first === reader, "the report named a reader other than the one whose output ended")
        #expect(reports.fedAtFirst == "LAST-WORDS", """
            the report came before the reader had fed what it read on the way out, so a handback \
            started from it could miss the session's last screen: \
            \(reports.fedAtFirst.debugDescription)
            """)
    }

    /// The end of a real pty's output, not a pipe's. The reader is handed the
    /// master, as a panel is handed a dup of one, and the session end closing
    /// is the job's last slave going away. The kernel says so on the master
    /// in its own way: measured on macOS, `poll` reports `POLLIN | POLLHUP`
    /// and `read` returns 0, and a kernel that answers `EIO` instead sends the
    /// reader down its other branch for the same end. Either way the reader
    /// reports once, and this asserts the report rather than the spelling.
    @Test("a reader on a pty whose session end closes reports it once")
    func aPTYWhoseSessionEndClosesReportsIt() async throws {
        let pty = try RawPTYPair()
        // The reader owns the master from `start()` and closes it itself, so
        // only the session end is ever closed here: closing the master as
        // well would close a number the kernel may already have reissued.
        defer { pty.closeSessionEnd() }
        let fed = Fed()
        let reports = Reports()
        let reader = HolderStreamReader(
            label: "end-pty", fd: pty.ptyFD,
            onEndedByItself: { reports.record($0, fedSoFar: fed.text) },
            onChunk: { fed.append($0) })
        reader.start()

        // Seen reading first, so the end below is what the reader leaves on,
        // not a descriptor it could never read.
        let bytes = [UInt8]("READING".utf8)
        let written = bytes.withUnsafeBytes { Darwin.write(pty.sessionEnd, $0.baseAddress, $0.count) }
        try #require(written == bytes.count, "the session end took \(written) of \(bytes.count) bytes")
        try await waitFor(
            "the reader to feed what the session wrote through the pty",
            observed: { "fed \(fed.text.debugDescription)" }
        ) {
            fed.text == "READING"
        }

        pty.closeSessionEnd()

        let ended = try await waitFor(
            "the reader to report that the pty's output ended",
            observed: { "\(reports.count) reports; fed \(fed.text.debugDescription)" }
        ) {
            reports.count > 0
        }
        // Released either way, so a reader that kept polling cannot hold the
        // test past its failure.
        if !ended { reader.stop() }
        await reader.awaitClosed()

        #expect(reports.count == 1, "the reader reported the end of the pty's output \(reports.count) times")
        #expect(reports.first === reader, "the report named a reader other than the one whose output ended")
    }

    /// A stop is its owner letting go on purpose, through a path that hands
    /// back or releases the attach itself. The report is made before the
    /// close is announced, so once `awaitClosed()` returns there is nothing
    /// left that could still report.
    @Test("a reader its owner stopped does not report")
    func aStoppedReaderDoesNotReport() async throws {
        let session = try Session()
        defer { session.tearDown() }
        let reports = Reports()
        let reader = HolderStreamReader(
            label: "end-stopped", fd: session.readEnd,
            onEndedByItself: { reports.record($0, fedSoFar: "") },
            onChunk: { _ in })
        reader.start()

        reader.stop()
        await reader.awaitClosed()

        #expect(reports.count == 0, "a reader its owner stopped reported that its output ended")
    }

    /// The stop and the end of the output can land together, as when a tab
    /// closes just as its session exits. The reader is first seen reading, so
    /// it is almost always parked in `poll` when both land: it wakes on the
    /// hang-up and leaves on the end of the output without looking at the
    /// stop flag, and only its second look at the stop keeps it from
    /// reporting. A run where it happens to see the stop first passes for that
    /// reason instead, never fails.
    @Test("a reader stopped as its output ends does not report")
    func aStopRaisedAsTheOutputEndsDoesNotReport() async throws {
        let session = try Session()
        defer { session.tearDown() }
        let fed = Fed()
        let reports = Reports()
        let reader = HolderStreamReader(
            label: "end-stopped-at-end", fd: session.readEnd,
            onEndedByItself: { reports.record($0, fedSoFar: fed.text) },
            onChunk: { fed.append($0) })
        reader.start()
        session.write("READING")
        try await waitFor(
            "the reader to feed what the session wrote",
            observed: { "fed \(fed.text.debugDescription)" }
        ) {
            fed.text == "READING"
        }

        reader.stop()
        session.hangUp()
        await reader.awaitClosed()

        #expect(reports.count == 0, "a reader stopped as its output ended reported the end anyway")
    }

    /// A descriptor `poll` refuses is not the end of the output. It says
    /// nothing about the session's job, which may be running still, so the
    /// reader leaves its loop and logs, and reports nothing.
    ///
    /// `POLLNVAL` comes from a number that is not open, not from closing the
    /// reader's descriptor under it. Every test target shares this process,
    /// and a number closed there is free at once for a sibling suite's next
    /// descriptor, which the reader would then poll, read from and close.
    /// `Int32.max` is past any descriptor the kernel hands out, so nobody can
    /// own it, and the reader's own close of it fails harmlessly.
    @Test("a reader whose descriptor is not open leaves without reporting")
    func aDescriptorThatIsNotOpenDoesNotReport() async throws {
        let reports = Reports()
        let reader = HolderStreamReader(
            label: "end-not-open", fd: Int32.max,
            onEndedByItself: { reports.record($0, fedSoFar: "") },
            onChunk: { _ in })
        reader.start()

        // No stop: the loop has to leave by itself, on the refusal.
        let closed = Closed()
        let watcher = Task {
            await reader.awaitClosed()
            closed.raise()
        }
        let left = try await waitFor(
            "the reader to leave its loop on a descriptor that is not open",
            observed: { "closed: \(closed.isRaised), reports: \(reports.count)" }
        ) {
            closed.isRaised
        }
        // Released either way, so a reader that kept polling cannot hold the
        // test past its failure.
        if !left { reader.stop() }
        await watcher.value

        #expect(reports.count == 0, """
            a reader whose descriptor could not be polled reported that the session's output \
            ended, so its panel would hand back a session whose job may still be running
            """)
    }

    // MARK: - Support

    /// Raised once `awaitClosed()` has returned.
    private final class Closed: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false

        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    /// A pipe standing in for the vended pty. The reader owns `readEnd` and
    /// closes it; the test plays the session on the write end.
    private final class Session: @unchecked Sendable {
        let readEnd: Int32
        private let lock = NSLock()
        private var writeEnd: Int32

        init() throws {
            var fds: [Int32] = [-1, -1]
            try #require(pipe(&fds) == 0)
            readEnd = fds[0]
            writeEnd = fds[1]
            // Close-on-exec at creation, so no sibling suite's child inherits
            // either end and holds the session open past its hang-up.
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            // The real vend is a `dup` of a pty the daemon opened `O_NONBLOCK`,
            // and the flag rides the dup; a reader that blocks here would wedge
            // in its drain instead of returning to `poll`.
            _ = fcntl(readEnd, F_SETFL, fcntl(readEnd, F_GETFL, 0) | O_NONBLOCK)
            // A write after the reader closed would otherwise raise SIGPIPE.
            _ = fcntl(writeEnd, F_SETNOSIGPIPE, 1)
        }

        /// Bytes the child writes. A few, into an empty pipe.
        func write(_ text: String) {
            let bytes = [UInt8](text.utf8)
            lock.withLock {
                guard writeEnd >= 0 else { return }
                _ = bytes.withUnsafeBytes { Darwin.write(writeEnd, $0.baseAddress, $0.count) }
            }
        }

        /// The child exits: the reader's next read returns 0.
        func hangUp() {
            lock.withLock {
                guard writeEnd >= 0 else { return }
                Darwin.close(writeEnd)
                writeEnd = -1
            }
        }

        func tearDown() { hangUp() }
    }

    /// What the reader fed, from its thread, read from the test's.
    private final class Fed: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: [UInt8] = []

        func append(_ data: Data) { lock.withLock { bytes.append(contentsOf: data) } }

        var text: String {
            lock.withLock { String(bytes: bytes, encoding: .utf8) ?? "<not UTF-8: \(bytes)>" }
        }
    }

    /// Every report the reader made, with what it had fed by then.
    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var readers: [HolderStreamReader] = []
        private var fed: [String] = []

        func record(_ reader: HolderStreamReader, fedSoFar: String) {
            lock.withLock {
                readers.append(reader)
                fed.append(fedSoFar)
            }
        }

        var count: Int { lock.withLock { readers.count } }
        var first: HolderStreamReader? { lock.withLock { readers.first } }
        var fedAtFirst: String? { lock.withLock { fed.first } }
    }
}
