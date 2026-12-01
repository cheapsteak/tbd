// Adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza) b4db5b0, Terminal.swift link matching; the pattern is Ghostty's (MIT).
import Foundation
import TBDGhosttyCore
import TBDGhosttyTerminal

/// URL and path detection in plain text, for the libghostty engine, which has none of its own: the
/// link a ⌘-click opens and the cells a ⌘-hover underlines, soft-wrapped across rows or not.
///
/// The rows the view hands over (`GhosttyClickedText`) are read as lines. A row's line is the row
/// with every row a soft wrap joins to it. A row no soft wrap joins is read with the rows an
/// editor's hard wrap seems to continue it into (`canJoin(upper:lower:)`). Ghostty's URL and path
/// pattern runs over the line's text, and the first match that covers the cell is the link, cut
/// into one span per row.
enum TerminalLinkDetector {
    /// The link under the pressed cell of `clicked`, or nil.
    static func link(in clicked: GhosttyClickedText) -> String? {
        textLink(in: clicked)?.text
    }

    /// The link under the hovered cell of `hovered`, with the cells it covers, or nil. Rows are
    /// those of `hovered.rows`.
    static func textLink(in hovered: GhosttyClickedText) -> GhosttyTextLink? {
        guard let screen = Screen(rows: hovered.rows, columns: hovered.columns),
              screen.holds(column: hovered.column, row: hovered.row) else { return nil }
        let line = screen.line(rows: screen.lineRows(around: hovered.row))
        return screen.link(column: hovered.column, row: hovered.row, in: line)
    }

    // MARK: - The pattern

    /// Ghostty's URL and path pattern, in ICU's syntax, which `NSRegularExpression` speaks: its
    /// lookbehinds run as written, and ICU's `\w` takes in letters outside ASCII. Three branches:
    /// a URL with a scheme, a rooted or relative path, and a bare relative path with a dot in it.
    private static let pattern: NSRegularExpression = {
        let urlSchemes = #"https?://|mailto:|ftp://|file:|ssh:|git://|ssh://|tel:|magnet:|ipfs://|ipns://|gemini://|gopher://|news:"#
        // `\[[:0-9a-fA-F]+(?:[:0-9a-fA-F]*)+\]` would accept the same text, but its nested
        // quantifier backtracks exponentially on a bracket that never closes: 41 characters of
        // `https://[aaa…` take minutes.
        let ipv6URLPattern = #"(?:\[[:0-9a-fA-F]+\](?::[0-9]+)?)"#
        let schemeURLChars = #"[\w\-.~:/?#@!$&*+,;=%]"#
        let pathChars = #"[\w\-.~:\/?#@!$&*+;=%]"#
        let noTrailingPunctuation = #"(?<![,.])"#
        let noTrailingColon = #"(?<!:)"#
        let trailingSpacesAtEOL = #"(?: +(?= *$))?"#
        let dottedPathLookahead = #"(?=[\w\-.~:\/?#@!$&*+;=%]*\.)"#
        let nonDottedPathLookahead = #"(?![\w\-.~:\/?#@!$&*+;=%]*\.)"#
        let dottedPathSpaceSegments = #"(?:(?<!:) (?!\w+:\/\/)[\w\-.~:\/?#@!$&*+;=%]*[\/.])*"#
        let anyPathSpaceSegments = #"(?:(?<!:) (?!\w+:\/\/)[\w\-.~:\/?#@!$&*+;=%]+)*"#

        // A URL's body takes one token per repetition: an IPv6 literal, or one URL character with
        // an optional bracketed word after it. A body of `(?:IPV6|CHARS+SUFFIX?)+` nests a `+` in
        // a `+`, and a URL ending in a run of `.` or `,`, which `noTrailingPunctuation` rejects at
        // every end, then tries every way of splitting the run: 17 dots after a URL take over a
        // second. One token per repetition also keeps a suffix on the character before it, and
        // keeps an IPv6 literal with a port from taking in bracketed text after it.
        let bracketedWordSuffix = #"(?:[\(\[]\w*[\)\]])"#
        let schemeURLToken =
            "(?:" + ipv6URLPattern + "|" +
            schemeURLChars + "(?:" + bracketedWordSuffix + ")?)"
        let schemeURLBranch =
            "(?:" + urlSchemes + ")" +
            schemeURLToken + "+" +
            noTrailingPunctuation

        let rootedOrRelativePathPrefix = #"(?:\.\.\/|\.\/|(?<!\w)~\/|(?:[\w][\w\-.]*\/)*(?<!\w)\$[A-Za-z_]\w*\/|\.[\w][\w\-.]*\/|(?<![\w~\/])\/(?!\/))"#
        let rootedOrRelativePathBranch =
            rootedOrRelativePathPrefix +
            "(?:" +
            dottedPathLookahead +
            pathChars + "+" +
            dottedPathSpaceSegments +
            noTrailingColon +
            trailingSpacesAtEOL +
            "|" +
            nonDottedPathLookahead +
            pathChars + "+" +
            anyPathSpaceSegments +
            noTrailingColon +
            trailingSpacesAtEOL +
            ")"

        // Ghostty also refuses a bare path after `$` and digits, with `(?<!\$\d*)`, a lookbehind
        // of no fixed length that ICU cannot take. `linkRanges(in:units:)` drops every match that
        // follows a `$` instead.
        let bareRelativePathPrefix = #"(?<!\w)[\w][\w\-.]*\/"#
        let bareRelativePathBranch =
            dottedPathLookahead +
            bareRelativePathPrefix +
            pathChars + "+" +
            dottedPathSpaceSegments +
            noTrailingColon +
            trailingSpacesAtEOL

        let pattern = schemeURLBranch + "|" + rootedOrRelativePathBranch + "|" + bareRelativePathBranch
        // A constant pattern: every test that finds a link compiles it.
        return try! NSRegularExpression(pattern: pattern)
    }()

