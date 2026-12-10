import AppKit
import SwiftUI
import TBDShared
import os

/// NSTableView-based live-transcript renderer. Each row hosts the existing
/// SwiftUI `SelectableTranscriptRow` inside an `NSHostingView<AnyView>`,
/// virtualized by AppKit's row reuse. Row heights are measured with the
/// codebase's proven `TranscriptCardSizing.fittingHeight` path
/// (`NSHostingController.sizeThatFits`) and cached keyed by
/// `(node.id, contentVersion, columnWidth)`, so a re-poll never re-measures an
/// unchanged row and a width change invalidates only what it must.
///
/// This replaces the fragile single-document TextKit approach: there is no
/// shared attributed string, no manual viewport bubble drawing — AppKit owns
/// virtualization and selection-highlight suppression. Streaming deltas are
/// classified by the shared `TranscriptStreamPlan` and mapped to minimal table
/// ops (insertRows / reconfigure-last / reloadData) so the common append path
/// never triggers a full reload. (#129)
@MainActor
struct TableTranscriptView: NSViewRepresentable {
    let context: TranscriptCardContext
    @Binding var atBottom: Bool
    /// Jump-to-bottom request token: incrementing it asks the coordinator to
    /// scroll to the last row.
    let scrollToBottomToken: Int
    /// Scroll-to-row request: a new token asks the coordinator to bring the
    /// row whose node id equals `itemID` into view, once per token.
    var scrollToItem: TranscriptScrollRequest?
    /// Bumped by the pane whenever the USER toggles an activity group open or
    /// shut. The node array that arrives with a bumped token is the result of a
    /// disclosure gesture, not of streaming, so the coordinator anchors the
    /// clicked row instead of following the tail (see `update`).
    let activityToggleToken: Int
    /// The pane's CURRENT worktree root — the same value the context's link
    /// resolver reads on every resolve. Passed as a plain value rather than
    /// captured, because a pane restored with the panel layout renders its
    /// history before the worktree-list RPC lands and the root then changes
    /// underneath a Coordinator that already exists. It is the change SIGNAL:
    /// the resolver still reads the root itself, and a transition here is what
    /// tells the Coordinator its composed rows were built against a stale one.
    let linkRoot: String
    let nodesProvider: @MainActor () -> [TranscriptRenderNode]
    /// Handed the table view once it exists, so the pane can register it as the
    /// place Escape in the composer returns focus to. Nil where nothing needs
    /// that handle — Session History mounts no composer.
    var onTableReady: (@MainActor (NSTableView) -> Void)?
    /// Bumped by a pane in the SAME update that delivers a node array with
    /// history added at its front. Like `activityToggleToken`, it says WHY the
    /// array changed: a node array that arrives with a moved token is earlier
    /// history arriving above the reader, so the coordinator holds the top
    /// visible row where it was on screen instead of leaving the clip at its old
    /// document offset (which would show whatever now sits there). Only the
    /// remote pane bumps it; every other pane leaves it at 0 and keeps today's
    /// behavior.
    var prependToken: Int = 0
    /// Called with whether the table is scrolled near its top — the first
    /// visible row index is at most `Coordinator.nearTopRowThreshold` — on each
    /// transition of that answer, whether a scroll or an update caused it. The
    /// call comes a main-queue turn later, outside any SwiftUI update
    /// (`Coordinator.scheduleViewportStateReport()`). Nil where nobody loads
    /// earlier history.
    var onNearTop: (@MainActor (Bool) -> Void)?
    /// The prompt rail to mount. `makeNSView` fixes the container's gutter
    /// from it for the life of the view and installs the rail's overlay.
    /// `.none` (the default) mounts no rail and no gutter.
    var promptRail: PromptRailMount = .none
    /// Called once, when the table's open has settled: two main-queue turns
    /// after `makeNSView`, with the first layout done and the re-pinned scroll
    /// to the end applied. A table out of its window by then (a kept-alive
    /// worktree's pane, which `WorktreePager` detaches) is reported a turn
    /// after it is next in one (`Coordinator.reportOpenSettled`). A table
    /// SwiftUI tore down is never in a window again, so its report never
    /// re-arms a widen for a session no longer shown. Session History widens
    /// its windowed node list here, so the rest of a long transcript reaches
    /// a table that is already in the window as an update rather than as a
    /// mount (`TranscriptTailFirstOpen`). Nil where nothing waits on the open.
    var onOpenSettled: (@MainActor () -> Void)?
    /// The pane's record of whether the prompt rail's lens is drawn, from
    /// when it starts to grow until it has shrunk away. The coordinator sets
    /// it on each change, a main-queue turn later and outside any SwiftUI
    /// update (`Coordinator.reportPromptLensDrawn(_:)`), and only the
    /// overlays above the rail read it. Nil where nothing does.
    var promptLensVisibility: PromptLensVisibility?
    /// The app's "Quieter tool rows" setting (`AppState.quietToolRowsKey`),
    /// which the pane also hands `TranscriptPresentation.build`. It sets the
    /// style and so the height of every native activity row, and whether an
    /// assistant message keeps its inner vertical padding; a change
    /// re-measures and reloads the table (`Coordinator.update`). Off draws
    /// the chrome rows and pads every message.
    var quietToolRows: Bool = false

    private static let log = Logger(subsystem: "com.tbd.app", category: "table-transcript")

    /// Whether a pane's jump-to-bottom button shows: the transcript is
    /// scrolled up from its newest message, and the prompt rail's lens is not
    /// on screen. The live, History and Remote panes all show it through
    /// `TranscriptJumpToLatestButton`, since it would cover the lens's rows
    /// and take their clicks.
    static func showsJumpToBottom(atBottom: Bool, promptLensShown: Bool) -> Bool {
        !atBottom && !promptLensShown
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(context: context)
    }

    func makeNSView(context ctx: Context) -> TranscriptContainerView {
        // OPEN-PATH BOUNDARY TIMING (#129 freeze hunt). Permanent-but-off: emitted
        // at `.debug` so it is silent + free by default; re-enable with:
        //   log stream --level debug --predicate
        //     'subsystem == "com.tbd.app" AND category == "table-transcript"'
        let makeStart = DispatchTime.now().uptimeNanoseconds
        let coordinator = ctx.coordinator

        // Disable AppKit's off-screen row-height ESTIMATION. On Ventura+
        // NSTableView estimates the height of not-yet-realized rows from the rows
        // it has already measured (a single blended value); for a transcript whose
        // row heights vary wildly that guess is far off, so a row reserves the
        // wrong space and then visibly jumps when it scrolls into view. Turning it
        // off forces AppKit to ask OUR `heightOfRow` for every row — which returns
        // the cached EXACT height when present, else a GOOD per-kind estimate we
        // compute ourselves (much better than AppKit's single blended value). The
        // authoritative register happens at app launch
        // (`applicationWillFinishLaunching`) so it precedes ANY NSTableView; this
        // redundant register is harmless. `register` (not `set`) means it never
        // persists into the real plist, per repo UserDefaults rules.
        UserDefaults.standard.register(defaults: ["NSTableViewCanEstimateRowHeights": false])

        let tableView = TranscriptBubbleTableView()
        tableView.headerView = nil
        tableView.gridStyleMask = []
        tableView.backgroundColor = .clear
        tableView.usesAutomaticRowHeights = false
        tableView.selectionHighlightStyle = .none
        tableView.allowsColumnReordering = false
        tableView.allowsColumnResizing = false
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.style = .plain
        tableView.rowSizeStyle = .custom

        let column = NSTableColumn(identifier: Coordinator.columnID)
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        tableView.dataSource = coordinator
        tableView.delegate = coordinator

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear

        // The view SwiftUI holds: the scroll view right of a leading gutter that
        // is fixed from here on, so the table's column width never changes on the
        // rail's account (a width change discards every cached row height).
        let container = TranscriptContainerView(
            scrollView: scrollView, leadingGutter: promptRail.containerGutter)
        container.coordinator = coordinator

        coordinator.tableView = tableView
        coordinator.scrollView = scrollView
        coordinator.lastScrollToken = scrollToBottomToken
        coordinator.lastScrollItemToken = scrollToItem?.token
        coordinator.lastActivityToggleToken = activityToggleToken
        // Seed the prepend token so the first `updateNSView` does not read a
        // pane's already-bumped token as a prepend.
        coordinator.lastPrependToken = prependToken
        coordinator.onNearTop = onNearTop
        coordinator.promptLensVisibility = promptLensVisibility
        // Seed the root the first composition below happens against, so the
        // first `updateNSView` does not read as a transition.
        coordinator.lastLinkRoot = linkRoot
        coordinator.atBottomBinding = $atBottom
        // Track the live scroll position so the jump-to-bottom button hides
        // once the viewport reaches the bottom — by the button OR a manual
        // scroll. Without this the flag only updated on node changes, so a
        // scroll-to-bottom left the button stuck on screen.
        coordinator.startObservingScroll()

        let nodes = nodesProvider()
        coordinator.nodes = nodes
        coordinator.previousNodes = nodes
        // Before the first measurement: the row style sets an activity row's
        // height.
        coordinator.quietToolRows = quietToolRows
        // LAZY MEASUREMENT (#129): eagerly measure + cache only the BOTTOM window
        // of rows (the open-at-bottom viewport + buffer) — a bounded, constant-time
        // cost regardless of session length. Older rows are sized by the cheap
        // per-kind estimate in `heightOfRow` until they scroll into view, where
        // `viewFor` measures them exactly and corrects. The instrumented variant
        // emits the `table.openperf` summary (now a SMALL precomputeMs) behind the
        // table-pane gate.
        coordinator.precomputeBottomWindowInstrumented()
        tableView.reloadData()
        coordinator.rowsAtMount = tableView.numberOfRows

        // Pin the initial open to the newest message (last row), deferred so the
        // table has performed its first layout pass and row frames exist.
        let onOpenSettled = self.onOpenSettled
        DispatchQueue.main.async {
            coordinator.scrollToEnd(animated: false)
            // Re-pin once more on the NEXT runloop turn. The first scroll-to-end
            // lands on the bottom window's exact heights, but a row realizing
            // across the viewport's top edge can still fire a zero-duration height
            // correction after this turn, and nothing compensates that one (only
            // a row wholly above the viewport is held still — see
            // `correctRowHeightIfNeeded`), so a second `scrollToEnd` reasserts the
            // bottom after those corrections settle. (#129)
            DispatchQueue.main.async {
                coordinator.scrollToEnd(animated: false)
                // First layout has settled (bottom window measured, initial
                // scroll-to-end + its re-pin applied). One-shot boundary marker.
                let settledMs = Double(DispatchTime.now().uptimeNanoseconds &- makeStart) / 1_000_000
                Self.log.debug(
                    "table.open.firstLayoutSettled ms=\(settledMs, format: .fixed(precision: 1), privacy: .public)")
                if let onOpenSettled {
                    coordinator.reportOpenSettled(onOpenSettled)
                }
            }
        }

        // Create the syntax-highlighting JSCore VM OFF the main thread, ahead of
        // the first code cell. The open path (height precompute + first paint)
        // renders code blocks as plain monospaced text and never touches
        // JavaScriptCore — colors are applied asynchronously after display. (#129)
        CodeHighlightService.shared.warm()

        // One-time runtime verification of FIX 1(a): with the app-launch register
        // in place, `canEstimate` must read false by the time any table is set up.
        Self.log.info(
            "table.estimation canEstimate=\(UserDefaults.standard.bool(forKey: "NSTableViewCanEstimateRowHeights"), privacy: .public) usesAutomaticRowHeights=\(tableView.usesAutomaticRowHeights, privacy: .public)")

        Self.log.debug("table.installed rows=\(nodes.count, privacy: .public)")

        let makeNSViewMs = Double(DispatchTime.now().uptimeNanoseconds &- makeStart) / 1_000_000
        Self.log.debug(
            "table.open.makeNSViewDone ms=\(makeNSViewMs, format: .fixed(precision: 1), privacy: .public) rows=\(nodes.count, privacy: .public)")
        attachPromptRail(to: coordinator, container: container)
        onTableReady?(tableView)
        return container
    }

    /// Installs the mounted rail and connects it to the coordinator: a rail
    /// overlay above the transcript with its own hover model, whose jumps go
    /// to this table. The rail becomes the presenter; attaching it pushes it
    /// the current outline and active prompt at once. With no rail mounted,
    /// this does nothing.
    private func attachPromptRail(to coordinator: Coordinator, container: TranscriptContainerView) {
        guard case .rail = promptRail else { return }
        let onJump: @MainActor (String) -> Void = { [weak coordinator] id in
            coordinator?.jump(toNodeID: id)
        }
        let hover = PromptRailHoverModel()
        let rail = PromptRailNSView(hover: hover, onJump: onJump)
        container.installPromptRail(rail: rail, hover: hover)
        coordinator.promptRailPresenter = rail
        coordinator.observePromptLensDrawn(of: container)
    }

    func updateNSView(_ container: TranscriptContainerView, context ctx: Context) {
        let coordinator = ctx.coordinator
        #if DEBUG
        coordinator.updateCount += 1
        #endif
        if scrollToBottomToken != coordinator.lastScrollToken {
            coordinator.lastScrollToken = scrollToBottomToken
            coordinator.scrollToEnd(animated: true)
        }
        coordinator.onNearTop = onNearTop
        coordinator.usePromptLensVisibility(promptLensVisibility, lensDrawn: container.isPromptRailLensDrawn)
        let nodes = nodesProvider()
        coordinator.update(
            nodes: nodes,
            atBottom: $atBottom,
            activityToggleToken: activityToggleToken,
            linkRoot: linkRoot,
            prependToken: prependToken,
            quietToolRows: quietToolRows
        )
        if let request = scrollToItem, request.token != coordinator.lastScrollItemToken {
            coordinator.lastScrollItemToken = request.token
            coordinator.scrollToRow(withNodeID: request.itemID)
        }
    }

    // MARK: - Coordinator

    @MainActor
    class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, TranscriptTableLayoutObserver {
        static let columnID = NSUserInterfaceItemIdentifier("transcript")
        private static let cellID = NSUserInterfaceItemIdentifier("transcriptCell")
        private static let bubbleCellID = NSUserInterfaceItemIdentifier("bubbleCell")
        private static let activityCellID = NSUserInterfaceItemIdentifier("activityCell")
        private static let log = Logger(subsystem: "com.tbd.app", category: "table-transcript")

        let context: TranscriptCardContext
        /// The table. A `TranscriptBubbleTableView` reports its layout passes
        /// here (`tableLayoutWillBegin()` / `tableLayoutDidEnd()`).
        weak var tableView: NSTableView? {
            didSet { (tableView as? TranscriptBubbleTableView)?.layoutObserver = self }
        }
        weak var scrollView: NSScrollView?

        var nodes: [TranscriptRenderNode] = []
        var previousNodes: [TranscriptRenderNode] = []
        var lastScrollToken = 0
        var lastScrollItemToken: Int?
        /// Last activity-group toggle token seen by `update`. A token that has
        /// MOVED means this node array came from the user opening or shutting a
        /// group, which must keep the clicked row where it is rather than
        /// re-pinning the tail.
        var lastActivityToggleToken = 0
        /// Last prepend token seen by `update`. A token that has MOVED means this
        /// node array carries earlier history added at its front, so the top
        /// visible row is held still across the reload (see `PrependAnchor`).
        var lastPrependToken = 0
        /// Whether native activity rows are drawn in the quiet-tool-rows style,
        /// and assistant messages without their inner vertical padding
        /// (`TableTranscriptView.quietToolRows`). Seeded by `makeNSView` before
        /// the first measurement and changed only by `update`, which
        /// re-measures every row it restyles when it changes.
        var quietToolRows = false

        /// First-visible-row index at or below which the table counts as "near
        /// the top" for `onNearTop` — about five rows of runway before the reader
        /// reaches the first row, so earlier history can start loading first.
        static let nearTopRowThreshold = 5
        /// See `TableTranscriptView.onNearTop`. Refreshed every `updateNSView`.
        var onNearTop: (@MainActor (Bool) -> Void)?
        /// The near-top answer last reported, so `onNearTop` fires on transitions
        /// only. Nil until the first report.
        private var lastNearTop: Bool?
        /// See `TableTranscriptView.promptLensVisibility`. Refreshed every
        /// `updateNSView`.
        var promptLensVisibility: PromptLensVisibility?
        #if DEBUG
        /// How many times `updateNSView` has run against this coordinator.
        /// Tests read it to show what does not re-render the table; debug
        /// builds only, as the tests are.
        var updateCount = 0
        #endif

        /// How many rows the table held when `makeNSView` built it, which is
        /// what the first layout, inside the window insertion, realizes from.
        /// The mount-time figure a hang is about; `numberOfRows` read later
        /// reflects every update since.
        var rowsAtMount: Int?

        /// The `onOpenSettled` report `makeNSView` could not make because the
        /// table was out of a window when its open settled. The container
        /// makes it once the table is back in one
        /// (`TranscriptContainerView.viewDidMoveToWindow`). Cleared when made,
        /// so a mount reports at most once.
        private(set) var pendingOpenSettled: (@MainActor () -> Void)?

        /// Make the open-settled report now if the table is in a window, and
        /// hold it until the table is in one otherwise.
        func reportOpenSettled(_ report: @escaping @MainActor () -> Void) {
            guard tableView?.window != nil else {
                pendingOpenSettled = report
                return
            }
            pendingOpenSettled = nil
            report()
        }

        /// Make the held open-settled report, if one is held.
        func reportPendingOpenSettled() {
            guard let pending = pendingOpenSettled else { return }
            reportOpenSettled(pending)
        }

