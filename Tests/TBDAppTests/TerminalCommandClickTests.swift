import Foundation
import Testing
@testable import TBDApp
import TBDGhosttyCore
import TBDGhosttyTerminal

/// TBD's own ⌘-click matcher, which the engine runs on the pressed row, and TBD's link detection
/// (`TerminalLinkDetector`) as the libghostty engine reaches it. Rows are built the way the engine
/// hands them over: one character per column, `"\0"` for a cell with no text.
struct TerminalCommandClickTests {
    private let worktree = "/work/tree"

    /// `text` padded with empty cells to `columns`.
    private func row(_ text: String, columns: Int = 60) -> String {
        text + String(repeating: "\0", count: max(0, columns - text.count))
    }

    /// The column of the first character of `needle` in `text`, plus `offset`.
    private func column(of needle: String, in text: String, offset: Int = 0) throws -> Int {
        let range = try #require(text.range(of: needle), "\(needle) is not in \(text)")
        return text.distance(from: text.startIndex, to: range.lowerBound) + offset
    }

    private func target(
        _ text: String, at column: Int, existing: Set<String> = [], remoteURL: String? = nil
    ) -> TerminalCommandClick.Target? {
        TerminalCommandClick.target(
            row: row(text), column: column, worktreePath: worktree, remoteURL: remoteURL,
            isReadableFile: { existing.contains($0) })
    }

    // MARK: - Paths

    @Test func anAbsolutePathOpensTheFileAndASentencesFullStopIsNotPartOfIt() throws {
        let text = "see /srv/acme/notes.txt."
        let found = target(text, at: try column(of: "notes", in: text), existing: ["/srv/acme/notes.txt"])
        #expect(found == .file("/srv/acme/notes.txt"))
    }

    @Test func aRelativePathResolvesAgainstTheWorktree() throws {
        let text = "edited Sources/App/main.swift and more"
        let found = target(text, at: try column(of: "App", in: text), existing: ["/work/tree/Sources/App/main.swift"])
        #expect(found == .file("/work/tree/Sources/App/main.swift"))
    }

    @Test func aTildePathExpandsToHome() throws {
        let text = "wrote ~/acme/notes.txt"
        let expanded = NSString(string: "~/acme/notes.txt").expandingTildeInPath
        let found = target(text, at: try column(of: "acme", in: text), existing: [expanded])
        #expect(found == .file(expanded))
    }

    /// A colon, a quote, a bracket and a space are not path characters, so a `:line:col` suffix
    /// and the punctuation around a path end it. A click on the line number names no file.
    @Test func aLineSuffixAndPunctuationEndThePath() throws {
        let text = #"failed at ("Sources/App/main.swift:42:7")"#
        let existing: Set<String> = ["/work/tree/Sources/App/main.swift"]
        let onPath = target(text, at: try column(of: "main", in: text), existing: existing)
        #expect(onPath == .file("/work/tree/Sources/App/main.swift"))
        let onLine = target(text, at: try column(of: "42", in: text), existing: existing)
        #expect(onLine == nil)
    }

    @Test func aPathToNothingOpensNothing() throws {
        let text = "see /srv/acme/missing.txt"
        let found = target(text, at: try column(of: "missing", in: text))
        #expect(found == nil)
    }

    @Test func aClickOnSpaceOrPastTheRowOpensNothing() throws {
        let text = "see /srv/acme/notes.txt"
        let existing: Set<String> = ["/srv/acme/notes.txt"]
        let onSpace = target(text, at: 3, existing: existing)
        #expect(onSpace == nil)
        let pastTheRow = target(text, at: 200, existing: existing)
        #expect(pastTheRow == nil)
    }

    /// A character of two scalars before the path. Counting scalars instead of characters would
    /// put the click and the token out of step and, with the path at the row's end, step past it.
    @Test func aCharacterOfSeveralScalarsKeepsTheColumns() throws {
        let text = "cafe\u{301} /srv/acme/notes.txt"
        let found = TerminalCommandClick.target(
            row: text, column: try column(of: "notes", in: text), worktreePath: worktree, remoteURL: nil,
            isReadableFile: { $0 == "/srv/acme/notes.txt" })
        #expect(found == .file("/srv/acme/notes.txt"))
    }

    // MARK: - Pull requests