    /// The characters an editor's hard wrap may leave either side of a row end inside a link.
    private static let continuationCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~:/?#[]@!$&*+,;=%()")

    private static let dollar = UInt16(UInt8(ascii: "$"))

    /// The links in `text`, whose UTF-16 code units are `units`, in order, as ranges of those
    /// units: every match of the pattern that is not empty and does not follow a `$`.
    private static func linkRanges(in text: String, units: [UInt16]) -> [Range<Int>] {
        pattern.matches(in: text, range: NSRange(location: 0, length: units.count)).compactMap { match in
            let range = match.range.location..<NSMaxRange(match.range)
            guard !range.isEmpty, range.lowerBound == 0 || units[range.lowerBound - 1] != dollar else { return nil }
            return range
        }
    }

    // MARK: - A screen's rows

    /// The rows of one screen, cell by cell.
    struct Screen {
        let rows: [GhosttyClickedText.Row]
        let columns: Int
        /// Each row's characters, `columns` of them, `"\0"` for a cell with no text.
        private let cells: [[Character]]

        /// nil for a screen with no rows or no columns.
        init?(rows: [GhosttyClickedText.Row], columns: Int) {
            guard columns > 0, !rows.isEmpty else { return nil }
            self.rows = rows
            self.columns = columns
            cells = rows.map { row in
                let characters = Array(row.text.prefix(columns))
                return characters + repeatElement("\0", count: columns - characters.count)
            }
        }

        func holds(column: Int, row: Int) -> Bool {
            rows.indices.contains(row) && (0..<columns).contains(column)
        }

        /// The rows read as one line with `row`: the rows soft wraps join to it, or, when none
        /// does, the rows above and below that `canJoin(upper:lower:)` joins on to it.
        func lineRows(around row: Int) -> ClosedRange<Int> {
            var top = row
            while top > 0, rows[top].isWrapContinuation { top -= 1 }
            var bottom = row
            while bottom + 1 < rows.count, rows[bottom + 1].isWrapContinuation { bottom += 1 }
            guard top == row, bottom == row else { return top...bottom }
            while top > 0, canJoin(upper: top - 1, lower: top) { top -= 1 }
            while bottom + 1 < rows.count, canJoin(upper: bottom, lower: bottom + 1) { bottom += 1 }
            return top...bottom
        }

        /// The line `lineRows` names, its text and the cell each character is in.
        ///
        /// Each row is read up to its last character. A row that continues the one above it, by a
        /// soft wrap or a hard one, is read from its first character that is not blank, so an
        /// indent is not part of the line. A cell with no text reads as a space, and the second
        /// half of a wide character as nothing.
        func line(rows lineRows: ClosedRange<Int>) -> Line {
            var line = Line(rows: lineRows)
            for row in lineRows {
                let end = textEnd(ofRow: row)
                guard end > 0 else { continue }
                let continues = row > lineRows.lowerBound
                    && (rows[row].isWrapContinuation || canJoin(upper: row - 1, lower: row))
                let start = continues ? firstTextColumn(ofRow: row, before: end) : 0
                guard start < end else { continue }
                line.content[row] = start..<end
                for column in start..<end {
                    guard let character = lineCharacter(column: column, row: row) else { continue }
                    line.append(character, in: Line.Cell(row: row, column: column, width: width(column: column, row: row)))
                }
            }
            line.findLinks()
            return line
        }