        /// Where the reader was looking when a prepend arrived: the first visible
        /// row that carries a stable id and that row's offset from the viewport
        /// top, plus the viewport's distance from the document bottom as the
        /// fallback when no visible row has a stable id (or the row is gone).
        ///
        /// Restoring by row IDENTITY, not by document offset, is what survives
        /// lazy measurement: the rows inserted above carry per-kind ESTIMATES
        /// until they realize, so any absolute offset computed before the reload
        /// is wrong after it. `rect(ofRow:)` of the anchor row, read after the
        /// reload, already sums whatever heights the rows above currently have.
        struct PrependAnchor: Equatable {
            let id: String?
            let offset: CGFloat
            let gapToBottom: CGFloat
            /// The summary row of the activity group the anchor row belongs to,
            /// used when the anchor row itself is gone after a rebuild: a
            /// setting change flips a failed group's default disclosure, which
            /// can remove the member the reader was looking at. Nil when the
            /// anchor row is not under a group summary.
            var fallbackID: String?
        }
        /// The anchor of the last prepend. While held, a realize-time height
        /// correction of a row ABOVE the anchor (an estimated row realizing in
        /// AppKit's overdraw region) re-pins the anchor, so heights settling
        /// above the reader never drag the rows they are reading. The end of
        /// each table layout pass re-pins it too (`tableLayoutDidEnd()`).
        ///
        /// Released by a reader scroll — a move of the clip's origin that
        /// neither the coordinator nor the table's layout made; a change to the
        /// clip's size alone keeps it — by a width change, by an update that
        /// changes the rows again, by the tail-follow (`followTail()`), and by
        /// a jump to a prompt, which moves the reader. The setter is internal
        /// for that last one: `jump(toNodeID:)` lives in
        /// TableTranscriptView+PromptRail.swift.
        var pendingPrependAnchor: PrependAnchor?
        /// The anchor of the last jump to a prompt (`jump(toNodeID:)`): the target
        /// row and where it landed in the viewport. Re-pinned exactly as
        /// `pendingPrependAnchor` is. A reader scroll, a width change, a rebuild
        /// or a prepend releases it together with `heldJumpTargetID`; the
        /// tail-follow releases it alone (see `followTail()`). Appends, tail
        /// re-renders and `.noop`s add or change rows below it and keep it. Set
        /// only by the jump; the setter is internal for the same reason as
        /// `pendingPrependAnchor`'s.
        var pendingJumpAnchor: PrependAnchor?
        /// Where the reader was looking when a row lying wholly above the
        /// viewport corrected its estimated height: the first visible row and
        /// its offset from the viewport top, read before the correction.
        ///
        /// A row realizes wherever something asks AppKit for it, not only on
        /// screen: in AppKit's overdraw region around the viewport, and
        /// wherever an accessibility client sizes a cell, which builds the
        /// row's view through `rowView(atRow:makeIfNecessary:)` — a dictation
        /// app walks every row of the transcript this way. A row above the
        /// viewport that grows as it realizes pushes everything the reader
        /// sees down, so this anchor holds the first visible row still, the
        /// way a held prepend or jump anchor holds its own row.
        ///
        /// Set by the first such correction while no anchor is held; a held
        /// prepend or jump anchor already re-pins when a row above it
        /// corrects. Restored at the end of each table layout pass and once
        /// on the next main-queue turn rather than after each correction, so
        /// the burst of corrections an accessibility walk makes between two
        /// passes costs one restore, not one per row. The end of the pass is
        /// what makes it hold: `noteHeightOfRows` may grow the document only
        /// in a later pass, and until then the clip cannot scroll past the old
        /// bottom. Released by what releases
        /// `pendingPrependAnchor`: a reader scroll, a width change, an update
        /// that changes the rows (which restores it first, so the update reads
        /// the clip where the reader sees it), the tail-follow and a jump. The
        /// setter is internal for the jump, as `pendingPrependAnchor`'s is.
        var pendingRealizeAnchor: PrependAnchor?
        /// Set while the coordinator itself moves the clip — restoring an anchor,
        /// jumping or following the tail — so the bounds observer can tell that
        /// scroll from the reader's.
        var isRestoringAnchor = false
        /// What last ended a jump's pin or hold, kept for diagnostics; tests
        /// name it when a hold ends early. Cleared by each jump.
        var lastJumpRelease: JumpRelease?
        #if DEBUG
        /// The last clip origin move the bounds observer counted as the
        /// reader's while a jump's pin, a jump's hold, a prepend anchor or a
        /// realize anchor was held, and so released: where the origin went and the stack that
        /// posted the bounds change. DEBUG builds only, for diagnostics; the
        /// jump, prepend and realize tests print it when a hold ends early, so the
        /// failure names what moved the clip. Cleared by each jump.
        var lastHeldReaderMove: HeldReaderMove?

        /// One origin move recorded in `lastHeldReaderMove`.
        struct HeldReaderMove: CustomStringConvertible {
            /// Frames of the posting stack kept: enough to reach past
            /// AppKit's notification frames to whatever moved the clip.
            static let stackDepth = 40

            /// The origin at the previous bounds change, nil before the first.
            let from: CGFloat?
            /// The origin this bounds change reported.
            let to: CGFloat?
            /// What was held when the move landed.
            let held: [String]
            /// The first `stackDepth` frames of `Thread.callStackSymbols`.
            let stack: [String]

            var description: String {
                let from = self.from.map { "\($0)" } ?? "nil"
                let to = self.to.map { "\($0)" } ?? "nil"
                return "reader move while holding \(held.joined(separator: ", ")): clip origin "
                    + "\(from) → \(to); stack:\n" + stack.joined(separator: "\n")
            }
        }
        #endif

        /// Counts the scrolls that supersede a queued tail-follow: every jump
        /// and every reader scroll (`supersedeQueuedTailFollow()`). `update`
        /// decides to follow the tail from where the clip is when the update
        /// lands, but the follow runs a main-queue turn later; a jump or a
        /// reader scroll in between makes that decision stale, and following
        /// the tail then would undo it. A queued follow captures the count and
        /// skips its scroll if it has moved.
        private(set) var scrollGeneration = 0
        /// The `scrollGeneration` the last queued tail-follow was decided
        /// against, until it runs; nil when none is queued.
        private var queuedTailFollowGeneration: Int?
        /// Whether a tail-follow is queued and still current: content landed
        /// at the bottom and grew the document, and the clip has not followed
        /// it yet. `refreshActivePrompt()` waits for the follow meanwhile,
        /// because the bottom rule would fail for that turn and hand the last
        /// prompt's notch to the one before it.
        var isAwaitingTailFollow: Bool { queuedTailFollowGeneration == scrollGeneration }

        /// The clip's origin at the last clip-bounds change, so the observer
        /// can tell a move of the origin from a change to the clip's size.
        private var lastClipOriginY: CGFloat?
        /// How many table layout passes are in progress: `layout()` or
        /// `tile()` of a `TranscriptBubbleTableView`. A clip move made during
        /// one is NSTableView keeping its visible rows in place as heights
        /// change, not the reader.
        private var tableLayoutDepth = 0
        /// How far the origin must move for a bounds change to count as a move.
        private static let clipMoveTolerance: CGFloat = 0.25

        // MARK: Prompt rail state (see TableTranscriptView+PromptRail.swift)

        /// Receives the prompt outline, the work counts and the active
        /// prompt. Attaching one pushes all three current values to it at once.
        weak var promptRailPresenter: PromptRailPresenter? {
            didSet {
                guard let promptRailPresenter else { return }
                promptRailPresenter.promptRail(entriesDidChange: promptEntries)
                promptRailPresenter.promptRail(workCountsDidChange: promptWorkCounts)
                promptRailPresenter.promptRail(activeIndexDidChange: activePromptIndex)
            }
        }
        /// The prompts and peer messages in `nodes`, kept by
        /// `refreshPromptOutline()`. Written only there; the setter is internal
        /// because `private(set)` does not reach an extension in another file.
        var promptEntries: [PromptOutlineEntry] = []
        /// The work each entry's turn did, parallel to `promptEntries`, kept by
        /// `refreshPromptWorkCounts()` and written only there; internal for the
        /// same reason as `promptEntries`.
        var promptWorkCounts: [Int] = []
        /// Each prompt's projection into the outline, by `(id, contentVersion)`,
        /// so a rebuild reads only the prompts that are new or changed. Used
        /// only by `refreshPromptOutline()`; internal for the same reason as
        /// `promptEntries`.
        var promptOutlineCache = PromptOutlineCache()
        /// Index into `promptEntries` of the active prompt, kept by
        /// `refreshActivePrompt()` and written only there. Nil with no entries.
        var activePromptIndex: Int?
        /// Node id of a jump target that stays active until the reader scrolls
        /// or a new prompt arrives after it. Set by `jump(toNodeID:)`. Released
        /// with `pendingJumpAnchor` by the events that release both, and alone
        /// by `refreshPromptOutline()` when the outline gains an entry after it.
        /// The tail-follow keeps it.
        var heldJumpTargetID: String?

        /// The worktree root the entries in `composedCache` were composed
        /// against. Optional so "never set" is distinguishable from the empty
        /// root a pane whose worktree row has not loaded legitimately composes
        /// against — a Coordinator built directly (tests) must see its first
        /// real root as a transition, while `makeNSView` seeds this to the root
        /// its own first composition used.
        var lastLinkRoot: String?

        /// Live binding driving the floating jump-to-bottom button. Held so the
        /// clip-bounds observer can keep it in sync with the ACTUAL scroll
        /// position — not just on node updates. Refreshed every `update(...)`;
        /// written only by `reportViewportState()`, a main-queue turn after the
        /// scroll or update that moved it.
        var atBottomBinding: Binding<Bool>?
        /// Whether a `scheduleViewportStateReport()` report is queued and has
        /// not run yet. A live scroll posts a bounds change per frame, and they
        /// all share the one report.
        private var viewportStateReportQueued = false

        /// Explicit per-row height cache, keyed by `(id, contentVersion, width)`.
        /// A re-poll that leaves a row's id+version unchanged reuses the cached
        /// height; a width change invalidates every entry (heights re-flow).
        private var heightCache: [HeightKey: CGFloat] = [:]
        /// Cheap per-kind ESTIMATE cache, keyed identically to `heightCache`.
        /// `heightOfRow` is called ~3×/row by AppKit and each compute scans the
        /// message text; caching the estimate turns those repeat scans into hash
        /// hits (~3× fewer `estimate(...)` computes per open). An entry here is
        /// SUPERSEDED by the exact height the moment a row is realized + measured
        /// in `viewFor` (the exact cache is consulted first). Both caches are
        /// cleared together on a width change and PRUNED (not cleared) to the live
        /// rows on a rebuild — see `pruneCaches`. (#129)
        private var estimateCache: [HeightKey: CGFloat] = [:]
        /// The column width the cache was last computed against. When the table's
        /// width changes, the cache is cleared and the table reloaded.
        private var cachedColumnWidth: CGFloat = 0

        struct HeightKey: Hashable {
            let id: String
            let version: UInt64
            let width: CGFloat
        }

        /// A single reusable hosting controller used ONLY for height measurement.
        /// Reusing one controller (swapping its `rootView` per measure) instead of
        /// allocating a fresh `NSHostingController` for every row is ~3-4x cheaper,
        /// which is what keeps authoritative `heightOfRow` measurement off the
        /// freeze path on a long session. (#129)
        private let measuringController = NSHostingController(rootView: AnyView(EmptyView()))

        /// Composed `[MessageBlock]` for chat-bubble rows, keyed by
        /// `(node.id, contentVersion)`. The blocks `heightOfRow` measures are the
        /// SAME values `viewFor` installs into the cell, so render == measure by
        /// construction. Invalidated for a node on `updateLast` (growing stream),
        /// pruned to the live rows on a rebuild, and cleared wholesale on a
        /// width-change reload.
        private var composedCache: [ComposedKey: [MessageBlock]] = [:]

        struct ComposedKey: Hashable {
            let id: String
            let version: UInt64
        }

        /// Per-block measured heights for chat-bubble rows, keyed by
        /// `(node.id, contentVersion, width)`. Populated when `measuredHeight`
        /// sizes a bubble (it measures each block to sum the row height anyway, so
        /// it captures them here for free) and consumed by `bubbleView` so a
        /// scroll-reused `TranscriptBubbleCellView` lays its blocks out from the
        /// cache instead of re-measuring — notably avoiding a fresh
        /// `NSHostingController.sizeThatFits` for every `.table` block on every
        /// dequeue. Cleared alongside `heightCache`/`estimateCache` on a width
        /// change, pruned to the live rows on a rebuild, and dropped per-node on
        /// `updateLast`. (#129)
        private var blockHeightCache: [BlockHeightKey: [CGFloat]] = [:]

        struct BlockHeightKey: Hashable {
            let id: String
            let version: UInt64
            let width: CGFloat
        }

        /// Reusable per-block measurer (TextKit-1 `usedRect` for prose, one-shot
        /// `sizeThatFits` for tables). Owned by the Coordinator so the
        /// storage/layout-manager allocation is paid once.
        private let blockMeasurer = MessageBlockMeasurer()

        /// Open-path precompute instrumentation (#129 freeze hunt). Per-category
        /// elapsed time + counts accumulated inside `measuredHeight`, summarized
        /// in ONE `table.openperf` log line after `precomputeBottomWindow()`. All
        /// nanoseconds; converted to ms at log time. Reset at the start of each
        /// precompute so the figures describe that precompute pass alone.
        struct OpenPerf {
            var chatBubbleNanos: UInt64 = 0
            var chatBubbleRenderNanos: UInt64 = 0
            var chatBubbleMeasureNanos: UInt64 = 0
            var activityNanos: UInt64 = 0
            var askNanos: UInt64 = 0
            var chatBubbleCount = 0
            var activityCount = 0
            var askCount = 0
        }
        private var openPerf = OpenPerf()

        /// Counts `tableView(_:heightOfRow:)` calls. Read once shortly after open
        /// (one-shot dispatch) to learn whether AppKit asks for ALL rows' heights
        /// or only a visible subset — informing whether lazy measurement helps.
        private var heightOfRowCalls = 0

        init(context: TranscriptCardContext) {
            self.context = context
            super.init()
            measuringController.sizingOptions = [.preferredContentSize]
        }

        /// Returns (and caches) the composed blocks for a chat-bubble node:
        /// rendered markdown split at GFM tables, plus the token-usage badge when
        /// present.
        func composedBubbleBlocks(for node: TranscriptRenderNode, item: TranscriptItem) -> [MessageBlock] {
            let key = ComposedKey(id: node.id, version: node.contentVersion)
            if let cached = composedCache[key] { return cached }
            let composed = TranscriptBubbleGeometry.composedBlocks(
                for: item, badgeUsage: node.badgeUsage, linkResolver: context.linkResolver)
            composedCache[key] = composed
            return composed
        }

        /// Number of rows at the BOTTOM of the list to measure EXACTLY up front.
        /// The pane opens anchored to the newest message, so this covers the open
        /// viewport plus a scroll buffer; every other (older) row carries the cheap
        /// per-kind estimate from `heightOfRow` until it is realized (and then
        /// measured exactly + corrected in `viewFor`). Bounded so the open cost is
        /// constant regardless of session length. (#129)
        static let bottomEagerWindow = 40

        /// LAZY measurement: eagerly measure + cache the EXACT height of ONLY the
        /// bottom `bottomEagerWindow` rows — the open-at-bottom viewport plus a
        /// buffer — rather than every row. The remaining (older) rows are sized by
        /// the cheap per-kind ESTIMATE in `heightOfRow` until they scroll into view,
        /// at which point `viewFor` measures them exactly and corrects. This makes
        /// the open cost constant-time in session length (was O(rows): a 1612-node
        /// session spent ~3.9s measuring all 861 bubbles here). Idempotent — an
        /// already-cached row is a no-op — so the streaming append/update paths can
        /// call it to measure just their newly-present bottom rows. (#129)
        func precomputeBottomWindow() {
            let width = columnWidth
            guard width > 1 else { return }
            let start = max(0, nodes.count - Self.bottomEagerWindow)
            for index in start..<nodes.count {
                _ = measuredHeight(for: nodes[index], width: width)
            }
        }

