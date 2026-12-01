import AppKit
import Foundation
import Testing
@testable import TBDApp
import TBDGhosttyCore
import TBDGhosttyTerminal
import TestSupport

/// What the factory builds and the notices it sends.
///
/// Every terminal runs libghostty. Where it starts, the factory sends one
/// notice naming the engine and the terminal; where it cannot, it builds no
/// engine and sends one unavailable notice that says why, and the terminal
/// shows that reason on a placard. The build itself is checked where this
/// machine has the Metal device libghostty needs; the failure and the notice
/// words are checked everywhere, through the `makeGhostty` seam. Every store is
/// an isolated suite. Design:
/// `docs/specs/2026-11-07-libghostty-terminal-engine-design.md`.
@MainActor
@Suite("Terminal engine factory", .fastPassBounded)
struct TerminalEngineFactoryTests {

    // MARK: - Build

    @Test("A panel and a local PTY are built on libghostty, each with one notice naming its engine and its terminal",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func buildsGhostty() throws {
        try withTestDefaults("TerminalEngineFactory.Build") { defaults in
            let appearance = AppearanceSettings(defaults: defaults)
            let terminalID = UUID()
            for (configuration, name) in [
                (TerminalEngineConfiguration(terminalID: terminalID), terminalID.uuidString),
                (TerminalEngineConfiguration(), "a local PTY"),
            ] {
                var notices: [TerminalEngineNotice] = []
                let engine = try TerminalEngineFactory.make(
                    font: appearance.font,
                    appearance: appearance,
                    configuration: configuration,
                    onNotice: { notices.append($0) }).get()
                #expect(engine is GhosttyEngine, "the factory built \(type(of: engine))")
                #expect(notices.map(\.message) == ["libghostty engine active for \(name)"],
                        "a libghostty build sent \(notices)")
            }
        }
    }

    // MARK: - Unavailable

    @Test("A libghostty engine that cannot start yields no engine and one unavailable notice that says why")
    func initFailureYieldsNoEngine() {
        withTestDefaults("TerminalEngineFactory.Unavailable") { defaults in
            let appearance = AppearanceSettings(defaults: defaults)
            let attempts = MakerAttempts()
            let terminalID = UUID()
            var notices: [TerminalEngineNotice] = []

            let result = TerminalEngineFactory.make(
                font: appearance.font,
                appearance: appearance,
                configuration: TerminalEngineConfiguration(terminalID: terminalID),
                makeGhostty: { _, _, _ in
                    attempts.count += 1
                    throw GhosttyError.metalUnavailable
                },
                onNotice: { notices.append($0) })

            #expect(attempts.count == 1, "the libghostty maker ran \(attempts.count) times")
            let reason = String(describing: GhosttyError.metalUnavailable)
            #expect(reason.contains("Metal"), "GhosttyError.metalUnavailable no longer says why: \(reason)")
            switch result {
            case .success(let engine):
                Issue.record("a maker that threw still gave an engine: \(type(of: engine))")
            case .failure(let unavailable):
                #expect(unavailable == TerminalEngineUnavailable(reason: reason),
                        "the failure lost the error's own words: \(unavailable)")
            }
            #expect(notices == [.unavailable(terminal: terminalID.uuidString, reason: reason)],
                    "the notice lost the terminal or the error's own words: \(notices)")
        }
    }

    @Test("The placard for an engine that cannot start shows the reason")
    func placardShowsTheReason() throws {
        let placard = TerminalEngineUnavailable(reason: "metalUnavailable").placard()
        let label = try #require(placard as? NSTextField, "the placard is a \(type(of: placard))")
        #expect(label.stringValue.contains("metalUnavailable"), "the placard reads \(label.stringValue)")
        #expect(!label.isEditable)
    }

    // MARK: - Engine notices

    /// The words `scripts/diag/terminal-latency-probe.py` matches. Pinned
    /// here, so changing them fails a test until the probe's patterns follow.
    @Test("Each engine notice reads exactly as the latency probe matches it")
    func noticeWords() {
        let terminal = "5A5A5A5A-0000-4000-8000-000000000001"
        #expect(TerminalEngineNotice.active(.ghostty, terminal: terminal).message
            == "libghostty engine active for \(terminal)")
        #expect(TerminalEngineNotice.unavailable(terminal: terminal, reason: "metalUnavailable").message
            == "libghostty engine unavailable for \(terminal): metalUnavailable")
        #expect(TerminalEngineFactory.describe(TerminalEngineConfiguration()) == "a local PTY")
    }

    // MARK: - History

    /// The app engine's history depth, pinned so a change to it is a choice
    /// someone makes in a test as well as in the engine.
    @Test("A new terminal keeps 500 lines of scrollback")
    func scrollbackIsFiveHundredLines() {
        #expect(GhosttyEngine.scrollbackLines == 500)
    }

    // MARK: - Local PTY focus

    /// A remote attach pane built on libghostty joins the focus registry: the
    /// registration chains onto the engine's own window hook rather than
    /// replacing it, and unregistering puts that hook back. Without the
    /// registry, the pane could not give focus back when the log fallback
    /// hides it.
    @Test("A libghostty local PTY view registers for remote attach focus, chained after the engine's own window hook",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func ghosttyLocalPTYViewJoinsTheRemoteFocusRegistry() throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "TerminalEngineFactory.RemoteFocus")
        defer { fixture.tearDown() }
        let state = AppState(userDefaults: fixture.suite.defaults)
        let selection = RemoteSessionSelection(provider: "acme", sessionID: "s-1")
        let view = try #require(fixture.engine.view as? any RemoteFocusTerminalView,
                                "the libghostty view cannot join the remote focus registry")
        let ghosttyView = try #require(fixture.engine.view as? GhosttyTerminalView)

        state.registerRemoteTerminalView(view, for: selection)
        #expect(state.remoteTerminalFocusTargets[selection]?.view === ghosttyView)
        ghosttyView.onMovedToWindow?()
        #expect(fixture.recorder.calls == ["movedToWindow"],
                "the registration replaced the engine's window hook: \(fixture.recorder.calls)")

        state.unregisterRemoteTerminalView(view, for: selection)
        #expect(state.remoteTerminalFocusTargets[selection] == nil)
        fixture.recorder.reset()
        ghosttyView.onMovedToWindow?()
        #expect(fixture.recorder.calls == ["movedToWindow"],
                "unregistering did not put the engine's window hook back: \(fixture.recorder.calls)")
    }
}

/// How many times an injected maker ran. A main-actor class, so the maker,
/// a main-actor closure, counts without capturing a mutable local.
@MainActor
private final class MakerAttempts {
    var count = 0
}
