import Darwin
import Foundation
import Testing

@testable import TBDDaemonLib

/// The emulator a holder-backed session's reader gets, and what happens when
/// it cannot be built.
///
/// The daemon builds one emulator, libghostty-vt's. When libghostty cannot
/// make a terminal there is nothing to fall back to, so the reader's
/// initializer throws, and the registry closes the pty it was handed rather
/// than leak it. Design: `docs/specs/2026-11-13-swiftterm-retirement-design.md`
/// ("D – SwiftTerm goes").
@Suite struct HolderEmulatorKindTests {

    // MARK: - The kind builds its emulator

    /// Each kind builds the emulator it names, and that emulator parses. At
    /// ground the libghostty emulator needs no sequence boundary before a
    /// snapshot.
    @Test(arguments: HolderEmulatorKind.allCases)
    func eachKindBuildsItsOwnEmulator(kind: HolderEmulatorKind) throws {
        let emulator = try Self.build(kind)
        #expect(emulator.kind == kind)
        #expect(!emulator.snapshotNeedsSequenceBoundary)
        emulator.feed(Array("hello".utf8)[...])
        #expect(emulator.renderScreen() == "hello")
    }

    /// The reader reports the kind it was built with, without a hop onto its
    /// actor.
    @Test(arguments: HolderEmulatorKind.allCases)
    func theReaderReportsItsEmulatorKind(kind: HolderEmulatorKind) throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[1]) }
        // The reader owns `pair[0]` and its `deinit` closes it, which is safe
        // because the reader is never started.
        let reader = try HolderReader(
            sessionID: UUID(), ptyFD: pair[0], columns: 40, rows: 8,
            emulator: kind, observedChildFromStart: true)
        #expect(reader.emulatorKind == kind)
    }

    // MARK: - A terminal libghostty cannot make

    /// libghostty that cannot make a terminal leaves the session no
    /// emulator, and the reader says so by throwing the factory's error.
    @Test func aReaderWhoseTerminalCannotBeMadeThrows() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            close(pair[0])
            close(pair[1])
        }
        // The initializer throws before the reader owns `pair[0]`, so this
        // test closes both ends.
        let ptyFD = pair[0]
        #expect(throws: FactoryFailure.self) {
            _ = try HolderReader(
                sessionID: UUID(), ptyFD: ptyFD, columns: 40, rows: 8,
                makeTerminal: { _, _, _, _ in throw FactoryFailure() },
                observedChildFromStart: true)
        }
    }

    /// The registry's builder closes the pty it was handed when the reader
    /// cannot be built: nothing else holds it, and a descriptor left open would
    /// keep the session's pty open in the daemon for as long as it runs.
    ///
    /// Read through the other end of a socketpair, which reports end of file
    /// only once every descriptor for its peer is closed. A peer still open
    /// would make the non-blocking read fail with `EAGAIN` instead. That holds
    /// even if the descriptor number is reused before the read.
    @Test func theRegistryClosesThePtyWhenTheReaderCannotBeBuilt() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { close(pair[1]) }
        let flags = fcntl(pair[1], F_GETFL, 0)
        try #require(fcntl(pair[1], F_SETFL, flags | O_NONBLOCK) == 0)

        let ptyFD = pair[0]
        #expect(throws: FactoryFailure.self) {
            _ = try HolderRegistry.makeReader(
                terminalID: UUID(), ptyFD: ptyFD, grid: (columns: 40, rows: 8),
                onEndOfOutput: nil, programStatus: nil, observedChildFromStart: true,
                makeTerminal: { _, _, _, _ in throw FactoryFailure() })
        }

        var byte: UInt8 = 0
        let count = Darwin.read(pair[1], &byte, 1)
        let code = errno
        #expect(
            count == 0,
            "the pty was left open: the read returned \(count), errno \(count < 0 ? code : 0)")
    }

    // MARK: - Support

    private struct FactoryFailure: Error {}

    /// Builds `kind`'s emulator through the production factory.
    private static func build(_ kind: HolderEmulatorKind) throws -> any HolderEmulator {
        try kind.makeEmulator(
            sessionID: UUID(), columns: 40, rows: 8, scrollback: 100,
            observedChildFromStart: true, monotonicNow: { ContinuousClock.now },
            programStatus: nil, reply: { _ in })
    }
}