        /// Open-path precompute + instrumentation (#129 freeze hunt). Resets the
        /// per-category accumulators, runs `precomputeBottomWindow()` measuring its
        /// wall-clock, then emits ONE `table.openperf` summary line: total node
        /// count, precompute ms (now the bounded BOTTOM-WINDOW cost only), and the
        /// per-category ms/count breakdown (chatBubble prose/table split into render
        /// vs measure, native activity, and the hosted askUserQuestion path). It
        /// also arms a one-shot dispatch to log how many `heightOfRow` calls AppKit
        /// made shortly after open.
        ///
        /// Called ONLY from the table pane's `makeNSView`. (#129)
        func precomputeBottomWindowInstrumented() {
            openPerf = OpenPerf()
            heightOfRowCalls = 0
            let start = DispatchTime.now().uptimeNanoseconds
            precomputeBottomWindow()
            let precomputeNanos = DispatchTime.now().uptimeNanoseconds &- start

            func ms(_ nanos: UInt64) -> Double { Double(nanos) / 1_000_000 }
            let p = openPerf
            // `.debug` so these perf summaries are silent + free by default. Read
            // them back with:
            //   log stream --level debug --predicate
            //     'subsystem == "com.tbd.app" AND category == "table-transcript"'
            Self.log.debug(
                """
                table.openperf nodeCount=\(self.nodes.count, privacy: .public) \
                precomputeMs=\(ms(precomputeNanos), format: .fixed(precision: 1), privacy: .public) \
                chatBubbleMs=\(ms(p.chatBubbleNanos), format: .fixed(precision: 1), privacy: .public) \
                chatBubbleCount=\(p.chatBubbleCount, privacy: .public) \
                markdownRenderMs=\(ms(p.chatBubbleRenderNanos), format: .fixed(precision: 1), privacy: .public) \
                textMeasureMs=\(ms(p.chatBubbleMeasureNanos), format: .fixed(precision: 1), privacy: .public) \
                activityMs=\(ms(p.activityNanos), format: .fixed(precision: 1), privacy: .public) \
                activityCount=\(p.activityCount, privacy: .public) \
                askUserQuestionMs=\(ms(p.askNanos), format: .fixed(precision: 1), privacy: .public) \
                askUserQuestionCount=\(p.askCount, privacy: .public)
                """
            )

            // One-shot: report how many heightOfRow calls landed during the first
            // run-loop turn after open (ALL rows ⇒ no lazy-measure win; a small
            // subset ⇒ lazy measurement could defer most of the precompute cost).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Self.log.debug(
                    "table.openperf.heightCalls heightOfRowCallsDuringOpen=\(self.heightOfRowCalls, privacy: .public) nodeCount=\(self.nodes.count, privacy: .public)")
            }
        }

        /// Test backstop: the cached per-block heights for `node` at the current
        /// column width, or nil if none are cached. Non-nil means a scroll-reused
        /// bubble cell will lay its blocks out from this cache rather than
        /// re-measuring (no `NSHostingController` re-alloc for a table block). (#129)
        func cachedBlockHeights(for node: TranscriptRenderNode) -> [CGFloat]? {
            blockHeightCache[BlockHeightKey(id: node.id, version: node.contentVersion, width: columnWidth)]
        }

        /// Test backstop: number of present rows whose EXACT height is already
        /// cached at the current column width. After `precomputeBottomWindow()`
        /// this is the bottom-window count (≤ `bottomEagerWindow`); the rest are
        /// sized by the per-kind estimate until realized. A realized row also
        /// becomes exact (measured + corrected in `viewFor`), so this grows as the
        /// user scrolls. (#129)
        var cachedHeightRowCount: Int {
            let width = columnWidth
            return nodes.reduce(into: 0) { count, node in
                let key = HeightKey(id: node.id, version: node.contentVersion, width: width)
                if heightCache[key] != nil { count += 1 }
            }
        }

        /// Authoritative natural content height of `node` at `width`, measured via
        /// the proven width-honouring `sizeThatFits` path over the `.fixedSize`
        /// row root, cached by `(id, contentVersion, width)`. A nil node (a row
        /// index AppKit asked for out of range) yields a small safe default.
        private func measuredHeight(for node: TranscriptRenderNode?, width: CGFloat) -> CGFloat {
            guard let node else { return 44 }
            let key = HeightKey(id: node.id, version: node.contentVersion, width: width)
            if let cached = heightCache[key] { return cached }

            let height: CGFloat
            if case .chatBubble(let item) = node.kind {
                // Chat bubbles: exact per-block height (TextKit-1 `usedRect` for
                // prose, one-shot `sizeThatFits` for tables) summed with
                // inter-block spacing, plus fixed chrome. This makes the row height
                // equal the cell's drawn block-stack height by construction.
                //
                // Instrumented in two phases so we know whether the cost is
                // RENDERING (markdown → attributed string; fenced code is rendered
                // PLAIN here — syntax highlighting is async + off-main) or
                // MEASURING (TK1 `usedRect`). (#129)
                let branchStart = DispatchTime.now().uptimeNanoseconds
                let renderStart = DispatchTime.now().uptimeNanoseconds
                let blocks = composedBubbleBlocks(for: node, item: item)
                let renderEnd = DispatchTime.now().uptimeNanoseconds
                let bodyWidth = TranscriptBubbleGeometry.bodyWidth(
                    columnWidth: width, role: TranscriptBubbleGeometry.role(for: item))
                // Measure each block once and CACHE the per-block heights so the
                // realized cell reuses them (no NSHostingController re-alloc for a
                // table block on scroll). The row's body height is the SAME summed-
                // plus-spacing form, so render == measure by construction.
                let perBlock = blockMeasurer.blockHeights(blocks, bodyWidth: bodyWidth)
                blockHeightCache[BlockHeightKey(id: node.id, version: node.contentVersion, width: width)] = perBlock
                let blocksHeight = blockMeasurer.blocksHeight(fromBlockHeights: perBlock)
                let measureEnd = DispatchTime.now().uptimeNanoseconds
                // The role carries the header budget: a peer bubble draws a sender
                // header the cell adds to the SAME block stack, and measure has to
                // reserve it here or the row drifts from what renders (#129). The
                // role and the setting together set the inner padding, which
                // `bubbleView` hands the cell from the same two values.
                height = TranscriptBubbleGeometry.rowHeight(
                    blocksHeight: blocksHeight,
                    role: TranscriptBubbleGeometry.role(for: item),
                    quiet: quietToolRows)
                openPerf.chatBubbleNanos &+= measureEnd &- branchStart
                openPerf.chatBubbleRenderNanos &+= renderEnd &- renderStart
                openPerf.chatBubbleMeasureNanos &+= measureEnd &- renderEnd
                openPerf.chatBubbleCount += 1
            } else if let presentation = ActivityRowFormatter.presentation(for: node, quiet: quietToolRows) {
                // Native activity rows are ONE line by construction (the title is
                // truncated, never wrapped), so their height is a fixed chrome
                // height — no `sizeThatFits`, no SwiftUI work. This is what keeps
                // these rows off the per-row hosting precompute cost. (#129)
                let branchStart = DispatchTime.now().uptimeNanoseconds
                height = Self.activityRowHeight(style: presentation.style)
                openPerf.activityNanos &+= DispatchTime.now().uptimeNanoseconds &- branchStart
                openPerf.activityCount += 1
            } else {
                // Remaining hosted (SwiftUI) path — currently only AskUserQuestion.
                let branchStart = DispatchTime.now().uptimeNanoseconds
                measuringController.rootView = AnyView(rowRootView(for: node))
                let proposed = NSSize(width: width, height: .greatestFiniteMagnitude)
                let measured = measuringController.sizeThatFits(in: proposed).height
                height = measured > 0 ? measured : 44
                openPerf.askNanos &+= DispatchTime.now().uptimeNanoseconds &- branchStart
                openPerf.askCount += 1
            }

            heightCache[key] = height
            return height
        }

        // MARK: Column width

        /// Content width available to a hosted row, derived from the table's
        /// current width. Mirrors the per-card inset used by the SwiftUI path so
        /// measured heights match what is rendered.
        private var columnWidth: CGFloat {
            guard let tableView else { return 0 }
            let raw = tableView.bounds.width
            return max(raw, 1)
        }

        // MARK: NSTableViewDataSource

        func numberOfRows(in tableView: NSTableView) -> Int {
            nodes.count
        }

        // MARK: NSTableViewDelegate

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            // Open-path instrumentation (#129): count how many heightOfRow calls
            // AppKit makes so we can tell whether it asks for every row up front
            // or only the visible window. Logged once via the one-shot dispatch.
            heightOfRowCalls += 1
            let width = columnWidth
            guard row >= 0, row < nodes.count else {
                return Self.estimate(for: nil, width: width, quiet: quietToolRows)
            }
            let node = nodes[row]

            // LAZY MEASUREMENT (#129): if this row's EXACT height is already cached
            // (bottom-window precompute, or a previously-realized row), return it —
            // a pure cache hit. Otherwise return a GOOD cheap per-kind estimate (no
            // TextKit/SwiftUI layout). The row is then measured exactly when it is
            // realized in `viewFor`, which corrects the estimate via
            // `noteHeightOfRows`. The estimate is calibrated to sit a little UNDER
            // the measurement, so that correction GROWS the row — a row that grows
            // pushes not-yet-read content down off screen, while one that shrinks
            // pulls content up into the reading area as a visible jump. Returning
            // our OWN estimate — not relying on AppKit's single blended estimate
            // (which we disabled) — is what keeps a deep scroll-up landing close
            // before the correction.
            let key = HeightKey(id: node.id, version: node.contentVersion, width: width)
            if let cached = heightCache[key] { return cached }
            // Lazy estimate: serve a cached estimate if we already computed one for
            // this key, else compute it ONCE and cache. AppKit asks for a row's
            // height repeatedly (~3×) before realizing it; without this cache each
            // ask re-scans the message text. The exact cache above always wins, so
            // a realized row stops hitting the estimate path entirely. (#129)
            if let cachedEstimate = estimateCache[key] { return cachedEstimate }
            let estimate = Self.estimate(for: node, width: width, quiet: quietToolRows)
            estimateCache[key] = estimate
            return estimate
        }

        func tableView(
            _ tableView: NSTableView,
            viewFor tableColumn: NSTableColumn?,
            row: Int
        ) -> NSView? {
            guard row >= 0, row < nodes.count else { return nil }
            let node = nodes[row]

            // LAZY MEASUREMENT (#129): note whether this row's EXACT height was
            // already cached BEFORE we build the cell. If it was NOT (the row was
            // sized by the estimate in `heightOfRow`), the cell-building path below
            // measures and caches the exact height as a side effect; once the cell
            // is configured we compare the now-cached exact height to the estimate
            // AppKit used and, if they differ, ask AppKit to re-lay just this row.
            let width = columnWidth
            let wasExact = isExactHeightCached(node, width: width)
            // Read the estimate AppKit actually used out of the cache rather than
            // recomputing it: `heightOfRow` has already computed and stored it for
            // this exact key, and recomputing paid the whole per-line scan a second
            // time on every realize (measured 33 ms on a 250 KB message).
            let estimateUsed = wasExact ? 0 : cachedEstimate(node, width: width)
            let cell = makeCell(tableView, node: node, row: row, width: width)
            if !wasExact {
                correctRowHeightIfNeeded(
                    tableView, row: row, node: node, width: width, estimate: estimateUsed)
            }
            return cell
        }

        /// Whether `node`'s exact height is already in the cache at `width` — i.e.
        /// `heightOfRow` returned an exact value (not the estimate) for this row.
        private func isExactHeightCached(_ node: TranscriptRenderNode, width: CGFloat) -> Bool {
            heightCache[HeightKey(id: node.id, version: node.contentVersion, width: width)] != nil
        }

        /// The estimate `heightOfRow` served for this row, from the cache it stored
        /// it in. Falls back to computing one only if the row is being realized
        /// without ever having been sized — which `heightOfRow` makes impossible in
        /// practice, but a miss must not silently report a zero-height estimate and
        /// suppress the correction.
        private func cachedEstimate(_ node: TranscriptRenderNode, width: CGFloat) -> CGFloat {
            let key = HeightKey(id: node.id, version: node.contentVersion, width: width)
            if let cached = estimateCache[key] { return cached }
            let estimate = Self.estimate(for: node, width: width, quiet: quietToolRows)
            estimateCache[key] = estimate
            return estimate
        }

        /// If the now-cached EXACT height differs from the `estimate` AppKit used
        /// for a freshly-realized (previously-estimated) row, ask AppKit to re-lay
        /// just this row, wrapped in a zero-duration animation so the height change
        /// is instant (no animated grow/shrink).
        ///
        /// Rows reach here from off screen as well as on it: from AppKit's
        /// overdraw region around the viewport, and from any accessibility
        /// client that sizes a cell, which can realize every row of the
        /// transcript. A row lying wholly above the viewport moves everything
        /// the reader sees when it corrects, so its correction holds the first
        /// visible row still (`pendingRealizeAnchor`), and a held prepend or jump
        /// anchor is re-pinned when the row lies above it. A row that straddles
        /// the viewport's top edge, lies inside the viewport or lies below it
        /// moves only the rows below its top, and gets no compensation. (#129)
        private func correctRowHeightIfNeeded(
            _ tableView: NSTableView,
            row: Int,
            node: TranscriptRenderNode,
            width: CGFloat,
            estimate: CGFloat
        ) {
            let key = HeightKey(id: node.id, version: node.contentVersion, width: width)
            guard let exact = heightCache[key], abs(exact - estimate) > 0.5 else { return }
            guard tableView.numberOfRows > row else { return }

            // Whether the row lies above the viewport is read before the
            // correction, off the height the reader's view was laid out with.
            // Once an anchor is held, nothing here needs reading: it is
            // restored against whatever heights the rows above have by then.
            // Skipped while the coordinator moves the clip itself
            // (`isRestoringAnchor`): the tail clamp, jump anchor or prepend
            // anchor owns where it lands.
            if !isRestoringAnchor, pendingRealizeAnchor == nil, pendingPrependAnchor == nil,
               pendingJumpAnchor == nil,
               let clip = scrollView?.contentView,
               tableView.rect(ofRow: row).maxY <= clip.bounds.minY,
               let anchor = capturePrependAnchor(acceptingPositionalIDs: true), anchor.id != nil {
                pendingRealizeAnchor = anchor
                // The same double pin the prepend and jump paths use: the end
                // of the layout pass restores it, and so does the next turn,
                // whether or not a pass has run by then.
                DispatchQueue.main.async { [weak self] in
                    guard let self, let held = self.pendingRealizeAnchor else { return }
                    self.restorePrependAnchor(held)
                }
            }

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row))
            }
            // A row above a held prepend or jump anchor just changed height,
            // which moved the anchor by the same amount: re-pin it. Rows at or
            // below the anchor cannot move it. A realize anchor is not re-pinned
            // here: it waits for the end of the layout pass.
            if let anchor = pendingPrependAnchor, row < anchorRowIndex(anchor) {
                restorePrependAnchor(anchor)
            }
            if let anchor = pendingJumpAnchor, row < anchorRowIndex(anchor) {
                restorePrependAnchor(anchor)
            }
        }

        /// Builds the cell for `node`, measuring its exact height as a side effect
        /// (the per-kind cell configure all flow through `measuredHeight`, which
        /// caches). Dual/triple dispatch: chat bubbles → attributed bubble cell,
        /// native activity rows → `ActivityRowCellView`, AskUserQuestion → SwiftUI
        /// hosting cell.
        private func makeCell(
            _ tableView: NSTableView,
            node: TranscriptRenderNode,
            row: Int,
            width: CGFloat
        ) -> NSView? {
            // Chat bubbles render as exactly-measured attributed text in a
            // selectable NSTextView (render height == measure height by
            // construction); every other kind keeps the SwiftUI hosting path.
            if case .chatBubble(let item) = node.kind {
                return bubbleView(tableView, node: node, item: item)
            }

            // Native activity rows (tool headers, system reminders, skill bodies,
            // subagent summaries) render in ONE AppKit `ActivityRowCellView` — no
            // per-row `NSHostingController`. Only AskUserQuestion (a full
            // multi-bubble card) falls through to the SwiftUI hosting path below
            // (its presentation is nil).
            if let presentation = ActivityRowFormatter.presentation(for: node, quiet: quietToolRows) {
                return activityView(tableView, node: node, presentation: presentation)
            }

            let cell = dequeueOrMakeCell(tableView)
            // Lock the hosting view to the SAME box `heightOfRow` measured —
            // `columnWidth × measuredHeight` — so the SwiftUI content renders into
            // exactly the row's box. This is what makes render-height == row-height
            // by construction and removes the live clip/gap that an unconstrained
            // hosting-view width (wrapping at a different width than measurement)
            // produced.
            let reservedHeight = measuredHeight(for: node, width: width)
            cell.setContentBox(width: width, height: reservedHeight)
            cell.hostingView.rootView = AnyView(rowRootView(for: node))
            return cell
        }

        /// Dequeues (or makes) the dedicated attributed bubble cell and configures
        /// it from the SAME composed string `heightOfRow` measured, locked to the
        /// SAME `columnWidth × cachedHeight` box.
        private func bubbleView(
            _ tableView: NSTableView,
            node: TranscriptRenderNode,
            item: TranscriptItem
        ) -> NSView {
            let cell: TranscriptBubbleCellView
            if let reused = tableView.makeView(withIdentifier: Self.bubbleCellID, owner: self)
                as? TranscriptBubbleCellView {
                cell = reused
            } else {
                cell = TranscriptBubbleCellView()
                cell.identifier = Self.bubbleCellID
            }
            let width = columnWidth
            let role: TranscriptBubbleGeometry.Role = TranscriptBubbleGeometry.role(for: item)
            let blocks = composedBubbleBlocks(for: node, item: item)
            // `measuredHeight` caches the row height AND (for a chat bubble) the
            // per-block heights as a side effect, so reading the block-height cache
            // afterward is a hit on the common scroll-reuse path — the cell then
            // never re-measures a table block. A miss (defensive) hands an empty
            // array; the cell re-measures per block.
            let height = measuredHeight(for: node, width: width)
            let blockHeights = blockHeightCache[
                BlockHeightKey(id: node.id, version: node.contentVersion, width: width)] ?? []
            // Resolved on every configure rather than cached with the composed
            // blocks: the composed cache is keyed by `contentVersion`, which covers
            // the sender (it is part of the item) but NOT the worktree list the
            // sender resolves against. Recomputing keeps a renamed or newly-loaded
            // worktree from leaving a stale link behind. It cannot move the row
            // height either way — the header's height is a role constant.
            var navigate: (@MainActor (UUID) -> Void)?
            if let appState = context.appState {
                navigate = { @MainActor id in appState.navigateToWorktree(id) }
            }
            let peerHeader = TranscriptBubbleGeometry.peerHeader(
                for: item,
                worktrees: context.appState?.allWorktrees ?? [],
                navigate: navigate)
            // A peer message is the one chat bubble whose overlay shows something
            // the bubble does not: the delivery it arrived in, envelope and
            // preamble included (`TranscriptOverlayView.peerBody`). Without this
            // the overlay is unreachable from a bubble — every other row kind
            // reaches it through `ActivityRowPresentation.openTargetID`, and
            // `.chatBubble` has no presentation. Wired for peer rows ONLY: a user
            // or assistant bubble has nothing extra to show, so its menu is
            // unchanged.
            var showDelivered: (() -> Void)?
            if case .peerMessage = item, let openOverlay = context.openTranscriptOverlay {
                let itemID = item.id
                showDelivered = { openOverlay(itemID) }
            }
            cell.configure(
                blocks: blocks,
                blockHeights: blockHeights,
                sourceText: TranscriptBubbleGeometry.text(for: item),
                role: role,
                quiet: quietToolRows,
                peerHeader: peerHeader,
                accessibilityAttribution: TranscriptBubbleGeometry.accessibilityAttribution(for: item),
                bodyWidth: TranscriptBubbleGeometry.bodyWidth(columnWidth: width, role: role),
                columnWidth: width,
                cachedHeight: height,
                onLinkClicked: context.onLinkClicked,
                onShowDelivered: showDelivered
            )
            return cell
        }

        /// Dequeues (or makes) the native activity cell and configures it from
        /// `presentation`, locked to `columnWidth × measuredHeight`. The click
        /// closure routes to the transcript overlay (most kinds) or the thread
        /// navigation (Agent/Task) per the presentation's target; a nil target
        /// (plain subagent summary) is a no-op.
        private func activityView(
            _ tableView: NSTableView,
            node: TranscriptRenderNode,
            presentation: ActivityRowPresentation
        ) -> NSView {
            let cell: ActivityRowCellView
            if let reused = tableView.makeView(withIdentifier: Self.activityCellID, owner: self)
                as? ActivityRowCellView {
                cell = reused
            } else {
                cell = ActivityRowCellView()
                cell.identifier = Self.activityCellID
            }
            let width = columnWidth
            let height = measuredHeight(for: node, width: width)
            let openOverlay = context.openTranscriptOverlay
            let onOpen: (() -> Void)?
            if case .activityGroupSummary(let summary) = node.kind {
                let toggleGroup = context.toggleActivityGroup
                onOpen = { toggleGroup?(summary.id, !summary.isExpanded) }
            } else {
                // The formatter only ever sets `openTargetID` (subagent drill-in
                // was removed); a nil target is a no-op.
                onOpen = presentation.openTargetID.map { target in
                    { openOverlay?(target) }
                }
            }
            cell.configure(
                presentation: presentation,
                columnWidth: width,
                height: height,
                onOpen: onOpen
            )
            return cell
        }

        private func dequeueOrMakeCell(_ tableView: NSTableView) -> TranscriptHostingCellView {
            if let reused = tableView.makeView(withIdentifier: Self.cellID, owner: self)
                as? TranscriptHostingCellView {
                return reused
            }
            let cell = TranscriptHostingCellView()
            cell.identifier = Self.cellID
            return cell
        }

        /// Resolves a peer sender against the app's ACTIVE worktrees, for the
        /// SwiftUI bubble's sender header. Nil without an `AppState`, which leaves
        /// the header plain rather than clickable.
        private var peerSenderResolution: (@MainActor (PeerSender) -> UUID?)? {
            guard let appState = context.appState else { return nil }
            return { @MainActor sender in
                PeerSenderResolver.resolve(sender, worktrees: appState.allWorktrees)
            }
        }

        /// Follows a resolved peer sender, through the same entry point a
        /// `tbd://open?worktree=<uuid>` click uses.
        private var openWorktree: (@MainActor (UUID) -> Void)? {
            guard let appState = context.appState else { return nil }
            return { @MainActor id in appState.navigateToWorktree(id) }
        }

        /// Builds the SwiftUI root view for a node: the existing
        /// `SelectableTranscriptRow` with the transcript environment injected so
        /// card affordances (overlay open, thread drill, text selection) work
        /// exactly as in the SwiftUI pane.
        private func rowRootView(for node: TranscriptRenderNode) -> some View {
            SelectableTranscriptRow(node: node, terminalID: context.terminalID)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                // Measure AND render at the view's natural content height. Without
                // this, any row whose SwiftUI content has flexible vertical layout
                // reports a HUGE height when proposed an unbounded height
                // (`sizeThatFits` with `.greatestFiniteMagnitude`), producing the
                // ~600pt empty gaps. Pinning vertical to the content's natural
                // height makes the measured height equal the rendered height. (#129)
                .fixedSize(horizontal: false, vertical: true)
                // The table pane is display-of-history with a single height
                // measurement per row, so its AskUserQuestion cards must render
                // statically (non-collapsible, fixed height) — otherwise a tap
                // collapses a historic card and breaks the cached row height.
                // The pending-question interaction lives in the live SwiftUI
                // pane, which leaves this env false. (#129)
                .environment(\.transcriptStaticCards, true)
                // The SwiftUI bubble's peer sender header resolves and follows
                // through the same two capabilities the native cell gets. Absent
                // them the header still draws — the name simply is not clickable.
                .environment(\.transcriptPeerSenderResolution, peerSenderResolution)
                .environment(\.transcriptOpenWorktree, openWorktree)
                .environment(\.openTranscriptOverlay, context.openTranscriptOverlay)
                .environment(\.toggleTranscriptActivityGroup, context.toggleActivityGroup)
                .environmentIfPresent(context.appState)
        }

        // MARK: Activity-row height

        /// Single-line subheadline height + vertical insets for a native activity
        /// row. Exact because the row is one truncated line: the title's tallest
        /// font is subheadline; the plain summary variant uses caption2. Vertical
        /// insets are the chrome's 4 (top) + 4 (bottom), and the row is at least
        /// as tall as the 14pt icon.
        private static let chromeRowHeight: CGFloat = {
            let font = NSFont.preferredFont(forTextStyle: .subheadline)
            let line = ceil(font.ascender - font.descender + font.leading)
            return ceil(max(line, 14) + 4 + 4)
        }()

        // The plain subagent-summary variant mirrors `SubagentSummaryRow`: a bare
        // caption2 HStack with NO vertical chrome padding, so its height is just
        // the caption2 line height (matching the SwiftUI oracle, ~13pt).
        private static let plainSummaryRowHeight: CGFloat = {
            let font = NSFont.preferredFont(forTextStyle: .caption2)
            return ceil(font.ascender - font.descender + font.leading)
        }()

        /// The quiet-tool-rows row: the chrome row's one subheadline line, at
        /// least as tall as the 14pt icon, with 2 (top) + 2 (bottom) insets
        /// instead of 4 + 4. Its text badges are no taller than the line:
        /// the error text is subheadline itself and the neutral text caption2.
        /// The intercell gap stays the table's 4pt.
        private static let quietRowHeight: CGFloat = {
            let font = NSFont.preferredFont(forTextStyle: .subheadline)
            let line = ceil(font.ascender - font.descender + font.leading)
            return ceil(max(line, 14) + 2 + 2)
        }()

        static func activityRowHeight(style: ActivityRowPresentation.RowStyle) -> CGFloat {
            switch style {
            case .chrome: return chromeRowHeight
            case .plainSummary: return plainSummaryRowHeight
            case .quiet: return quietRowHeight
            }
        }

        // MARK: Estimate

        /// Rendered height of one line fragment set in `font`, which is what the
        /// bubble's TextKit-1 `usedRect` reports per wrapped line. Derived from the
        /// font rather than frozen as a number: the theme's body font is
        /// `NSFont.preferredFont(forTextStyle: .body)`, so a host running a
        /// different system text size renders taller lines and a constant would be
        /// wrong there. `defaultLineHeight(for:)` is exactly the metric TextKit
        /// lays a fragment out at — measured against the production renderer it
        /// reproduces the true 16.0 pt body line for 13 pt SF to the point, which
        /// `ceil(ascender - descender + leading)` does not for every face (the
        /// monospaced code font rounds up from 15.31). (#129)
        private static func lineHeight(of font: NSFont) -> CGFloat {
            ceil(NSLayoutManager().defaultLineHeight(for: font))
        }

        /// Height of one wrapped prose line in a chat bubble (16.0 pt at 13 pt SF).
        private static let bubbleLineHeight: CGFloat =
            lineHeight(of: TranscriptTextTheme.chatBubble.bodyFont)
        /// Height of one line inside a fenced code block. `codeFont` is the
        /// monospaced face at the SAME point size as the body font, so this
        /// currently equals `bubbleLineHeight` — kept separate because that is a
        /// property of the theme, not a law.
        private static let codeLineHeight: CGFloat =
            lineHeight(of: TranscriptTextTheme.chatBubble.codeFont)
        /// Height of the trailing token-usage badge's own line. The badge is set in
        /// `NSFont.systemFont(ofSize: 9)` by `TranscriptBubbleGeometry.composedBlocks`.
        private static let badgeLineHeight: CGFloat = lineHeight(of: NSFont.systemFont(ofSize: 9))
        /// Line height of an ATX heading, indexed by `level - 1` (h1…h6). Headings
        /// are set in a scaled semibold system font, so they are materially taller
        /// than body prose (22 pt for h1 at 13 pt SF).
        private static let headingLineHeights: [CGFloat] = (1...6).map {
            lineHeight(of: TranscriptTextTheme.chatBubble.headingFont(level: $0))
        }
        /// Height of one GFM table grid row (header or body). MEASURED against the
        /// production `TranscriptTableView` at 2 and 4 columns and 2–7 grid rows: a
        /// non-wrapping row is 24.0 pt at every one of them. A row whose cell text
        /// wraps is taller (48 pt for two lines) and is deliberately not modelled —
        /// see `chatBubbleEstimate`.
        private static let tableRowHeight: CGFloat = 24

        /// Correction applied to the body font's raw mean character advance to turn
        /// it into the divisor `ceil(len / charsPerLine)` wants. MEASURED, not
        /// guessed: sweeping this factor against 1920 paragraph layouts (480
        /// generated paragraphs laid out at each of the four body widths the pane
        /// uses) and counting how often the arithmetic line count equals the
        /// laid-out one puts the peak on a broad plateau over 0.992…1.004, around
        /// 93% of paragraphs, falling away by more than ten points of exactness 4%
        /// to either side. The value is picked from INSIDE that plateau, at the end
        /// where the residual leans low: 106 paragraphs one line short against 38
        /// one line long, a mean of −0.035 lines per paragraph.
        ///
        /// Two ~1% effects sit underneath it and pull opposite ways — word wrap's
        /// ragged right edge fits ~1.2% fewer characters on a line than the pure
        /// advance says, while `ceil` rounds up ~1.2% more often than the true line
        /// count does. Both are small, which is why the plateau is broad; the old
        /// 7.0 pt/char constant was 14% off and had no plateau to sit on.
        ///
        /// `TranscriptEstimatorAccuracyTests.wrapArithmeticStaysCalibrated` is the
        /// standing guard: it re-runs the comparison (not the sweep) on every test
        /// run and fails if exactness falls off the plateau or the residual stops
        /// leaning low.
        private static let wrapCalibration: CGFloat = 0.994

        /// Representative English prose the mean character advance is taken from.
        /// Any long natural-language sample works; this one is fixed so the derived
        /// constant is reproducible.
        private static let advanceSample = """
            The table reserves space for an unrealized row with a cheap arithmetic \
            estimate, then corrects it to the measured height the moment the row is \
            realized, which means a biased estimate shows up to the reader as content \
            sliding under the cursor rather than as a wrong number anywhere.
            """

        /// Horizontal advance charged per prose character when approximating the
        /// wrapped line count — the theme body font's own mean advance over
        /// representative prose (6.138 pt at 13 pt SF), times `wrapCalibration`.
        /// Derived from the font for the same reason `bubbleLineHeight` is: a host
        /// at a different system text size wraps at a different character count,
        /// and the frozen 7.0 pt this replaces was 14% wrong even at the default
        /// size.
        ///
        /// `bodyWidth / this` is the number of characters that fit on a FULL
        /// (non-final) line, which is the quantity `ceil(len / charsPerLine)`
        /// wants: a paragraph of `len` characters fills ⌈len ÷ full-line capacity⌉
        /// lines. It yields 107 characters at the assistant body width of 656 pt,
        /// against a measured mean of 105.3 characters per laid-out full line.
        private static let bubbleCharAdvance: CGFloat = {
            meanAdvance(of: TranscriptTextTheme.chatBubble.bodyFont) * wrapCalibration
        }()

        /// What one character of an inline `code span` costs in body characters.
        /// The inline-code face is monospaced, so it is materially WIDER per
        /// character than the proportional body font (1.17× at the default size)
        /// — and this transcript's assistant prose is full of `file/paths` and
        /// `symbolNames()`. Ignoring it made a 200-character paragraph carrying one
        /// code span estimate two lines where it draws three.
        private static let inlineCodeCharWeight: CGFloat = {
            meanAdvance(of: TranscriptTextTheme.chatBubble.inlineCodeFont)
                / meanAdvance(of: TranscriptTextTheme.chatBubble.bodyFont)
        }()

        private static func meanAdvance(of font: NSFont) -> CGFloat {
            NSAttributedString(string: advanceSample, attributes: [.font: font]).size().width
                / CGFloat(advanceSample.count)
        }

        /// GOOD cheap per-kind height ESTIMATE — pure arithmetic, NO TextKit or
        /// SwiftUI layout — returned by `heightOfRow` for a row whose exact height
        /// is not yet cached, and corrected to the measured height when the row
        /// realizes. Calibrated to land within a few points of the measurement, and
        /// to leave what error remains on the LOW side so the correction GROWS the
        /// row: a row that grows as it realizes pushes not-yet-read content further
        /// down (off screen, unnoticed), while one that shrinks pulls content up
        /// into the reading area as a visible jump. (#129)
        ///
        /// * chatBubble: `chatBubbleEstimate` walks the message's source lines once
        ///   and sums what each will render as — wrapped prose lines, list items,
        ///   fenced code, GFM table grid rows, attached images — plus the paragraph
        ///   spacing between them and the bubble's chrome, whose inner padding
        ///   `quiet` drops for an assistant message as the measured height does.
        /// * activity rows (systemReminder / skillBody / non-Ask toolCall /
        ///   subagentSummary): the row is ONE truncated line, so its height is the
        ///   EXACT fixed chrome height (`activityRowHeight`) — cheap and exact, no
        ///   estimate error. `quiet` (the quiet-tool-rows setting) gives every
        ///   row but the plain summary the quiet height instead, as
        ///   `ActivityRowPresentation.quieted(indented:)` restyles every chrome
        ///   row.
        /// * askUserQuestion (a hosted SwiftUI card): a calibrated constant; the
        ///   realized card measures exactly and corrects.
        /// * prompt cards: the permission card and the interactive question card
        ///   each have their own count-driven estimate.
        static func estimate(for node: TranscriptRenderNode?, width: CGFloat, quiet: Bool = false) -> CGFloat {
            guard let node else { return 32 }
            let lineStyle: ActivityRowPresentation.RowStyle = quiet ? .quiet : .chrome
            switch node.kind {
            case .chatBubble(let item):
                return chatBubbleEstimate(item, badgeUsage: node.badgeUsage, columnWidth: width, quiet: quiet)
            case .systemReminder, .skillBody:
                return activityRowHeight(style: lineStyle)
            case .activityGroupSummary:
                return activityRowHeight(style: lineStyle)
            case .subagentSummary:
                return activityRowHeight(style: .plainSummary)
            case .thinking:
                return activityRowHeight(style: lineStyle)
            case .toolCall(_, let name, let inputJSON, _, _, _):
                // AskUserQuestion is the one toolCall that stays a hosted SwiftUI
                // card (its activity presentation is nil); every other toolCall is
                // a one-line chrome activity row.
                if let prompt = node.pendingPrompt, prompt.rendersAsPromptCard, prompt.kind == .permission {
                    return permissionCardEstimate(prompt)
                }
                if let prompt = node.pendingPrompt, prompt.rendersAsPromptCard, prompt.kind == .question,
                   prompt.rendersAsInteractiveQuestionCard {
                    return interactiveQuestionCardEstimate(prompt)
                }
                if name == "AskUserQuestion" { return askUserQuestionEstimate(inputJSON: inputJSON) }
                return activityRowHeight(style: lineStyle)
            }
        }

        /// Estimated height of an unrealized AskUserQuestion card, corrected
        /// exactly when the card realizes.
        ///
        /// The card is a stack of chat bubbles — one per question, one per option
        /// (the table pane renders these cards always-expanded and static), plus an
        /// answer bubble. Measured against the production card, that structure is
        /// startlingly linear in the COUNTS and almost flat in the text: 1 question
        /// with 1/2/4/6 options is 171/213/297/381 pt (42 pt per option, dead
        /// straight), and 1/2/3 questions with two options each is 213/378/543
        /// (165 pt per question, likewise). A question whose text is four times
        /// longer moves the card not at all.
        ///
        /// The counts come from DECODING the payload with the same shape the card
        /// itself decodes, not from scanning it for `"question":` and `"label":`.
        /// A scan cannot tell a sound payload from a malformed one, and the two
        /// render as completely different things: a payload the card cannot decode
        /// falls back to a small raw-JSON block, so a renamed key or an option
        /// whose `label` is a number — exactly what the fallback exists for —
        /// counted as a full card and over-reserved by up to 210 pt. Decoding is
        /// affordable here precisely because this kind is rare and the result is
        /// memoized in `estimateCache`; the scan bought nothing for the risk.
        ///
        /// The base is 40 rather than the 48 the fit gives, which buys a uniform
        /// 8 pt under-reservation on every answered card and lands exactly on a
        /// PENDING one (measured 163 for 1×1 with no result yet, against 171
        /// answered). Where the card does grow past its counts — a question,
        /// description or free-form answer long enough to wrap — it only grows, so
        /// the estimate falls further under: -50 pt at worst across thirteen card
        /// shapes, against the -59 to -439 pt of the flat constant it replaced.
        static let askCardBase: CGFloat = 40
        static let askCardPerQuestion: CGFloat = 81
        static let askCardPerOption: CGFloat = 42
        /// An option whose description is absent, null or empty draws one line less.
        static let askCardPerBareOption: CGFloat = 27
        /// An input the card cannot decode renders a compact raw-JSON block —
        /// measured 53 to 79 pt across malformed payloads. Sized under all of them.
        static let askCardFallbackHeight: CGFloat = 50

        /// Decoded with the card's OWN `Question` (and therefore its own `Option`),
        /// not a local mirror of it.
        ///
        /// A mirror is unsound in the direction that matters. The safety property
        /// is `decodes here ⇒ decodes there`, and a mirror carrying only the
        /// required fields breaks it: Swift's synthesized `decodeIfPresent` THROWS
        /// on a present-but-wrong-typed value and returns nil only for an absent or
        /// null one, so a payload malformed in an OPTIONAL field — `"description":
        /// 5`, `"multiSelect": "false"` — decoded against the mirror and failed
        /// against the card, re-creating the +139 pt over-reservation the decode was
        /// introduced to remove. Sharing the card's types makes the two agree by
        /// construction rather than by review.
        private struct AskCardInput: Decodable {
            let questions: [AskUserQuestionCard.Question]
        }

        /// Estimated height of an unrealized permission prompt card: its fixed
        /// preview and footer, the title, and one line per suggestion. The
        /// realized card measures exactly and corrects.
        static func permissionCardEstimate(_ prompt: PendingPromptPresentation) -> CGFloat {
            let chrome: CGFloat = 8 + 16 + 20 + 18
            var height = chrome + PermissionPromptCard.previewHeight + PermissionPromptCard.footerHeight
            if prompt.hasSuggestions {
                height += 14 + 16 * CGFloat(prompt.suggestionLines.count)
            }
            return height
        }

        /// Estimated height of an unrealized interactive question card
        /// (`InteractiveQuestionCard`), corrected exactly when the card realizes.
        ///
        /// That card is laid out differently from the static AskUserQuestion
        /// card `askUserQuestionEstimate` models: compact option rows rather
        /// than one bubble each, descriptions cut to two lines, an Other row
        /// under every question, and one fixed footer. Its height therefore
        /// follows the counts alone. Line heights are the fonts' one-line
        /// heights rounded down, so what error remains is on the low side.
        static func interactiveQuestionCardEstimate(_ prompt: PendingPromptPresentation) -> CGFloat {
            // Outer vertical padding, the role header line and its spacing, and
            // the bubble's vertical padding.
            let chrome: CGFloat = 8 + (12 + 3) + 16
            var height = chrome + InteractiveQuestionCard.footerHeight
            for question in prompt.questions {
                // The stack spacing that separates this block from what follows.
                height += 10
                if let header = question.header, !header.isEmpty, header != question.text {
                    height += 12 + 4
                }
                // The question line, the block's spacing, the options' top padding.
                height += 13 + 4 + 4
                for option in question.options {
                    // Row padding and its label line, then the row spacing.
                    height += 6 + 14 + 2
                    if let description = option.description, !description.isEmpty {
                        height += 2 + 12
                    }
                }
                // The Other row: its text field and the row padding.
                height += 22 + 6
            }
            return height
        }

        static func askUserQuestionEstimate(inputJSON: String) -> CGFloat {
            guard let decoded = try? JSONDecoder().decode(
                AskCardInput.self, from: Data(inputJSON.utf8)), !decoded.questions.isEmpty else {
                return askCardFallbackHeight
            }
            var height = askCardBase + askCardPerQuestion * CGFloat(decoded.questions.count)
            for question in decoded.questions {
                for option in question.options {
                    // An option with no description draws one line less inside its
                    // bubble. Measured -15 pt per option, dead straight across 1, 2
                    // and 4 options and across two questions; an empty string
                    // behaves exactly like an absent or null one.
                    height += (option.description ?? "").isEmpty
                        ? askCardPerBareOption
                        : askCardPerOption
                }
            }
            return height
        }

        /// Arithmetic height estimate for a chat bubble. ONE pass over the message's
        /// source lines, no markdown parse and no text layout.
        ///
        /// The model mirrors what `MarkdownAttributedRenderer.renderBlocks` +
        /// `MessageBlockMeasurer` actually produce, which is what makes it accurate
        /// rather than merely cheap:
        ///
        /// * The message renders as an ordered list of BLOCKS — runs of prose, GFM
        ///   tables, attached images — separated by `interBlockSpacing`. Table and
        ///   image source lines are therefore counted ONCE, by their own term; the
        ///   prose loop skips them instead of also charging them as prose (charging
        ///   both put a four-row table 140 pt over).
        /// * Inside a prose block the renderer emits one paragraph per non-blank
        ///   source line and stamps each with a TRAILING spacing — `paragraphSpacing`
        ///   for ordinary text, the much tighter `listItemSpacing` for a list item —
        ///   which the LAST paragraph of the block does not pay. Blank source lines
        ///   render nothing at all: they are separators, not lines, so charging one
        ///   for each was 2 pt of over-estimate per paragraph break.
        /// * A fenced code block draws only its code lines; the ``` delimiters and
        ///   the language tag are not drawn. When such a block is followed by more
        ///   prose the visitor's trailing newline survives as one empty line
        ///   fragment, which is charged here in place of paragraph spacing.
        ///
        /// Five shapes are deliberately NOT modelled because they need real layout
        /// to see. Four of them make this estimate SMALL, which is the safe
        /// direction since an under-reservation grows on realize; the fifth is the
        /// one residual that goes the other way, and it is called out as such:
        ///
        /// * a GFM cell whose text wraps (that grid row is 48 pt, not 24) —
        ///   measured -48 pt on a four-times-wrapping cell;
        /// * a `- - -` or `* * *` thematic break, which the list-item test claims
        ///   before the rule test can — measured -12 pt for both, while the `---`
        ///   spelling is exact;
        /// * a list item whose continuation lines wrap inside the 24 pt list
        ///   indent — measured exact out to 20 wrapped lines, so the indent has
        ///   yet to cost a whole line in practice;
        /// * a blockquote, whose `headIndent`/`firstLineHeadIndent` are also the
        ///   24 pt list indent, so it wraps narrower than the body width used here
        ///   while its `> ` markers are still counted as drawn characters —
        ///   measured exact to 12 wrapped lines and -16 pt (one line) at 20.
        ///
        /// * — the one on the UNSAFE side — a NESTED list (`- outer` /
        ///   `  - inner`) or a list-item continuation that follows a BLANK line.
        ///   Both collapse to a single rendered line today, because
        ///   `visitListItem` flattens an item's children inline and a nested list
        ///   or a second paragraph arrives with no break between them. The
        ///   arithmetic here predicts what those SHOULD draw — 2 lines at
        ///   `listItemSpacing` for the nested pair, which is exactly what it
        ///   returns — so it reads as a +20 to +40 pt OVER-reservation only for as
        ///   long as the renderer mangles them. Teaching the estimator to reproduce
        ///   the collapse would encode the defect in a second place and make fixing
        ///   the renderer a silent two-file trap. It is the largest single family
        ///   in the generated corpus's residual.
        ///
        /// The image term is not an approximation at all: an attached image is laid
        /// out at `TranscriptImageGeometry.displaySize`, which derives from a
        /// SYNCHRONOUS header-only probe (~0.1 ms, cached per file) rather than a
        /// decode — so the estimate can read the same true size the exact
        /// measurement will. Without it a screenshot row estimated ~1 line of prose
        /// for the marker text and then corrected by up to ~200pt on realize,
        /// dragging every row below it.
        private static func chatBubbleEstimate(
            _ item: TranscriptItem,
            badgeUsage: TokenUsage?,
            columnWidth: CGFloat,
            quiet: Bool
        ) -> CGFloat {
            let bodyWidth = TranscriptBubbleGeometry.bodyWidth(
                columnWidth: columnWidth, role: TranscriptBubbleGeometry.role(for: item))
            let charsPerLine = max(Int(bodyWidth / bubbleCharAdvance), 12)
            let text = TranscriptBubbleGeometry.text(for: item)

            // Remove terminal-paste wrappers (user prompts only) and then split on
            // image markers exactly as `renderBlocks` does, so neither wrapper is
            // counted as prose: each image contributes its own block height. Text
            // with neither (the overwhelmingly common case) costs a substring
            // search per pass and yields a single text segment.
            var blocks = BlockAccumulator(charsPerLine: charsPerLine)
            let typed = TranscriptBubbleGeometry.role(for: item) == .user
                ? TranscriptPastedContent.unwrap(text)
                : text
            for segment in TranscriptImageMarker.split(typed) {
                switch segment {
                case .text(let run):
                    blocks.appendTextRun(run)
                case .image(let attachment):
                    blocks.appendBlock(
                        MessageBlockMeasurer.imageSize(attachment, bodyWidth: bodyWidth).height)
                }
            }
            blocks.flushProse()
            // The badge is appended to the LAST prose block (a new paragraph there,
            // so the paragraph before it starts paying its trailing spacing), or —
            // when the message has no prose at all — becomes a trailing prose block
            // of its own.
            if badgeUsage != nil { blocks.appendBadge() }

            // No floor: a message that renders to NO blocks — one that is only raw
            // HTML, or only a reference-link definition — measures at bare chrome,
            // and flooring it to one line put it 16 pt over.
            return TranscriptBubbleGeometry.rowHeight(
                blocksHeight: blocks.totalHeight,
                role: TranscriptBubbleGeometry.role(for: item),
                quiet: quiet)
        }

        /// Accumulates the estimated block structure of one chat message: a
        /// sequence of prose / table / image blocks separated by
        /// `interBlockSpacing`, where a prose block is a sequence of paragraph
        /// units each of which pays a trailing spacing unless it is the block's
        /// last. Pure arithmetic over source lines.
        ///
        /// `@MainActor` because it reads the main-actor theme and the lazy
        /// font-derived constants above (a nested type does not inherit the
        /// enclosing class's isolation); it is only ever built inside
        /// `chatBubbleEstimate`, which is already on the main actor.
        @MainActor
        private struct BlockAccumulator {
            let charsPerLine: Int

            /// Summed heights of the blocks already closed.
            private var closedBlocksHeight: CGFloat = 0
            private var closedBlockCount = 0
            /// Whether any closed block is prose — the badge merges into the last
            /// such block rather than becoming a block of its own.
            private var hasProseBlock = false
            /// Height of the prose block currently being built, and the trailing
            /// spacing owed by its most recent unit (charged only if another unit
            /// follows).
            private var proseHeight: CGFloat = 0
            private var proseUnits = 0
            private var pendingTrailing: CGFloat = 0
            /// Paragraph spacing carried by the STYLE of the last prose block's
            /// final unit — what a paragraph appended after it would pay. Not the
            /// same as `pendingTrailing`, which for a code block is the phantom
            /// empty line rather than a paragraph spacing.
            private var lastProseUnitStyleSpacing: CGFloat = 0
            private var pendingUnitStyleSpacing: CGFloat = 0

            init(charsPerLine: Int) {
                self.charsPerLine = charsPerLine
            }

            /// Total body height: every block plus the spacing between them.
            var totalHeight: CGFloat {
                guard closedBlockCount > 0 else { return 0 }
                return closedBlocksHeight
                    + TranscriptBubbleGeometry.interBlockSpacing * CGFloat(closedBlockCount - 1)
            }

            /// Adds one already-sized block (image or table).
            mutating func appendBlock(_ height: CGFloat) {
                flushProse()
                closedBlocksHeight += height
                closedBlockCount += 1
            }

            /// Closes the prose block under construction, if any.
            mutating func flushProse() {
                guard proseUnits > 0 else { return }
                closedBlocksHeight += proseHeight
                closedBlockCount += 1
                hasProseBlock = true
                lastProseUnitStyleSpacing = pendingUnitStyleSpacing
                proseHeight = 0
                proseUnits = 0
                pendingTrailing = 0
                pendingUnitStyleSpacing = 0
            }

            /// One rendered paragraph: `lines` fragments of `lineHeight`, followed
            /// by `trailing` points of spacing IF another unit follows it in the
            /// same block.
            /// `styleSpacing` defaults to `trailing` because for every unit but a
            /// fenced code block the two ARE the same number; the fence is the one
            /// place where what follows pays 0 while the unit itself is followed by
            /// a phantom empty line.
            private mutating func appendUnit(
                lines: Int,
                lineHeight: CGFloat,
                trailing: CGFloat,
                styleSpacing: CGFloat? = nil
            ) {
                if proseUnits > 0 { proseHeight += pendingTrailing }
                proseHeight += CGFloat(max(lines, 1)) * lineHeight
                pendingTrailing = trailing
                pendingUnitStyleSpacing = styleSpacing ?? trailing
                proseUnits += 1
            }

            /// Wrapped line count of a source line at an effective wrap width of
            /// `charsPerLine / widthScale` characters.
            private func wrappedLines(_ line: String, widthScale: CGFloat = 1) -> Int {
                let capacity = max(Int(CGFloat(charsPerLine) / widthScale), 1)
                let length = Self.drawnLength(of: line)
                return max(1, (length + capacity - 1) / capacity)
            }

            /// Length of `line` measured in BODY characters — what it will cost on
            /// a wrapped line, rather than how many characters the markdown source
            /// spends saying it.
            ///
            /// Three kinds of markup are not drawn and so are not charged:
            ///
            /// * backticks, whose CONTENTS are drawn in the wider monospaced
            ///   inline-code face and are charged at `inlineCodeCharWeight`;
            /// * a link's destination — `[text](https://…)` draws `text` and
            ///   nothing else, and this transcript's prose is full of doc, PR and
            ///   file links. A 100-character URL was 100 characters of reservation
            ///   that never appeared, measured at +16 pt per link;
            /// * a reference link's `[ref]` suffix, and its `[ref]: url` definition
            ///   line, which draws nothing at all.
            ///
            /// A run of inline spaces is charged once, because cmark collapses one
            /// to a single space before anything is drawn.
            ///
            /// Emphasis markers are still counted: `**` and `*` are two to four
            /// characters against a whole line, and they make the line estimate
            /// LONGER, which is the direction that under-reserves once the ceiling
            /// rounds — the safe one.
            private static func drawnLength(of line: String) -> Int {
                guard line.contains("`") || line.contains("[") || line.contains("  ") else {
                    return line.count
                }
                var total: CGFloat = 0
                var inCode = false
                let characters = Array(line)
                var index = 0
                while index < characters.count {
                    let character = characters[index]
                    if character == "`" {
                        inCode.toggle()
                        index += 1
                        continue
                    }
                    if !inCode, character == "[",
                       let close = Self.matchingBracket(in: characters, from: index) {
                        // `[text](dest)` or `[text][ref]`: the text is drawn, the
                        // destination is not.
                        let after = close + 1
                        if after < characters.count, characters[after] == "(" || characters[after] == "[" {
                            let terminator: Character = characters[after] == "(" ? ")" : "]"
                            if let end = characters[after...].firstIndex(of: terminator) {
                                total += CGFloat(close - index - 1)
                                index = end + 1
                                continue
                            }
                        }
                    }
                    if character == " ", !inCode, index > 0, characters[index - 1] == " " {
                        // cmark collapses a run of inline whitespace to one space,
                        // so the extra characters are never drawn.
                        index += 1
                        continue
                    }
                    total += inCode ? inlineCodeCharWeight : 1
                    index += 1
                }
                return Int(total.rounded())
            }

            /// Index of the `]` closing the `[` at `open`, or nil if it is unclosed.
            private static func matchingBracket(in characters: [Character], from open: Int) -> Int? {
                var depth = 0
                var index = open
                while index < characters.count {
                    if characters[index] == "[" { depth += 1 }
                    if characters[index] == "]" {
                        depth -= 1
                        if depth == 0 { return index }
                    }
                    index += 1
                }
                return nil
            }

            /// How an HTML block may begin, if `line` begins one.
            enum HTMLBlockStart {
                /// CommonMark types 1-6: may INTERRUPT a paragraph, no blank line
                /// needed before it.
                case interrupting
                /// CommonMark type 7 — a complete tag alone on its line. May only
                /// START a block, never interrupt a paragraph.
                case blockStartOnly
            }

            /// Classifies `line` as the opening of a raw-HTML block, or nil.
            ///
            /// Two failures made this worth doing properly rather than testing for
            /// a leading `<`:
            ///
            /// * types 1-6 can interrupt a paragraph with NO blank line before
            ///   them, and gating the whole branch on a block start charged an
            ///   interrupting `<div>` as six lines of prose — +96 pt, twice the
            ///   ceiling the generated corpus allows for a whole message;
            /// * "`<` then a letter" is far wider than CommonMark, so a paragraph
            ///   led by an autolink (`<https://…>`) or by inline HTML (`<span>`)
            ///   was swallowed whole and charged nothing — measured -80 and -68 pt.
            ///   Under-reserving is the safe direction, but a blank-line-free run
            ///   charged 32 pt however long it is defeats the deep-scroll landing
            ///   this estimate exists for.
            private static func htmlBlockStart(_ line: String) -> HTMLBlockStart? {
                guard line.hasPrefix("<"), line.count > 1 else { return nil }
                // Types 2-5: comment, processing instruction, declaration, CDATA.
                if line.hasPrefix("<!") || line.hasPrefix("<?") { return .interrupting }

                var rest = line.dropFirst()
                if rest.first == "/" { rest = rest.dropFirst() }
                let name = rest.prefix { $0.isLetter || $0.isNumber }
                guard !name.isEmpty else { return nil }
                // The tag name has to actually END for this to be a tag at all —
                // `<https://…>` fails here on the colon, which is what keeps an
                // autolink out.
                let after = rest.dropFirst(name.count).first
                guard after == nil || after == " " || after == ">" || after == "/" else { return nil }

                if htmlBlockTagNames.contains(name.lowercased()) { return .interrupting }
                // Type 7: any other complete tag, alone on its line.
                return line.hasSuffix(">") ? .blockStartOnly : nil
            }

            /// CommonMark's type-6 block tag names — the ones whose opening tag may
            /// interrupt a paragraph. Inline tags (`span`, `em`, `code`, `a`, `img`)
            /// are deliberately absent: those only ever open a block under type 7,
            /// alone on their line.
            private static let htmlBlockTagNames: Set<String> = [
                "address", "article", "aside", "base", "basefont", "blockquote", "body", "caption",
                "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt",
                "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset",
                "h1", "h2", "h3", "h4", "h5", "h6", "head", "header", "hr", "html", "iframe",
                "legend", "li", "link", "main", "menu", "menuitem", "nav", "noframes", "ol",
                "optgroup", "option", "p", "param", "pre", "script", "search", "section", "style",
                "summary", "table", "tbody", "td", "textarea", "tfoot", "th", "thead", "title",
                "tr", "track", "ul"
            ]

            /// Whether `line` is a reference-link DEFINITION — `[ref]: url` — which
            /// the renderer consumes and draws nothing for.
            private static func isLinkDefinition(_ line: String) -> Bool {
                guard line.hasPrefix("[") else { return false }
                guard let close = line.firstIndex(of: "]") else { return false }
                let rest = line[line.index(after: close)...]
                return rest.hasPrefix(":")
            }

            /// Appends the blocks a marker-free run of message text renders as.
            ///
            /// Walks the source lines once with a single line of LOOKAHEAD, which is
            /// what setext headings and pipe-less GFM tables need to be recognised
            /// at all — both are defined by the line that FOLLOWS them.
            mutating func appendTextRun(_ run: String) {
                let theme = TranscriptTextTheme.chatBubble
                let lines = Array(run.split(omittingEmptySubsequences: false,
                                            whereSeparator: Self.isLineTerminator))
                var pendingTableRows = 0
                /// Whether the unit most recently appended was a list item, so an
                /// INDENTED line following it is that item's continuation rather
                /// than a paragraph of its own.
                var lastUnitWasListItem = false
                /// Whether the next line starts a fresh block — the top of the run,
                /// or the line after a blank.
                var atBlockStart = true
                /// Whether the last unit appended was an ordinary PARAGRAPH. An
                /// indented code block is the one construct that cannot interrupt
                /// one (CommonMark reserves the indentation for lazy continuation),
                /// but it opens perfectly well straight after a heading, a table or
                /// a fence — gating it on `atBlockStart` charged those as prose and
                /// cost up to 80 pt.
                var lastUnitWasParagraph = false
                /// Whether a list is still open. Unlike `lastUnitWasListItem` this
                /// SURVIVES a blank line, because an indented line under a list is
                /// that list's continuation however loosely it is written — never
                /// the indented code block the same indentation would open at the
                /// top level.
                var inListContext = false

                func flushTable() {
                    guard pendingTableRows > 0 else { return }
                    appendBlock(CGFloat(pendingTableRows) * tableRowHeight)
                    pendingTableRows = 0
                }

                var index = 0
                while index < lines.count {
                    let raw = lines[index]
                    let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    index += 1

                    if line.isEmpty {
                        // A blank source line draws nothing — the separation it
                        // expresses is already paid by the previous unit's trailing
                        // spacing. It does end a list and a table, though: what
                        // follows is a fresh block, not a continuation.
                        flushTable()
                        lastUnitWasListItem = false
                        lastUnitWasParagraph = false
                        atBlockStart = true
                        continue
                    }

                    // Fenced code: the ``` delimiters and the language tag are not
                    // drawn, only the lines between them.
                    if line.hasPrefix("```") || line.hasPrefix("~~~") {
                        flushTable()
                        var fenceLines = 0
                        var closed = false
                        while index < lines.count {
                            let fenceLine = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
                            index += 1
                            if fenceLine.hasPrefix("```") || fenceLine.hasPrefix("~~~") {
                                closed = true
                                break
                            }
                            // Code never wraps into fewer lines than it has; long
                            // lines do wrap, but the tail indent makes that rare
                            // enough that one source line == one drawn line is the
                            // better model.
                            fenceLines += 1
                        }
                        appendCodeUnit(lines: fenceLines, terminated: closed)
                        lastUnitWasListItem = false
                        inListContext = false
                        lastUnitWasParagraph = false
                        atBlockStart = false
                        continue
                    }

                    // Indented code block: four spaces (or a tab) at the top of a
                    // block. It draws in the code face with NO paragraph spacing
                    // between its lines, so charging each line as a paragraph cost
                    // 32 pt on a three-line block and 304 on a twenty-line one.
                    if !inListContext, !lastUnitWasParagraph, Self.indentWidth(of: raw) >= 4 {
                        flushTable()
                        var codeLines = 1
                        var lookahead = index
                        while lookahead < lines.count {
                            let next = lines[lookahead]
                            let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                // A blank line only ends the block if what follows
                                // is not indented too.
                                var probe = lookahead + 1
                                while probe < lines.count,
                                      lines[probe].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    probe += 1
                                }
                                guard probe < lines.count, Self.indentWidth(of: lines[probe]) >= 4 else { break }
                                codeLines += probe - lookahead
                                lookahead = probe
                                continue
                            }
                            guard Self.indentWidth(of: next) >= 4 else { break }
                            codeLines += 1
                            lookahead += 1
                        }
                        index = lookahead
                        appendCodeUnit(lines: codeLines, terminated: true)
                        lastUnitWasParagraph = false
                        atBlockStart = false
                        continue
                    }

                    // Raw HTML draws NOTHING: the renderer implements no
                    // `visitHTMLBlock`, so `defaultVisit` walks zero children and
                    // emits an empty string. A `<details>` block was 96 pt of
                    // reservation for blank space.
                    if let htmlStart = Self.htmlBlockStart(line),
                       atBlockStart || htmlStart == .interrupting {
                        flushTable()
                        while index < lines.count,
                              !lines[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            index += 1
                        }
                        lastUnitWasListItem = false
                        inListContext = false
                        lastUnitWasParagraph = false
                        atBlockStart = false
                        continue
                    }

                    // A reference-link definition is consumed by the parser and
                    // drawn as nothing.
                    if Self.isLinkDefinition(line) {
                        flushTable()
                        atBlockStart = false
                        continue
                    }

                    // GFM grid row — with leading pipes, or, since cmark-gfm accepts
                    // it, without them, in which case the row is only recognisable
                    // by the delimiter line underneath it. A table inside a
                    // blockquote (`> | A | B |`, or nested `> > |`) is lifted out
                    // and drawn as its own grid block, so its rows are tested with
                    // the quote markers stripped.
                    let row = Self.strippingBlockquoteMarkers(line[...])
                    if row.contains("|"),
                       pendingTableRows > 0 || row.hasPrefix("|")
                        || (index < lines.count
                            && Self.isTableDelimiter(Self.strippingBlockquoteMarkers(lines[index]))) {
                        // The `|---|` separator draws as a border rather than a row,
                        // so it is not counted.
                        let cells = row.filter { $0 != "|" && $0 != "-" && $0 != ":" && $0 != " " }
                        if !cells.isEmpty { pendingTableRows += 1 }
                        lastUnitWasListItem = false
                        inListContext = false
                        lastUnitWasParagraph = false
                        atBlockStart = false
                        continue
                    }
                    flushTable()

                    // Setext heading: the underline is not drawn, and the line above
                    // it is set in the heading face rather than the body one.
                    if index < lines.count, let level = Self.setextLevel(of: lines[index]),
                       !Self.isListItem(line), Self.headingLevel(of: line) == nil {
                        index += 1
                        appendHeadingUnit(line: line, level: level)
                        lastUnitWasListItem = false
                        inListContext = false
                        lastUnitWasParagraph = false
                        atBlockStart = false
                        continue
                    }

                    if let level = Self.headingLevel(of: line) {
                        appendHeadingUnit(line: line, level: level)
                        lastUnitWasListItem = false
                        inListContext = false
                        lastUnitWasParagraph = false
                        atBlockStart = false
                        continue
                    }

                    // A line that opens a list item, and an INDENTED line carrying
                    // an open item's continuation, are both spaced with the tight
                    // `listItemSpacing`: `visitListItem` pulls the item's inline
                    // children out, so the soft break before a continuation sits
                    // inside the item's own paragraph style rather than starting a
                    // fresh 16 pt paragraph. `lastUnitWasListItem` covers the tight
                    // form and `inListContext` the loose one, where a blank line
                    // sits between the item and its continuation.
                    let indented = raw.first == " " || raw.first == "\t"
                    let isListItem = Self.isListItem(line) || (indented && (lastUnitWasListItem || inListContext))
                    appendUnit(
                        lines: wrappedLines(line),
                        lineHeight: bubbleLineHeight,
                        trailing: isListItem ? theme.listItemSpacing : theme.paragraphSpacing)
                    lastUnitWasListItem = isListItem
                    lastUnitWasParagraph = !isListItem
                    // An ordinary, unindented paragraph is what closes a list.
                    if isListItem {
                        inListContext = true
                    } else if !indented {
                        inListContext = false
                    }
                    atBlockStart = false
                }
                flushTable()
            }

            /// A code block of `lines` drawn lines. When more content follows a
            /// TERMINATED block, the visitor's surviving trailing newline shows up
            /// as one empty line fragment, which is charged in place of paragraph
            /// spacing; the block's own style carries none, which is what a trailing
            /// usage badge would pay.
            private mutating func appendCodeUnit(lines: Int, terminated: Bool) {
                appendUnit(lines: lines,
                           lineHeight: codeLineHeight,
                           trailing: terminated ? bubbleLineHeight : 0,
                           styleSpacing: 0)
            }

            /// A heading, whose scaled font both draws taller than body prose and
            /// wraps at proportionally fewer characters.
            private mutating func appendHeadingUnit(line: String, level: Int) {
                let theme = TranscriptTextTheme.chatBubble
                let scale = theme.headingFont(level: level).pointSize / theme.bodyFont.pointSize
                appendUnit(lines: wrappedLines(line, widthScale: scale),
                           lineHeight: headingLineHeights[level - 1],
                           trailing: theme.paragraphSpacing)
            }

            /// Charges the trailing token-usage badge.
            ///
            /// `composedBlocks` merges it into the last PROSE block as
            /// `existing + "\n" + badge`, which turns the block's final paragraph
            /// into a non-final one — so the spacing that appears is whatever THAT
            /// paragraph's own style carries, not a fixed `paragraphSpacing`.
            /// Measured: 27 pt after ordinary prose (16 + the badge's 11 pt line),
            /// 15 pt after a bullet or ordered list (`listItemSpacing` is 4), and
            /// 11 pt after a fenced code block, whose style sets no paragraph
            /// spacing at all. Charging 16 unconditionally over-reserved 12 pt on
            /// the list shape and 16 on the fence — the shrink direction, on the
            /// very common "assistant summarises in bullets" message.
            ///
            /// With no prose to join, the badge becomes its own trailing block and
            /// pays `interBlockSpacing` instead (17 pt measured after a table).
            mutating func appendBadge() {
                if hasProseBlock {
                    closedBlocksHeight += lastProseUnitStyleSpacing + badgeLineHeight
                } else {
                    appendBlock(badgeLineHeight)
                }
            }

            /// The three line endings CommonMark recognises — and NOT the other
            /// things `Character.isNewline` reports, which cmark draws as ordinary
            /// characters.
            ///
            /// Splitting on the single `Character` `"\n"` is not enough, because
            /// `"\r\n"` is ONE extended grapheme cluster in Swift and therefore not
            /// equal to `"\n"`. A CRLF message contains no `"\n"` Character at all,
            /// so the old split handed back the entire message as a single line:
            /// no paragraphs, no list items, no fences, no table rows, one estimated
            /// line for the lot. Measured on a six-line CRLF message, that reserved
            /// 48 pt against a rendered 128.
            private static func isLineTerminator(_ character: Character) -> Bool {
                character == "\n" || character == "\r" || character == "\r\n"
            }

            /// Leading indentation of `line` in columns, counting a tab as four.
            /// Four or more at the top of a block opens an indented code block.
            private static func indentWidth(of line: Substring) -> Int {
                var width = 0
                for character in line {
                    if character == " " {
                        width += 1
                    } else if character == "\t" {
                        width += 4
                    } else {
                        break
                    }
                    if width >= 4 { return width }
                }
                return width
            }

            /// `line` without its leading blockquote markers: each `>` and the
            /// spaces or tabs around it, however deeply nested (`> > | A |`).
            private static func strippingBlockquoteMarkers(_ line: Substring) -> Substring {
                var rest = line.drop(while: { $0 == " " || $0 == "\t" })
                while rest.first == ">" {
                    rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
                }
                return rest
            }

            /// Whether `line` is a GFM table delimiter row — `| --- | --- |` or the
            /// leading-pipe-free `--- | ---`. It is what identifies the row ABOVE it
            /// as a table header, which is the only way a pipe-less table can be
            /// recognised at all. Requires a pipe, so a setext `-----` underline and
            /// a `---` thematic break are not mistaken for one.
            private static func isTableDelimiter(_ line: Substring) -> Bool {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.contains("|"), trimmed.contains("-") else { return false }
                return trimmed.allSatisfy { $0 == "-" || $0 == ":" || $0 == "|" || $0 == " " }
            }

            /// Setext underline level: 1 for a run of `=`, 2 for a run of `-`, nil
            /// otherwise. The underline is not drawn; it re-faces the line above it.
            private static func setextLevel(of line: Substring) -> Int? {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, indentWidth(of: line) < 4 else { return nil }
                if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
                if trimmed.allSatisfy({ $0 == "-" }) { return 2 }
                return nil
            }

            /// ATX heading level (1…6) of `line`, or nil. `#hashtag` is not a
            /// heading — CommonMark requires whitespace (or end of line) after the
            /// hashes.
            private static func headingLevel(of line: String) -> Int? {
                var level = 0
                for character in line {
                    if character == "#" {
                        level += 1
                        if level > 6 { return nil }
                    } else {
                        return (level > 0 && character == " ") ? level : nil
                    }
                }
                return level > 0 ? level : nil
            }

            /// Whether `line` opens a bullet or ordered list item — the units the
            /// renderer spaces with the tight `listItemSpacing` instead of a full
            /// paragraph break.
            private static func isListItem(_ line: String) -> Bool {
                if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") { return true }
                var digits = 0
                for character in line {
                    if character.isNumber {
                        digits += 1
                        continue
                    }
                    guard digits > 0, character == "." || character == ")" else { return false }
                    let rest = line.dropFirst(digits + 1)
                    return rest.first == " "
                }
                return false
            }
        }

        // MARK: Streaming update

        /// Apply a new poll result with a minimal table op derived from
        /// `TranscriptStreamPlan`. Captures at-bottom BEFORE the edit so a grown
        /// document doesn't misjudge whether to follow the tail.
        ///
        /// `activityToggleToken` distinguishes the two reasons a node array can
        /// change shape. Streaming grows the transcript at the tail, and a viewer
        /// parked at the bottom expects to follow it. A disclosure toggle instead
        /// splices rows in (or out) UNDER the row the user just clicked, and there
        /// the only acceptable outcome is that the clicked row does not move: the
        /// toggle also classifies as a `.rebuild` (indices shift and the summary
        /// node's `contentVersion` folds in `isExpanded`), so without this signal
        /// the tail-follow below would re-pin the bottom and translate everything
        /// on screen upward by the height of the rows just revealed.
        ///
        /// `prependToken` is the same kind of signal for earlier history arriving
        /// at the FRONT of the array (only the remote pane bumps it). A prepend
        /// also classifies as a `.rebuild`; with the viewport away from the
        /// bottom, the reload would leave the clip at its old document offset, so
        /// the reader would see whatever rows now sit there. A moved token
        /// instead holds the top visible row still (see `PrependAnchor`). At the
        /// bottom the ordinary tail-follow already keeps the view still.
        ///
        /// `quietToolRows` is the row style for native activity rows, and it sets
        /// whether an assistant message keeps its inner vertical padding. A
        /// change re-measures every such row (`restyleRowHeights`: user and
        /// peer messages keep their heights, since the setting does not touch
        /// them) and reloads the table even when the node array is unchanged — a
        /// lone tool row reads the setting only here. Away from the bottom, the
        /// top visible row is held still across that reload as a prepend's is.
        /// Defaulted off for the tests that drive the coordinator without it.
        func update(
            nodes newNodes: [TranscriptRenderNode],
            atBottom: Binding<Bool>,
            activityToggleToken: Int,
            linkRoot: String,
            prependToken: Int = 0,
            quietToolRows: Bool = false
        ) {
            // Keep the observer's binding fresh (SwiftUI hands us a new binding
            // each update).
            atBottomBinding = atBottom
            // Consume the toggle token unconditionally — BEFORE any early return —
            // so a toggle that lands on a `.noop` (or on a torn-down view) cannot
            // leave the signal armed and suppress the tail-follow of a later,
            // genuine streaming append.
            let isActivityToggle = activityToggleToken != lastActivityToggleToken
            lastActivityToggleToken = activityToggleToken
            // The prepend token likewise, so a token bumped on a `.noop` cannot
            // anchor a later, unrelated rebuild.
            let isPrepend = prependToken != lastPrependToken
            lastPrependToken = prependToken
            // `scrollView` must exist (downstream `scrollToEnd` / `isAtBottom`
            // read it via the stored property); bind it only to gate on presence.
            guard let tableView, scrollView != nil else { return }
            // Whatever this update does to the rows or the clip, report the
            // jump-to-bottom flag and the near-top answer once it has landed, on
            // the next main-queue turn: `update` runs inside SwiftUI's
            // `updateNSView`, where the flag's write, or the state a pane writes
            // from `onNearTop`, is a mid-update mutation SwiftUI drops (see
            // `scheduleViewportStateReport()`).
            defer { scheduleViewportStateReport() }
            // A row-style change restyles rows whose nodes did not change, so it
            // takes the rebuild path whatever the plan says.
            let quietChanged = quietToolRows != self.quietToolRows
            if quietChanged {
                self.quietToolRows = quietToolRows
                restyleRowHeights(reachableFrom: nodes + newNodes)
            }
            let plannedStep = TranscriptStreamPlan.step(previous: previousNodes, next: newNodes)
            let step: TranscriptStreamStep = quietChanged ? .rebuild : plannedStep
            // A held anchor describes the array it was restored into: rows that
            // change again (or a new prepend) supersede it. A `.noop` — SwiftUI
            // re-rendering the pane, e.g. for state the pane wrote from
            // `onNearTop` — leaves it held so heights still settling above the
            // reader keep re-pinning it.
            //
            // A realize anchor goes the same way, but is put back first: a
            // correction above the viewport may have grown the document
            // without the clip having followed yet, and `isAtBottom()` and a
            // prepend's capture below must read the clip where the reader
            // sees it. It is restored against the old rows, still in `nodes`.
            if step != .noop || isPrepend {
                pendingPrependAnchor = nil
                if let held = pendingRealizeAnchor {
                    restorePrependAnchor(held)
                    pendingRealizeAnchor = nil
                }
            }
            // A jump anchor is held by row identity, so appended rows and a
            // re-rendered tail, which only add or change rows below it, keep it.
            // A rebuild re-lays the rows around it, and a prepend brings its own
            // anchor for where the reader is looking.
            if step == .rebuild || isPrepend { releaseJumpAnchor(isPrepend ? .prepend : .rebuild) }

            // Worktree-root change: the composed blocks carry the `.link` ranges
            // the link pass baked in, and `composedCache` is keyed by
            // `(id, contentVersion)` alone — so a row composed against the empty
            // root of a not-yet-loaded worktree keeps its plain text forever, on
            // every cache hit, however live the resolver itself reads the root.
            // Drop the composed blocks so the rows recompose against the new
            // root. Measured HEIGHTS survive deliberately: linking adds only
            // `.foregroundColor` and `.underlineStyle`, neither of which changes
            // layout, so `heightCache`/`estimateCache`/`blockHeightCache` still
            // describe the rows they were measured for.
            let rootChanged = lastLinkRoot != linkRoot
            if rootChanged {
                lastLinkRoot = linkRoot
                composedCache.removeAll(keepingCapacity: true)
            }

            // Width change: heights re-flow, so drop the cache, recompute every
            // height at the new width, then reload (a true rebuild, paired with a
            // full cache clear + recompute per FIX 1d).
            let width = columnWidth
            if abs(width - cachedColumnWidth) > 0.5 {
                cachedColumnWidth = width
                pendingPrependAnchor = nil
                pendingRealizeAnchor = nil
                releaseJumpAnchor(.widthChange)
                heightCache.removeAll(keepingCapacity: true)
                estimateCache.removeAll(keepingCapacity: true)
                composedCache.removeAll(keepingCapacity: true)
                blockHeightCache.removeAll(keepingCapacity: true)
                nodes = newNodes
                previousNodes = newNodes
                precomputeBottomWindow()
                tableView.reloadData()
                refreshPromptOutline()
                return
            }

            guard step != .noop else {
                previousNodes = newNodes
                nodes = newNodes
                // Nothing about the content moved, but a root change means every
                // realized cell holds prose composed against the old root.
                if rootChanged { tableView.reloadData() }
                // A prepend token on an unchanged array still released a held
                // jump target above, so the rule picks the active prompt again.
                if isPrepend { refreshActivePrompt() }
                return
            }

            let wasAtBottom = isAtBottom()
            // Follow the tail only for content the SESSION produced. A user-driven
            // disclosure toggle keeps the viewport exactly where it is, so the row
            // that was clicked stays under the pointer and only the content below
            // it moves. (Everything above the clicked row keeps its cached exact
            // height across the rebuild, so its rows do not re-lay either.)
            let followsTail = wasAtBottom && !isActivityToggle
            // From here until the follow runs, the active prompt waits for it
            // (`isAwaitingTailFollow`): the table ops below grow the document
            // past a clip that has not followed yet.
            if followsTail { queuedTailFollowGeneration = scrollGeneration }
            // Capture BEFORE `nodes` is replaced: the visible rows are read off
            // the old geometry and the old node array. A row-style change holds
            // the reader's row the same way; it adds no rows at the front, so a
            // positional id still names the same row — unless a prepend arrived
            // with it.
            let prependAnchor = (isPrepend || quietChanged) && !wasAtBottom
                ? capturePrependAnchor(acceptingPositionalIDs: !isPrepend)
                : nil
            let oldCount = nodes.count
            nodes = newNodes
            previousNodes = newNodes

            switch step {
            case .noop:
                break
            case .rebuild:
                // True rebuild: the row ORDER changed, but every cache here is
                // content-addressed by `(id, contentVersion[, width])`, so a
                // surviving entry still describes the row it was measured for.
                // Prune to what the new list can reach, measure the bottom window
                // exactly, reload (older rows lazily estimate + correct on realize).
                pruneCaches(to: newNodes)
                precomputeBottomWindow()
                tableView.reloadData()
            case let .append(fromIndex):
                let newCount = newNodes.count
                guard newCount > fromIndex, fromIndex <= oldCount else {
                    pruneCaches(to: newNodes)
                    precomputeBottomWindow()
                    tableView.reloadData()
                    break
                }
                // Measure the newly-appended bottom rows EXACTLY before the insert,
                // so the streaming tail (which is on-screen) never displays from an
                // estimate. `precomputeBottomWindow` measures the bottom window —
                // which contains the just-appended rows — and is idempotent, so it
                // only measures rows not already cached.
                precomputeBottomWindow()
                let inserted = IndexSet(integersIn: fromIndex..<newCount)
                tableView.insertRows(at: inserted, withAnimation: [])
            case .updateLast:
                let last = newNodes.count - 1
                guard last >= 0 else { break }
                // Invalidate the last node's cached height across widths AND its
                // composed string (a growing streaming bubble must re-render and
                // re-measure), recompute its exact height, then ask the table to
                // re-fetch its cell and height.
                invalidateHeight(for: newNodes[last])
                invalidateComposed(for: newNodes[last])
                _ = measuredHeight(for: newNodes[last], width: columnWidth)
                if tableView.numberOfRows > last {
                    tableView.reloadData(
                        forRowIndexes: IndexSet(integer: last),
                        columnIndexes: IndexSet(integer: 0)
                    )
                    // FIX 1(c): this is a genuine post-hoc height change (the
                    // streamed last row grew), so `noteHeightOfRows` is legitimate
                    // here — but wrap it in a zero-duration NSAnimationContext so
                    // the row doesn't animate its height change.
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0
                        tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integer: last))
                    }
                }
            }

            // A root change must re-fetch every realized cell. `.rebuild` already
            // reloaded; `.append` and `.updateLast` leave the rows above the tail
            // showing their previously composed (unlinked) prose.
            if rootChanged, step != .rebuild { tableView.reloadData() }

            // A prepend (or a row-style change) away from the bottom: put the
            // reader's row back where it was, synchronously, so no frame ever
            // shows the clip at its stale offset. Then hold the anchor so heights
            // settling above it re-pin it (`correctRowHeightIfNeeded`), and
            // re-assert once more on the next turn, after AppKit's first layout
            // of the new rows — the same double pin the initial open uses. No
            // tail-follow: the reader is not at the bottom, and `wasAtBottom`
            // already rules it out below.
            if let prependAnchor {
                // Size the document for the new rows (row heights come from the
                // caches and per-kind estimates; nothing is realized or measured
                // here) so the clip can be placed against the new extent.
                tableView.tile()
                restorePrependAnchor(prependAnchor)
                pendingPrependAnchor = prependAnchor
                // The reload above may have captured a realize anchor; the
                // prepend anchor now owns where the clip lands.
                pendingRealizeAnchor = nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, let held = self.pendingPrependAnchor else { return }
                    self.restorePrependAnchor(held)
                }
            }

            // The tail-follow is decided against the clip as this update's own
            // table ops left it: a clamp they caused is not a later scroll that
            // supersedes the follow, so the generation is read again here.
            let tailFollowGeneration = scrollGeneration
            if followsTail { queuedTailFollowGeneration = tailFollowGeneration }

            // After the table ops and any anchor restore, so the active prompt
            // is read off the rows and clip the reader will see. A streaming
            // tick re-renders only the last row: unless that row is or was a
            // prompt, the outline cannot have changed, so skip rebuilding it,
            // recount the work — a tool call joining a collapsed group arrives
            // this way — and re-read the active prompt against the grown
            // document. With a tail-follow queued, the follow re-reads the
            // active prompt itself once the clip has followed; the entries and
            // counts are delivered now.
            if step == .updateLast, !updateLastCanChangeOutline() {
                refreshPromptWorkCounts()
                refreshActivePrompt()
            } else {
                refreshPromptOutline()
            }

            // The deferred report above reads the clip this update left. A
            // tail-follow moves the clip a turn later, so it asks for a report
            // once it has moved; a report still queued by then is shared, and
            // reads the followed clip.
            if followsTail {
                DispatchQueue.main.async { [weak self] in
                    self?.runQueuedTailFollow(decidedAt: tailFollowGeneration)
                    self?.scheduleViewportStateReport()
                }
            }
        }

        /// Brings the cached heights of every row in `candidates` whose height
        /// follows `quietToolRows` in line with the current setting, so the next
        /// `heightOfRow` answers under it.
        ///
        /// * A native activity row's cached height and estimate are dropped. Its
        ///   exact height is the style's fixed line height
        ///   (`activityRowHeight(style:)`), which the estimate returns too, so a
        ///   dropped row is never corrected on realize.
        /// * An assistant message's inner padding follows the setting
        ///   (`TranscriptBubbleGeometry.bodyVerticalPadding(for:quiet:)`) and its
        ///   blocks do not, so its exact height is re-derived from its cached
        ///   per-block heights: the same sum `measuredHeight` makes, with no text
        ///   layout. It stays exact, so a row far above the viewport does not fall
        ///   back to an estimate and correct when it is next realized. One with no
        ///   cached block heights is dropped and measured again on realize. Its
        ///   estimate is dropped.
        ///
        /// User and peer messages keep every entry: they draw a bubble, and keep
        /// its padding under both settings.
        private func restyleRowHeights(reachableFrom candidates: [TranscriptRenderNode]) {
            var activityRows = Set<String>()
            var assistantMessages = Set<String>()
            for node in candidates {
                if ActivityRowFormatter.drawsActivityRow(node) {
                    activityRows.insert(node.id)
                } else if case .chatBubble(let item) = node.kind,
                          TranscriptBubbleGeometry.role(for: item) == .assistant {
                    assistantMessages.insert(node.id)
                }
            }
            let restyled = activityRows.union(assistantMessages)
            guard !restyled.isEmpty else { return }
            estimateCache = estimateCache.filter { !restyled.contains($0.key.id) }
            var heights: [HeightKey: CGFloat] = [:]
            heights.reserveCapacity(heightCache.count)
            for (key, height) in heightCache where !activityRows.contains(key.id) {
                guard assistantMessages.contains(key.id) else {
                    heights[key] = height
                    continue
                }
                let blocksKey = BlockHeightKey(id: key.id, version: key.version, width: key.width)
                guard let perBlock = blockHeightCache[blocksKey] else { continue }
                heights[key] = TranscriptBubbleGeometry.rowHeight(
                    blocksHeight: blockMeasurer.blocksHeight(fromBlockHeights: perBlock),
                    role: .assistant,
                    quiet: quietToolRows)
            }
            heightCache = heights
        }

        /// Drops every cache entry that the new node list can no longer reach,
        /// keeping the rest.
        ///
        /// Every cache here is keyed by `(id, contentVersion[, width])`, so a
        /// stale entry — one whose row changed content, or which is gone from the
        /// list — is unreachable by construction: a lookup for the row's NEW
        /// version simply misses. Clearing them on a rebuild was therefore pure
        /// pessimism with a real cost: a row measured EXACTLY fell back to the
        /// arithmetic estimate, got re-measured on realize, and was corrected via
        /// `noteHeightOfRows` with no scroll compensation — so a visible row above
        /// the user's focus that corrected by δ dragged everything below it by δ.
        ///
        /// Keeping them needs a growth story, which is what this prune is: after
        /// it, the caches hold at most one entry per LIVE row per cache (plus
        /// whatever the width-change path already clears wholesale). Between
        /// prunes only live rows are ever measured — `.append` adds entries for
        /// the rows it appended, and `.updateLast` invalidates the grown row's
        /// entries by id before re-measuring — so a long streaming session cannot
        /// accumulate one entry per superseded `contentVersion`.
        private func pruneCaches(to newNodes: [TranscriptRenderNode]) {
            var live = Set<ComposedKey>(minimumCapacity: newNodes.count)
            for node in newNodes {
                live.insert(ComposedKey(id: node.id, version: node.contentVersion))
            }
            heightCache = heightCache.filter { live.contains(ComposedKey(id: $0.key.id, version: $0.key.version)) }
            estimateCache = estimateCache.filter { live.contains(ComposedKey(id: $0.key.id, version: $0.key.version)) }
            composedCache = composedCache.filter { live.contains($0.key) }
            blockHeightCache = blockHeightCache.filter {
                live.contains(ComposedKey(id: $0.key.id, version: $0.key.version))
            }
        }

        /// Test backstop: total entries held across every per-row cache. Bounds the
        /// growth story in `pruneCaches` — after a rebuild this cannot exceed a
        /// small multiple of the live row count.
        var totalCachedEntryCount: Int {
            heightCache.count + estimateCache.count + composedCache.count + blockHeightCache.count
        }

        /// Test backstop: the cached EXACT height for `node` at the current column
        /// width, or nil when the row would be sized by the estimate instead.
        func cachedExactHeight(for node: TranscriptRenderNode) -> CGFloat? {
            heightCache[HeightKey(id: node.id, version: node.contentVersion, width: columnWidth)]
        }

        private func invalidateHeight(for node: TranscriptRenderNode) {
            for key in heightCache.keys where key.id == node.id {
                heightCache.removeValue(forKey: key)
            }
            // Drop any cached estimate for this node too, so a growing streaming
            // bubble re-estimates (and re-measures) at its new content rather than
            // serving the stale estimate the first poll cached. (#129)
            for key in estimateCache.keys where key.id == node.id {
                estimateCache.removeValue(forKey: key)
            }
            // Drop this node's cached per-block heights — they'll be re-measured
            // (and re-cached) when the grown bubble is re-sized.
            for key in blockHeightCache.keys where key.id == node.id {
                blockHeightCache.removeValue(forKey: key)
            }
        }

        private func invalidateComposed(for node: TranscriptRenderNode) {
            for key in composedCache.keys where key.id == node.id {
                composedCache.removeValue(forKey: key)
            }
        }

        // MARK: Scrolling / at-bottom

        /// Subscribe to clip-bounds changes so `atBottom` reflects the LIVE scroll
        /// position. AppKit posts this on the main thread during every scroll
        /// (button-driven or manual), so the jump-to-bottom button hides once
        /// the viewport reaches the bottom and reappears when the user scrolls
        /// away — instead of only re-evaluating on a node update.
        ///
        /// AppKit posts the notification synchronously, from inside whatever
        /// moved the clip. When that is the coordinator scrolling during
        /// `updateNSView` — a jump-to-bottom token, a scroll-to-row request, a
        /// reload that clamps the clip — the observer runs inside SwiftUI's
        /// update. So it never writes SwiftUI state directly: the `atBottom`
        /// flag and the `onNearTop` report go through
        /// `scheduleViewportStateReport()`. Its AppKit-side work — releasing
        /// held anchors, superseding a queued tail-follow, moving the prompt
        /// rail's active notch — stays synchronous.
        func startObservingScroll() {
            guard let clip = scrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(clipBoundsDidChange),
                name: NSView.boundsDidChangeNotification,
                object: clip
            )
            lastClipOriginY = clip.bounds.minY
        }

        @objc private func clipBoundsDidChange() {
            #if DEBUG
            let originBefore = lastClipOriginY
            #endif
            if clipOriginMovedByReader() {
                #if DEBUG
                recordHeldReaderMove(from: originBefore)
                #endif
                // The reader moved the viewport: a held prepend, realize or jump
                // anchor no longer describes where they are looking, so stop
                // re-pinning it, and a jump target stops overriding the
                // active-prompt rule. A tail-follow queued before the scroll
                // would pull them back.
                pendingPrependAnchor = nil
                pendingRealizeAnchor = nil
                releaseJumpAnchor(.readerScroll)
                supersedeQueuedTailFollow()
            }
            scheduleViewportStateReport()
            // AppKit only: the rail's and card's views, never SwiftUI state.
            refreshActivePrompt()
        }

        /// Whether this bounds change is a reader scroll: the clip's origin
        /// moved, and neither the coordinator (`isRestoringAnchor`) nor the
        /// table's own layout pass (`tableLayoutDepth`) moved it. A change to
        /// the clip's size that leaves the origin where it was — the pane
        /// resizing, the autohiding scroller claiming its width — is not one,
        /// and neither is a bounds change AppKit posts when only the document's
        /// frame changed. Records the origin for the next change either way.
        ///
        /// The table's layout moves the clip when row heights have changed, to
        /// keep its own choice of visible row in place; `tableLayoutDidEnd()`
        /// then puts any held anchor back. AppKit's own row-height estimation,
        /// which would move the origin as it swapped its guesses for real
        /// heights, is off for the whole process
        /// (`applicationWillFinishLaunching`). What else moves the origin
        /// without the coordinator is the clip clamping to a document that got
        /// shorter than the viewport's reach, and that counts as the reader's:
        /// nothing tells it apart, and it is rare.
        private func clipOriginMovedByReader() -> Bool {
            let origin = scrollView?.contentView.bounds.minY
            defer { lastClipOriginY = origin }
            guard !isRestoringAnchor, tableLayoutDepth == 0 else { return false }
            guard let origin, let last = lastClipOriginY else { return true }
            return abs(origin - last) > Self.clipMoveTolerance
        }

        // MARK: Table layout passes (TranscriptTableLayoutObserver)

        func tableLayoutWillBegin() {
            tableLayoutDepth += 1
        }

        /// At the end of the outermost pass, puts a held realize, prepend or jump
        /// anchor back where it says its row belongs. The pass may have moved the
        /// clip to keep a different row in place, or grown the document for rows
        /// that corrected since the last pass, and this lands the anchored row
        /// before anything is drawn. A realize anchor is never held alongside the
        /// prepend or jump anchor: both clear it when they are set, and its
        /// capture refuses while either is held or while the coordinator is
        /// moving the clip.
        func tableLayoutDidEnd() {
            tableLayoutDepth = max(0, tableLayoutDepth - 1)
            guard tableLayoutDepth == 0 else { return }
            if let anchor = pendingRealizeAnchor { restorePrependAnchor(anchor) }
            if let anchor = pendingPrependAnchor { restorePrependAnchor(anchor) }
            if let anchor = pendingJumpAnchor { restorePrependAnchor(anchor) }
        }

        #if DEBUG
        /// Records a reader move in `lastHeldReaderMove` when it is about to
        /// release something held; a move with nothing held records nothing.
        /// Call before the release, so what was held can still be read.
        private func recordHeldReaderMove(from origin: CGFloat?) {
            var held: [String] = []
            if pendingRealizeAnchor != nil { held.append("realize anchor") }
            if pendingJumpAnchor != nil { held.append("jump pin") }
            if heldJumpTargetID != nil { held.append("jump hold") }
            if pendingPrependAnchor != nil { held.append("prepend anchor") }
            guard !held.isEmpty else { return }
            lastHeldReaderMove = HeldReaderMove(
                from: origin,
                to: scrollView?.contentView.bounds.minY,
                held: held,
                stack: Array(Thread.callStackSymbols.prefix(HeldReaderMove.stackDepth)))
        }
        #endif

        // MARK: Prepend anchor / near top

        /// Whether a node id can anchor a prepend. The positional fallback ids
        /// `TranscriptParser` and `IncrementalTranscript` mint for records with
        /// no `uuid` (`line-<n>`, `tail-<n>`) count lines from the start of the
        /// file, so after a prepend the same id names a DIFFERENT record.
        static func anchorID(_ id: String) -> Bool {
            !(id.hasPrefix("line-") || id.hasPrefix("tail-"))
        }

        /// Records the first visible row with a stable id, its offset from the
        /// viewport top, and the viewport's distance from the document bottom.
        /// Reads the CURRENT geometry and node array: the pre-reload ones for a
        /// prepend, the pre-correction ones for a realize anchor.
        ///
        /// `acceptingPositionalIDs` takes the first visible row whatever its id.
        /// A realize anchor can: it is released by any update that changes the
        /// rows, so a positional id names the same row for as long as it is held.
        private func capturePrependAnchor(acceptingPositionalIDs: Bool = false) -> PrependAnchor? {
            guard let tableView, let scrollView else { return nil }
            let clip = scrollView.contentView
            let visible = tableView.rows(in: clip.documentVisibleRect)
            var anchorID: String?
            var fallbackID: String?
            var offset: CGFloat = 0
            if visible.location != NSNotFound {
                for row in visible.location..<(visible.location + visible.length)
                where row < nodes.count && (acceptingPositionalIDs || Self.anchorID(nodes[row].id)) {
                    anchorID = nodes[row].id
                    fallbackID = nodes[..<row].last(where: { $0.id.hasSuffix(Self.activityGroupIDSuffix) })?.id
                    offset = tableView.rect(ofRow: row).minY - clip.bounds.minY
                    break
                }
            }
            return PrependAnchor(
                id: anchorID, offset: offset, gapToBottom: viewportGapToBottom(), fallbackID: fallbackID)
        }

        /// The id suffix of an activity group's summary row
        /// (`TranscriptPresentation`: `"<keyID>#activity-group"`).
        private static let activityGroupIDSuffix = "#activity-group"

        /// The row a held anchor names: its own row, else its group's summary.
        private func anchorRow(of anchor: PrependAnchor) -> Int? {
            for id in [anchor.id, anchor.fallbackID] {
                if let id, let index = nodes.firstIndex(where: { $0.id == id }) { return index }
            }
            return nil
        }

        /// The row index a held anchor protects: its row when that row is still
        /// present, else (bottom-distance fallback) the first visible row — a
        /// height change above either moves what the reader sees.
        private func anchorRowIndex(_ anchor: PrependAnchor) -> Int {
            if let index = anchorRow(of: anchor) { return index }
            guard let tableView, let scrollView else { return 0 }
            let first = tableView.rows(in: scrollView.contentView.documentVisibleRect).location
            return first == NSNotFound ? 0 : first
        }

        /// Moves the clip so the anchor row sits at its recorded offset from the
        /// viewport top, or — when the anchor has no row in the current array —
        /// so the viewport keeps its recorded distance from the bottom. Reads
        /// `rect(ofRow:)` NOW, so it accounts for whatever heights (exact or
        /// estimated) the rows above currently have; calling it again after any
        /// of them changes is what keeps the anchor pinned. Idempotent. A jump
        /// anchor (`pendingJumpAnchor`) and a realize anchor
        /// (`pendingRealizeAnchor`) are restored the same way.
        func restorePrependAnchor(_ anchor: PrependAnchor) {
            guard !isRestoringAnchor, let tableView, let scrollView else { return }
            let clip = scrollView.contentView
            let documentHeight = tableView.frame.height
            let maxOrigin = max(0, documentHeight - clip.bounds.height)
            let target: CGFloat
            if let index = anchorRow(of: anchor) {
                target = tableView.rect(ofRow: index).minY - anchor.offset
            } else {
                target = documentHeight - clip.bounds.height - anchor.gapToBottom
            }
            let clamped = min(max(0, target), maxOrigin)
            guard abs(clamped - clip.bounds.origin.y) > 0.25 else { return }
            isRestoringAnchor = true
            defer { isRestoringAnchor = false }
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clamped))
            scrollView.reflectScrolledClipView(clip)
        }

        /// Whether the first visible row is within `nearTopRowThreshold` of the
        /// top. An empty table counts as near the top; the pane decides whether
        /// there is anything earlier to load.
        private func isNearTop() -> Bool {
            guard let tableView, let scrollView, tableView.numberOfRows > 0 else { return true }
            let first = tableView.rows(in: scrollView.contentView.documentVisibleRect).location
            return first == NSNotFound || first <= Self.nearTopRowThreshold
        }

        /// Calls `onNearTop` when the near-top answer differs from the last one
        /// reported (always, the first time).
        func reportNearTopIfChanged() {
            guard let onNearTop else { return }
            let value = isNearTop()
            guard value != lastNearTop else { return }
            lastNearTop = value
            onNearTop(value)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        /// Vertical gap between the viewport's bottom edge and the document
        /// bottom, in points (≤0 when the last content is flush with or above the
        /// viewport bottom).
        func viewportGapToBottom() -> CGFloat {
            guard let scrollView, let documentView = scrollView.documentView else { return 0 }
            let clip = scrollView.contentView
            let visibleMaxY = clip.bounds.origin.y + clip.bounds.height
            return documentView.frame.height - visibleMaxY
        }

        /// Whether the clip is within ~120pt of the document bottom — the tight
        /// FOLLOW-THE-TAIL threshold (shared with the TextKit path). Kept small so
        /// a modest upward scroll stops new streamed content from yanking the
        /// viewport back down.
        private func isAtBottom() -> Bool {
            guard scrollView?.documentView != nil else { return true }
            return TranscriptStreamPlan.isNearBottom(
                documentMaxY: viewportGapToBottom(), visibleMaxY: 0)
        }

        /// Whether the viewport is close enough to the bottom to HIDE the floating
        /// jump-to-bottom button. Deliberately looser than `isAtBottom()`: the
        /// button only appears once you're a meaningful distance away — at least
        /// 400pt or half a viewport, whichever is larger. This keeps it from
        /// lingering after a near-bottom landing (a small residual gap from
        /// lazy-height realization no longer pins it open) and from flickering
        /// near the bottom, while leaving stream auto-scroll on the tight
        /// threshold above.
        private func isViewportAtBottomForButton() -> Bool {
            guard let scrollView, scrollView.documentView != nil else { return true }
            let viewportHeight = scrollView.contentView.bounds.height
            let threshold = max(400, viewportHeight * 0.5)
            return viewportGapToBottom() <= threshold
        }

        /// Brings the row for `nodeID` into view; falls back to the end when no
        /// row carries that id (an appended card sits at the tail).
        func scrollToRow(withNodeID nodeID: String) {
            guard let tableView else { return }
            guard let row = nodes.firstIndex(where: { $0.id == nodeID }),
                  row < tableView.numberOfRows else {
                scrollToEnd(animated: true)
                return
            }
            tableView.scrollRowToVisible(row)
        }

        func scrollToEnd(animated: Bool) {
            guard let tableView, let scrollView else { return }
            let count = tableView.numberOfRows
            guard count > 0 else { return }
            tableView.scrollRowToVisible(count - 1)
            // Clamp the clip hard to the bottom: scrollRowToVisible can park a few
            // points short when the last row is tall.
            if let documentView = scrollView.documentView {
                let clip = scrollView.contentView
                let target = max(0, documentView.frame.height - clip.bounds.height)
                if target > clip.bounds.origin.y {
                    clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: target))
                    scrollView.reflectScrolledClipView(clip)
                }
            }
        }

        /// Follows the tail after content the session produced. This is the
        /// coordinator's own scroll, not the reader's, so it runs under
        /// `isRestoringAnchor` and a held jump target stays active. It ends any
        /// held pin first, since an anchor holding a row still and the tail
        /// pulling the clip to the end would fight over it.
        private func followTail() {
            pendingPrependAnchor = nil
            pendingRealizeAnchor = nil
            if pendingJumpAnchor != nil { lastJumpRelease = .tailFollow }
            pendingJumpAnchor = nil
            isRestoringAnchor = true
            defer { isRestoringAnchor = false }
            scrollToEnd(animated: false)
        }

        /// Runs a tail-follow `update` queued against `generation`: follows the
        /// tail unless a jump or a reader scroll has superseded it since, then
        /// re-derives the active prompt, which waited for the follow. The
        /// explicit refresh covers a clip already at the end, whose scroll
        /// posts no bounds change.
        private func runQueuedTailFollow(decidedAt generation: Int) {
            if queuedTailFollowGeneration == generation { queuedTailFollowGeneration = nil }
            if generation == scrollGeneration { followTail() }
            refreshActivePrompt()
        }

        /// A jump or a reader scroll: a tail-follow queued before it is stale
        /// and must not undo it. See `scrollGeneration`.
        func supersedeQueuedTailFollow() {
            scrollGeneration &+= 1
        }

        /// Reports the viewport's state to SwiftUI on the next main-queue turn:
        /// the jump-to-bottom flag through `atBottomBinding` and the near-top
        /// answer through `onNearTop`. Calls made before the report runs share
        /// it, so a live scroll's per-frame bounds changes queue one report.
        ///
        /// Never written in place, because both callers can run inside SwiftUI's
        /// update: `update(...)` always does, and the clip-bounds observer does
        /// whenever the coordinator scrolls during `updateNSView`. SwiftUI drops
        /// a state write made there ("Modifying state during view update"), and
        /// nothing writes the flag again until the next scroll, so the
        /// jump-to-bottom button would stay on screen after its own jump.
        func scheduleViewportStateReport() {
            guard !viewportStateReportQueued else { return }
            viewportStateReportQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.viewportStateReportQueued = false
                self.reportViewportState()
            }
        }

        /// Writes each value only when it changed, so a scroll gesture writes
        /// the flag at most twice, entering and leaving the bottom. Reads the
        /// binding and callback `update(...)` stored last, and the clip as it
        /// is now rather than as it was when the report was asked for.
        private func reportViewportState() {
            reportNearTopIfChanged()
            guard let binding = atBottomBinding else { return }
            let value = isViewportAtBottomForButton()
            if binding.wrappedValue != value {
                binding.wrappedValue = value
            }
        }
    }
}