    @Test func aPullRequestNumberAnywhereOnTheRowOpensItsPage() throws {
        let found = target("merged in PR #42 today", at: 0, remoteURL: "git@github.com:acme/widgets.git")
        let expected = try #require(URL(string: "https://github.com/acme/widgets/pull/42"))
        #expect(found == .url(expected))
    }

    /// A row has `"\0"` where a cell holds nothing; the pattern reads it as a space.
    @Test func anEmptyCellBetweenPRAndItsNumberReadsAsASpace() throws {
        let link = TerminalCommandClick.pullRequestLink(in: row("PR\0#7"), remoteURL: "https://github.com/acme/widgets")
        #expect(link == "https://github.com/acme/widgets/pull/7")
    }

    @Test func aPullRequestNumberWithNoRemoteOpensNothing() {
        let found = target("merged in PR #42 today", at: 0)
        #expect(found == nil)
    }

    @Test func aFileWinsOverAPullRequestNumberOnTheSameRow() throws {
        let text = "PR #42 changed /srv/acme/notes.txt"
        let found = target(
            text, at: try column(of: "notes", in: text), existing: ["/srv/acme/notes.txt"],
            remoteURL: "git@github.com:acme/widgets.git")
        #expect(found == .file("/srv/acme/notes.txt"))
    }

    // MARK: - TBD's link detection, as the libghostty engine reaches it

    /// `rows` as the view hands them over, each padded with empty cells to `columns`. Row `n`'s
    /// wide characters end in the columns `spacerTails[n]` names.
    private func clicked(
        _ rows: [(String, Bool)], column: Int, row: Int, columns: Int, spacerTails: [IndexSet] = []
    ) -> GhosttyClickedText {
        GhosttyClickedText(
            rows: rows.enumerated().map { index, entry in
                GhosttyClickedText.Row(
                    text: self.row(entry.0, columns: columns), isWrapContinuation: entry.1,
                    spacerTailColumns: spacerTails.indices.contains(index) ? spacerTails[index] : [])
            },
            column: column, row: row, columns: columns)
    }

    @Test func aPrintedURLIsFound() throws {
        let text = "see https://example.com/acme now"
        let link = TerminalLinkDetector.link(in: clicked(
            [(text, false), ("", false)], column: try column(of: "example", in: text), row: 0, columns: 40))
        #expect(link == "https://example.com/acme")
    }

    @Test func plainWordsAreNotALink() {
        let link = TerminalLinkDetector.link(in: clicked(
            [("just some words", false)], column: 2, row: 0, columns: 40))
        #expect(link == nil)
    }

    /// The seam falls on an `é`, which the rule for joining rows a program did not wrap refuses to
    /// join across, so the path is found whole only from the wrap itself: the continuation row
    /// alone holds no path.
    @Test func aSoftWrappedPathIsFoundWholeFromEitherRow() throws {
        let path = "/srv/acme/notes-caf\u{E9}-final.txt"
        let upper = String(path.prefix(20))
        let lower = String(path.dropFirst(20))
        let seamIsTheAccent = upper.last == "\u{E9}"
        try #require(seamIsTheAccent, "the seam is not on the é: \(upper)")
        let wrapped = [(upper, false), (lower, true), ("", false)]
        let fromBelow = TerminalLinkDetector.link(in: clicked(wrapped, column: 2, row: 1, columns: 20))
        #expect(fromBelow == path)
        let fromAbove = TerminalLinkDetector.link(in: clicked(wrapped, column: 3, row: 0, columns: 20))
        #expect(fromAbove == path)

        // Control: the same rows, not wrapped.
        let unwrapped = [(upper, false), (lower, false), ("", false)]
        let belowAlone = TerminalLinkDetector.link(in: clicked(unwrapped, column: 2, row: 1, columns: 20))
        #expect(belowAlone == nil)
    }

    /// The second half of a wide character holds no text and is read as nothing, so the URL after
    /// two wide characters starts where it did on the screen. Pressed on the URL's first column,
    /// which a shift to the right would leave on the space before it.
    @Test func wideCharactersKeepTheColumnsOfWhatFollows() throws {
        let text = "\u{65E5}\0\u{672C}\0 https://example.com/acme"
        let link = TerminalLinkDetector.link(in: clicked(
            [(text, false)], column: try column(of: "https", in: text), row: 0, columns: 40,
            spacerTails: [[1, 3]]))
        #expect(link == "https://example.com/acme")
    }

