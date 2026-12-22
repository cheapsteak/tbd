import CoreGraphics
import Foundation
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

/// What the app does when a scratch space is promoted: the archive delta names
/// the repo's main worktree as the scratch row's `successor`, and the live
/// sessions' terminals, tabs and selection move there. An archive that names
/// no successor ends its sessions, as before.
@MainActor
@Suite("Scratch promote successor")
struct ScratchPromoteSuccessorTests {

    /// A scratch space with a split tab over two terminals, a labelled tab
    /// that is the active one, and a web tab only the app knows of.
    private struct Fixture {
        let repoID = UUID()
        let scratch: Worktree
        let main: Worktree
        /// Another worktree of another repo, for selections and history.
        let other: Worktree
        let agent = UUID()
        let build = UUID()
        let shell = UUID()
        let web = UUID()
        let split: LayoutNode

        init() {
            scratch = Fixture.worktree("scratch", repoID: nil, status: .active)
            main = Fixture.worktree("main", repoID: repoID, status: .main)
            other = Fixture.worktree("other", repoID: UUID(), status: .active)
            split = .split(
                id: UUID(), direction: .horizontal,
                children: [.pane(.terminal(terminalID: agent)), .pane(.terminal(terminalID: build))],
                ratios: [0.5, 0.5])
        }

        static func worktree(_ name: String, repoID: UUID?, status: WorktreeStatus) -> Worktree {
            Worktree(
                id: UUID(), repoID: repoID, name: name, displayName: name, branch: "main",
                path: "/acme/\(name)", status: status, tmuxServer: "tbd-acme")
        }

        var promoted: StateDelta {
            .worktreeArchived(WorktreeIDDelta(worktreeID: scratch.id, successor: main))
        }

        /// The tab strip, in order.
        var tabIDs: [UUID] { [agent, shell, web] }

        func terminals(in worktreeID: UUID) -> [TBDShared.Terminal] {
            [agent, build, shell].map { id in
                TBDShared.Terminal(
                    id: id, worktreeID: worktreeID, tmuxWindowID: "", tmuxPaneID: "",
                    label: "shell", createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                    kind: .shell, transport: .holder)
            }
        }

        @MainActor
        func seed(_ state: AppState) {
            state.scratchWorktrees = [scratch]
            if let otherRepoID = other.repoID { state.worktrees = [otherRepoID: [other]] }
            state.terminals[scratch.id] = terminals(in: scratch.id)
            state.layouts[agent] = split
            state.tabs[scratch.id] = [
                TBDShared.Tab(id: agent, content: .terminal(terminalID: agent)),
                TBDShared.Tab(id: shell, content: .terminal(terminalID: shell), label: "My Tab"),
                TBDShared.Tab(id: web, content: .webview(id: web, url: URL(fileURLWithPath: "/acme/page")))
            ]
            state.worktreeTabOrders[scratch.id] = tabIDs
            state.tabStateHydratedWorktreeIDs.insert(scratch.id)
            state.activeTabIndices[scratch.id] = 1
        }
    }

    private func withState(_ body: @MainActor (AppState, Fixture) async throws -> Void) async rethrows {
        let suite = TestDefaultsSuite("ScratchPromoteSuccessorTests")
        defer { suite.tearDown() }
        let state = AppState(userDefaults: suite.defaults)
        state.archivedScratchFetcher = { @MainActor in [] }
        state.reposFetcher = { @MainActor in [] }
        state.tabStatesFetcher = { @MainActor _ in TabListResponse(tabs: [], order: [], activeTabID: nil) }
        state.tabLabelSetter = { @MainActor _, _, _ in }
        state.composerDraftsSetter = { @MainActor _ in }
        let fixture = Fixture()
        fixture.seed(state)
        try await body(state, fixture)
    }