        /// The link in `line` that covers the cell at `column`, `row`, or nil. A press on the
        /// second half of a wide character is a press on the character.
        func link(column: Int, row: Int, in line: Line) -> GhosttyTextLink? {
            line.link(column: isSpacerTail(column: column, row: row) ? column - 1 : column, row: row)
        }

        // MARK: Joining rows an editor wrapped

        /// Whether `lower` reads as the continuation of `upper` that an editor or a TUI wrapped
        /// onto a row of its own: `upper`'s text reaches its last fifth (its last two columns, on
        /// a grid narrower than ten), both rows have a link character either side of the row end,
        /// and a link crosses the row end when the two are joined.
        private func canJoin(upper: Int, lower: Int) -> Bool {
            guard let upperEdges = edges(ofRow: upper), let lowerEdges = edges(ofRow: lower),
                  upperEdges.lastColumn >= max(0, columns - max(2, columns / 5)),
                  Self.mayContinue(upperEdges.last), Self.mayContinue(lowerEdges.first) else { return false }
            return seamHoldsLink(
                upper: upper, lower: lower, upperLastColumn: upperEdges.lastColumn,
                lowerFirstColumn: lowerEdges.firstColumn)
        }

        private static func mayContinue(_ character: Character) -> Bool {
            character.unicodeScalars.allSatisfy { TerminalLinkDetector.continuationCharacters.contains($0) }
        }

        /// Whether a link crosses the row end when the end of `upper`'s text, up to 96 columns
        /// of it, runs on into the start of `lower`'s, up to 96 columns of it.
        private func seamHoldsLink(upper: Int, lower: Int, upperLastColumn: Int, lowerFirstColumn: Int) -> Bool {
            let upperEnd = min(columns, upperLastColumn + 1)
            let upperText = text(ofRow: upper, columns: max(0, upperEnd - 96)..<upperEnd)
            let lowerEnd = textEnd(ofRow: lower)
            guard !upperText.isEmpty, lowerFirstColumn < lowerEnd else { return false }
            let lowerText = text(ofRow: lower, columns: lowerFirstColumn..<min(lowerEnd, lowerFirstColumn + 96))
            guard !lowerText.isEmpty else { return false }
            let joined = upperText + lowerText
            let seam = upperText.utf16.count
            return TerminalLinkDetector.linkRanges(in: joined, units: Array(joined.utf16)).contains {
                $0.lowerBound < seam && $0.upperBound > seam
            }
        }

        /// The first and last cells of `row` that show a character that is not blank, and those
        /// characters. nil for a row with none.
        private func edges(ofRow row: Int) -> (firstColumn: Int, first: Character, lastColumn: Int, last: Character)? {
            let end = textEnd(ofRow: row)
            guard let first = (0..<end).first(where: { showsText(column: $0, row: row) }),
                  let last = (first..<end).last(where: { showsText(column: $0, row: row) }),
                  let firstCharacter = character(column: first, row: row),
                  let lastCharacter = character(column: last, row: row) else { return nil }
            return (first, firstCharacter, last, lastCharacter)
        }

        /// `row`'s characters in `range`, as a line reads them (`lineCharacter(column:row:)`).
        private func text(ofRow row: Int, columns range: Range<Int>) -> String {
            String(range.clamped(to: 0..<columns).compactMap { lineCharacter(column: $0, row: row) })
        }

        // MARK: Cells

        /// The column after `row`'s last character, past the second half of a wide one, or 0 for
        /// a row with none.
        private func textEnd(ofRow row: Int) -> Int {
            guard let last = cells[row].lastIndex(where: { $0 != "\0" }) else { return 0 }
            return min(columns, last + width(column: last, row: row))
        }

        /// The first column before `end` that shows a character that is not blank, or `end`.
        private func firstTextColumn(ofRow row: Int, before end: Int) -> Int {
            (0..<end).first { showsText(column: $0, row: row) } ?? end
        }

        private func showsText(column: Int, row: Int) -> Bool {
            character(column: column, row: row).map { !$0.isWhitespace } ?? false
        }

        /// The character the cell adds to a line's text: its own, or a space for a cell with no
        /// text. nil for the second half of a wide character, which adds nothing.
        private func lineCharacter(column: Int, row: Int) -> Character? {
            if isSpacerTail(column: column, row: row) { return nil }
            let character = cells[row][column]
            return character == "\0" ? " " : character
        }

        /// The character the cell shows: its own, or the wide character it is the second half
        /// of. nil for a cell with no text.
        private func character(column: Int, row: Int) -> Character? {
            let character = cells[row][column]
            if character != "\0" { return character }
            if column > 0, isWide(column: column - 1, row: row), cells[row][column - 1] != "\0" {
                return cells[row][column - 1]
            }
            return nil
        }

