import Foundation
import TBDShared

/// Durable provider identity and launch metadata for recovery and wake.
/// Eligibility here does not authorize stopping a live process: recovery must
/// first prove transport ownership is gone. Other parking paths remain Claude-only.
enum AgentResumePlan: Sendable, Equatable {
    case claude(sessionID: String, transcriptPath: String?, profileID: UUID?, spawnExtras: ClaudeSpawnExtras?)
    case codex(sessionID: String, transcriptPath: String?, launchOptions: CodexLaunchOptions?)

    var identity: AgentSessionIdentity {
        switch self {
        case let .claude(sessionID, _, _, _):
            return AgentSessionIdentity(agentKind: .claude, sessionID: sessionID)
        case let .codex(sessionID, _, _):
            return AgentSessionIdentity(agentKind: .codex, sessionID: sessionID)
        }
    }
}

extension Terminal {
    /// The session recovery and wake would resume on this row, or nil when
    /// there is none. Whether there is one is `hasRecoverableAgentSession`'s
    /// answer, in TBDShared, so the app reads the same rule this applies.
    var recoveryResumePlan: AgentResumePlan? {
        guard hasRecoverableAgentSession, let sessionID = claudeSessionID else { return nil }
        if let claudeID = claudeResumeDecision.resumableSessionID {
            return .claude(sessionID: claudeID, transcriptPath: transcriptPath,
                           profileID: profileID, spawnExtras: claudeSpawnExtras)
        }
        // A Codex label prevents a Claude resume for compatibility, but only
        // an explicit kind is positive evidence that the native ID is Codex's.
        guard kind == .codex else { return nil }
        return .codex(sessionID: sessionID, transcriptPath: transcriptPath,
                      launchOptions: codexLaunchOptions)
    }
}