    /// The scratch space's whole tab strip stands under the main worktree, with
    /// nothing added, and nothing of it is left under the scratch row.
    private func expectMovedStrip(
        _ state: AppState, _ fixture: Fixture, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let tabs = state.tabs[fixture.main.id] ?? []
        let tabIDs = tabs.map { $0.id }
        let labels = tabs.map { $0.label }
        let expectedLabels: [String?] = [nil, "My Tab", nil]
        #expect(tabIDs == fixture.tabIDs, sourceLocation: sourceLocation)
        #expect(labels == expectedLabels, sourceLocation: sourceLocation)
        #expect(state.layouts[fixture.agent] == fixture.split, sourceLocation: sourceLocation)
        let active = state.resolvedActiveTab(worktreeID: fixture.main.id)?.id
        #expect(active == fixture.shell, sourceLocation: sourceLocation)

        let rows = state.terminals[fixture.main.id] ?? []
        #expect(rows == fixture.terminals(in: fixture.main.id), sourceLocation: sourceLocation)
        #expect(state.recentlyDeletedTerminalIDs.isEmpty, sourceLocation: sourceLocation)
        #expect(state.tabs[fixture.scratch.id] == nil, sourceLocation: sourceLocation)
        #expect(state.terminals[fixture.scratch.id] == nil, sourceLocation: sourceLocation)
    }

    // MARK: - Selection

    @Test func aSolelySelectedScratchSpaceHandsItsTabsAndSelectionToTheMainWorktree() async {
        await withState { state, fixture in
            state.selectedWorktreeIDs = [fixture.other.id]
            state.selectedWorktreeIDs = [fixture.scratch.id]
            state.touchVisitedWorktree(fixture.scratch.id)
            state.composerDraft(for: fixture.agent).text = "half a sentence"
            state.unreadTerminals = [fixture.agent]
            state.terminalAttachRetries[fixture.agent] = 2

            state.handleDelta(fixture.promoted)

            expectMovedStrip(state, fixture)
            #expect(state.scratchWorktrees.isEmpty)
            #expect(state.recentlyArchivedWorktreeIDs[fixture.scratch.id] != nil)
            #expect(state.worktrees[fixture.repoID] == [fixture.main])
            #expect(state.selectedWorktreeIDs == [fixture.main.id])
            #expect(state.selectionOrder == [fixture.main.id])

            // What the app holds for the sessions themselves survives.
            #expect(state.composerDrafts[.terminal(fixture.agent)]?.text == "half a sentence")
            #expect(state.unreadTerminals == [fixture.agent])
            #expect(state.terminalAttachRetries[fixture.agent] == 2)

            // The archived row's view is not kept mounted.
            #expect(!state.keepAliveWorktreeIDs.contains(fixture.scratch.id))
            #expect(!state.recentWorktreeIDs.contains(fixture.scratch.id))

            // The next terminal list for the main worktree keeps them all.
            state.adoptTerminalSnapshot(fixture.terminals(in: fixture.main.id), worktreeID: fixture.main.id)
            expectMovedStrip(state, fixture)
        }
    }

    @Test func backFromTheMainWorktreeSkipsTheScratchSpace() async {
        await withState { state, fixture in
            state.selectedWorktreeIDs = [fixture.other.id]
            state.selectedWorktreeIDs = [fixture.scratch.id]

            state.handleDelta(fixture.promoted)

            let expected: [NavigationEntry] = [.worktrees([fixture.other.id]), .worktrees([fixture.main.id])]
            #expect(state.navigationEntries == expected)
            #expect(state.navigationIndex == 1)

            state.navigateBack()
            #expect(state.selectedWorktreeIDs == [fixture.other.id])
        }
    }

    @Test func aMainWorktreeAlreadyInTheHistoryIsOneStop() async {
        await withState { state, fixture in
            state.worktrees[fixture.repoID] = [fixture.main]
            state.selectedWorktreeIDs = [fixture.other.id]
            state.selectedWorktreeIDs = [fixture.main.id]
            state.selectedWorktreeIDs = [fixture.scratch.id]

            state.handleDelta(fixture.promoted)

            let expected: [NavigationEntry] = [.worktrees([fixture.other.id]), .worktrees([fixture.main.id])]
            #expect(state.navigationEntries == expected)
            #expect(state.navigationIndex == 1)
            #expect(state.worktrees[fixture.repoID] == [fixture.main])
        }
    }