// MARK: - Table view subclass

/// NSTableView subclass for the transcript pane.
///
/// FIX 2: NSTableView normally intercepts a cell subview's `mouseDown` and DELAYS
/// first responder by one click, so the first click on a chat bubble selects the
/// ROW instead of starting a text drag — selection (and Cmd-C copy) appears
/// broken. Overriding `validateProposedFirstResponder(_:for:)` to immediately
/// accept our `TranscriptBubbleTextView` lets the text view take the mouse on the
/// first click, so click-drag selection and copy work. `selectionHighlightStyle =
/// .none` does NOT bypass this gate, which is why selection failed before.
///
/// It also tells `layoutObserver` when it lays itself out. When row heights
/// change (`noteHeightOfRows`), NSTableView's layout keeps its visible rows in
/// place by moving the clip itself (`NSTableRowData` updating its visible row
/// entries scrolls the `NSClipView`). That move is AppKit's, not the
/// reader's, and the coordinator needs to know a pass is in progress to tell
/// the two apart.
@MainActor
final class TranscriptBubbleTableView: NSTableView {
    /// Told when a layout pass begins and ends. The coordinator sets itself
    /// here when it is given the table.
    weak var layoutObserver: TranscriptTableLayoutObserver?

    override func validateProposedFirstResponder(
        _ responder: NSResponder,
        for event: NSEvent?
    ) -> Bool {
        // Let the selectable bubble text view become first responder immediately
        // (the click starts a text selection rather than a row selection).
        if responder is TranscriptBubbleTextView { return true }
        return super.validateProposedFirstResponder(responder, for: event)
    }

