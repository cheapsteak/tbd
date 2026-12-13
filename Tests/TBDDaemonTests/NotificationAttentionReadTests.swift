import Foundation
import GRDB
import Testing
import TestSupport
@testable import TBDDaemonLib
import TBDShared

/// `NotificationStore.markAttentionRead`: the retraction of a waiting agent's
/// banner, which must leave every other unread row standing.
///
/// Tier 1: an in-memory database and nothing else.
@Suite struct NotificationAttentionReadTests {
    private static let permission = "Claude needs your permission"
    private static let question = "Claude has a question"

    private struct Fixture {
        let db: TBDDatabase
        let worktreeID: UUID
        let otherWorktreeID: UUID

        static func make() async throws -> Fixture {
            let db = try TBDDatabase(inMemory: true)
            let repo = try await db.repos.create(
                path: "/tmp/nar-repo-\(UUID().uuidString)", displayName: "acme",
                defaultBranch: "main")
            let worktree = try await db.worktrees.create(
                repoID: repo.id, name: "wt", branch: "main",
                path: "/tmp/nar-wt-\(UUID().uuidString)", tmuxServer: "tbd-nar")
            let other = try await db.worktrees.create(
                repoID: repo.id, name: "wt-other", branch: "feature",
                path: "/tmp/nar-wt-\(UUID().uuidString)", tmuxServer: "tbd-nar")
            return Fixture(db: db, worktreeID: worktree.id, otherWorktreeID: other.id)
        }

        @discardableResult
        func create(
            _ type: NotificationType = .attentionNeeded, message: String,
            terminalID: UUID?, on worktreeID: UUID? = nil
        ) async throws -> UUID {
            try await db.notifications.create(
                worktreeID: worktreeID ?? self.worktreeID, type: type,
                message: message, terminalID: terminalID).id
        }

        func unreadIDs(on worktreeID: UUID) async throws -> Set<UUID> {
            Set(try await db.notifications.unread(worktreeID: worktreeID).map(\.id))
        }
    }

    @Test func marksOnlyTheTerminalsUnreadAttentionRowsWithAGivenMessage() async throws {
        let f = try await Fixture.make()
        let terminalID = UUID()

        let permissionBanner = try await f.create(message: Self.permission, terminalID: terminalID)
        let questionBanner = try await f.create(message: Self.question, terminalID: terminalID)
        let otherTerminal = try await f.create(message: Self.permission, terminalID: UUID())
        let unstamped = try await f.create(message: Self.permission, terminalID: nil)
        let otherProducer = try await f.create(
            message: "Auto-resume failed — acme. Claude may still be parked at the limit screen.",
            terminalID: terminalID)
        let otherType = try await f.create(
            .responseComplete, message: Self.permission, terminalID: terminalID)
        let otherWorktree = try await f.create(
            message: Self.permission, terminalID: terminalID, on: f.otherWorktreeID)

        let changed = try await f.db.notifications.markAttentionRead(
            worktreeID: f.worktreeID, terminalID: terminalID,
            messages: [Self.permission, Self.question])

        #expect(changed == 2)
        let unread = try await f.unreadIDs(on: f.worktreeID)
        #expect(!unread.contains(permissionBanner))
        #expect(!unread.contains(questionBanner))
        #expect(unread == [otherTerminal, unstamped, otherProducer, otherType])
        #expect(try await f.unreadIDs(on: f.otherWorktreeID) == [otherWorktree])
    }

    /// A row already read is not counted again, so the common call — an agent
    /// leaving a wait whose banner is already read, or that never raised one —
    /// changes nothing.
    @Test func aSecondCallChangesNothing() async throws {
        let f = try await Fixture.make()
        let terminalID = UUID()
        try await f.create(message: Self.permission, terminalID: terminalID)

        let first = try await f.db.notifications.markAttentionRead(
            worktreeID: f.worktreeID, terminalID: terminalID, messages: [Self.permission])
        let second = try await f.db.notifications.markAttentionRead(
            worktreeID: f.worktreeID, terminalID: terminalID, messages: [Self.permission])

        #expect(first == 1)
        #expect(second == 0)
    }

    @Test func noMessagesMarksNothing() async throws {
        let f = try await Fixture.make()
        let terminalID = UUID()
        let banner = try await f.create(message: Self.permission, terminalID: terminalID)

        let changed = try await f.db.notifications.markAttentionRead(
            worktreeID: f.worktreeID, terminalID: terminalID, messages: [])

        #expect(changed == 0)
        #expect(try await f.unreadIDs(on: f.worktreeID) == [banner])
    }

    /// The retraction runs on every write that leaves a wait, across every
    /// agent, so it searches the worktree's unread rows through the partial
    /// index rather than scanning the table.
    @Test func searchesThroughTheUnreadIndex() async throws {
        let db = try TBDDatabase(inMemory: true)
        let messages = ProgramStatusAttention.messages
        let arguments = StatementArguments(
            [UUID().uuidString, UUID().uuidString, NotificationType.attentionNeeded.rawValue]
                + messages)

        let details = try await db.writerForTests.write { connection in
            try Row.fetchAll(
                connection,
                sql: "EXPLAIN QUERY PLAN \(NotificationStore.markAttentionReadSQL(messageCount: messages.count))",
                arguments: arguments
            ).compactMap { $0["detail"] as String? }
        }

        #expect(
            details.contains { $0.contains("USING INDEX idx_notification_unread_worktree") },
            "the retraction does not use the unread index: \(details)")
    }
}
