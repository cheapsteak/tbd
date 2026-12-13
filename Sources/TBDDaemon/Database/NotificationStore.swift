import Foundation
import GRDB
import os
import TBDShared

private let decodeLogger = Logger(subsystem: "com.tbd.daemon", category: "database.decode")

/// GRDB Record type for the `notification` table.
struct NotificationRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "notification"

    var id: String
    var worktreeID: String
    var type: String
    var message: String?
    var read: Bool
    var createdAt: Date
    var terminalID: String?

    init(from notification: TBDNotification) {
        self.id = notification.id.uuidString
        self.worktreeID = notification.worktreeID.uuidString
        self.type = notification.type.rawValue
        self.message = notification.message
        self.read = notification.read
        self.createdAt = notification.createdAt
        self.terminalID = notification.terminalID?.uuidString
    }

    /// Failable decode: skips (returns nil after a logged warning) rather than
    /// crashing when a required UUID or the notification type fails to parse.
    /// A single unknown `type` rawValue (e.g. a row written by a branch build
    /// whose enum has a case this build lacks) must not take down the whole
    /// `notifications.list` fetch — and thus the daemon — on startup.
    func toModel() -> TBDNotification? {
        guard let uuid = UUID(uuidString: id) else {
            decodeLogger.warning("Skipping notification row \(id, privacy: .public): malformed id")
            return nil
        }
        guard let wtID = UUID(uuidString: worktreeID) else {
            decodeLogger.warning("Skipping notification row \(id, privacy: .public): malformed worktreeID \(worktreeID, privacy: .public)")
            return nil
        }
        guard let notificationType = NotificationType(rawValue: type) else {
            decodeLogger.warning("Skipping notification row \(id, privacy: .public): unknown type \(type, privacy: .public)")
            return nil
        }
        return TBDNotification(
            id: uuid,
            worktreeID: wtID,
            type: notificationType,
            message: message,
            read: read,
            createdAt: createdAt,
            terminalID: terminalID.flatMap(UUID.init(uuidString:))
        )
    }
}

/// Provides CRUD operations for notifications.
public struct NotificationStore: Sendable {
    let writer: any DatabaseWriter

    init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    /// Create a new notification.
    public func create(
        worktreeID: UUID,
        type: NotificationType,
        message: String? = nil,
        terminalID: UUID? = nil
    ) async throws -> TBDNotification {
        let notification = TBDNotification(
            worktreeID: worktreeID,
            type: type,
            message: message,
            terminalID: terminalID
        )
        let record = NotificationRecord(from: notification)
        try await writer.write { db in
            try record.insert(db)
        }
        return notification
    }

    /// Get all unread notifications for a worktree.
    public func unread(worktreeID: UUID) async throws -> [TBDNotification] {
        try await writer.read { db in
            try NotificationRecord
                .filter(Column("worktreeID") == worktreeID.uuidString)
                .filter(Column("read") == false)
                .order(Column("createdAt").desc)
                .fetchAll(db)
                .compactMap { $0.toModel() }
        }
    }

    /// The statement `markRead` runs. `AND read = 0` changes no outcome, since
    /// a read row stays read, but it is what lets SQLite answer through the
    /// partial index `idx_notification_unread_worktree` instead of scanning
    /// the table, and it stops every mark-read rewriting the worktree's
    /// already-read rows.
    static let markReadSQL = "UPDATE notification SET read = 1 WHERE worktreeID = ? AND read = 0"

    /// Mark all notifications for a worktree as read.
    public func markRead(worktreeID: UUID) async throws {
        try await writer.write { db in
            try db.execute(
                sql: Self.markReadSQL,
                arguments: [worktreeID.uuidString]
            )
        }
    }

    /// The statement `markAttentionRead` runs, for `messageCount` messages.
    /// `worktreeID = ? AND read = 0` is what lets SQLite answer through the
    /// partial index `idx_notification_unread_worktree`, as `markReadSQL`
    /// does, so the common call, which matches nothing, reads only the
    /// worktree's unread rows. The terminal's row is looked up by its key.
    static func markAttentionReadSQL(messageCount: Int) -> String {
        """
        UPDATE notification SET read = 1 \
        WHERE worktreeID = ? AND read = 0 AND terminalID = ? AND type = ? \
        AND message IN (\(databaseQuestionMarks(count: messageCount))) \
        AND NOT EXISTS (SELECT 1 FROM terminal WHERE id = ? AND activityState = ?)
        """
    }