    @Test func aPressOutsideTheRowsFindsNothing() {
        let rows = [("see https://example.com/acme now", false)]
        let belowTheRows = TerminalLinkDetector.link(in: clicked(rows, column: 8, row: 3, columns: 40))
        #expect(belowTheRows == nil)
        let pastTheColumns = TerminalLinkDetector.link(in: clicked(rows, column: 40, row: 0, columns: 40))
        #expect(pastTheColumns == nil)
    }

    // MARK: - The cells a link covers, for the ⌘-hover underline

    @Test func aPrintedURLCoversItsOwnCells() throws {
        let text = "see https://example.com/acme now"
        let link = TerminalLinkDetector.textLink(in: clicked(
            [(text, false)], column: try column(of: "example", in: text), row: 0, columns: 40))
        #expect(link == GhosttyTextLink(text: "https://example.com/acme", spans: [.init(row: 0, columns: 4..<28)]))
    }

    @Test func plainWordsCoverNoCells() {
        let link = TerminalLinkDetector.textLink(in: clicked(
            [("just some words", false)], column: 2, row: 0, columns: 40))
        #expect(link == nil)
    }

    /// The URL runs past the end of the first row and on at the start of the second.
    @Test func aSoftWrappedURLCoversBothRowsFromEither() {
        let wrapped = [("see https://example.", false), ("com/acme/wrapped now", true), ("", false)]
        let expected = GhosttyTextLink(
            text: "https://example.com/acme/wrapped",
            spans: [.init(row: 0, columns: 4..<20), .init(row: 1, columns: 0..<16)])
        let fromBelow = TerminalLinkDetector.textLink(in: clicked(wrapped, column: 2, row: 1, columns: 20))
        #expect(fromBelow == expected)
        let fromAbove = TerminalLinkDetector.textLink(in: clicked(wrapped, column: 6, row: 0, columns: 20))
        #expect(fromAbove == expected)
    }

    /// A program that wraps its own lines ends the row with a newline and indents the next. The two
    /// rows are joined when the first row's text reaches near its end. The indent is not the link's.
    @Test func aURLItsProgramWrappedCoversBothRowsFromEither() {
        let wrapped = [("see https://example.com/", false), ("  acme/wrapped now", false), ("", false)]
        let expected = GhosttyTextLink(
            text: "https://example.com/acme/wrapped",
            spans: [.init(row: 0, columns: 4..<24), .init(row: 1, columns: 2..<14)])
        let fromBelow = TerminalLinkDetector.textLink(in: clicked(wrapped, column: 5, row: 1, columns: 24))
        #expect(fromBelow == expected)
        let fromAbove = TerminalLinkDetector.textLink(in: clicked(wrapped, column: 10, row: 0, columns: 24))
        #expect(fromAbove == expected)
    }

    /// The same URL ends one row and starts the next, rows that are not joined: the first row's
    /// text stops short of the end. Each is a link of its own.
    @Test func theSameURLOnTheNextRowIsAnotherLink() {
        let url = "https://example.com/acme"
        let rows = [("see \(url)", false), ("\(url) again", false), ("", false)]
        let upper = TerminalLinkDetector.textLink(in: clicked(rows, column: 10, row: 0, columns: 40))
        #expect(upper == GhosttyTextLink(text: url, spans: [.init(row: 0, columns: 4..<28)]))
        let lower = TerminalLinkDetector.textLink(in: clicked(rows, column: 10, row: 1, columns: 40))
        #expect(lower == GhosttyTextLink(text: url, spans: [.init(row: 1, columns: 0..<24)]))
    }

    /// Two wide characters before the URL take two columns each, so its cells are the screen's.
    @Test func wideCharactersLeaveTheLinksCellsWhereTheyAreOnScreen() throws {
        let text = "\u{65E5}\0\u{672C}\0 https://example.com/acme"
        let link = TerminalLinkDetector.textLink(in: clicked(
            [(text, false)], column: try column(of: "https", in: text), row: 0, columns: 40,
            spacerTails: [[1, 3]]))
        #expect(link == GhosttyTextLink(text: "https://example.com/acme", spans: [.init(row: 0, columns: 5..<29)]))
    }

