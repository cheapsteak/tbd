import Foundation
import enum TBDShared.ANSIEscape
import TBDGhosttyCore
import Testing

/// The styled capture of a libghostty terminal
/// (`GhosttyScreenProjection.styledCapture`): what a viewer answers a styled
/// screen request with, and what Closed Terminals records and a revive prints.
///
/// A revive prints the capture with `cat`, so its rules are about what a
/// terminal makes of the text: soft-wrapped rows joined into one line,
/// trailing blank rows dropped, every blank a space, and every style change
/// an SGR run that a second terminal reads back as the same style.
@Suite("Styled capture")
struct GhosttyStyledCaptureTests {

    // MARK: - Rows

    @Test("A capture drops the blank rows below a cleared screen's text")
    func dropsTheBlankRowsBelowTheText() throws {
        let terminal = try CapturedTerminal()
        terminal.feed(Self.numberedLines(60) + "\u{1b}[H\u{1b}[2J$ ls\r\na  b  c\r\n$ ")

        // 37 rows of history and three of text, with nothing after the
        // prompt: a revive prints this, so a blank row here pushes its prompt
        // down.
        let capture = terminal.capture()
        #expect(capture.components(separatedBy: "\r\n").count == 40)
        #expect(capture.hasSuffix("$ \u{1b}[0m"))
    }

