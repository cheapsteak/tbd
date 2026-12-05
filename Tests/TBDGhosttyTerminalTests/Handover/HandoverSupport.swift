// The libghostty terminal as the handover suites drive it: fed a state's bytes, written with
// `GhosttySnapshotWriter`, and read back the way both ends of a handover read a snapshot.
import Foundation
@testable import TBDGhosttyCore
import TerminalCorpus

/// The scrollback both stores keep and both handovers carry: `HolderReader.scrollbackLines` and
/// `HolderHandback.handbackScrollbackLines`.
let handoverScrollback = 5_000

extension HandoverState {
    /// A libghostty terminal that has read this state's bytes.
    func ghostty() throws -> GhosttyTerminal {
        let terminal = try freshGhostty()
        terminal.feed(bytes[...])
        return terminal
    }

    /// A libghostty terminal of this state's size that has read nothing.
    func freshGhostty() throws -> GhosttyTerminal {
        try GhosttyTerminal(
            cols: cols, rows: rows, scrollbackLines: handoverScrollback, callbacks: GhosttyTerminalCallbacks())
    }
}

/// `terminal`'s snapshot with at most `handoverScrollback` rows of scrollback: what the daemon's
/// holder emulator writes a viewer that attaches, and what a viewer hands back when it detaches.
func handoverSnapshot(of terminal: GhosttyTerminal) throws -> [UInt8] {
    [UInt8](try GhosttySnapshotWriter.snapshot(of: terminal, maxScrollbackLines: handoverScrollback))
}

extension GhosttyTerminal {
    /// Reads a snapshot the way both ends of a handover read one: a CAN and a full reset, then the
    /// parse, all muted. The daemon's holder emulator reads a handback so, in one hold of the lock
    /// (`GhosttyHolderEmulator.feedPreamble`), and a viewer's engine reads an attach snapshot so,
    /// in two steps (`GhosttyEngine.prepareForPreamble`, then `ingestSnapshot`).
    func readHandover(_ snapshot: [UInt8]) {
        feed(snapshot[...], muted: true, resetFirst: true, underLock: {})
    }
}

/// The first line two line lists disagree on, for a failure message.
func handoverFirstDifference(_ expected: [String], _ actual: [String]) -> String {
    for index in 0..<max(expected.count, actual.count) {
        let left = index < expected.count ? expected[index] : "<none>"
        let right = index < actual.count ? actual[index] : "<none>"
        if left != right {
            return "line \(index) of \(expected.count) vs \(actual.count): \(left.debugDescription) vs \(right.debugDescription)"
        }
    }
    return "no line differs"
}