    /// A URL that ends in a wide character covers both halves of it, and a hover on the second
    /// half finds it. Read as an empty cell, the second half would be past the row's text, and
    /// the link would stop a column short.
    @Test func aURLEndingInAWideCharacterCoversBothItsHalves() {
        let rows = [("see https://example.com/\u{65E5}\0", false)]
        let expected = GhosttyTextLink(text: "https://example.com/\u{65E5}", spans: [.init(row: 0, columns: 4..<26)])
        let onTheURL = TerminalLinkDetector.textLink(in: clicked(
            rows, column: 10, row: 0, columns: 40, spacerTails: [[25]]))
        #expect(onTheURL == expected)
        let onTheSecondHalf = TerminalLinkDetector.textLink(in: clicked(
            rows, column: 25, row: 0, columns: 40, spacerTails: [[25]]))
        #expect(onTheSecondHalf == expected)

        // Control: the same row with no wide character marked.
        let unmarked = TerminalLinkDetector.textLink(in: clicked(rows, column: 25, row: 0, columns: 40))
        #expect(unmarked == nil)
    }

    /// The hover asks about every cell the pointer crosses. One line is built once, whatever is
    /// asked about it, and a screen that changed is read again rather than answered from the old
    /// one.
    @Test func hoverLinksBuildsEachLineOnce() {
        let hover = TerminalLinkDetector.HoverLinks()
        let screen = [("see https://example.com/acme and /srv/acme/notes.txt", false)]
        let url = hover.textLink(in: clicked(screen, column: 10, row: 0, columns: 60))
        #expect(url == GhosttyTextLink(text: "https://example.com/acme", spans: [.init(row: 0, columns: 4..<28)]))
        let sameURL = hover.textLink(in: clicked(screen, column: 20, row: 0, columns: 60))
        #expect(sameURL == url)
        let path = hover.textLink(in: clicked(screen, column: 40, row: 0, columns: 60))
        #expect(path == GhosttyTextLink(text: "/srv/acme/notes.txt", spans: [.init(row: 0, columns: 33..<52)]))
        let between = hover.textLink(in: clicked(screen, column: 30, row: 0, columns: 60))
        #expect(between == nil)
        #expect(hover.linesBuilt == 1)

        let changed = hover.textLink(in: clicked([("see nothing here", false)], column: 10, row: 0, columns: 60))
        #expect(changed == nil)
        #expect(hover.linesBuilt == 2)
    }

    /// A line of 20,000 characters, soft-wrapped over 200 rows, with a URL crossing a row end in the
    /// middle. The line is built once, from any of its rows, and serves a hover anywhere on it.
    @Test func aLinkOnALongLineIsFoundFromOneBuildOfTheLine() throws {
        let url = "https://example.com/acme"
        let columns = 100
        // The URL starts 10,090 characters in, at column 90 of row 100, and runs on into row 101.
        let text = String(repeating: "word ", count: 2_018) + url + " " + String(repeating: "word ", count: 1_977)
        let characters = Array(text)
        try #require(characters.count == 20_000)
        let rows = (0..<200).map { index in
            (String(characters[(index * columns)..<((index + 1) * columns)]), index > 0)
        }
        let hover = TerminalLinkDetector.HoverLinks()
        let expected = GhosttyTextLink(
            text: url, spans: [.init(row: 100, columns: 90..<100), .init(row: 101, columns: 0..<14)])

        let fromBelow = hover.textLink(in: clicked(rows, column: 5, row: 101, columns: columns))
        #expect(fromBelow == expected)
        let fromAbove = hover.textLink(in: clicked(rows, column: 95, row: 100, columns: columns))
        #expect(fromAbove == expected)
        let onAWord = hover.textLink(in: clicked(rows, column: 2, row: 0, columns: columns))
        #expect(onAWord == nil)
        #expect(hover.linesBuilt == 1)
    }

    /// A letter outside ASCII is one column wide unless it is a wide character. At the end of a
    /// link with nothing written after it, the empty cell after it is no part of the link, so the
    /// hover there finds nothing.
    @Test func aNarrowAccentedLetterEndsItsLinkAtItsOwnCell() {
        let url = "https://fr.wikipedia.org/wiki/Caf\u{E9}"
        let screen = [("see \(url)", false), ("next", false)]
        let hover = TerminalLinkDetector.HoverLinks()
        let link = hover.textLink(in: clicked(screen, column: 10, row: 0, columns: 60))
        #expect(link == GhosttyTextLink(text: url, spans: [.init(row: 0, columns: 4..<38)]))
        let pastTheAccent = hover.textLink(in: clicked(screen, column: 38, row: 0, columns: 60))
        #expect(pastTheAccent == nil)
    }

