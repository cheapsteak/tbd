import AppKit
import Metal
import os

private let engineLogger = Logger(subsystem: "com.tbd.app", category: "terminalEngine")

/// A `.notice` line on `com.tbd.app` / `terminalEngine`: which engine a
/// terminal was built on, or why it has none.
///
/// `message` is the one place these words live.
/// `scripts/diag/terminal-latency-probe.py` matches them word for word, and
/// `TerminalEngineFactoryTests` pins them, so a change here must change the
/// probe's patterns too.
enum TerminalEngineNotice: Equatable, Sendable {
    /// A terminal built on `kind`. `terminal` is its id, or "a local PTY".
    case active(TerminalEngineKind, terminal: String)
    /// A libghostty build that could not start, so the terminal shows a
    /// placard instead of an engine.
    case unavailable(terminal: String, reason: String)

    var message: String {
        switch self {
        case .active(let kind, let terminal):
            return "\(Self.name(of: kind)) engine active for \(terminal)"
        case .unavailable(let terminal, let reason):
            return "libghostty engine unavailable for \(terminal): \(reason)"
        }
    }

    /// Logs the notice at `.notice`. Every part of the message is the app's
    /// own words, a terminal id or an error's description.
    static func log(_ notice: TerminalEngineNotice) {
        engineLogger.notice("\(notice.message, privacy: .public)")
    }

    // Exhaustive, so a new kind cannot be logged under another's name.
    private static func name(of kind: TerminalEngineKind) -> String {
        switch kind {
        case .ghostty: return "libghostty"
        }
    }
}

/// Why a terminal has no engine: libghostty could not start. `reason` is the
/// error's own words, as the `.unavailable` notice logs them.
struct TerminalEngineUnavailable: LocalizedError, Equatable {
    let reason: String

    var errorDescription: String? { "libghostty could not start: \(reason)" }

    /// What the terminal shows in place of its engine: the reason, in a
    /// wrapping label.
    @MainActor
    func placard() -> NSView {
        let label = NSTextField(
            wrappingLabelWithString: "This terminal cannot be shown, because libghostty could not start: \(reason)")
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        return label
    }
}

/// Builds the terminal engine a coordinator runs.
///
/// Every terminal runs `GhosttyEngine`. When libghostty cannot start (no Metal
/// device, or a renderer or terminal that fails to build), there is no other
/// engine: the factory logs the `.unavailable` notice and returns the reason,
/// and the terminal shows `TerminalEngineUnavailable.placard()`.
@MainActor
enum TerminalEngineFactory {
    /// What builds a libghostty engine. A seam: a test passes one that throws,
    /// to reach the failure on a machine where libghostty would start.
    typealias GhosttyMaker = @MainActor (
        _ font: NSFont, _ appearance: AppearanceSettings, _ configuration: TerminalEngineConfiguration
    ) throws -> any TerminalEngine

    /// The kinds the engine contract suite runs over: every kind this build can
    /// actually make on this machine. libghostty draws only with Metal, so on a
    /// machine with no Metal device there is none, and the suite's
    /// parameterised tests do not run. `nonisolated` so a test's `arguments:`
    /// can read it.
    nonisolated static var availableKinds: [TerminalEngineKind] {
        MTLCreateSystemDefaultDevice() == nil ? [] : [.ghostty]
    }

    /// Builds a libghostty engine and sends `.active(.ghostty, ...)`. When it
    /// cannot start, sends `.unavailable` with the error's own words and
    /// returns them as the failure, so the caller can show them.
    ///
    /// - Parameter makeGhostty: builds the libghostty engine; the default is
    ///   `GhosttyEngine`'s initializer.
    /// - Parameter onNotice: where the notices go; the default logs them. A
    ///   test passes its own to read them.
    static func make(
        font: NSFont,
        appearance: AppearanceSettings,
        configuration: TerminalEngineConfiguration,
        makeGhostty: GhosttyMaker = TerminalEngineFactory.makeGhosttyEngine,
        onNotice: (TerminalEngineNotice) -> Void = TerminalEngineNotice.log
    ) -> Result<any TerminalEngine, TerminalEngineUnavailable> {
        let terminal = describe(configuration)
        do {
            let engine = try makeGhostty(font, appearance, configuration)
            onNotice(.active(.ghostty, terminal: terminal))
            return .success(engine)
        } catch {
            let reason = Self.reason(for: error)
            onNotice(.unavailable(terminal: terminal, reason: reason))
            return .failure(TerminalEngineUnavailable(reason: reason))
        }
    }

    static func makeGhosttyEngine(
        font: NSFont, appearance: AppearanceSettings, configuration: TerminalEngineConfiguration
    ) throws -> any TerminalEngine {
        try GhosttyEngine(font: font, appearance: appearance, configuration: configuration)
    }

    /// An error's own words: `GhosttyError` describes itself, payload
    /// included, where the NSError bridge would drop the payload.
    nonisolated static func reason(for error: any Error) -> String {
        String(describing: error)
    }

    /// How a notice names the terminal: its id, or "a local PTY", which has
    /// none.
    nonisolated static func describe(_ configuration: TerminalEngineConfiguration) -> String {
        configuration.terminalID?.uuidString ?? "a local PTY"
    }
}
