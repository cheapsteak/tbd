import Foundation
import Observation
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

/// Which history entries back/forward may land on (`usableEntryIndex`), and
/// that a walk reads only the lists its entries need.
@MainActor
@Suite("Navigation history walk")
struct NavigationWalkTests {

    private func withState(_ body: (AppState) -> Void) {
        let suite = TestDefaultsSuite("TBDAppTests.NavWalk")
        defer { suite.tearDown() }
        body(AppState(userDefaults: suite.defaults))
    }

    private func worktree(_ id: UUID, repoID: UUID?) -> Worktree {
        Worktree(
            id: id, repoID: repoID, name: "w", displayName: "W", branch: "b", path: "/tmp/w",
            status: .active, tmuxServer: "s")
    }

    private func session(_ id: String, gone: Bool = false, dismissed: Bool = false) -> RemoteSessionInfo {
        RemoteSessionInfo(
            provider: "acme", payload: RemoteSessionPayload(id: id, state: .running),
            gone: gone, dismissed: dismissed, lastSeen: Date(timeIntervalSince1970: 1_000))
    }

    private func remote(_ id: String) -> NavigationEntry {
        .remoteSession(RemoteSessionSelection(provider: "acme", sessionID: id))
    }

    /// The indices of `entries` a walk may land on, probed one at a time.
    private func usable(_ state: AppState, _ entries: [NavigationEntry], excluding: UUID? = nil) -> [Int] {
        entries.indices.filter { index in
            state.navigationEntries = [entries[index]]
            return state.usableEntryIndex(from: 0, step: 1, excluding: excluding) == 0
        }
    }

    @Test func worktreeEntriesNeedEveryWorktreePresentAndNoneExcluded() {
        withState { state in
            let repoID = UUID(), a = UUID(), b = UUID(), scratch = UUID(), missing = UUID()
            state.worktrees = [repoID: [worktree(a, repoID: repoID), worktree(b, repoID: repoID)]]
            state.scratchWorktrees = [worktree(scratch, repoID: nil)]
            let entries: [NavigationEntry] = [
                .worktrees([a]), .worktrees([a, b]), .worktrees([a, missing]), .worktrees([]), .worktrees([scratch]),
            ]
            #expect(usable(state, entries) == [0, 1, 4])
            #expect(usable(state, entries, excluding: b) == [0, 4])
        }
    }

    @Test func repoEntriesNeedAKnownRepo() {
        withState { state in
            let repo = Repo(path: "/tmp/r", displayName: "r", defaultBranch: "main")
            state.repos = [repo]
            #expect(usable(state, [.repo(repo.id), .repo(UUID())]) == [0])
        }
    }

    @Test func remoteEntriesNeedAMirroredSessionThatIsNotDismissed() {
        withState { state in
            state.remoteSessions = [
                session("live"), session("gone", gone: true), session("dismissed", dismissed: true),
            ]
            #expect(usable(state, [remote("live"), remote("gone"), remote("dismissed"), remote("absent")]) == [0, 1])
        }
    }

    @Test func walksSkipStaleEntriesOfEveryKindBothWays() {
        withState { state in
            let repoID = UUID(), a = UUID()
            state.worktrees = [repoID: [worktree(a, repoID: repoID)]]
            state.remoteSessions = [session("live")]
            state.navigationEntries = [
                .worktrees([a]), .repo(UUID()), remote("absent"), .worktrees([a]),
                .worktrees([UUID()]), remote("absent"), remote("live"),
            ]
            state.navigationIndex = 3
            #expect(state.usableEntryIndex(from: 2, step: -1) == 0)
            #expect(state.usableEntryIndex(from: 4, step: 1) == 6)
            #expect(state.usableEntryIndex(from: 7, step: 1) == nil)
            #expect(state.usableEntryIndex(from: -1, step: -1) == nil)
            state.updateNavigationFlags()
            #expect(state.canGoBack)
            #expect(state.canGoForward)

            state.remoteSessions = []
            state.updateNavigationFlags()
            #expect(state.canGoBack)
            #expect(!state.canGoForward)
        }
    }

    /// Reads are seen through observation: a list the walk never read does
    /// not fire when it changes.
    @Test func flagsReadTheMirrorOnlyWhenARemoteEntryIsReached() {
        withState { state in
            let repoID = UUID(), a = UUID()
            state.worktrees = [repoID: [worktree(a, repoID: repoID)]]
            @MainActor func readsMirror(_ entries: [NavigationEntry]) -> Bool {
                state.navigationEntries = entries
                state.navigationIndex = 1
                state.remoteSessions = []
                let fired = Fired()
                withObservationTracking { state.updateNavigationFlags() } onChange: { fired.value = true }
                state.remoteSessions = [session("s")]
                return fired.value
            }
            #expect(!readsMirror([.worktrees([a]), .worktrees([a]), .worktrees([a])]))
            #expect(readsMirror([remote("s"), .worktrees([a]), .worktrees([a])]))
        }
    }
}

/// `onChange` is `@Sendable`; it runs synchronously inside the mutation here.
private final class Fired: @unchecked Sendable {
    var value = false
}