    /// A soft-wrapped row is read from its first cell that is not blank, as a row an editor's hard
    /// wrap joins is, so the indent is not part of the link, and its cells start after it.
    @Test func aSoftWrappedRowIsReadFromItsFirstCharacter() {
        let wrapped = [("see https://example.", false), ("  com/acme now", true)]
        let link = TerminalLinkDetector.textLink(in: clicked(wrapped, column: 4, row: 1, columns: 20))
        #expect(link == GhosttyTextLink(
            text: "https://example.com/acme", spans: [.init(row: 0, columns: 4..<20), .init(row: 1, columns: 2..<10)]))
    }

    // MARK: - The pattern's edges

    /// A match right after a `$` is a shell variable's value, not a path, so it is no link. A
    /// variable that names a directory starts a path that is.
    @Test func aMatchAfterADollarSignIsNotALink() {
        let positional = TerminalLinkDetector.textLink(in: clicked(
            [("run $1/notes.txt now", false)], column: 8, row: 0, columns: 40))
        #expect(positional == nil)

        // Control: `$HOME/` is a path's start, `$` and all.
        let variable = TerminalLinkDetector.textLink(in: clicked(
            [("run $HOME/notes.txt now", false)], column: 12, row: 0, columns: 40))
        #expect(variable == GhosttyTextLink(text: "$HOME/notes.txt", spans: [.init(row: 0, columns: 4..<19)]))
    }

    /// A URL stops before a comma or full stop that ends it, and a path before a colon, after a
    /// line number or not.
    @Test func trailingPunctuationIsNotPartOfTheLink() {
        func link(_ text: String) -> GhosttyTextLink? {
            TerminalLinkDetector.textLink(in: clicked([(text, false)], column: 8, row: 0, columns: 60))
        }
        let url = GhosttyTextLink(text: "https://example.com/acme", spans: [.init(row: 0, columns: 4..<28)])
        #expect(link("see https://example.com/acme, then") == url)
        #expect(link("see https://example.com/acme.") == url)
        #expect(link("at /srv/acme/notes.txt: error")
            == GhosttyTextLink(text: "/srv/acme/notes.txt", spans: [.init(row: 0, columns: 3..<22)]))
        #expect(link("at /srv/acme/notes.txt:42: error")
            == GhosttyTextLink(text: "/srv/acme/notes.txt:42", spans: [.init(row: 0, columns: 3..<25)]))
    }

    /// A word in brackets right after a URL character, as a wiki page names a sense, is part of
    /// the URL. A bracket around the URL is not.
    @Test func aBracketedWordSuffixIsPartOfTheURL() {
        let suffixed = TerminalLinkDetector.textLink(in: clicked(
            [("see https://en.wikipedia.org/wiki/Rust_(programming_language) now", false)],
            column: 40, row: 0, columns: 80))
        #expect(suffixed == GhosttyTextLink(
            text: "https://en.wikipedia.org/wiki/Rust_(programming_language)", spans: [.init(row: 0, columns: 4..<61)]))

        // Control: the closing bracket of a URL in brackets.
        let bracketed = TerminalLinkDetector.textLink(in: clicked(
            [("(see https://example.com/acme)", false)], column: 10, row: 0, columns: 80))
        #expect(bracketed == GhosttyTextLink(text: "https://example.com/acme", spans: [.init(row: 0, columns: 5..<29)]))
    }

    /// Text that a pattern with nested quantifiers backtracks over for minutes: a URL followed by
    /// a run of full stops, and a bracket that never closes. Both answer at once.
    @Test func textThatCouldBacktrackAnswersAtOnce() {
        let dotted = TerminalLinkDetector.textLink(in: clicked(
            [("see https://example.com/a/b/c" + String(repeating: ".", count: 40) + " now", false)],
            column: 10, row: 0, columns: 120))
        #expect(dotted == GhosttyTextLink(text: "https://example.com/a/b/c", spans: [.init(row: 0, columns: 4..<29)]))
        let unclosed = TerminalLinkDetector.textLink(in: clicked(
            [("see https://[" + String(repeating: "0", count: 60) + " now", false)],
            column: 10, row: 0, columns: 120))
        #expect(unclosed == nil)
    }
}
