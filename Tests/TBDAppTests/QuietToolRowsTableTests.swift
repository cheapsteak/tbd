import AppKit
import SwiftUI
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

/// Tier 2 (offscreen AppKit). The "Quieter tool rows" setting in the table
/// (`docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.4, §4.6): a quiet
/// activity row's exact height is its style's line height, the estimate
/// agrees with it so no row corrects on realize, and a change of the setting
/// re-measures every activity row — including a lone row whose node is the
/// same under both styles — while a scrolled-up reader's row stays put.
///
/// The scene tests build the production coordinator in `TableTranscriptScene`
/// and hand the main actor back between rows and settle turns
/// (`settleYielding()`), as `TableTranscriptPaneTests` does.
@Suite("Quiet tool rows: table heights")
@MainActor
struct QuietToolRowsTableTests {
    private typealias Coordinator = TableTranscriptView.Coordinator

    private static var quietHeight: CGFloat { Coordinator.activityRowHeight(style: .quiet) }
    private static var chromeHeight: CGFloat { Coordinator.activityRowHeight(style: .chrome) }

    // MARK: Height maths

    @Test("a quiet row is the chrome row less 2 pt top and 2 pt bottom")
    func quietRowIsFourPointsShorter() {
        #expect(Self.chromeHeight - Self.quietHeight == 4)
        #expect(Self.quietHeight >= 14 + 4, "the row must still fit the 14 pt icon and its insets")
    }

    @Test("the estimate is the exact height of every activity kind, in both styles", arguments: [true, false])
    func estimateMatchesTheStyle(quiet: Bool) throws {
        let nodes = QuietToolRowsFormatterTests.chromeKindNodes + [
            TranscriptRenderNode.makeSubagentSummary(id: "p1#subagent", count: 2, agentType: nil)
        ]
        for node in nodes {
            let presentation = try #require(ActivityRowFormatter.presentation(for: node, quiet: quiet))
            let exact = Coordinator.activityRowHeight(style: presentation.style)
            let estimate = Coordinator.estimate(for: node, width: TableTranscriptScene.width, quiet: quiet)
            #expect(estimate == exact, "\(node.id): estimate \(estimate) vs exact \(exact)")
        }
        // The default argument is the chrome style the existing callers mean.
        let bash = QuietToolRowsFormatterTests.chromeKindNodes[0]
        #expect(Coordinator.estimate(for: bash, width: TableTranscriptScene.width) == Self.chromeHeight)
    }

    // MARK: Realized rows