    /// Mark read the unread `.attentionNeeded` notifications on `worktreeID`
    /// stamped with `terminalID` whose message is one of `messages`, unless
    /// the terminal's activity column holds `.waitingForUser` right now, and
    /// return how many changed.
    ///
    /// The terminal and the messages together pick out one producer's rows.
    /// Other producers post `.attentionNeeded` too: some unstamped, such as
    /// the stale-account and balancing-fallback alerts, and some stamped with
    /// the same terminal, such as a failed auto-resume. Those stay unread
    /// until their worktree is selected.
    ///
    /// The column is read in the same statement, so the caller's view of it
    /// does not matter: a retraction asked for by a write that a newer wait
    /// has since overtaken leaves that wait's banner unread, and one asked
    /// for while the terminal waits for nothing marks the banner read
    /// whatever wrote the column. A terminal with no row waits for nothing.
    @discardableResult
    public func markAttentionRead(
        worktreeID: UUID, terminalID: UUID, messages: [String]
    ) async throws -> Int {
        guard !messages.isEmpty else { return 0 }
        let arguments = StatementArguments(
            [worktreeID.uuidString, terminalID.uuidString, NotificationType.attentionNeeded.rawValue]
                + messages
                + [terminalID.uuidString, TerminalActivityState.waitingForUser.rawValue])
        return try await writer.write { db in
            try db.execute(
                sql: Self.markAttentionReadSQL(messageCount: messages.count),
                arguments: arguments)
            return db.changesCount
        }
    }

    /// The rows the retention sweep removes: a read row created before the
    /// cutoff, and every row, read or unread, on an archived worktree. Unread
    /// rows on any other worktree never match, so an unread badge on a worktree
    /// that is not archived never vanishes on its own. One predicate for the
    /// count and the delete, so a dry run reports exactly what a real run
    /// removes.
    ///
    /// The archived arm deletes unread rows on purpose, including the
    /// "Archived <name> — PR #N merged" notice `AutoArchiveOnMergeCoordinator`
    /// writes on the worktree it has just archived: once a worktree is
    /// archived, its notifications no longer matter. That notice reaches a
    /// running app as a live event when it is written; this removes only the
    /// stored row. The maintainer chose this rule; do not narrow it to read
    /// rows or exempt a producer.
    private static let expiredPredicate = """
        (read = 1 AND createdAt < ?)
        OR worktreeID IN (SELECT id FROM worktree WHERE status = ?)
        """

    private static func expiredArguments(readBefore cutoff: Date) -> StatementArguments {
        [cutoff, WorktreeStatus.archived.rawValue]
    }

    /// How many rows `deleteExpired(readBefore:)` would remove now. Read-only;
    /// the sweep's dry run reports it.
    public func countExpired(readBefore cutoff: Date) async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM notification WHERE \(Self.expiredPredicate)",
                arguments: Self.expiredArguments(readBefore: cutoff)
            ) ?? 0
        }
    }

    /// Delete the read rows created before `cutoff` and every row on an
    /// archived worktree, in one statement. Returns the number of rows
    /// removed so the sweep can report what it reclaimed.
    ///
    /// Archived status is read at delete time, so a worktree revived before
    /// the sweep keeps its unread rows. Rows of a deleted worktree need no
    /// rule here: `notification.worktreeID` cascades on delete.
    @discardableResult
    public func deleteExpired(readBefore cutoff: Date) async throws -> Int {
        try await writer.write { db in
            try db.execute(
                sql: "DELETE FROM notification WHERE \(Self.expiredPredicate)",
                arguments: Self.expiredArguments(readBefore: cutoff)
            )
            return db.changesCount
        }
    }

    /// Get the highest severity unread notification type for a worktree.
    public func highestSeverity(worktreeID: UUID) async throws -> NotificationType? {
        let unreadNotifications = try await unread(worktreeID: worktreeID)
        return unreadNotifications
            .map(\.type)
            .max(by: { $0.severity < $1.severity })
    }

    /// The query `unreadSummaryByWorktree` runs. Raw SQL with a literal
    /// `read = 0` on purpose: SQLite uses the partial index
    /// `idx_notification_unread_worktree` only when the query's WHERE matches
    /// the index's own. GRDB's `Column("read") == false` renders as `NOT
    /// "read"` (or a bound parameter), which reads the same rows but which
    /// SQLite does not match against the index, so it scans the whole table.
    static let unreadSummarySQL = "SELECT * FROM notification WHERE read = 0"

    /// One row per worktree with at least one unread notification: the highest
    /// severity unread type and the timestamp of the most-recent unread row.
    /// Used by the cmd-K jump menu to sort worktrees by attention-recency.
    public func unreadSummaryByWorktree() async throws -> [UUID: UnreadSummary] {
        let records = try await writer.read { db in
            try NotificationRecord.fetchAll(db, sql: Self.unreadSummarySQL)
        }
        var result: [UUID: UnreadSummary] = [:]
        for record in records {
            guard let model = record.toModel() else { continue }
            if let existing = result[model.worktreeID] {
                let newType = model.type.severity > existing.type.severity
                    ? model.type
                    : existing.type
                let newAt = model.createdAt > existing.mostRecentAt
                    ? model.createdAt
                    : existing.mostRecentAt
                result[model.worktreeID] = UnreadSummary(type: newType, mostRecentAt: newAt)
            } else {
                result[model.worktreeID] = UnreadSummary(
                    type: model.type,
                    mostRecentAt: model.createdAt
                )
            }
        }
        return result
    }
}
