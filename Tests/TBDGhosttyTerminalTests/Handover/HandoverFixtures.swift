// The states the handover suites run beside the corpus, each state's bytes and preamble built
// once per process, and the threads the suites run their bodies on.
import Foundation
import Synchronization
import TerminalCorpus
import TestSupport
import Testing

/// States a review of the handback named, each one a sequence the formatter's order broke for a
/// SwiftTerm receiver. They are kept apart from the proof of concept's corpus, whose counts are
/// pinned.
enum HandoverReviewStates {
    private static let e = "\u{1b}"

    /// Numbered, coloured lines, for a primary screen with something on it.
    private static func lines(_ count: Int) -> String {
        (0..<count).map { "\(e)[3\($0 % 8)mreview line \($0)\(e)[0m\r\n" }.joined()
    }

    static let states: [HandoverState] = {
        let cases: [(String, String)] = [
            // Soft-wrapped rows in scrollback and one on the screen, then `tput rmam`.
            ("wrapped-history-then-nowrap",
             (0..<40).map { "\($0) " + String(repeating: "w", count: 150) + "\r\n" }.joined()
                + String(repeating: "v", count: 120) + "\(e)[?7l"),
            // A full-screen program that turns autowrap off on the alternate screen.
            ("alt-tui-nowrap",
             lines(30) + "\(e)[?1049h\(e)[2J\(e)[1;1H status\(e)[?7l\(e)[24;1H" + String(repeating: "-", count: 90)
                + "\(e)[5;5H"),
            // crossterm's EnableMouseCapture: three tracking modes, urxvt's encoding, then SGR's.
            ("mouse-crossterm", "\(e)[?1000h\(e)[?1002h\(e)[?1003h\(e)[?1015h\(e)[?1006h"),
            // The legacy alternate screens, which save no cursor, with the cursor away from home
            // on both screens.
            ("alt-47-cursor-moved", lines(5) + "\(e)[3;10Hprimary\(e)[?47h\(e)[2J\(e)[12;30Halt"),
            ("alt-1047-cursor-moved", lines(5) + "\(e)[3;10Hprimary\(e)[?1047h\(e)[2J\(e)[12;30Halt"),
            // Reverse wrap, DECLRMM with margins, and autowrap off, all set on the alternate
            // screen. SwiftTerm's `?1049l` puts back the primary's values, saved by `?1049h`.
            ("alt-saved-modes", lines(10) + "\(e)[?1049h\(e)[?45h\(e)[?69h\(e)[5;40s\(e)[?7l\(e)[3;10Hx"),
        ]
        return cases.map {
            HandoverState(
                name: $0.0, bytes: Array($0.1.utf8), cols: HandoverCorpus.scenarioCols, rows: HandoverCorpus.scenarioRows)
        }
    }()
}

/// Each state's bytes and the daemon's preamble for it, built the first time a test asks and
/// shared after that. Both are immutable, so the suites and their cases can share them.
enum HandoverFixtures {
    /// Every state the crossings run: the corpus's, then the review's.
    static let names: [String] = HandoverCorpus.names + HandoverReviewStates.states.map(\.name)

    /// Every state but the workload cuts: the corpus's scenarios, then the review's states. A
    /// crossing that reads one viewer from cut to cut runs these one at a time and each of
    /// `workloads` at every cut.
    static let stateNames: [String] = HandoverCorpus.scenarios.map(\.name) + HandoverReviewStates.states.map(\.name)

    /// The corpus's workloads, each cut at its `HandoverCorpus.checkpoints` offsets.
    static let workloads: [String] = HandoverCorpus.checkpoints.map { $0.workload }

    private static let reviewStates: [String: HandoverState] = Dictionary(
        uniqueKeysWithValues: HandoverReviewStates.states.map { ($0.name, $0) })
    private static let states = Mutex<[String: HandoverState]>([:])
    private static let preambles = Mutex<[String: [UInt8]]>([:])

    /// A workload's cuts in order, each with its state's name, `<workload>@<offset>`. nil when the
    /// corpus has no workload of that name.
    static func cuts(of workload: String) -> [(offset: Int, name: String)]? {
        guard let entry = HandoverCorpus.checkpoints.first(where: { $0.workload == workload }) else { return nil }
        return entry.offsets.map { (offset: $0, name: "\(workload)@\($0)") }
    }