    @Test("quiet activity rows realize at the height the table lays them out at")
    func quietRowsRealizeAtTheirMeasuredHeight() async throws {
        let suite = TestDefaultsSuite("quiet-rows-realize")
        defer { suite.tearDown() }
        let appState = AppState(userDefaults: suite.defaults)

        let nodes = Self.groupedNodes(quiet: true)
        let scene = TableTranscriptScene(items: Self.groupedItems, appState: appState, nodes: nodes)
        defer { withExtendedLifetime(scene.coordinator) {} }
        // As `makeNSView` seeds it before the first measurement.
        scene.coordinator.quietToolRows = true
        await scene.primeYielding(nodes: nodes, quietToolRows: true)

        let activityRows = Self.activityRows(in: nodes)
        #expect(activityRows.count >= 5, "fixture must hold a group title, members and lone rows")
        for row in activityRows {
            let cell = try #require(
                scene.coordinator.tableView(scene.tableView, viewFor: nil, row: row) as? ActivityRowCellView,
                "row \(row) (\(nodes[row].id)) must be a native activity cell")
            #expect(cell.realizedContentHeight == Self.quietHeight, "\(nodes[row].id)")
            #expect(scene.coordinator.tableView(scene.tableView, heightOfRow: row) == Self.quietHeight,
                    "\(nodes[row].id)")
            await Task.yield()
        }
        await scene.settleYielding()
        try scene.requireDelegateRowHeights()
        let spacing = scene.tableView.intercellSpacing.height
        for row in activityRows {
            #expect(scene.tableView.rect(ofRow: row).height - spacing == Self.quietHeight, "\(nodes[row].id)")
        }
    }

    @Test("changing the setting re-measures every activity row, a lone row included")
    func togglingReMeasuresEveryActivityRow() async throws {
        let suite = TestDefaultsSuite("quiet-rows-toggle")
        defer { suite.tearDown() }
        let appState = AppState(userDefaults: suite.defaults)

        let plainNodes = Self.groupedNodes(quiet: false)
        let quietNodes = Self.groupedNodes(quiet: true)
        // The discriminating row: a lone tool call is the same node under both
        // styles, so nothing in the node array tells the table to re-measure it.
        let lonePlain = plainNodes.first { $0.id == "lone-bash" }
        let loneQuiet = quietNodes.first { $0.id == "lone-bash" }
        #expect(lonePlain != nil)
        #expect(lonePlain?.contentVersion == loneQuiet?.contentVersion)

        let scene = TableTranscriptScene(items: Self.groupedItems, appState: appState, nodes: plainNodes)
        defer { withExtendedLifetime(scene.coordinator) {} }
        let primedWidth = await scene.primeYielding(nodes: plainNodes)
        await realizeAllRows(scene, count: plainNodes.count)
        try expectActivityRows(scene, at: Self.chromeHeight, style: "chrome")
        let bubbles = plainNodes.filter { node in
            if case .chatBubble = node.kind { return true }
            return false
        }
        let bubbleHeights = bubbles.map { scene.coordinator.cachedExactHeight(for: $0) }
        let unmeasured = bubbleHeights.filter { $0 == nil }.count
        #expect(!bubbles.isEmpty && unmeasured == 0, "precondition: every bubble measured exactly")

        scene.coordinator.update(
            nodes: quietNodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: "",
            quietToolRows: true)
        await scene.settleYielding()
        #expect(scene.tableView.bounds.width == primedWidth,
                "the column width moved, so the toggle took the width-change branch")
        try expectActivityRows(scene, at: Self.quietHeight, style: "quiet")
        try scene.requireDelegateRowHeights()
        // The setting does not touch a bubble, so its exact height survives.
        let bubbleHeightsAfter = bubbles.map { scene.coordinator.cachedExactHeight(for: $0) }
        #expect(bubbleHeightsAfter == bubbleHeights)

        scene.coordinator.update(
            nodes: plainNodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: "",
            quietToolRows: false)
        await scene.settleYielding()
        try expectActivityRows(scene, at: Self.chromeHeight, style: "chrome again")
        try scene.requireDelegateRowHeights()
    }

    @Test("a change of setting with no node change still restyles the rows")
    func togglingWithAnUnchangedArrayReloads() async throws {
        let suite = TestDefaultsSuite("quiet-rows-noop")
        defer { suite.tearDown() }
        let appState = AppState(userDefaults: suite.defaults)

        // Lone rows only: both styles project the same array, so the stream
        // plan calls the update a no-op.
        let nodes = Self.loneRowNodes(exchanges: 3)
        let scene = TableTranscriptScene(items: [], appState: appState, nodes: nodes)
        defer { withExtendedLifetime(scene.coordinator) {} }
        await scene.primeYielding(nodes: nodes)
        await realizeAllRows(scene, count: nodes.count)
        try expectActivityRows(scene, at: Self.chromeHeight, style: "chrome")

        scene.coordinator.update(
            nodes: nodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: "",
            quietToolRows: true)
        await scene.settleYielding()
        try expectActivityRows(scene, at: Self.quietHeight, style: "quiet")

        // The same update again is a no-op: the style holds.
        scene.coordinator.update(
            nodes: nodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: "",
            quietToolRows: true)
        await scene.settleYielding()
        try expectActivityRows(scene, at: Self.quietHeight, style: "quiet, repeated")
    }

    // MARK: Reader position

    @Test("a reader scrolled up keeps their row in place when the setting changes")
    func scrolledUpReaderKeepsTheirRow() async throws {
        let suite = TestDefaultsSuite("quiet-rows-anchor")
        defer { suite.tearDown() }
        let appState = AppState(userDefaults: suite.defaults)

        let nodes = Self.loneRowNodes(exchanges: 20)
        let scene = TableTranscriptScene(items: [], appState: appState, nodes: nodes)
        defer { withExtendedLifetime(scene.coordinator) {} }
        await scene.primeYielding(nodes: nodes)

        // Row 30, a prompt, has ten lone tool rows above it, each 4 pt shorter
        // once quiet: without the hold the reader's view would rise by about
        // 40 pt. Parking the answer below it 20 pt under the viewport top
        // leaves the prompt straddling the top edge as the first visible row,
        // the row the hold keeps still.
        await scene.parkYielding(row: 31, below: 20)
        #expect(scene.gapToBottom > 120,
                Comment(rawValue: "precondition: the viewport must be clear of the tail-follow "
                    + "threshold (gap=\(scene.gapToBottom))"))
        let anchorRow = scene.tableView.rows(in: scene.scrollView.contentView.documentVisibleRect).location
        #expect(anchorRow == 30, "precondition: the prompt above the parked answer is the top visible row")
        let offsetBefore = scene.screenOffset(ofRow: anchorRow)

        scene.coordinator.update(
            nodes: nodes, atBottom: .constant(false), activityToggleToken: 0, linkRoot: "",
            quietToolRows: true)
        let offsetFirstFrame = scene.screenOffset(ofRow: anchorRow)
        #expect(abs(offsetFirstFrame - offsetBefore) <= 1.0,
                Comment(rawValue: "the reader's row moved in the first frame: "
                    + "before=\(offsetBefore) firstFrame=\(offsetFirstFrame)"))

        scene.tableView.layoutSubtreeIfNeeded()
        await drainMainQueue()
        await scene.settleYielding()
        let offsetAfter = scene.screenOffset(ofRow: anchorRow)
        #expect(abs(offsetAfter - offsetBefore) <= 1.0,
                Comment(rawValue: "the reader's row moved across the change of setting: "
                    + "before=\(offsetBefore) after=\(offsetAfter)"))
        // The rows above did change: the hold is what kept the reader still.
        let spacing = scene.tableView.intercellSpacing.height
        #expect(scene.tableView.rect(ofRow: 2).height - spacing == Self.quietHeight)
    }

    /// The direction matters. Turning quiet ON only shrinks rows, and a clip
    /// past the shrunken content clamps to the bottom whether or not the
    /// tail-follow runs, so that direction cannot fail. Turning it OFF grows
    /// every activity row by 4 pt: without the tail-follow the clip stays put
    /// and the bottom moves away by 4 pt per row, which is what this test sees.
    @Test("a reader at the bottom stays at the bottom when the setting turns off")
    func readerAtBottomStaysAtBottom() async throws {
        let suite = TestDefaultsSuite("quiet-rows-bottom")
        defer { suite.tearDown() }
        let appState = AppState(userDefaults: suite.defaults)

        // 40 lone rows grow 160 pt together, past the 120 pt follow threshold.
        let nodes = Self.loneRowNodes(exchanges: 40)
        let scene = TableTranscriptScene(items: [], appState: appState, nodes: nodes)
        defer { withExtendedLifetime(scene.coordinator) {} }
        await scene.primeYielding(nodes: nodes, quietToolRows: true)
        scene.coordinator.scrollToEnd(animated: false)
        await scene.settleYielding()
        #expect(scene.gapToBottom <= 120, "precondition: the viewport starts at the bottom")

        scene.coordinator.update(
            nodes: nodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: "",
            quietToolRows: false)
        scene.tableView.layoutSubtreeIfNeeded()
        await drainMainQueue()
        await scene.settleYielding()

        #expect(scene.gapToBottom <= 120,
                Comment(rawValue: "a change of setting at the bottom must leave the viewport at the "
                    + "bottom (gap=\(scene.gapToBottom))"))
    }

    /// A failed group opens by default with the setting off and stays closed
    /// with it on, so turning the setting on removes the group's members. A
    /// reader whose top row is one of them keeps their place at the group's
    /// summary instead of falling back to the distance from the bottom.
    @Test("a reader on a failed group's member keeps the group when the setting closes it")
    func readerOnVanishingMemberKeepsTheGroup() async throws {
        let suite = TestDefaultsSuite("quiet-rows-vanishing-member")
        defer { suite.tearDown() }
        let appState = AppState(userDefaults: suite.defaults)

        var items = Self.exchanges("before", count: 10)
        items.append(.toolCall(
            id: "fail-bash", name: "Bash", inputJSON: #"{"command":"exit 1"}"#, inputTruncatedTo: nil,
            result: ToolResult(text: "failed", truncatedTo: nil, isError: true),
            subagent: nil, timestamp: Date(timeIntervalSince1970: 1_000)))
        items.append(Self.succeeded("fail-read-1", "Read", #"{"file_path":"/x/A.swift"}"#))
        items.append(Self.succeeded("fail-read-2", "Read", #"{"file_path":"/x/B.swift"}"#))
        items.append(Self.succeeded("fail-read-3", "Read", #"{"file_path":"/x/C.swift"}"#))
        items.append(contentsOf: Self.exchanges("after", count: 30))

        let plain = TranscriptPresentation.build(
            items: items, quietToolRows: false, memo: TranscriptPresentationMemo()).nodes
        let quiet = TranscriptPresentation.build(
            items: items, quietToolRows: true, memo: TranscriptPresentationMemo()).nodes
        let groupID = "fail-bash#activity-group"
        let summaryOff = try #require(plain.firstIndex { $0.id == groupID })
        let summaryOn = try #require(quiet.firstIndex { $0.id == groupID })
        #expect(plain.count == quiet.count + 4, "precondition: the group is open off and closed on")

        let scene = TableTranscriptScene(items: [], appState: appState, nodes: plain)
        defer { withExtendedLifetime(scene.coordinator) {} }
        await scene.primeYielding(nodes: plain)

        // Straddle the top edge with the group's second member, so it is the
        // first visible row.
        let memberRow = summaryOff + 2
        await scene.parkYielding(row: memberRow, below: -5)
        #expect(scene.gapToBottom > 120, "precondition: clear of the tail-follow threshold")
        let top = scene.tableView.rows(in: scene.scrollView.contentView.documentVisibleRect).location
        #expect(top == memberRow, "precondition: the member is the top visible row (top=\(top))")

        scene.coordinator.update(
            nodes: quiet, atBottom: .constant(false), activityToggleToken: 0, linkRoot: "",
            quietToolRows: true)
        scene.tableView.layoutSubtreeIfNeeded()
        await drainMainQueue()
        await scene.settleYielding()

        let topAfter = scene.tableView.rows(in: scene.scrollView.contentView.documentVisibleRect).location
        #expect(topAfter == summaryOn,
                Comment(rawValue: "the group summary must be the top row after its members vanish: "
                    + "top=\(topAfter) summary=\(summaryOn)"))
    }

    // MARK: Fixtures

    /// `count` rounds of a prompt and a wrapping answer, ids prefixed by `tag`.
    private static func exchanges(_ tag: String, count: Int) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        for index in 0..<count {
            items.append(.userPrompt(id: "\(tag)-u\(index)", text: "Question \(index)?", timestamp: nil))
            items.append(.assistantText(
                id: "\(tag)-a\(index)",
                text: "Answer \(index): " + String(repeating: "it reads the record and writes the row. ", count: 4),
                timestamp: nil, usage: nil))
        }
        return items
    }

    /// A narrative turn, an open group (Read + Bash + a hook note), another
    /// turn, a lone Bash call, and a closing turn: a group title, its members
    /// and a lone row, each of which the setting restyles.
    private static var groupedItems: [TranscriptItem] {
        [
            .userPrompt(id: "u1", text: "Build it and tell me what broke.", timestamp: nil),
            .assistantText(id: "a1", text: "Reading the sources first.", timestamp: nil, usage: nil),
            succeeded("grp-read", "Read", #"{"file_path":"/x/Sources/A.swift"}"#),
            succeeded("grp-bash", "Bash", #"{"command":"make","description":"Build"}"#),
            .systemReminder(id: "grp-hook", kind: .hookOutput, text: "checked", timestamp: nil,
                            source: "PostToolUse:Bash"),
            .assistantText(id: "a2", text: "One more check.", timestamp: nil, usage: nil),
            succeeded("lone-bash", "Bash", #"{"command":"make test","description":"Run the tests"}"#),
            .assistantText(id: "a3", text: "All green.", timestamp: nil, usage: nil)
        ]
    }

    private static func groupedNodes(quiet: Bool) -> [TranscriptRenderNode] {
        TranscriptPresentation.build(
            items: groupedItems,
            expansionOverrides: ["grp-read#activity-group": true],
            quietToolRows: quiet,
            memo: TranscriptPresentationMemo()
        ).nodes
    }

    /// `exchanges` rounds of a prompt, a wrapping answer and one lone Bash
    /// call: no run of two, so no group, and the same nodes under both styles.
    private static func loneRowNodes(exchanges: Int) -> [TranscriptRenderNode] {
        var items: [TranscriptItem] = []
        for index in 0..<exchanges {
            items.append(.userPrompt(
                id: "x-u\(index)", text: "Question \(index): what does this step do?", timestamp: nil))
            items.append(.assistantText(
                id: "x-a\(index)",
                text: "Answer \(index): "
                    + String(repeating: "it reads the record and writes the summary row. ", count: 4),
                timestamp: nil, usage: nil))
            items.append(succeeded("x-b\(index)", "Bash", #"{"command":"make step\#(index)"}"#))
        }
        let quiet = TranscriptPresentation.build(
            items: items, quietToolRows: true, memo: TranscriptPresentationMemo()).nodes
        let plain = TranscriptPresentation.build(
            items: items, quietToolRows: false, memo: TranscriptPresentationMemo()).nodes
        #expect(quiet == plain, "a transcript of lone rows must project the same nodes in both styles")
        return plain
    }

    private static func succeeded(_ id: String, _ name: String, _ input: String) -> TranscriptItem {
        .toolCall(
            id: id, name: name, inputJSON: input, inputTruncatedTo: nil,
            result: ToolResult(text: "ok", truncatedTo: nil, isError: false),
            subagent: nil, timestamp: Date(timeIntervalSince1970: 1_000))
    }

    private static func activityRows(in nodes: [TranscriptRenderNode]) -> [Int] {
        nodes.indices.filter { ActivityRowFormatter.drawsActivityRow(nodes[$0]) }
    }

    // MARK: Driving

    /// Realizes every row once, handing the main actor back after each.
    private func realizeAllRows(_ scene: TableTranscriptScene, count: Int) async {
        for row in 0..<count {
            _ = scene.coordinator.tableView(scene.tableView, viewFor: nil, row: row)
            await Task.yield()
        }
        await scene.settleYielding()
    }

    /// Every activity row of the scene's current nodes is laid out at
    /// `height`, and its realized cell is that tall.
    private func expectActivityRows(
        _ scene: TableTranscriptScene, at height: CGFloat, style: String
    ) throws {
        let nodes = scene.coordinator.nodes
        let spacing = scene.tableView.intercellSpacing.height
        for row in Self.activityRows(in: nodes) {
            let laidOut = scene.tableView.rect(ofRow: row).height - spacing
            #expect(laidOut == height, "\(style): row \(row) (\(nodes[row].id)) laid out at \(laidOut)")
            let cell = try #require(
                scene.coordinator.tableView(scene.tableView, viewFor: nil, row: row) as? ActivityRowCellView,
                "\(style): row \(row) (\(nodes[row].id)) must be a native activity cell")
            #expect(cell.realizedContentHeight == height,
                    "\(style): row \(row) (\(nodes[row].id)) realized at \(cell.realizedContentHeight)")
        }
    }
}
