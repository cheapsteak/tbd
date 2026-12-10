import AppKit
import SwiftUI
import Testing
@testable import TBDApp
import TBDShared
import TestProcessDefaults

/// Driving helpers for `TableTranscriptScene`, shared by `TableTranscriptPaneTests`
/// and the prompt-rail suites: prime the coordinator the way production's first
/// update does, move the clip, and read row geometry back.
@MainActor
extension TableTranscriptScene {
    /// The scene over `items` with the bounds observer running, primed parked
    /// at the end, as a pane opens on a long session.
    ///
    /// `prime(nodes:)` settles with the clip at the top, which realizes and
    /// measures the first screen of rows. Here every round scrolls to the end
    /// before it settles instead. The autohiding scroller's arrival after the
    /// first round changes the column width, and the next round's width change
    /// drops every height measured before it, so afterwards only the bottom
    /// window and the rows realized at the end are exact; rows far above carry
    /// estimates.
    ///
    /// Throws first if AppKit's own row-height estimation is on in this
    /// process: AppKit would then move the clip itself, and every pin and
    /// hold assertion would fail for that reason instead of its own.
    static func primedAtEnd(items: [TranscriptItem], appState: AppState) throws -> TableTranscriptScene {
        let scene = TableTranscriptScene(items: items, appState: appState)
        scene.coordinator.startObservingScroll()
        let nodes = transcriptRenderNodes(from: items)
        for _ in 0..<4 {
            let widthAtUpdate = scene.tableView.bounds.width
            // Keep the clip at the end while the update reloads the table, so
            // whatever realizes is at the end.
            scene.coordinator.scrollToEnd(animated: false)
            scene.coordinator.update(
                nodes: nodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: "")
            scene.tableView.tile()
            scene.coordinator.scrollToEnd(animated: false)
            scene.settle()
            if scene.tableView.bounds.width == widthAtUpdate {
                try scene.requireDelegateRowHeights()
                return scene
            }
        }
        Issue.record("the table's column width never settled: \(scene.tableView.bounds.width)")
        return scene
    }

    /// Throws `AppKitRowHeightEstimationIsOn` when the table holds a row
    /// height its delegate does not give for that row.
    ///
    /// With `NSTableViewCanEstimateRowHeights` off, as production runs, AppKit
    /// asks the delegate for every row's height, so once the table has settled
    /// every row's rectangle is the delegate's height plus the intercell
    /// spacing; a realize-time correction under 0.5pt is not passed on, hence
    /// the 1pt tolerance. With it on, rows AppKit has never shown keep a height
    /// of its own guessing, and AppKit moves the clip itself as it swaps the
    /// guesses out — so a test that scrolls or pins would fail for a reason
    /// its own assertions cannot name. Asks the delegate through its
    /// `heightOfRow`, which reads cached heights and estimates and builds no
    /// cell.
    func requireDelegateRowHeights() throws {
        let spacing = tableView.intercellSpacing.height
        var mismatched = 0
        var first: AppKitRowHeightEstimationIsOn.Row?
        for row in 0..<tableView.numberOfRows {
            let appKit = tableView.rect(ofRow: row).height - spacing
            let delegate = coordinator.tableView(tableView, heightOfRow: row)
            guard abs(appKit - delegate) > 1 else { continue }
            mismatched += 1
            if first == nil {
                first = AppKitRowHeightEstimationIsOn.Row(index: row, appKit: appKit, delegate: delegate)
            }
        }
        guard let first else { return }
        throw AppKitRowHeightEstimationIsOn(
            mismatchedRows: mismatched, rowCount: tableView.numberOfRows, first: first,
            registeredAtLoad: TBDTestProcessDefaultsRegistered())
    }

    /// Primes the scene on `nodes` exactly as production's first `updateNSView`
    /// does, then keeps updating until the table's COLUMN WIDTH stops moving.
    ///
    /// The first `update` after `makeNSView` always takes the width-change branch
    /// (`cachedColumnWidth` starts at 0): it measures the bottom window and reloads.
    /// That reload is also what first makes the document taller than the viewport,
    /// so an autohiding legacy scroller claims its 17pt on the NEXT layout pass —
    /// AFTER those heights were cached. Every cache here is keyed by `(id,
    /// contentVersion, width)`, so the whole cache is then unreachable, and the next
    /// `update` legitimately takes the width-change branch again (wipe + re-measure)
    /// instead of the `.rebuild` branch a disclosure test means to exercise. Rows
    /// above the click fall back to the arithmetic estimate, and even though that
    /// estimate is now accurate to a point or two on these fixtures
    /// (`TranscriptEstimatorAccuracyTests` pins it), a re-measure at a DIFFERENT
    /// width re-flows every one of them, so the anchor still jumps.
    ///
    /// So: settle the width FIRST, and only then take a "before" snapshot. Returns
    /// the settled column width; fails the test if it never settles, or if
    /// AppKit's own row-height estimation is on in this process
    /// (`requireDelegateRowHeights()`).
    @discardableResult
    func prime(nodes: [TranscriptRenderNode], linkRoot: String = "") -> CGFloat {
        for _ in 0..<4 {
            let widthAtUpdate = tableView.bounds.width
            coordinator.update(
                nodes: nodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: linkRoot)
            settle()
            if let primed = primedWidth(ifUnchangedSince: widthAtUpdate) { return primed }
        }
        Issue.record("the table's column width never settled: \(tableView.bounds.width)")
        return tableView.bounds.width
    }