    @Test("A capture keeps a coloured gap as spaces, so its text keeps the gap")
    func keepsAColouredGap() throws {
        let terminal = try CapturedTerminal()
        // `left`, then the rest of the row erased under a background colour,
        // then `right` at column 20: cells 4 to 18 are coloured blanks.
        terminal.feed("left\u{1b}[44m\u{1b}[K\u{1b}[0m\u{1b}[20Gright")

        let capture = terminal.capture()
        Self.expectTextAndSGROnly(capture)
        #expect(ANSIEscape.strip(capture) == "left" + String(repeating: " ", count: 15) + "right",
                "the Session History viewer shows the capture with its gap closed up")
    }

    @Test("A capture of an erased wrapped row holds no backspace")
    func erasedWrappedRow() throws {
        let terminal = try CapturedTerminal()
        // A hundred `a`s wrap onto the last row, which `ESC[2K` then erases.
        terminal.feed(Self.numberedLines(30) + String(repeating: "a", count: 100) + "\r\u{1b}[2K")

        let capture = terminal.capture()
        #expect(!capture.contains("\u{8}"), "a BS lands in the viewer's text as a raw U+0008")
        Self.expectTextAndSGROnly(capture)
        #expect(ANSIEscape.strip(capture).hasSuffix("\r\n" + String(repeating: "a", count: 80)))
    }

    @Test("A soft-wrapped line is captured as one line, its last row trimmed")
    func softWrappedLine() throws {
        let terminal = try CapturedTerminal(cols: 10, rows: 5)
        terminal.feed(String(repeating: "a", count: 25))

        // 25 columns across a 10-column terminal is one logical line, so a
        // capture that joined its rows with line endings would break it in
        // three, and one that padded its last row would add spaces the
        // session never wrote.
        let capture = terminal.capture()
        #expect(capture.components(separatedBy: "\r\n").count == 1, "the wrapped rows were separated")
        #expect(ANSIEscape.strip(capture) == String(repeating: "a", count: 25))
    }

    @Test("A wide character is captured once, not doubled by its second half")
    func wideCharacter() throws {
        let terminal = try CapturedTerminal()
        terminal.feed("日本語")
        #expect(ANSIEscape.strip(terminal.capture()) == "日本語")
    }

    @Test("A cell nobody wrote inside a row is captured as a space, not a NUL")
    func unwrittenCellIsASpace() throws {
        let terminal = try CapturedTerminal()
        // The cursor moves 11 columns without writing, so the row's first 11
        // cells were never written.
        terminal.feed("\u{1b}[11Chello")

        let capture = terminal.capture()
        #expect(!capture.unicodeScalars.contains { $0.value == 0 }, "an unwritten cell was captured as NUL")
        #expect(ANSIEscape.strip(capture) == String(repeating: " ", count: 11) + "hello")
    }

    @Test("A capture keeps the newest scrollback rows, up to its cap")
    func scrollbackIsCapped() throws {
        let terminal = try CapturedTerminal(rows: 5)
        for line in 1...40 { terminal.feed("line-\(line)\r\n") }

        let all = Self.lines(of: terminal.capture(maxScrollbackLines: 1_000))
        #expect(all == (1...40).map { "line-\($0)" })

        // Ten rows of scrollback and the five-row screen, less the blank row
        // the cursor sits on.
        let capped = Self.lines(of: terminal.capture(maxScrollbackLines: 10))
        #expect(capped == (27...40).map { "line-\($0)" })
    }

    // MARK: - Styles

    @Test("A plain cell is captured under a bare reset, and each style gets its own parameter",
          arguments: [
              ("\u{1b}[0m", "0"),
              ("\u{1b}[1m", "0;1"),
              ("\u{1b}[2m", "0;2"),
              ("\u{1b}[3m", "0;3"),
              ("\u{1b}[5m", "0;5"),
              ("\u{1b}[7m", "0;7"),
              ("\u{1b}[8m", "0;8"),
              ("\u{1b}[9m", "0;9"),
          ])
    func styleParameters(sgr: String, parameters: String) throws {
        #expect(try Self.captureOfOneCell(after: sgr) == "\u{1b}[\(parameters)mX\u{1b}[0m")
    }

    /// A palette index below 16 takes its 16-colour form, so 15 is bright
    /// white, `97`; from 16 on it takes the 256-colour form.
    @Test("A colour is captured in its shortest form, and the 256-colour range starts at 16",
          arguments: [
              ("\u{1b}[31m", "0;31"),
              ("\u{1b}[91m", "0;91"),
              ("\u{1b}[41m", "0;41"),
              ("\u{1b}[101m", "0;101"),
              ("\u{1b}[38;5;15m", "0;97"),
              ("\u{1b}[38;5;16m", "0;38;5;16"),
              ("\u{1b}[38;2;10;20;30;48;2;40;50;60m", "0;38;2;10;20;30;48;2;40;50;60"),
          ])
    func colourParameters(sgr: String, parameters: String) throws {
        #expect(try Self.captureOfOneCell(after: sgr) == "\u{1b}[\(parameters)mX\u{1b}[0m")
    }

    @Test("An underline's style and colour are captured")
    func underline() throws {
        #expect(try Self.captureOfOneCell(after: "\u{1b}[4:3m") == "\u{1b}[0;4:3mX\u{1b}[0m")
        #expect(try Self.captureOfOneCell(after: "\u{1b}[4m\u{1b}[58;2;1;2;3m")
                    == "\u{1b}[0;4;58;2;1;2;3mX\u{1b}[0m")
    }

    @Test("A capture fed into a fresh terminal captures the same", arguments: [
        "\u{1b}[1;4;38;5;200;48;2;9;8;7m",
        "\u{1b}[2;3;9;38;2;1;2;3m",
        "\u{1b}[7;31;42m",
        "\u{1b}[5;1;38;5;200m",
    ])
    func roundTrip(sgr: String) throws {
        let source = try CapturedTerminal()
        source.feed(sgr + "styled\u{1b}[0m plain")
        let capture = source.capture()

        let fresh = try CapturedTerminal()
        fresh.feed(capture)
        #expect(fresh.capture() == capture, "the round trip changed \(sgr.debugDescription)")
    }

    // MARK: - Support

    /// A headless libghostty terminal, the emulator the app's engine and the
    /// daemon's holder both capture from. It has no callbacks, so nothing it
    /// provokes goes anywhere.
    private final class CapturedTerminal {
        private let terminal: TBDGhosttyCore.GhosttyTerminal

        init(cols: Int = 80, rows: Int = 24) throws {
            terminal = try TBDGhosttyCore.GhosttyTerminal(
                cols: cols, rows: rows, scrollbackLines: 1_000, callbacks: GhosttyTerminalCallbacks())
        }

        func feed(_ text: String) {
            terminal.feed(Array(text.utf8)[...])
        }

        func capture(maxScrollbackLines: Int = 500) -> String {
            terminal.withLocked { GhosttyScreenProjection.styledCapture($0, maxScrollbackLines: maxScrollbackLines) }
        }
    }

    /// `count` numbered lines, each ending in a line feed, so the cursor ends
    /// on a blank row below the last of them.
    private static func numberedLines(_ count: Int) -> String {
        (1...count).map { "line \($0)\r\n" }.joined()
    }

    /// The capture's lines as a revive prints them, escapes taken out.
    private static func lines(of capture: String) -> [String] {
        ANSIEscape.strip(capture).components(separatedBy: "\r\n")
    }

    /// The capture of one `X` printed after `sgr`.
    private static func captureOfOneCell(after sgr: String) throws -> String {
        let terminal = try CapturedTerminal()
        terminal.feed(sgr + "X")
        return terminal.capture()
    }

    /// A capture's text with its SGR runs taken out holds nothing else a
    /// terminal acts on: no other escape and no control character but the
    /// `\r\n` that joins its rows. What `ANSIEscape.strip` leaves of it is
    /// then the text a revive prints, gaps and all.
    private static func expectTextAndSGROnly(
        _ capture: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let text = capture.replacingOccurrences(
            of: "\u{1b}\\[[0-9;:]*m", with: "", options: .regularExpression)
        let others = text.unicodeScalars.filter {
            ($0.value < 0x20 && $0 != "\r" && $0 != "\n") || $0.value == 0x7f
        }
        #expect(others.isEmpty, "the capture holds \(others.map { $0.value })",
                sourceLocation: sourceLocation)
    }
}