    @Test func anUnselectedScratchSpaceLeavesTheSelectionAlone() async {
        await withState { state, fixture in
            state.selectedWorktreeIDs = [fixture.other.id]

            state.handleDelta(fixture.promoted)

            expectMovedStrip(state, fixture)
            #expect(state.selectedWorktreeIDs == [fixture.other.id])
            #expect(state.selectionOrder == [fixture.other.id])
            #expect(state.navigationEntries == [.worktrees([fixture.other.id])])
        }
    }

    @Test func aMultiSelectionPutsTheMainWorktreeInTheScratchSpacesPlace() async {
        await withState { state, fixture in
            state.selectedWorktreeIDs = [fixture.scratch.id]
            state.selectedWorktreeIDs = [fixture.scratch.id, fixture.other.id]

            state.handleDelta(fixture.promoted)

            expectMovedStrip(state, fixture)
            #expect(state.selectedWorktreeIDs == [fixture.main.id, fixture.other.id])
            #expect(state.selectionOrder == [fixture.main.id, fixture.other.id])
        }
    }

    // MARK: - Ordering

    /// The `terminalCreated` deltas precede the archive delta, so a terminal
    /// list for the main worktree can land first and give every terminal a
    /// default tab there.
    @Test func terminalsAlreadyListedUnderTheMainWorktreeGetNoSecondTab() async {
        await withState { state, fixture in
            state.adoptTerminalSnapshot(fixture.terminals(in: fixture.main.id), worktreeID: fixture.main.id)
            let defaultTabIDs = (state.tabs[fixture.main.id] ?? []).map { $0.id }
            #expect(defaultTabIDs == [fixture.agent, fixture.build, fixture.shell])

            state.handleDelta(fixture.promoted)

            expectMovedStrip(state, fixture)
        }
    }

    /// A worktree list requested before the promote names the scratch space and
    /// not the main worktree. Landing after the delta, it changes neither.
    @Test func aWorktreeListFromBeforeThePromoteDoesNotDropTheMainWorktree() async {
        await withState { state, fixture in
            state.selectedWorktreeIDs = [fixture.scratch.id]
            state.worktreesFetcher = { @MainActor [weak state] _ in
                state?.handleDelta(fixture.promoted)
                return [fixture.scratch, fixture.other]
            }
            state.terminalsListFetcher = { @MainActor in fixture.terminals(in: fixture.main.id) }

            await state.refreshWorktrees()

            #expect(state.worktrees[fixture.repoID] == [fixture.main])
            #expect(state.scratchWorktrees.isEmpty)
            #expect(state.selectedWorktreeIDs == [fixture.main.id])
            expectMovedStrip(state, fixture)
        }
    }

    /// A promote that commits between a poll's worktree list and its terminal
    /// list shows the scratch space with no terminals. Its tabs and layouts
    /// wait for the archive delta.
    @Test func aPollStraddlingThePromoteKeepsTheTabsForTheDelta() async {
        await withState { state, fixture in
            state.worktreesFetcher = { @MainActor _ in [fixture.scratch, fixture.other] }
            state.terminalsListFetcher = { @MainActor in fixture.terminals(in: fixture.main.id) }

            await state.refreshWorktrees()
            state.handleDelta(fixture.promoted)

            expectMovedStrip(state, fixture)
        }
    }

    /// A terminal list read before the promote and landing after the delta puts
    /// nothing back under the scratch row.
    @Test func aTerminalListFromBeforeThePromoteDoesNotRefillTheScratchRow() async {
        await withState { state, fixture in
            state.worktreesFetcher = { @MainActor _ in [fixture.scratch, fixture.other] }
            state.terminalsListFetcher = { @MainActor [weak state] in
                state?.handleDelta(fixture.promoted)
                return fixture.terminals(in: fixture.scratch.id)
            }

            await state.refreshWorktrees()

            expectMovedStrip(state, fixture)
        }
    }

