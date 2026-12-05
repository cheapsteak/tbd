import Foundation
@testable import TBDGhosttyCore
@testable import TBDGhosttyTerminal
import TerminalCorpus
import TestSupport
import Testing

/// A screen must survive every handover. The daemon's holder emulator and a viewer's engine are
/// both libghostty terminals, and each hands its screen to the other as a `GhosttySnapshotWriter`
/// snapshot: the emulator to a viewer that attaches, and the viewer back to the emulator when it
/// detaches. The receiver reads it muted, after a CAN and a full reset (`readHandover`).
///
/// So every state, the corpus's and the review's, is fed to a terminal, written, and read by a
/// fresh one, and the two are compared in everything `handoverCompare` reads: the screen and its
/// scrollback, the cursor, the modes, the mouse modes, the region, the pen and the kitty flags. On
/// an alternate screen both then leave it, the way the state entered it, and are compared again:
/// the primary screen behind it, with its scrollback, and what the leave puts back.
///
/// A state may differ only where the snapshot does not carry what the terminal holds, and only in
/// the categories its entry in `snapshotMisses` names. The list is exact: a new difference fails,
/// a difference outside a listed state's categories fails, and so does a listed category that
/// stops differing, which means the list is stale.
///
/// The tests after the crossing hold a program that leaves its alternate screen while a viewer is
/// attached, the snapshot's reorderings, its scrollback cap and a detach inside a sequence. A
/// receiver with an earlier life is `HandoverReusedReceiverCorpusTests`, below, a suite of its own
/// so that it runs beside this one instead of after it. Every body runs on a thread the tests own,
/// one at a time in each suite: see `onHandoverThread`.
@Suite(.serialized, .fastPassBounded)
struct HandoverCorpusTests {
    /// Why a state that set several mouse modes differs in their bits.
    static let replacedMouseBits = """
        the snapshot writes only the mouse tracking mode and the report encoding in effect, so the \
        receiver lacks the bits of the modes a later one replaced. Those bits do not change what a \
        terminal reports: libghostty tracks with the mode set last and reports in the encoding set \
        last, and resetting any one of them turns tracking off or the encoding back to X10's \
        (`MouseEncoder`). A DECRQM query of a replaced mode reads its bit, so there the receiver \
        answers reset where the source answers set
        """

    /// The states whose snapshot does not carry everything the terminal holds, and what differs.
    static let snapshotMisses: [String: HandoverMiss] = [
        // `?1003h ?1000h`: clicks only, with the any-motion bit still set.
        "mouse-downgrade": HandoverMiss(reason: replacedMouseBits, categories: ["mode.mouse1003"]),
        // crossterm's `?1000h ?1002h ?1003h ?1015h ?1006h`: any motion in SGR, with three bits replaced.
        "mouse-crossterm": HandoverMiss(
            reason: replacedMouseBits, categories: ["mode.mouse1000", "mode.mouse1002", "mode.mouseURXVT"]),
    ]

    // MARK: - Every state through a snapshot

