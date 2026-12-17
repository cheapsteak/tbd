import Foundation
import Testing
@testable import TBDApp
import TBDShared

/// The pure copy and decisions behind archiving a worktree with nested
/// worktrees (`NestedArchive`): the labels, the shortcut's chooser and the
/// blocker that disables "Archive with Nested Worktrees". Spec:
/// docs/specs/2026-12-03-archive-with-nested-worktrees-design.md. The live
/// wiring is in `SelectionArchiveTests` ("Archive with nested worktrees").
@Suite("NestedArchive — copy and decisions")
struct NestedArchiveTests {
    private static func alert(
        _ direct: [NestedArchive.NestedRow], deeperCount: Int = 0, rowIsNested: Bool = false,
        blocker: NestedArchive.Blocker? = nil
    ) -> NestedArchive.Alert {
        NestedArchive.alert(
            rowName: "acme", rowIsNested: rowIsNested, direct: direct, deeperCount: deeperCount, blocker: blocker)
    }

    @Test func moveLabelDependsOnNesting() {
        let topLevel = NestedArchive.moveLabel(rowIsNested: false)
        let nested = NestedArchive.moveLabel(rowIsNested: true)
        #expect(topLevel == "Archive, Move Nested to Top Level")
        #expect(nested == "Archive, Move Nested Up One Level")
        #expect(NestedArchive.archiveWithNestedLabel == "Archive with Nested Worktrees")
    }

    /// A direct nested worktree: a lane on the `acme` provider when
    /// `sessionID` is given, a local worktree otherwise.
    private static func nested(_ name: String, sessionID: String? = nil) -> Worktree {
        let location = sessionID.map { WorktreeLocation.remote(provider: "acme", sessionID: $0) } ?? .local
        return Worktree(repoID: UUID(), name: name, displayName: name, branch: "feature",
                        path: location.storagePath ?? "/tmp/acme-\(name)", tmuxServer: "acme",
                        location: location)
    }

    /// A row with no nested worktree has none that are remote; one local row
    /// among lanes keeps the choice.
    @Test func allRemoteNeedsAtLeastOneRowAndNoLocalOne() {
        let none: [Worktree] = []
        #expect(!NestedArchive.allRemote(none))

        let lanes = [Self.nested("a", sessionID: "s1"), Self.nested("b", sessionID: "s2")]
        #expect(NestedArchive.allRemote(lanes))
        let oneLane = [Self.nested("a", sessionID: "s1")]
        #expect(NestedArchive.allRemote(oneLane))

        let mixed = [Self.nested("a", sessionID: "s1"), Self.nested("local"), Self.nested("b", sessionID: "s2")]
        #expect(!NestedArchive.allRemote(mixed))
        let local = [Self.nested("local")]
        #expect(!NestedArchive.allRemote(local))
    }

    @Test func alertBodyListsDirectRowsAndMarksRemote() {
        let alert = Self.alert([.init(name: "a", isRemote: true), .init(name: "b", isRemote: false)])
        #expect(alert.title == "Archive \"acme\"?")
        #expect(alert.body == "It has 2 nested worktrees: a (remote), b.")
    }

    @Test func alertBodySingularAndDeeperCount() {
        let alert = Self.alert([.init(name: "a", isRemote: false)], deeperCount: 3)
        #expect(alert.body == "It has 1 nested worktree: a. \"a\" has 3 more nested worktrees below it.")
        // No deeper rows, no second sentence.
        let flat = Self.alert([.init(name: "a", isRemote: false)])
        #expect(flat.body == "It has 1 nested worktree: a.")
    }

    @Test func alertBodyPluralDeeper() {
        let alert = Self.alert(
            [.init(name: "a", isRemote: false), .init(name: "b", isRemote: false)], deeperCount: 1)
        #expect(alert.body == "It has 2 nested worktrees: a, b. They have 1 more nested worktree below them.")
    }

    /// The move choice comes first, so Return archives only the selected row;
    /// a blocker leaves the archive-with-nested button out. The buttons use
    /// the menu's words, so each choice has one name everywhere.
    @Test func alertChoicesWithAndWithoutBlocker() {
        let open = Self.alert([.init(name: "a", isRemote: false)])
        let allChoices: [NestedArchive.Choice] = [.moveNestedUp, .archiveWithNested, .cancel]
        #expect(open.choices == allChoices)
        let titles = open.choices.map { open.buttonTitle($0) }
        let expectedTitles = ["Archive, Move Nested to Top Level", "Archive with Nested Worktrees", "Cancel"]
        #expect(titles == expectedTitles)

        let nested = Self.alert([.init(name: "a", isRemote: false)], rowIsNested: true)
        #expect(nested.rowIsNested)
        #expect(nested.buttonTitle(.moveNestedUp) == "Archive, Move Nested Up One Level")

        let blocked = Self.alert(
            [.init(name: "a", isRemote: false)],
            blocker: NestedArchive.Blocker(name: "a", reason: .stillCreating))
        let blockedChoices: [NestedArchive.Choice] = [.moveNestedUp, .cancel]
        #expect(blocked.choices == blockedChoices)
    }

    @Test func alertBlockerSentence() {
        let creating = NestedArchive.Blocker(name: "a", reason: .stillCreating)
        #expect(creating.sentence == "\"a\" is still being created")
        let lane = NestedArchive.Blocker(name: "b", reason: .providerCannotArchive)
        #expect(lane.sentence == "\"b\"'s provider hasn't implemented the archive capability yet")

        let alert = Self.alert([.init(name: "a", isRemote: false)], blocker: creating)
        let expectedBody =
            "It has 1 nested worktree: a. Archive with Nested Worktrees is unavailable: \"a\" is still being created."
        #expect(alert.body == expectedBody)

        let withDeeper = Self.alert([.init(name: "b", isRemote: true)], deeperCount: 2, blocker: lane)
        let expectedDeeperBody = "It has 1 nested worktree: b (remote). \"b\" has 2 more nested worktrees below it. "
            + "Archive with Nested Worktrees is unavailable: "
            + "\"b\"'s provider hasn't implemented the archive capability yet."
        #expect(withDeeper.body == expectedDeeperBody)
    }

    @Test func blockerPicksFirstUnarchivableInOrder() {
        let ready = SelectionArchive.Candidate(id: UUID())
        let creating = SelectionArchive.Candidate(id: UUID(), status: .creating)
        let lane = SelectionArchive.Candidate(
            id: UUID(), location: .remote(provider: "acme", sessionID: "s1"), providerCapabilities: ["stop"])
        let goneLane = SelectionArchive.Candidate(
            id: UUID(), location: .remote(provider: "acme", sessionID: "s2"), isGone: true)
        let names = [ready.id: "ready", creating.id: "creating", lane.id: "lane", goneLane.id: "gone"]

        // A gone lane is filed row-only by the daemon, so it blocks nothing.
        let none = NestedArchive.blocker(nested: [ready, goneLane], names: names)
        #expect(none == nil)

        let creatingFirst = NestedArchive.blocker(nested: [ready, creating, lane], names: names)
        let expectedCreating = NestedArchive.Blocker(name: "creating", reason: .stillCreating)
        #expect(creatingFirst == expectedCreating)

        let laneFirst = NestedArchive.blocker(nested: [lane, creating], names: names)
        let expectedLane = NestedArchive.Blocker(name: "lane", reason: .providerCannotArchive)
        #expect(laneFirst == expectedLane)
    }
}