        /// Whether the cell holds the first half of a wide character.
        private func isWide(column: Int, row: Int) -> Bool {
            rows[row].spacerTailColumns.contains(column + 1)
        }

        /// Whether the cell is the second half of a wide character, which holds no text of its own.
        private func isSpacerTail(column: Int, row: Int) -> Bool {
            column > 0 && cells[row][column] == "\0" && isWide(column: column - 1, row: row)
        }

        /// How many columns the character in the cell takes: two for a wide one.
        private func width(column: Int, row: Int) -> Int {
            isWide(column: column, row: row) ? 2 : 1
        }
    }

    // MARK: - A line

    /// Rows read as one line: its text, the cell each character is in, and the links in it.
    struct Line {
        /// A character's cell.
        struct Cell {
            let row: Int
            let column: Int
            /// Two for a wide character, one otherwise.
            let width: Int

            /// The columns the character takes.
            var columns: Range<Int> { column..<(column + width) }
        }

        /// The rows the line was read from.
        let rows: ClosedRange<Int>
        /// The columns read from each row that adds text to the line.
        fileprivate var content: [Int: Range<Int>] = [:]
        private var text = ""
        /// Each character's cell, in the order of the text.
        private var cells: [Cell] = []
        /// For each UTF-16 code unit of the text, the index in `cells` of its character.
        private var cellOfUnit: [Int] = []
        /// The text's UTF-16 code units, which the pattern's ranges count in.
        private var units: [UInt16] = []
        /// The links in the text, in order, as ranges of `units`.
        private var links: [Range<Int>] = []

        fileprivate init(rows: ClosedRange<Int>) {
            self.rows = rows
        }

        fileprivate mutating func append(_ character: Character, in cell: Cell) {
            cellOfUnit.append(contentsOf: repeatElement(cells.count, count: character.utf16.count))
            cells.append(cell)
            text.append(character)
        }

        fileprivate mutating func findLinks() {
            units = Array(text.utf16)
            links = TerminalLinkDetector.linkRanges(in: text, units: units)
        }

        /// The first link that covers the cell at `column`, `row`, with the cells it covers on
        /// each row, or nil. The cell must hold part of the line's text.
        fileprivate func link(column: Int, row: Int) -> GhosttyTextLink? {
            guard content[row]?.contains(column) == true else { return nil }
            for range in links {
                let linkCells = cells[cellOfUnit[range.lowerBound]...cellOfUnit[range.upperBound - 1]]
                guard linkCells.contains(where: { $0.row == row && $0.columns.contains(column) }) else { continue }
                return GhosttyTextLink(text: String(decoding: units[range], as: UTF16.self), spans: Self.spans(of: linkCells))
            }
            return nil
        }

        /// `cells` as spans, one per row, top row first.
        private static func spans(of cells: ArraySlice<Cell>) -> [GhosttyTextLink.Span] {
            var spans: [Int: Range<Int>] = [:]
            for cell in cells {
                if let span = spans[cell.row] {
                    spans[cell.row] = min(span.lowerBound, cell.columns.lowerBound)..<max(span.upperBound, cell.columns.upperBound)
                } else {
                    spans[cell.row] = cell.columns
                }
            }
            return spans.sorted { $0.key < $1.key }.map { GhosttyTextLink.Span(row: $0.key, columns: $0.value) }
        }
    }

    // MARK: - The ⌘-hover's lookups

    /// The ⌘-hover's lookups for one terminal. A hover asks about every cell the pointer crosses,
    /// so the lines built from the screen last read are kept: a line is built, and the pattern run
    /// over it, once for all its cells, until the screen changes.
    final class HoverLinks {
        private var screen: Screen?
        private var lines: [Line] = []
        /// How many lines have been built. Tests only.
        private(set) var linesBuilt = 0

        init() {}

        /// `TerminalLinkDetector.textLink(in:)`, from the lines kept where it can be.
        func textLink(in hovered: GhosttyClickedText) -> GhosttyTextLink? {
            if screen?.columns != hovered.columns || screen?.rows != hovered.rows {
                screen = Screen(rows: hovered.rows, columns: hovered.columns)
                lines = []
            }
            guard let screen, screen.holds(column: hovered.column, row: hovered.row) else { return nil }
            let lineRows = screen.lineRows(around: hovered.row)
            let line: Line
            if let built = lines.first(where: { $0.rows == lineRows }) {
                line = built
            } else {
                line = screen.line(rows: lineRows)
                lines.append(line)
                linesBuilt += 1
            }
            return screen.link(column: hovered.column, row: hovered.row, in: line)
        }
    }
}