    override func layout() {
        layoutObserver?.tableLayoutWillBegin()
        super.layout()
        layoutObserver?.tableLayoutDidEnd()
    }

    /// `tile()` lays out the same row geometry and is also called directly,
    /// outside a layout pass, so it is bracketed the same way.
    override func tile() {
        layoutObserver?.tableLayoutWillBegin()
        super.tile()
        layoutObserver?.tableLayoutDidEnd()
    }
}

/// Learns when `TranscriptBubbleTableView` lays itself out. Passes can nest:
/// `layout()` may call `tile()`.
@MainActor
protocol TranscriptTableLayoutObserver: AnyObject {
    func tableLayoutWillBegin()
    func tableLayoutDidEnd()
}

// MARK: - Hosting cell

/// An `NSTableCellView` that hosts a SwiftUI row in an `NSHostingView<AnyView>`.
/// Reused by row identifier across the table's lifetime so scrolling virtualizes
/// the hosted views. (#129)
///
/// ## Why explicit width AND height constraints (not a top+bottom stretch)
/// The row's height is measured separately by `heightOfRow`
/// (`NSHostingController.sizeThatFits(width: columnWidth, height: ∞)`). For the
/// live pane to render WITHOUT clip or gap, the hosting view must lay the
/// SwiftUI content out into the EXACT same box that measurement assumed:
/// `columnWidth × measuredHeight`. The previous edge-pinned approach left the
/// hosting view's width unconstrained, so its SwiftUI layout could wrap at a
/// different effective width than the 680pt `sizeThatFits` used — producing a
/// render whose true height diverged from the row height (the live bottom-clip
/// of tall messages / token badges and the top-clip of the next header). Pinning
/// BOTH the width (= the measured width) and the height (= the measured height)
/// forces render-box == measure-box == row-box by construction. (#129)
@MainActor
final class TranscriptHostingCellView: NSTableCellView {
    let hostingView: NSHostingView<AnyView>
    private let widthConstraint: NSLayoutConstraint
    private let heightConstraint: NSLayoutConstraint

