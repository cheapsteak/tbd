import Foundation
import TBDShared

/// Archiving a worktree that has active or creating nested worktrees: the row
/// menu's two items and the archive shortcut's chooser
/// (`docs/specs/2026-12-03-archive-with-nested-worktrees-design.md`). Pure,
/// like `RowActionMenu` and `SelectionArchive`, so the copy and the decisions
/// are unit-testable without an `AppState` or a daemon:
///
/// - the labels both surfaces use, so each choice has one name everywhere;
/// - `allRemote` – whether a row's nested worktrees are all remote lanes,
///   which makes its archive a plain Archive that moves them up, with no
///   choice offered;
/// - `blocker` – the first nested row that "Archive with Nested Worktrees"
///   can never archive, and why;
/// - `alert` – the shortcut's chooser: its title, body and buttons.
///
/// `AppState+SelectionArchive.swift` wires these to live state.
enum NestedArchive {
    // MARK: - Labels

    /// Archives the row and every active or creating worktree below it.
    static let archiveWithNestedLabel = "Archive with Nested Worktrees"
    /// Archives the row alone after its direct nested worktrees take its
    /// place at the top level: the label for a top-level row.
    static let moveNestedToTopLevelLabel = "Archive, Move Nested to Top Level"
    /// The same, for a row that is itself nested: its nested worktrees move
    /// under its own parent.
    static let moveNestedUpOneLevelLabel = "Archive, Move Nested Up One Level"

    /// The move choice's label: where the nested worktrees go depends on
    /// whether the row itself has a parent.
    static func moveLabel(rowIsNested: Bool) -> String {
        rowIsNested ? moveNestedUpOneLevelLabel : moveNestedToTopLevelLabel
    }

    // MARK: - Nested worktrees that are all remote lanes

    /// Whether a row's nested worktrees are all remote lanes: `direct`, its
    /// active and creating direct nested worktrees (`AppState.children(of:)`),
    /// is not empty, and none of them is local. Such a row archives like any
    /// other, with one plain Archive that moves the lanes into its place and
    /// asks nothing: a lane under a row is usually an agent session the user
    /// means to keep, so archiving it with the row is rarely what they want.
    /// The row menu and the archive shortcut both decide by it, so they
    /// cannot disagree. Rows deeper down are not looked at: they move with
    /// their own parent.
    static func allRemote(_ direct: [Worktree]) -> Bool {
        !direct.isEmpty && direct.allSatisfy { !$0.location.isLocal }
    }

    // MARK: - What keeps Archive with Nested Worktrees from running

    /// Why a nested row can never be archived by the run.
    enum Reason: Equatable {
        /// The row is still being created.
        case stillCreating
        /// A remote lane whose provider has not declared the `archive` verb
        /// (`RowActionMenu.missingArchiveCapability`).
        case providerCannotArchive
    }

    /// The first nested row the run could never archive, and why. While one
    /// exists, "Archive with Nested Worktrees" is disabled with `sentence` as
    /// its help, and the shortcut's chooser leaves its button out.
    struct Blocker: Equatable {
        let name: String
        let reason: Reason

        /// Names the row and the reason, without a closing full stop: it is
        /// the menu item's help as is, and the chooser's body ends it.
        var sentence: String {
            switch reason {
            case .stillCreating:
                "\"\(name)\" is still being created"
            case .providerCannotArchive:
                "\"\(name)\"'s provider hasn't implemented the archive capability yet"
            }
        }
    }

    /// The first of `nested`, in the order given, that cannot be archived on
    /// its own facts (`SelectionArchive.canArchiveItself`), or nil when every
    /// one can. `nested` holds active and creating rows only
    /// (`AppState.children(of:)`), so a row that fails is either still
    /// creating or a remote lane whose provider cannot archive it. `names`
    /// gives each row's display name.
    static func blocker(nested: [SelectionArchive.Candidate], names: [UUID: String]) -> Blocker? {
        guard let first = nested.first(where: { !SelectionArchive.canArchiveItself($0) }) else { return nil }
        return Blocker(
            name: names[first.id] ?? "worktree",
            reason: first.status == .creating ? .stillCreating : .providerCannotArchive)
    }

    // MARK: - The shortcut's chooser

    /// One direct nested worktree, as the chooser's body names it.
    struct NestedRow: Equatable {
        let name: String
        /// A remote lane: the body marks it "(remote)".
        let isRemote: Bool
    }

    /// What the archive shortcut does about one row's nested worktrees
    /// before it sends anything (`AppState.nestedArchiveShortcut(for:)`).
    enum ShortcutAction: Equatable {
        /// Show the chooser.
        case ask(Alert)
        /// Archive the row with `moveNestedUp` and ask nothing, as the row
        /// menu's plain Archive does: its nested worktrees are all remote
        /// lanes (`allRemote`).
        case moveNestedUp
    }

    /// What the user picked in the chooser.
    enum Choice: Equatable {
        /// `archiveWorktree(id:moveNestedUp: true)`.
        case moveNestedUp
        /// `archiveWithNested(id:)`.
        case archiveWithNested
        case cancel
    }

    /// The chooser the archive shortcut shows for a row with nested
    /// worktrees: `title` and `body` are the alert's message and informative
    /// text, and `choices` its buttons in order. The first button takes
    /// Return, and the one titled "Cancel" takes Escape.
    struct Alert: Equatable {
        let title: String
        let body: String
        let choices: [Choice]
        /// Whether the row has a parent, which names the move choice
        /// (`moveLabel(rowIsNested:)`).
        let rowIsNested: Bool

        /// The button title for `choice`, in the menu's words.
        func buttonTitle(_ choice: Choice) -> String {
            switch choice {
            case .moveNestedUp: NestedArchive.moveLabel(rowIsNested: rowIsNested)
            case .archiveWithNested: NestedArchive.archiveWithNestedLabel
            case .cancel: "Cancel"
            }
        }
    }

    /// The chooser for row `rowName`. `direct` are its direct nested
    /// worktrees in sibling order, and `deeperCount` counts the active and
    /// creating worktrees below them. The move choice comes first, so Return
    /// archives only the row the user selected; with a `blocker`, the
    /// archive-with-nested choice is left out and the body says why.
    static func alert(
        rowName: String, rowIsNested: Bool, direct: [NestedRow], deeperCount: Int, blocker: Blocker?
    ) -> Alert {
        let names = direct.map { $0.isRemote ? "\($0.name) (remote)" : $0.name }
        var sentences = ["It has \(nestedCount(direct.count)): \(names.joined(separator: ", "))."]
        if deeperCount > 0 {
            if direct.count == 1, let only = direct.first {
                sentences.append("\"\(only.name)\" has \(nestedCount(deeperCount, more: true)) below it.")
            } else {
                sentences.append("They have \(nestedCount(deeperCount, more: true)) below them.")
            }
        }
        if let blocker {
            sentences.append("\(archiveWithNestedLabel) is unavailable: \(blocker.sentence).")
        }
        return Alert(
            title: "Archive \"\(rowName)\"?",
            body: sentences.joined(separator: " "),
            choices: blocker == nil ? [.moveNestedUp, .archiveWithNested, .cancel] : [.moveNestedUp, .cancel],
            rowIsNested: rowIsNested)
    }

    /// "1 nested worktree", "2 nested worktrees", or with `more`, "1 more
    /// nested worktree".
    private static func nestedCount(_ n: Int, more: Bool = false) -> String {
        "\(n) \(more ? "more " : "")nested worktree\(n == 1 ? "" : "s")"
    }
}