    /// A terminal's snapshot, read by a fresh terminal, against the terminal. The terminal's
    /// scrollback is cut to the newest rows the snapshot carries.
    @Test(arguments: HandoverFixtures.stateNames)
    func snapshotIntoFreshGhosttyMatches(_ name: String) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: name)
            try Self.expectSnapshotMatches(name, state: state, source: state.ghostty())
        }
    }

    /// The same crossing at every cut of a workload, from one terminal that reads the workload
    /// once, a cut at a time, and is written at each cut into a fresh one. At each cut the
    /// terminal holds what one fed the cut's bytes in one feed holds: libghostty's parser carries
    /// its state from one feed to the next, every cut falls between sequences, and the writer
    /// only reads the terminal. Leaving an alternate screen feeds the terminal, so a cut on one is
    /// written from a terminal of its own, fed the cut's bytes; no workload enters one.
    @Test(arguments: HandoverFixtures.workloads)
    func snapshotIntoFreshGhosttyMatchesAtEveryCut(_ workload: String) async throws {
        try await onHandoverThread {
            guard let cuts = HandoverFixtures.cuts(of: workload) else {
                Issue.record("the corpus has no workload named \(workload)")
                return
            }
            let bytes = HandoverCorpus.workloadBytes(workload)
            let terminal = try GhosttyTerminal(
                cols: HandoverCorpus.workloadCols, rows: HandoverCorpus.workloadRows,
                scrollbackLines: handoverScrollback, callbacks: GhosttyTerminalCallbacks())
            var fed = 0
            for cut in cuts {
                terminal.feed(bytes[fed..<cut.offset])
                fed = cut.offset
                // An error at one cut is recorded against that cut, and the cuts after it still run.
                do {
                    let state = HandoverFixtures.state(named: cut.name)
                    let onAlternate: Bool = terminal.withLocked { $0.isAlternateScreen }
                    let source: GhosttyTerminal = try onAlternate ? state.ghostty() : terminal
                    try Self.expectSnapshotMatches(cut.name, state: state, source: source)
                } catch {
                    Issue.record(error, "at \(cut.name)")
                }
            }
        }
    }

    /// The crossing's two tests run every state the reused receiver's suite runs, the workload
    /// cuts through the second, and no state twice.
    @Test func theCrossingRunsEveryState() {
        let cuts: [String] = HandoverFixtures.workloads.flatMap { HandoverFixtures.cuts(of: $0) ?? [] }.map { $0.name }
        let run: [String] = HandoverFixtures.stateNames + cuts
        #expect(run.count == HandoverFixtures.names.count, "\(run.count) states run, of \(HandoverFixtures.names.count)")
        #expect(Set(run) == Set(HandoverFixtures.names))
    }

    /// The outcome check itself, on a fake entry: a state that differs in every category its
    /// entry names passes, and one that has stopped differing in one of them fails, naming it.
    @Test func aListedCategoryThatMatchesFailsTheOutcome() {
        let misses = ["fake-state": HandoverMiss(reason: "a fake miss", categories: ["text", "wide"])]
        var differsInBoth = HandoverTally()
        differsInBoth.add("text", "fake")
        differsInBoth.add("wide", "fake")
        let passing = Self.outcomeFailures("fake-state", tally: differsInBoth, misses: misses, crossing: "fake crossing")
        #expect(passing.isEmpty, "\(passing)")

        var differsInText = HandoverTally()
        differsInText.add("text", "fake")
        let failures = Self.outcomeFailures("fake-state", tally: differsInText, misses: misses, crossing: "fake crossing")
        #expect(failures.count == 1, "\(failures)")
        #expect(failures.first?.contains("now matches in [\"wide\"]") == true, "\(failures)")
    }

    @Test func snapshotMissesNameStatesAndCategories() {
        let names = Set(HandoverFixtures.names)
        for (name, miss) in Self.snapshotMisses {
            #expect(names.contains(name), "\(name) is listed as a miss but is not a state")
            #expect(!miss.categories.isEmpty, "\(name) is listed as a miss with no category it may differ in")
        }
    }

    // MARK: - A program that leaves while a viewer is attached

    struct ProgramLeave: Sendable, CustomTestStringConvertible {
        let state: String
        /// The reset the program leaves with, the one that matches how the state entered.
        let leave: String

        var testDescription: String { "\(state), then \(leave.debugDescription)" }
    }

    static let programLeaves: [ProgramLeave] = [
        ProgramLeave(state: "alt-legacy-47", leave: "\u{1b}[?47l"),
        ProgramLeave(state: "alt-47-cursor-moved", leave: "\u{1b}[?47l"),
        ProgramLeave(state: "alt-1047", leave: "\u{1b}[?1047l"),
        ProgramLeave(state: "alt-1047-cursor-moved", leave: "\u{1b}[?1047l"),
        ProgramLeave(state: "alt-saved-cursor", leave: "\u{1b}[?1049l"),
    ]

    /// A viewer attaches on an alternate screen, the program leaves it, and the viewer detaches.
    /// The attach snapshot enters with `?1049h`, and libghostty sets or resets only the bit of
    /// the mode it is given, so after `?47l` or `?1047l` the `?1049` bit stays set on the primary
    /// screen. A handback that took the switch from the mode table would switch the receiver to
    /// its alternate screen and write the primary there. Fed the handback, the receiver must match
    /// a terminal fed the program's own bytes and its leave, in every category.
    @Test(arguments: HandoverCorpusTests.programLeaves)
    func handbackAfterTheProgramLeftTheAlternateScreenMatches(_ program: ProgramLeave) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: program.state)
            let leave = Array(program.leave.utf8)
            let viewer = try state.freshGhostty()
            viewer.readHandover(try HandoverFixtures.snapshot(named: program.state))
            let attachedOnAlternate: Bool = viewer.withLocked { $0.isAlternateScreen }
            #expect(attachedOnAlternate, "\(program.state) must attach on the alternate screen")
            viewer.feed(leave[...])
            let leftAlternate: Bool = viewer.withLocked { !$0.isAlternateScreen }
            #expect(leftAlternate, "\(program.testDescription) must leave the alternate screen")

            let receiver = try Self.handedOver(viewer, state: state)
            let receiverOnPrimary: Bool = receiver.withLocked { !$0.isAlternateScreen }
            #expect(receiverOnPrimary, "\(program.testDescription): the receiver is on its alternate screen")
            let direct = try state.ghostty()
            direct.feed(leave[...])
            let tally = handoverCompare(direct.handoverSnap(), receiver.handoverSnap())
            #expect(
                tally.isEmpty,
                "\(program.testDescription), with a viewer attached, then handed back: the receiver differs from a terminal fed the program's bytes: \(tally.summary)")
        }
    }

    // MARK: - The snapshot's reorderings

    /// A cursor hidden on the alternate screen arrives hidden there. The handback switches screens
    /// first and writes every mode after the switch, `?25l` included.
    @Test(arguments: ["hidden-then-alt", "alt-tui-full"])
    func handbackKeepsCursorHiddenOnAlternateScreen(_ name: String) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: name)
            let source = try state.ghostty()
            #expect(
                source.withLocked { !$0.isCursorVisible && $0.isAlternateScreen },
                "\(name) must leave a hidden cursor on the alternate screen")

            let receiver = try Self.handedOver(source, state: state)
            #expect(receiver.withLocked { $0.isAlternateScreen })
            #expect(receiver.withLocked { !$0.mode(25) }, "\(name): the receiver shows a cursor the source hid")
        }
    }

    /// A program that saved its cursor on the primary screen, entered the alternate one with
    /// `?47h` and left it again gets the saved cursor back from DECRC. `?47h` saves nothing, so
    /// the receiver's DECRC reads what the handback's `?1049h` saved: the primary's cursor, which
    /// the clone's `?1049l` put back from DECSC. A receiver switched with `?47h` would restore
    /// the home cell instead.
    @Test func handbackKeepsThePrimarysSavedCursorBehindALegacyAlternateScreen() async throws {
        try await onHandoverThread {
            let e = "\u{1b}"
            let bytes = "one\r\ntwo\r\n\(e)[3;10H\(e)7\(e)[6;20Hprimary\(e)[?47h\(e)[2J\(e)[12;30Halt"
            let state = HandoverState(
                name: "decsc-then-alt-47", bytes: Array(bytes.utf8),
                cols: HandoverCorpus.scenarioCols, rows: HandoverCorpus.scenarioRows)
            let source = try state.ghostty()
            let receiver = try Self.handedOver(source, state: state)
            let leaveThenRestore = Array("\(e)[?47l\(e)8".utf8)
            source.feed(leaveThenRestore[...])
            receiver.feed(leaveThenRestore[...])
            let restored: [Int] = source.withLocked { [$0.cursor.col, $0.cursor.row] }
            #expect(restored == [9, 2], "the program's own DECRC must put back the cursor DECSC saved")
            let tally = handoverCompare(source.handoverSnap(), receiver.handoverSnap())
            #expect(
                tally.isEmpty,
                "handed back on ?47h, then ?47l and DECRC: the receiver differs from the source: \(tally.summary)")
        }
    }

    struct MouseCase: Sendable, CustomTestStringConvertible {
        let state: String
        /// The one tracking mode the handback may set, or 0 for none.
        let mode: Int

        var testDescription: String { state }
    }

    static let mouseCases: [MouseCase] = [
        MouseCase(state: "mouse-downgrade", mode: 1000),
        MouseCase(state: "mouse-crossterm", mode: 1003),
        MouseCase(state: "mouse-1000", mode: 1000),
        MouseCase(state: "mouse-1002-sgr", mode: 1002),
        MouseCase(state: "mouse-1003-sgr", mode: 1003),
        MouseCase(state: "mouse-x10", mode: 9),
        MouseCase(state: "primary-fresh", mode: 0),
    ]

    /// After `?1003h ?1000h` libghostty tracks clicks only, but keeps both modes set in its table,
    /// and the formatter writes the table in number order. A receiver fed both would track with
    /// the one written last, every motion. The handback writes only the mode in effect.
    @Test(arguments: HandoverCorpusTests.mouseCases)
    func handbackWritesOnlyTheEffectiveMouseMode(_ mouse: MouseCase) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: mouse.state)
            let source = try state.ghostty()
            #expect(source.withLocked { $0.mouseTrackingInEffect } == mouse.mode)
            let snapshot = try handoverSnapshot(of: source)
            let text = String(decoding: snapshot, as: UTF8.self)
            let written = handoverMouseTrackingModes.sorted().filter { text.contains("\u{1b}[?\($0)h") }
            #expect(written == (mouse.mode == 0 ? [] : [mouse.mode]), "\(mouse.state) wrote mouse modes \(written)")

            let receiver = try Self.received(snapshot, state: state)
            #expect(receiver.withLocked { $0.mouseTrackingInEffect } == mouse.mode)
        }
    }

    struct EncodingCase: Sendable, CustomTestStringConvertible {
        let state: String
        /// The one encoding the handback may set, or 0 for X10's.
        let encoding: Int

        var testDescription: String { state }
    }

    static let encodingCases: [EncodingCase] = [
        EncodingCase(state: "mouse-crossterm", encoding: 1006),
        EncodingCase(state: "mouse-urxvt", encoding: 1015),
        EncodingCase(state: "mouse-utf8", encoding: 1005),
        EncodingCase(state: "mouse-sgr-pixels", encoding: 1016),
        EncodingCase(state: "mouse-1002-sgr", encoding: 1006),
        EncodingCase(state: "mouse-1000", encoding: 0),
    ]

    /// libghostty reports in the encoding set last and keeps the others set in its table.
    /// crossterm sets `?1015h` and then `?1006h`, so in the formatter's number order the receiver
    /// would report in urxvt's encoding, which cannot name a column past 223 to every reader. The
    /// handback writes only the encoding in effect.
    @Test(arguments: HandoverCorpusTests.encodingCases)
    func handbackWritesOnlyTheEffectiveMouseEncoding(_ mouse: EncodingCase) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: mouse.state)
            let source = try state.ghostty()
            #expect(source.withLocked { $0.mouseEncodingInEffect } == mouse.encoding)
            let snapshot = try handoverSnapshot(of: source)
            let text = String(decoding: snapshot, as: UTF8.self)
            let written = handoverMouseEncodingModes.sorted().filter { text.contains("\u{1b}[?\($0)h") }
            #expect(written == (mouse.encoding == 0 ? [] : [mouse.encoding]), "\(mouse.state) wrote encodings \(written)")

            let receiver = try Self.received(snapshot, state: state)
            #expect(receiver.withLocked { $0.mouseEncodingInEffect } == mouse.encoding)
        }
    }

    /// The review's case end to end: after crossterm's `?1015h ?1006h`, a click in column 251 that
    /// the receiver reports is an SGR report.
    @Test func handbackReceiverReportsAClickInSGRAfterCrosstermsModes() async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: "mouse-crossterm")
            let receiver = try Self.handedOver(try state.ghostty(), state: state)
            // 300 columns and 24 rows of 10-pixel cells, so the point (2505, 55) is column 251, row 6.
            let encoder = try MouseEncoder(
                geometry: TerminalPixelGeometry(screenWidth: 3_000, screenHeight: 240, cellWidth: 10, cellHeight: 10))
            let click = MousePress(action: .press, button: .left, position: SurfacePoint(x: 2_505, y: 55))
            let report = try receiver.withLocked { terminal in
                try encoder.encode(click, terminal: try #require(terminal.raw, "the receiver is closed"))
            }
            #expect(report == Array("\u{1b}[<0;251;6M".utf8), "the click encoded as \(String(describing: report))")
        }
    }

    /// Reverse wrap arrives on and autowrap off. The handback writes `?7l` after the rows and
    /// every other mode, `?45h` included.
    @Test func handbackTurnsReverseWrapOnBeforeAutowrapOff() async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: "reverse-wrap-no-autowrap")
            let source = try state.ghostty()
            #expect(source.withLocked { $0.mode(45) && !$0.mode(7) })
            let snapshot = try handoverSnapshot(of: source)
            let text = String(decoding: snapshot, as: UTF8.self)
            let reverseOn = text.range(of: "\u{1b}[?45h")
            let wrapOff = text.range(of: "\u{1b}[?7l")
            #expect(reverseOn != nil && wrapOff != nil, "the handback must write both modes")
            if let reverseOn, let wrapOff {
                #expect(reverseOn.lowerBound < wrapOff.lowerBound, "?45h must precede ?7l")
            }

            let receiver = try Self.received(snapshot, state: state)
            #expect(receiver.withLocked { $0.mode(45) })
            #expect(receiver.withLocked { !$0.mode(7) })
        }
    }

    /// The formatter writes a soft-wrapped line as one run, which lays out only while autowrap is
    /// on. In the formatter's own order `?7l` comes before the rows, and a receiver would write
    /// the rest of each wrapped line over its last column. The handback writes it after every row.
    @Test func handbackLaysOutWrappedLinesBeforeTurningAutowrapOff() async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: "wrapped-history-then-nowrap")
            let source = try state.ghostty()
            #expect(source.withLocked { !$0.mode(7) && $0.historyRowCount > 0 })
            let snapshot = try handoverSnapshot(of: source)
            let text = String(decoding: snapshot, as: UTF8.self)
            let wrapOff = text.range(of: "\u{1b}[?7l")
            let lastRow = text.range(of: "v", options: .backwards)
            #expect(wrapOff != nil && lastRow != nil, "the handback must write autowrap off and the wrapped row")
            if let wrapOff, let lastRow {
                #expect(lastRow.lowerBound < wrapOff.lowerBound, "?7l must follow the rows")
            }

            let receiver = try Self.received(snapshot, state: state)
            #expect(receiver.withLocked { !$0.mode(7) })
            let tally = handoverCompare(source.handoverSnap(), receiver.handoverSnap())
            #expect(tally.isEmpty, "the wrapped rows arrive changed: \(tally.summary)")
        }
    }

    /// A program that turned autowrap off on the alternate screen turns it back on and leaves. It
    /// finds autowrap on, and the primary screen as the source has it.
    @Test func handbackLeavesAutowrapOnWhenTheProgramTurnsItBackOnAndLeaves() async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: "alt-tui-nowrap")
            let source = try state.ghostty()
            #expect(source.withLocked { $0.isAlternateScreen && !$0.mode(7) })
            let receiver = try Self.handedOver(source, state: state)
            #expect(receiver.withLocked { !$0.mode(7) }, "the alternate screen's autowrap must arrive off")

            let leave = Array("\u{1b}[?7h\u{1b}[?1049l".utf8)
            source.feed(leave[...])
            receiver.feed(leave[...])
            #expect(source.withLocked { $0.mode(7) })
            #expect(receiver.withLocked { $0.mode(7) }, "autowrap is off after the program turned it on and left")
            let tally = handoverCompare(source.handoverSnap(history: false), receiver.handoverSnap(history: false), history: false)
                .filtered(to: handoverScreenCategories)
            #expect(tally.isEmpty, "the primary screen differs after the program left: \(tally.summary)")
        }
    }

    /// Two alternate screens whose origin mode differs from the primary's saved one: set only on
    /// the alternate screen, and set only on the primary before the switch.
    static let originStates: [HandoverState] = [
        HandoverFixtures.state(named: "region-origin-alt"),
        HandoverState(
            name: "primary-origin-then-alt",
            bytes: Array("\u{1b}[5;20r\u{1b}[?6h\u{1b}[2;2H\u{1b}[?1049h\u{1b}[?6lx".utf8),
            cols: HandoverCorpus.scenarioCols, rows: HandoverCorpus.scenarioRows),
    ]

    /// Origin mode belongs to the screen that set it: libghostty saves it with the cursor on
    /// `?1049h` and restores it on `?1049l`. So the handback must leave the receiver's saved
    /// primary cursor with the primary's origin mode and its alternate screen with the live one.
    /// In the formatter's own order the alternate screen's `?6h` would come before the switch and
    /// be saved with the primary's cursor.
    @Test(arguments: HandoverCorpusTests.originStates)
    func handbackRestoresThePrimaryOriginModeOnLeavingTheAlternateScreen(_ state: HandoverState) async throws {
        try await onHandoverThread {
            let source = try state.ghostty()
            #expect(source.withLocked { $0.isAlternateScreen })
            let receiver = try Self.handedOver(source, state: state)
            #expect(receiver.withLocked { $0.isAlternateScreen })

            let leave = Array("\u{1b}[?1049l".utf8)
            for leaving in [false, true] {
                if leaving {
                    source.feed(leave[...])
                    receiver.feed(leave[...])
                }
                let screen = leaving ? "after leaving the alternate screen" : "on the alternate screen"
                let sourceOrigin = source.withLocked { $0.mode(6) }
                #expect(receiver.withLocked { $0.mode(6) } == sourceOrigin, "\(state.name), \(screen): origin mode differs")
                let expected: [Int] = source.withLocked { [$0.cursor.col, $0.cursor.row] }
                let actual: [Int] = receiver.withLocked { [$0.cursor.col, $0.cursor.row] }
                #expect(actual == expected, "\(state.name), \(screen): cursor \(actual) vs \(expected) (x,y)")
            }
        }
    }

    // MARK: - The scrollback cap

    struct CapCase: Sendable, CustomTestStringConvertible {
        let name: String
        /// What follows the 5,000 lines: nothing, or a switch to the alternate screen.
        let tail: String
        /// What leaves the alternate screen before the scrollback is compared, or nothing.
        let leave: String

        var testDescription: String { name }
    }

    static let capCases: [CapCase] = [
        CapCase(name: "on the primary screen", tail: "", leave: ""),
        CapCase(name: "on the alternate screen", tail: "\u{1b}[?1049h\u{1b}[2;3Hin alt", leave: "\u{1b}[?1049l"),
    ]

    /// 5,000 lines with a cap of 1,000 replay to 1,000 lines of scrollback, the newest ones. On the
    /// alternate screen the primary's scrollback comes from the clone, and it is compared once
    /// both have left the alternate screen.
    @Test(arguments: HandoverCorpusTests.capCases)
    func handbackRespectsScrollbackCap(_ capCase: CapCase) async throws {
        try await onHandoverThread {
            let cols = 80, rows = 24, cap = 1_000, kept = 10_000
            let source = try GhosttyTerminal(
                cols: cols, rows: rows, scrollbackLines: kept, callbacks: GhosttyTerminalCallbacks())
            source.feed(Array(((0..<5_000).map { "line \($0)\r\n" }.joined() + capCase.tail).utf8)[...])

            let handback = try GhosttySnapshotWriter.snapshot(of: source, maxScrollbackLines: cap)
            let receiver = try GhosttyTerminal(
                cols: cols, rows: rows, scrollbackLines: kept, callbacks: GhosttyTerminalCallbacks())
            receiver.readHandover([UInt8](handback))
            #expect(receiver.withLocked { $0.isAlternateScreen } == !capCase.leave.isEmpty)
            let leave = Array(capCase.leave.utf8)
            source.feed(leave[...])
            receiver.feed(leave[...])

            let sourceHistory = source.withLocked { $0.scrollbackRows }
            #expect(sourceHistory > cap, "the source must hold more scrollback than the cap, not \(sourceHistory) rows")
            let replayed = receiver.withLocked { GhosttyScreenProjection.project($0, maxLines: kept + rows) }
            #expect(replayed.viewportStart <= cap, "the receiver holds \(replayed.viewportStart) rows of scrollback")

            // The newest scrollback and the screen arrive intact.
            let expected = source.withLocked { GhosttyScreenProjection.project($0, maxLines: cap + rows) }
            let actual = receiver.withLocked { GhosttyScreenProjection.project($0, maxLines: cap + rows) }
            #expect(actual.viewportStart == expected.viewportStart)
            #expect(actual.lines == expected.lines, "\(handoverFirstDifference(expected.lines, actual.lines))")
            #expect(actual.cursorRow == expected.cursorRow && actual.cursorColumn == expected.cursorColumn)
        }
    }

    // MARK: - A detach inside a sequence

    struct UnfinishedTail: Sendable, CustomTestStringConvertible {
        let name: String
        /// What the viewer's terminal read before it detached.
        let head: [UInt8]
        /// The rest of the sequence and what follows it, which arrive after the handback.
        let rest: [UInt8]
        /// What the rest writes at the cursor, and the colour of its first cell.
        let written: String
        let foreground: HandoverColor

        var testDescription: String { name }
    }

    static let unfinishedTails: [UnfinishedTail] = [
        UnfinishedTail(
            name: "half an SGR colour", head: Array("\u{1b}[38;5".utf8), rest: Array(";196mX\u{1b}[0m".utf8),
            written: "X", foreground: .palette(196)),
        UnfinishedTail(
            name: "half a UTF-8 character", head: [0xe2, 0x94], rest: [0x80] + Array("X".utf8),
            written: "─X", foreground: .standard),
        UnfinishedTail(
            name: "half a window title", head: Array("\u{1b}]2;half a ti".utf8), rest: Array("tle\u{07}X".utf8),
            written: "X", foreground: .standard),
    ]

    /// A viewer can detach while its terminal is inside a sequence. The handback ends with the
    /// sequence's unfinished bytes, so the receiver's parser is left inside it and the live bytes
    /// that follow finish it. Fed the handback and then the rest, the receiver must match a
    /// terminal that read the whole stream: the screen in view, the primary screen under an
    /// alternate one, and the cells the finished sequence wrote.
    @Test(arguments: ["sgr-colors", "alt-tui-full"], HandoverCorpusTests.unfinishedTails)
    func handbackFinishesTheSequenceTheTerminalStoppedInside(_ name: String, _ tail: UnfinishedTail) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: name)
            let source = try state.ghostty()
            source.feed(tail.head[...])
            #expect(source.withLocked { !$0.isAtGround }, "\(name) must be left inside \(tail.name)")

            let receiver = try Self.handedOver(source, state: state)
            receiver.feed(tail.rest[...])
            let reference = try state.freshGhostty()
            reference.feed((state.bytes + tail.head + tail.rest)[...])

            for terminal in [reference, receiver] {
                let (text, foreground) = Self.writtenBeforeCursor(terminal, count: tail.written.unicodeScalars.count)
                #expect(text == tail.written, "\(name), \(tail.name): the rest wrote \(text.debugDescription)")
                #expect(foreground == tail.foreground, "\(name), \(tail.name): its first cell is \(foreground)")
            }
            Self.expectSameScreen(reference, receiver, "\(name), stopped inside \(tail.name)")
            if reference.withLocked({ $0.isAlternateScreen }) {
                let leave = Array("\u{1b}[?1049l".utf8)
                reference.feed(leave[...])
                receiver.feed(leave[...])
                Self.expectSameScreen(reference, receiver, "\(name), stopped inside \(tail.name), on the primary screen")
            }
        }
    }

    struct OverlongSequence: Sendable, CustomTestStringConvertible {
        let name: String
        /// More of one sequence than libghostty keeps.
        let head: [UInt8]
        /// The end of the sequence, which arrives after the handback.
        let rest: [UInt8]

        var testDescription: String { name }
    }

    static let overlongSequences: [OverlongSequence] = {
        let base64 = String(repeating: "QUJD", count: 17_500)
        return [
            OverlongSequence(
                name: "a window title", head: Array(("\u{1b}]2;" + String(repeating: "t", count: 70_000)).utf8),
                rest: Array("t\u{07}".utf8)),
            OverlongSequence(
                name: "an OSC 52 copy", head: Array(("\u{1b}]52;c;" + base64).utf8), rest: Array("QUJD\u{07}".utf8)),
            OverlongSequence(
                name: "a sixel image",
                head: Array(("\u{1b}Pq\"1;1;10;10#0;2;100;0;0#0" + String(repeating: "~", count: 70_000)).utf8),
                rest: Array("~-\u{1b}\\".utf8)),
            OverlongSequence(
                name: "a kitty graphics image", head: Array(("\u{1b}_Ga=t,f=100,i=1;" + base64).utf8),
                rest: Array("QUJD\u{1b}\\".utf8)),
        ]
    }()

    /// A sequence longer than the 64 KiB libghostty keeps of one cannot be handed on, and a title,
    /// an OSC 52 copy, a sixel image or a kitty graphics image can be that long. The handback then
    /// rebuilds the screen in view and ends with an opener that takes in the rest of the sequence,
    /// so the rest prints nothing and what follows it prints as it does on the viewer. On the
    /// alternate screen that screen comes alone, because a terminal inside such a sequence cannot
    /// be cloned for its primary.
    @Test(arguments: ["sgr-colors", "alt-tui-full"], HandoverCorpusTests.overlongSequences)
    func handbackDropsTheRestOfASequenceThatOutgrewItsBound(_ name: String, _ sequence: OverlongSequence) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: name)
            let source = try state.ghostty()
            source.feed(sequence.head[...])
            #expect(
                source.withLocked { !$0.isAtGround && $0.pendingContinuationBytes() == nil },
                "\(name) must be left inside \(sequence.name), past what libghostty keeps of it")
            let receiver = try Self.handedOver(source, state: state)

            func expectScreensMatch(_ moment: String) {
                let tally = handoverCompare(source.handoverSnap(history: false), receiver.handoverSnap(history: false), history: false)
                    .filtered(to: handoverScreenCategories)
                #expect(tally.isEmpty, "\(name), inside \(sequence.name), \(moment): the screens differ: \(tally.summary)")
            }
            expectScreensMatch("at the handback")
            let rest = sequence.rest + Array("X".utf8)
            source.feed(rest[...])
            receiver.feed(rest[...])
            expectScreensMatch("once the rest arrived")
            let (text, _) = Self.writtenBeforeCursor(receiver, count: 1)
            #expect(text == "X", "\(name), \(sequence.name): what follows the sequence wrote \(text.debugDescription)")
        }
    }

    // MARK: - Helpers

    /// The crossing for one state, from `source`, a terminal that has read the state's bytes. On
    /// an alternate screen `source` is then fed the program's leave.
    private static func expectSnapshotMatches(_ name: String, state: HandoverState, source: GhosttyTerminal) throws {
        let receiver = try Self.handedOver(source, state: state)
        let crossing = "snapshot into a fresh terminal"
        let tally = handoverCompare(source.handoverSnap().keepingNewestHistory(handoverScrollback), receiver.handoverSnap())
        Self.expectOutcome(name, tally: tally, misses: Self.snapshotMisses, crossing: crossing)

        guard let leave = Self.leave(state, on: source) else { return }
        source.feed(leave[...])
        receiver.feed(leave[...])
        let left = handoverCompare(source.handoverSnap().keepingNewestHistory(handoverScrollback), receiver.handoverSnap())
            .excluding(Self.snapshotMisses[name]?.categories ?? [])
        #expect(left.isEmpty, "\(name), \(crossing), then \(Self.describe(leave)): \(left.summary)")
    }

    /// The reset that leaves the alternate screen the way the state's own bytes last entered it,
    /// as the program would send it. nil when `terminal` is on the primary screen. It is read from
    /// the bytes, not from a terminal's mode table: libghostty keeps a bit for each switch mode, and
    /// a terminal that read a snapshot has `?1049` set whichever mode the program used.
    fileprivate static func leave(_ state: HandoverState, on terminal: GhosttyTerminal) -> [UInt8]? {
        guard terminal.withLocked({ $0.isAlternateScreen }) else { return nil }
        let entries = [47, 1047, 1049].compactMap { mode in
            lastIndex(of: Array("\u{1b}[?\(mode)h".utf8), in: state.bytes).map { (mode: mode, at: $0) }
        }
        let entered = entries.max { $0.at < $1.at }?.mode ?? 1049
        return Array("\u{1b}[?\(entered)l".utf8)
    }

    private static func lastIndex(of needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        // A workload state runs to a megabyte, so the first byte is checked before any slice is made.
        return (0...(haystack.count - needle.count)).last {
            haystack[$0] == needle[0] && haystack[$0..<($0 + needle.count)].elementsEqual(needle)
        }
    }

    fileprivate static func describe(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self).debugDescription }

    /// A fresh terminal of the state's size that has read `source`'s snapshot.
    private static func handedOver(_ source: GhosttyTerminal, state: HandoverState) throws -> GhosttyTerminal {
        try received(handoverSnapshot(of: source), state: state)
    }

    /// A fresh terminal of the state's size that has read `snapshot`.
    private static func received(_ snapshot: [UInt8], state: HandoverState) throws -> GhosttyTerminal {
        let receiver = try state.freshGhostty()
        receiver.readHandover(snapshot)
        return receiver
    }

    /// The text of the `count` cells before the cursor on its row, and the first one's colour.
    private static func writtenBeforeCursor(_ terminal: GhosttyTerminal, count: Int) -> (String, HandoverColor) {
        let snap = terminal.handoverSnap(history: false)
        let end = snap.pending ? snap.cursorX + 1 : snap.cursorX
        let cells = snap.grid[snap.cursorY][max(0, end - count)..<end]
        return (cells.map(\.text).joined(), cells.first?.foreground ?? .standard)
    }

    private static func expectSameScreen(_ expected: GhosttyTerminal, _ actual: GhosttyTerminal, _ what: String) {
        let tally = handoverCompare(expected.handoverSnap(history: false), actual.handoverSnap(history: false), history: false)
            .filtered(to: handoverScreenCategories)
        #expect(tally.isEmpty, "\(what): the receiver differs from a terminal fed the whole stream: \(tally.summary)")
    }

    fileprivate static func expectOutcome(_ name: String, tally: HandoverTally, misses: [String: HandoverMiss], crossing: String) {
        for failure in outcomeFailures(name, tally: tally, misses: misses, crossing: crossing) {
            Issue.record(HandoverOutcomeFailure(description: failure))
        }
    }

    /// Why a state's tally in one crossing fails, one message each: a difference in a category
    /// its entry does not name, or in a state with no entry, and a category its entry names that
    /// no longer differs, which leaves the list stale. Empty when the tally is what the list says.
    static func outcomeFailures(
        _ name: String, tally: HandoverTally, misses: [String: HandoverMiss], crossing: String
    ) -> [String] {
        guard let miss = misses[name] else {
            return tally.isEmpty ? [] : ["\(name): the \(crossing) differs: \(tally.summary)"]
        }
        var failures: [String] = []
        let matching = miss.categories.subtracting(tally.categories)
        if !matching.isEmpty {
            failures.append(
                "\(name) is a known miss for the \(crossing) (\(miss.reason)) but now matches in \(matching.sorted()): remove them from its entry")
        }
        let unexplained = tally.excluding(miss.categories)
        if !unexplained.isEmpty {
            failures.append("\(name): the \(crossing) differs beyond its known miss (\(miss.reason)): \(unexplained.summary)")
        }
        return failures
    }
}