    override init(frame frameRect: NSRect) {
        hostingView = NSHostingView(rootView: AnyView(EmptyView()))
        widthConstraint = hostingView.widthAnchor.constraint(equalToConstant: 1)
        heightConstraint = hostingView.heightAnchor.constraint(equalToConstant: 1)
        super.init(frame: frameRect)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            widthConstraint,
            heightConstraint
        ])
    }

    /// Locks the hosted SwiftUI row to the box the row height was measured for —
    /// `width × height` (the column width and the `sizeThatFits` height) — so the
    /// render and the row height cannot diverge.
    func setContentBox(width: CGFloat, height: CGFloat) {
        let w = max(width, 1)
        let h = max(height, 1)
        if abs(widthConstraint.constant - w) > 0.5 { widthConstraint.constant = w }
        if abs(heightConstraint.constant - h) > 0.5 { heightConstraint.constant = h }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - Environment helper

private extension View {
    /// Injects `AppState` into the environment only when present, so the
    /// hosted row's `@Environment(AppState.self) var appState` resolves exactly
    /// as it does in the SwiftUI pane. A nil appState (headless harness without a wired
    /// state) leaves the row to render its appState-independent content.
    @ViewBuilder
    func environmentIfPresent(_ appState: AppState?) -> some View {
        if let appState {
            self.environment(appState)
        } else {
            self
        }
    }
}