    /// `prime(nodes:linkRoot:)` for an async test: each round settles with
    /// `settleYielding()`, so the main actor is handed back between turns.
    /// `quietToolRows` is the row style every round's update carries, as a
    /// pane passes its setting on each update.
    @discardableResult
    func primeYielding(
        nodes: [TranscriptRenderNode], linkRoot: String = "", quietToolRows: Bool = false
    ) async -> CGFloat {
        for _ in 0..<4 {
            let widthAtUpdate = tableView.bounds.width
            coordinator.update(
                nodes: nodes, atBottom: .constant(true), activityToggleToken: 0, linkRoot: linkRoot,
                quietToolRows: quietToolRows)
            await settleYielding()
            if let primed = primedWidth(ifUnchangedSince: widthAtUpdate) { return primed }
        }
        Issue.record("the table's column width never settled: \(tableView.bounds.width)")
        return tableView.bounds.width
    }

    /// After a priming round has settled: the column width, when the round
    /// left it where its update found it, checked for AppKit's own row-height
    /// estimation; nil when the width moved and another round is needed.
    private func primedWidth(ifUnchangedSince widthAtUpdate: CGFloat) -> CGFloat? {
        guard tableView.bounds.width == widthAtUpdate else { return nil }
        do { try requireDelegateRowHeights() } catch { Issue.record(error) }
        return widthAtUpdate
    }

    /// Scrolls so `row`'s top sits `below` points under the viewport top.
    func park(row: Int, below: CGFloat) {
        moveClip(toPark: row, below: below)
        settle()
    }

    /// `park(row:below:)` for an async test: it settles with
    /// `settleYielding()`.
    func parkYielding(row: Int, below: CGFloat) async {
        moveClip(toPark: row, below: below)
        await settleYielding()
    }

    /// Moves the clip so `row`'s top sits `below` points under the viewport top.
    private func moveClip(toPark row: Int, below: CGFloat) {
        let clip = scrollView.contentView
        let target = max(0, tableView.rect(ofRow: row).minY - below)
        clip.scroll(to: NSPoint(x: 0, y: target))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Moves the clip to `y`, clamped to the document.
    func scroll(toY y: CGFloat) {
        let clip = scrollView.contentView
        let maxY = max(0, tableView.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(max(0, y), maxY)))
        scrollView.reflectScrolledClipView(clip)
    }

    /// Screen-space offset of `row`'s top edge from the top of the viewport.
    func screenOffset(ofRow row: Int) -> CGFloat {
        tableView.rect(ofRow: row).origin.y - scrollView.contentView.bounds.origin.y
    }

    /// Vertical gap between the viewport's bottom edge and the document bottom.
    var gapToBottom: CGFloat {
        let clip = scrollView.contentView
        return tableView.frame.height - (clip.bounds.origin.y + clip.bounds.height)
    }

    /// The last clip move the bounds observer counted as the reader's while
    /// a jump or prepend anchor was held, with the stack that posted it
    /// (`Coordinator.lastHeldReaderMove`), for a failure's comment: a hold
    /// that ends early then names what moved the clip. A test may make such a
    /// move itself on purpose; this reports the latest one.
    var heldReaderMoveNote: String {
        #if DEBUG
        return coordinator.lastHeldReaderMove.map { "\($0)" } ?? "no reader move while anything was held"
        #else
        return "reader moves are recorded in DEBUG builds only"
        #endif
    }
}

/// The table holds row heights its delegate never gave it: NSTableView's own
/// row-height estimation is on in this test process. See
/// `TableTranscriptScene.requireDelegateRowHeights()`.
struct AppKitRowHeightEstimationIsOn: Error, CustomStringConvertible {
    struct Row {
        let index: Int
        let appKit: CGFloat
        let delegate: CGFloat
    }

    let mismatchedRows: Int
    let rowCount: Int
    let first: Row
    /// Whether `TestProcessDefaults` registered the opt-out when the test
    /// bundle loaded.
    let registeredAtLoad: Bool

    var description: String {
        "NSTableView's row-height estimation is on in this test process: \(mismatchedRows) of "
            + "\(rowCount) rows hold a height the delegate does not give (row \(first.index): "
            + "AppKit \(first.appKit) pt, delegate \(first.delegate) pt). The app turns it off at "
            + "launch; the TestProcessDefaults target registers NSTableViewCanEstimateRowHeights = NO "
            + "when the test bundle loads (registered: \(registeredAtLoad)). With it on, AppKit moves "
            + "the clip as it swaps its guesses for real heights, so scroll and pin assertions fail "
            + "for that reason."
    }
}

/// Lets work the coordinator deferred with `DispatchQueue.main.async` — the
/// tail-follow `scrollToEnd` — actually run.
///
/// `TableTranscriptScene.settle()` cannot do it: a Swift Testing `@MainActor`
/// test body is ITSELF a block executing on the serial main queue, so the
/// nested run loop that settle turns can never re-enter that queue, and the
/// deferred block sits there until the test ends. Suspending is what returns
/// the queue, so the queued block runs and only then does this continuation
/// resume. Without this a test would "pass" against a tail-follow that never
/// fired.
@MainActor
func drainMainQueue() async {
    for _ in 0..<4 { await Task.yield() }
}