/// A receiver with an earlier life. A viewer's engine can be reused for a later attach, and the
/// daemon's emulator has read the program's output by the time a viewer hands back. Both read a
/// snapshot after a CAN and a full reset (`readHandover`), so a reused receiver must end exactly as
/// a fresh one does: every category, scrollback included. No state may differ. A workload cut's
/// snapshot comes with every other cut's of its workload from one terminal that reads the
/// workload once (`HandoverFixtures.snapshot(named:)`), so the first of its cases to run writes
/// them all.
///
/// Every body runs on a thread the tests own, one at a time: see `onHandoverThread`.
@Suite(.serialized, .fastPassBounded)
struct HandoverReusedReceiverCorpusTests {
    @Test(arguments: HandoverFixtures.names)
    func snapshotIntoReusedGhosttyMatchesAFreshOne(_ name: String) async throws {
        try await onHandoverThread {
            let state = HandoverFixtures.state(named: name)
            let snapshot = try HandoverFixtures.snapshot(named: name)
            let fresh = try state.freshGhostty()
            fresh.readHandover(snapshot)
            let expected = fresh.handoverSnap()
            // On an alternate screen, the same again once the program has left it.
            let leave = HandoverCorpusTests.leave(state, on: fresh)
            var expectedLeft: HandoverSnap?
            if let leave {
                fresh.feed(leave[...])
                expectedLeft = fresh.handoverSnap()
            }
            fresh.close()

            for life in HandoverCorpus.priorLives {
                let reused = try state.freshGhostty()
                reused.feed(life.bytes[...])
                reused.readHandover(snapshot)
                let tally = handoverCompare(expected, reused.handoverSnap())
                #expect(tally.isEmpty, "\(name), after a \(life.name) life: \(tally.summary)")
                if let leave, let expectedLeft {
                    reused.feed(leave[...])
                    let left = handoverCompare(expectedLeft, reused.handoverSnap())
                    #expect(
                        left.isEmpty,
                        "\(name), after a \(life.name) life, then \(HandoverCorpusTests.describe(leave)): \(left.summary)")
                }
            }
        }
    }
}

// `public` because the corpus declares `HandoverState` public in its own target, so this
// conformance is public too.
extension HandoverState: CustomTestStringConvertible {
    public var testDescription: String { name }
}