    /// The state's bytes. A workload state's are cut from its workload once.
    static func state(named name: String) -> HandoverState {
        if let review = reviewStates[name] { return review }
        if let cached = states.withLock({ $0[name] }) { return cached }
        let state = HandoverCorpus.state(named: name)
        states.withLock { $0[name] = state }
        return state
    }

    /// What the daemon writes a viewer that attaches to the state: TBD's handover writer, run on a
    /// SwiftTerm emulator that read the state's bytes. A workload cut's is built with every other
    /// cut's of its workload, by `workloadPreambles`.
    static func preamble(named name: String) -> [UInt8] {
        if let cached = preambles.withLock({ $0[name] }) { return cached }
        if let at = name.firstIndex(of: "@") {
            let built = workloadPreambles(String(name[..<at]))
            preambles.withLock { cache in cache.merge(built) { cached, _ in cached } }
            if let preamble = built[name] { return preamble }
        }
        let preamble = state(named: name).swiftTerm().writerBytes()
        preambles.withLock { $0[name] = preamble }
        return preamble
    }

    /// Every cut's preamble of a workload, keyed by the cut's name, from one SwiftTerm emulator
    /// that reads the workload once, a cut at a time, and has the writer run at each cut, as the
    /// daemon's emulator does at each attach before it reads on. Empty when the corpus has no
    /// workload of that name.
    ///
    /// At each cut that emulator holds what a fresh one fed the cut's bytes in one feed holds.
    /// SwiftTerm's parser carries its state from one feed to the next, so the bytes parse as one
    /// feed of them would. The writer leaves the terminal as it found it wherever
    /// `writerLeavesTerminalAsItWas`: it reads the cells and asks for each mode with DECRQM, which
    /// moves no cursor and writes no cell. A cut inside a grapheme cluster, with those queries
    /// between its parts, joins the cluster as one feed does, because SwiftTerm joins a codepoint
    /// to the glyph in the cell before the cursor, not to anything its parser kept from the
    /// codepoint before. Where the writer would change the terminal, the cut's preamble comes from
    /// an emulator of its own, as any other state's does, and the one that reads on is not written
    /// from; no workload enters an alternate screen, and every cut falls between sequences.
    private static func workloadPreambles(_ workload: String) -> [String: [UInt8]] {
        guard let workloadCuts = Self.cuts(of: workload) else { return [:] }
        let bytes = HandoverCorpus.workloadBytes(workload)
        let writer = HandoverSwiftTerm(cols: HandoverCorpus.workloadCols, rows: HandoverCorpus.workloadRows)
        var built: [String: [UInt8]] = [:]
        var fed = 0
        for cut in workloadCuts {
            writer.feed(Array(bytes[fed..<cut.offset]))
            fed = cut.offset
            built[cut.name] = writer.writerLeavesTerminalAsItWas
                ? writer.writerBytes() : state(named: cut.name).swiftTerm().writerBytes()
        }
        return built
    }
}

/// Runs `body` on a thread the tests own, not on the cooperative pool. The handover suites feed
/// and walk workloads of a megabyte and 5,000 rows of scrollback without suspending, and on CI's
/// three-thread pool that holds up every suite waiting on it (`Tests/CLAUDE.md`, "A stall is a
/// spell of 1–20 s"). A preference for `GateExecutor` moves this nonisolated operation onto one
/// of its threads, and `body` never suspends, so it runs start to finish there. Its assertions
/// still belong to the test: it is the same task.
///
/// The thread is checked by name first, so a preference that stopped reaching the body fails
/// here instead of quietly putting the work back on the pool. The suites are `.serialized`
/// because `GateExecutor` starts a thread for every job: in parallel, every case would get one.
func onHandoverThread(_ body: () throws -> Void) async throws {
    try await withTaskExecutorPreference(GateExecutor.shared) {
        #expect(handoverThreadName() == GateExecutor.threadName)
        try body()
    }
}

/// Which thread runs this code. Synchronous on purpose: `Thread.current` is unavailable from an
/// async context, because the answer can change across a suspension point.
private func handoverThreadName() -> String? {
    Thread.current.name
}
