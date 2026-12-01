import Foundation
import Testing

@testable import TBDShared

/// Whether a row has an agent session the daemon's recovery could resume. The
/// daemon parks a row that has one and deletes a row that has none, and the
/// app reads the same answer before it hands a session back, so a tab the
/// person is looking at is never handed back to be deleted.
@Suite("Recoverable agent session")
struct HasRecoverableAgentSessionTests {
    private static func row(
        kind: TerminalKind?, label: String? = nil, sessionID: String?
    ) -> Terminal {
        Terminal(
            worktreeID: UUID(), tmuxWindowID: "", tmuxPaneID: "", label: label,
            claudeSessionID: sessionID, kind: kind, transport: .holder)
    }

    @Test func aClaudeTabWithASessionHasOne() {
        #expect(Self.row(kind: .claude, sessionID: "S").hasRecoverableAgentSession)
    }

    /// A row written before kinds were recorded resumes as Claude, exactly as
    /// `claudeResumeDecision` reads it.
    @Test func aRowWithNoKindAndASessionHasOne() {
        #expect(Self.row(kind: nil, sessionID: "S").hasRecoverableAgentSession)
    }

    @Test func aCodexTabWithASessionHasOne() {
        #expect(Self.row(kind: .codex, sessionID: "T").hasRecoverableAgentSession)
        #expect(Self.row(kind: .codex, label: TerminalLabel.codex, sessionID: "T")
            .hasRecoverableAgentSession)
    }

    /// The tab the rule protects: `SessionStart` can record an id onto a shell
    /// row, and that id is still nothing to resume in it.
    @Test(arguments: [nil, "S"] as [String?])
    func aShellTabHasNone(sessionID: String?) {
        #expect(!Self.row(kind: .shell, sessionID: sessionID).hasRecoverableAgentSession)
    }

    @Test(arguments: [TerminalKind.claude, .codex, nil])
    func aRowWithNoSessionHasNone(kind: TerminalKind?) {
        #expect(!Self.row(kind: kind, sessionID: nil).hasRecoverableAgentSession)
    }

    /// A blank id is no id, on every kind that could otherwise resume one.
    @Test(arguments: [TerminalKind.claude, .codex, nil])
    func aRowWithABlankSessionHasNone(kind: TerminalKind?) {
        for blank in ["", "   ", "\n\t "] {
            #expect(!Self.row(kind: kind, sessionID: blank).hasRecoverableAgentSession,
                    "kind \(String(describing: kind)), session \(blank.debugDescription)")
        }
    }

    /// A Codex label keeps a row from resuming as Claude
    /// (`claudeResumeDecision` answers `.notAClaudeTab(.codex)`), but only an
    /// explicit `.codex` kind says the recorded id is Codex's. A row labelled
    /// Codex of any other kind therefore has nothing to resume.
    @Test(arguments: [TerminalKind.claude, .shell, nil])
    func aCodexLabelOnAnotherKindHasNone(kind: TerminalKind?) {
        let terminal = Self.row(kind: kind, label: TerminalLabel.codex, sessionID: "native")
        #expect(terminal.claudeResumeDecision == .notAClaudeTab(.codex))
        #expect(!terminal.hasRecoverableAgentSession)
    }
}
