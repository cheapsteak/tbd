import Foundation
import Testing
import TBDShared

@testable import TBDCLI

/// Tier 1: the daemon is a closure over an in-memory row list that applies the
/// `worktree.list` filters and records what each lookup asked for.
@Suite("Worktree lookups that skip archived rows")
struct WorktreeLookupTests {
    private final class StubDaemon {
        let rows: [Worktree]
        /// An older daemon ignores filters it does not know.
        let ignoresFilters: Bool
        private(set) var requests: [WorktreeListParams] = []

        init(_ rows: [Worktree], ignoresFilters: Bool = false) {
            self.rows = rows
            self.ignoresFilters = ignoresFilters
        }

        var lookup: WorktreeLookup {
            WorktreeLookup { params in
                self.requests.append(params)
                if self.ignoresFilters { return self.rows }
                return self.rows.filter { row in
                    if params.excludeArchived == true, row.status == .archived { return false }
                    if params.scratchOnly == true, row.repoID != nil { return false }
                    guard let query = params.nameQuery else { return true }
                    // Like SQLite's LIKE: code point by code point, folding the
                    // case of ASCII only. `contains` on String would apply
                    // canonical equivalence, and `lowercased()` would turn the
                    // Kelvin sign into "k".
                    return [row.name, row.displayName].contains { text in
                        asciiFolded(text).containsRun(asciiFolded(query))
                    }
                }
            }
        }

        /// `excludeArchived` of each request, in order.
        var liveOnly: [Bool?] { requests.map(\.excludeArchived) }
    }

    private func row(
        _ name: String, displayName: String? = nil, status: WorktreeStatus = .active,
        session: String? = nil, scratch: Bool = false
    ) -> Worktree {
        let location: WorktreeLocation =
            session.map { .remote(provider: "agentbox", sessionID: $0) } ?? .local
        return Worktree(
            repoID: scratch ? nil : UUID(), name: name, displayName: displayName ?? name,
            branch: "b", path: location.storagePath ?? "/tmp/acme/\(name)", status: status,
            tmuxServer: "tbd-test", location: location)
    }

    // MARK: - By id

    @Test func aLiveIDNeverReadsArchivedRows() throws {
        let live = row("live")
        let daemon = StubDaemon([row("old", status: .archived), live])
        #expect(try daemon.lookup.row(id: live.id)?.id == live.id)
        #expect(daemon.liveOnly == [true])
        #expect(daemon.requests.first?.includeSessionCounts == false)
    }

    @Test func anArchivedIDFallsBackToTheFullList() throws {
        let old = row("old", status: .archived)
        let daemon = StubDaemon([old, row("live")])
        #expect(try daemon.lookup.row(id: old.id)?.id == old.id)
        #expect(daemon.liveOnly == [true, false])
    }

    @Test func anUnknownIDIsNil() throws {
        #expect(try StubDaemon([row("live")]).lookup.row(id: UUID()) == nil)
    }

    /// Reparent reads the moved row, the parent's name and the live siblings
    /// from one list, so one archived id must bring in the full list.
    @Test func severalIDsFallBackWhenAnyIsArchived() throws {
        let moving = row("moving")
        let parent = row("parent")
        let old = row("old", status: .archived)

        let allLive = StubDaemon([moving, parent, old])
        #expect(try allLive.lookup.rows(including: [moving.id, parent.id]).count == 2)
        #expect(allLive.liveOnly == [true])

        let oneArchived = StubDaemon([moving, parent, old])
        #expect(try oneArchived.lookup.rows(including: [moving.id, old.id]).count == 3)
        #expect(oneArchived.liveOnly == [true, false])
    }

    // MARK: - By name

    @Test func aNameIsNarrowedByTheDaemonAndMatchedExactlyHere() throws {
        let target = row("probe")
        let daemon = StubDaemon([target, row("probe-2"), row("PROBE"), row("other")])
        #expect(try resolveWorktreeNameOrID("probe", lookup: daemon.lookup) == target.id)
        #expect(daemon.requests.map(\.nameQuery) == ["probe"])
    }

    @Test func aDaemonThatIgnoresFiltersGivesTheSameAnswer() throws {
        let target = row("probe", status: .archived)
        let daemon = StubDaemon([row("other"), row("probe-2"), target], ignoresFilters: true)
        #expect(try resolveWorktreeNameOrID("probe", lookup: daemon.lookup) == target.id)
    }