    /// A terminal list with none of the scratch space's terminals anywhere is
    /// the daemon's word that they ended.
    @Test func aPollWithoutTheTerminalsStillClosesTheirTabs() async {
        await withState { state, fixture in
            state.worktreesFetcher = { @MainActor _ in [fixture.scratch, fixture.other] }
            state.terminalsListFetcher = { @MainActor in [] }

            await state.refreshWorktrees()

            #expect(state.terminals[fixture.scratch.id]?.isEmpty == true)
            let tabIDs = (state.tabs[fixture.scratch.id] ?? []).map { $0.id }
            #expect(tabIDs == [fixture.web])
        }
    }

    /// A tab close whose delete is still in flight when the promote lands
    /// settles under the main worktree: the daemon lists the kept terminal
    /// there, and no longer under the scratch space.
    @Test func aRefusedCloseComesBackUnderTheMainWorktree() async {
        await withState { state, fixture in
            state.tabs[fixture.scratch.id]?.removeAll { $0.id == fixture.shell }
            state.closingTerminals[fixture.shell] = AppState.ClosingTerminal(
                worktreeID: fixture.scratch.id, tabID: fixture.shell, tabLabel: "My Tab")

            state.terminalDeleter = { @MainActor [weak state] _ in
                state?.handleDelta(fixture.promoted)
                throw DaemonClientError.rpcError("busy", code: nil)
            }
            state.worktreeTerminalsFetcher = { @MainActor worktreeID in
                worktreeID == fixture.main.id ? fixture.terminals(in: worktreeID) : []
            }

            let outcome = await state.deleteTerminal(
                terminalID: fixture.shell, worktreeID: fixture.scratch.id)
            #expect(outcome == .refused("busy"))
            #expect(state.recentlyDeletedTerminalIDs.isEmpty)
            let whileClosing = (state.tabs[fixture.main.id] ?? []).map { $0.id }
            #expect(whileClosing == [fixture.agent, fixture.web])

            state.settleTerminalClose(
                terminalID: fixture.shell, worktreeID: fixture.scratch.id,
                outcome: outcome, refusals: TabCloseRefusals())

            let returned = state.tabs[fixture.main.id]?.first { $0.id == fixture.shell }
            #expect(returned?.label == "My Tab")
            #expect(state.closingTerminals.isEmpty)
        }
    }

    // MARK: - Lists the delta refreshes

    @Test func thePromoteLoadsTheNewRepoAndTheArchivedScratchList() async {
        await withState { state, fixture in
            let repo = Repo(id: fixture.repoID, path: "/acme/main", displayName: "acme")
            state.reposFetcher = { @MainActor in [repo] }
            var archivedRow = fixture.scratch
            archivedRow.status = .archived
            let archived = [archivedRow]
            state.archivedScratchFetcher = { @MainActor in archived }
            // A poll has already dropped the scratch row.
            state.scratchWorktrees = []

            state.handleDelta(fixture.promoted)
            await PanelTabsFixture.drainMainActor()

            #expect(state.repos == [repo])
            #expect(state.archivedScratchWorktrees == archived)
        }
    }

    // MARK: - No successor

    @Test func anArchiveWithoutASuccessorEndsTheTerminalsAndNavigatesBack() async {
        await withState { state, fixture in
            state.selectedWorktreeIDs = [fixture.other.id]
            state.selectedWorktreeIDs = [fixture.scratch.id]

            state.handleDelta(.worktreeArchived(WorktreeIDDelta(worktreeID: fixture.scratch.id)))

            let tombstoned = Set(state.recentlyDeletedTerminalIDs.keys)
            #expect(tombstoned == [fixture.agent, fixture.build, fixture.shell])
            #expect(state.terminals[fixture.scratch.id] == nil)
            #expect(state.selectedWorktreeIDs == [fixture.other.id])
            #expect(state.navigationIndex == 0)
            #expect(state.worktreeFetchFence == 0)
        }
    }
}