    @Test func aLiveAndAnArchivedRowOfOneNameAreAmbiguous() {
        let daemon = StubDaemon([row("probe"), row("x", displayName: "probe", status: .archived)])
        #expect(throws: CLIError.self) {
            try resolveWorktreeNameOrID("probe", lookup: daemon.lookup)
        }
    }

    @Test func aUUIDOperandIsReturnedWithoutAFetch() throws {
        let id = UUID()
        let daemon = StubDaemon([])
        #expect(try resolveWorktreeNameOrID(id.uuidString, lookup: daemon.lookup) == id)
        #expect(daemon.requests.isEmpty)
    }

    @Test(arguments: [
        ("probe", "probe"),
        ("100%_done", "100%_done"),
        (" padded ", "padded"),
        ("⏱ Fix Login Timeout", "Fix Login Timeout"),
        // "e" may be the base of a combining mark, so it is left out.
        ("cafe\u{301} menu", "menu"),
        ("caf\u{e9}", "ca"),
        ("K lane", "lane"),
        ("Kit;lane`x", "lane"),
        ("k lane", "k lane"),
        ("K", nil),
        (";K`", nil),
        ("\u{e9}", nil),
        ("e\u{301}", nil),
        ("", nil),
        ("  ", nil),
    ] as [(String, String?)])
    func nameQueryIsTheLongestSafeASCIIRun(name: String, expected: String?) {
        #expect(WorktreeLookup.nameQuery(forExactName: name) == expected)
    }

    /// Swift calls the two spellings equal and the daemon does not, so a query
    /// carrying the accent would lose the row.
    @Test func aNameStoredInTheOtherUnicodeSpellingStillResolves() throws {
        let decomposed = row("x", displayName: "cafe\u{301}")
        let composed = row("y", displayName: "th\u{e9} vert")
        let daemon = StubDaemon([decomposed, composed])
        #expect(try resolveWorktreeNameOrID("caf\u{e9}", lookup: daemon.lookup) == decomposed.id)
        #expect(try resolveWorktreeNameOrID("the\u{301} vert", lookup: daemon.lookup) == composed.id)
    }

    /// U+212A is the Kelvin sign, which Swift calls equal to "K". The daemon
    /// does not, so "K" must stay out of the query.
    @Test func aNameStoredWithAnASCIILookalikeStillResolves() throws {
        for (stored, operand) in [
            ("\u{212A} lane", "K lane"), ("K lane", "\u{212A} lane"),
            ("a\u{37E}b", "a;b"), ("a\u{1FEF}b", "a`b"),
        ] {
            let target = row("x", displayName: stored)
            let daemon = StubDaemon([target, row("other")])
            #expect(try resolveWorktreeNameOrID(operand, lookup: daemon.lookup) == target.id)
        }
    }

    @Test(arguments: ["K lane", "\u{212A} lane"])
    func rowsDifferingOnlyByAnASCIILookalikeAreAmbiguous(operand: String) {
        let daemon = StubDaemon([
            row("K lane"), row("x", displayName: "\u{212A} lane", status: .archived),
        ])
        #expect(throws: CLIError.self) {
            try resolveWorktreeNameOrID(operand, lookup: daemon.lookup)
        }
    }

    // MARK: - tbd remote operands

    @Test func theProviderSlashSessionFormFetchesNoWorktrees() throws {
        let daemon = StubDaemon([row("lane", session: "s1")])
        let target = try RemoteSessionRef.resolve("agentbox/s1", sessions: [], lookup: daemon.lookup)
        #expect(target?.provider == "agentbox")
        #expect(target?.sessionID == "s1")
        #expect(try RemoteSessionRef.resolve("agentbox/", sessions: [], lookup: daemon.lookup) == nil)
        #expect(try RemoteSessionRef.resolve("  ", sessions: [], lookup: daemon.lookup) == nil)
        #expect(daemon.requests.isEmpty)
    }

    @Test func aMirrorRowIDFetchesNoWorktrees() throws {
        let info = RemoteSessionInfo(
            provider: "agentbox",
            payload: RemoteSessionPayload(id: "s1", title: "s1", state: .running),
            gone: false, dismissed: false, lastSeen: Date(timeIntervalSince1970: 0))
        let daemon = StubDaemon([])
        let target = try RemoteSessionRef.resolve(
            info.id.uuidString, sessions: [info], lookup: daemon.lookup)
        #expect(target?.sessionID == "s1")
        #expect(daemon.requests.isEmpty)
    }

    @Test func aLiveLaneUUIDReadsLiveRowsOnly() throws {
        let lane = row("lane", session: "s1")
        let daemon = StubDaemon([lane, row("old", status: .archived, session: "s0")])
        let target = try RemoteSessionRef.resolve(
            lane.id.uuidString, sessions: [], lookup: daemon.lookup)
        #expect(target?.sessionID == "s1")
        #expect(daemon.liveOnly == [true])
    }

    @Test func anArchivedLaneResolvesByUUIDAndByName() throws {
        let lane = row("lane", displayName: "Old Lane", status: .archived, session: "s1")
        let daemon = StubDaemon([lane, row("live", session: "s2")])
        for operand in [lane.id.uuidString, "lane", "Old Lane"] {
            let target = try RemoteSessionRef.resolve(operand, sessions: [], lookup: daemon.lookup)
            #expect(target?.sessionID == "s1", "\(operand)")
        }
        #expect(daemon.requests.map(\.nameQuery) == [nil, nil, "lane", "Old Lane"])
    }

    @Test func aLiveAndAnArchivedLaneOfOneNameAreAmbiguous() throws {
        let daemon = StubDaemon([
            row("lane", session: "s1"), row("lane", status: .archived, session: "s2"),
        ])
        #expect(try RemoteSessionRef.resolve("lane", sessions: [], lookup: daemon.lookup) == nil)
    }

    // MARK: - The end-of-turn hook

    /// The hook's output for `row`, through the same row lookup production uses.
    private func hookOutput(for row: Worktree, daemon: StubDaemon) -> String? {
        let counter = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-worktree-lookup-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: counter) }
        return StopRenameCheckCore.decide(
            stdinData: Data(#"{"session_id":"s","cwd":"/tmp/acme"}"#.utf8),
            dependencies: .init(
                fetchWorktree: { _ in
                    try? StopRenameCheckCore.worktreeSummary(id: row.id, lookup: daemon.lookup)
                },
                fetchBranch: { _ in "tbd/lane" },
                fetchFolder: { _ in "lane" },
                counterPath: { _ in counter }))
    }

    @Test func theHookReadsLiveRowsOnlyForALiveWorktree() {
        let live = row("lane")
        let daemon = StubDaemon([row("old", status: .archived), live])
        #expect(hookOutput(for: live, daemon: daemon)?.contains("tbd worktree rename lane") == true)
        #expect(daemon.liveOnly == [true])
        #expect(daemon.requests.first?.includeSessionCounts == false)
    }

    @Test func theHookStaysSilentForMainAndRenamedWorktrees() {
        for quiet in [row("main", status: .main), row("lane", displayName: "Renamed")] {
            let daemon = StubDaemon([quiet])
            #expect(hookOutput(for: quiet, daemon: daemon) == nil)
            #expect(daemon.liveOnly == [true])
        }
    }

    /// A session can run in an archived scratch space's folder. It is prompted
    /// exactly as a live worktree is.
    @Test func theHookTreatsAnArchivedRowLikeALiveOne() {
        let unnamed = row("lane", status: .archived)
        let daemon = StubDaemon([unnamed])
        #expect(hookOutput(for: unnamed, daemon: daemon)?.contains("tbd worktree rename lane") == true)
        #expect(daemon.liveOnly == [true, false])

        let renamed = row("lane", displayName: "Renamed", status: .archived)
        #expect(hookOutput(for: renamed, daemon: StubDaemon([renamed])) == nil)
    }

    // MARK: - tbd scratch list

    @Test(arguments: [false, true])
    func scratchListAsksForScratchRowsAndKeepsArchivedOnes(ignoresFilters: Bool) throws {
        let live = row("s-live", scratch: true)
        let old = row("s-old", status: .archived, scratch: true)
        let daemon = StubDaemon([live, row("repo-lane"), old], ignoresFilters: ignoresFilters)
        #expect(try ScratchList.scratchSpaces(lookup: daemon.lookup).map(\.id) == [live.id, old.id])
        #expect(daemon.requests.map(\.scratchOnly) == [true])
    }
}

private func asciiFolded(_ text: String) -> [UInt8] {
    text.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
}

private extension Array where Element == UInt8 {
    func containsRun(_ run: [UInt8]) -> Bool {
        run.isEmpty || (count >= run.count
            && (0...(count - run.count)).contains { self[$0..<($0 + run.count)].elementsEqual(run) })
    }
}
