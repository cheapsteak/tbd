import AppKit
import Foundation
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

/// Who gets a click over a panel terminal: TBD's own selection, or the program
/// running in it.
///
/// A panel answers from its transport (`reportsMouseToApps`) and writes the
/// answer into its engine's configuration (`applyMouseRouting`) on every
/// update, so a panel whose terminal row loads late follows its transport.
/// Whatever the transport, a click on a program that holds the mouse reaches
/// it exactly once: a click that reached it twice, or not at all, would be a
/// silent regression in every mouse-aware program.
/// `TerminalEngineCommandClickTests` pins what a Cmd+click sends a program
/// that holds the mouse.
///
/// The engine is libghostty, built through the factory, in a real but
/// offscreen, never-key `NSWindow`, with a recorder as its delegate: no daemon,
/// no pty. Mouse events are handed straight to the view's overrides, the way
/// AppKit would call them, because nothing dispatches events to a window that
/// is never key.
@MainActor
@Suite("Mouse routing: a panel's transport decides who gets its clicks", .fastPassBounded)
struct TerminalMouseRoutingTests {

    /// A left-button press report, `ESC [ < 0 ; col ; row M`.
    nonisolated private static func isLeftPress(_ report: String) -> Bool {
        report.hasPrefix("\u{1b}[<0;") && report.hasSuffix("M")
    }

    /// A button release report, `ESC [ < 0 ; col ; row m`.
    nonisolated private static func isLeftRelease(_ report: String) -> Bool {
        report.hasPrefix("\u{1b}[<0;") && report.hasSuffix("m")
    }

    /// Each mouse report in `bytes`, as text. With SGR encoding (mode 1006)
    /// every report starts `ESC [ <`.
    nonisolated private static func reports(in bytes: [UInt8]) -> [String] {
        let start = "\u{1b}[<"
        return (String(bytes: bytes, encoding: .utf8) ?? "")
            .components(separatedBy: start).dropFirst().map { start + $0 }
    }

    /// Reports with ESC spelled out, for failure messages.
    nonisolated private static func readable(_ reports: [String]) -> String {
        reports.map { $0.replacingOccurrences(of: "\u{1b}", with: "ESC") }.description
    }

    @Test("reporting turns on only for a holder panel")
    func reportsOnlyForHolder() {
        #expect(TerminalPanelRepresentable.reportsMouseToApps(transport: .holder))
        #expect(!TerminalPanelRepresentable.reportsMouseToApps(transport: .tmux))
    }

    /// Re-application is what carries the transport to a live engine: a panel
    /// made before its terminal row loaded read `.tmux` at `makeNSView` and
    /// `.holder` afterwards, and one that reads `.tmux` again must go back
    /// off. A new engine's configuration has reporting on and the Option
    /// bypass off, so the first step proves the apply writes both. The Option
    /// bypass is on throughout.
    @Test("re-applying the routing follows the transport",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func reapplyFollowsTransport() throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "TerminalMouseRouting")
        defer { fixture.tearDown() }
        let engine = fixture.engine
        try #require(engine.configuration.allowMouseReporting && !engine.configuration.optionBypassesMouseReporting,
                     "a new engine's routing is \(engine.configuration), so the first apply proves nothing")

        TerminalPanelRepresentable.applyMouseRouting(to: engine, transport: .tmux)
        #expect(!engine.configuration.allowMouseReporting,
                "a tmux panel took the mouse; tmux holds a mouse mode permanently")
        #expect(engine.configuration.optionBypassesMouseReporting)

        TerminalPanelRepresentable.applyMouseRouting(to: engine, transport: .holder)
        #expect(engine.configuration.allowMouseReporting, "the panel's row loaded as holder and reporting stayed off")
        #expect(engine.configuration.optionBypassesMouseReporting)

        TerminalPanelRepresentable.applyMouseRouting(to: engine, transport: .tmux)
        #expect(!engine.configuration.allowMouseReporting, "re-applying a tmux transport left an open panel reporting")
        #expect(engine.configuration.optionBypassesMouseReporting)
    }

    /// The engine's view is the only thing that forwards a click, so the
    /// program sees one press and one release on either transport.
    @Test(
        "a plain click reaches a mouse-mode program exactly once",
        .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice),
        arguments: [TerminalTransport.holder, TerminalTransport.tmux])
    func plainClickReachesProgramOnce(transport: TerminalTransport) async throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "TerminalMouseRouting")
        let engine = fixture.engine
        let window = EngineTestSupport.mount(engine.view, size: NSSize(width: 600, height: 300))
        defer {
            EngineTestSupport.unmount(window)
            fixture.tearDown()
        }

        TerminalPanelRepresentable.applyMouseRouting(to: engine, transport: transport)
        // Normal tracking (1000), SGR encoding (1006).
        fixture.feed("\u{1b}[?1000h\u{1b}[?1006h")
        await EngineTestSupport.settle()
        fixture.recorder.reset()

        // The centre of the cell at column 4, row 2. The view is flipped: row
        // 0 is at the top.
        let cell = engine.cellSize
        let location = engine.view.convert(
            NSPoint(x: cell.width * 4.5, y: cell.height * 2.5), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
        }
        engine.view.mouseDown(with: try event(.leftMouseDown))
        engine.view.mouseUp(with: try event(.leftMouseUp))
        await EngineTestSupport.settle()

        let reports = Self.reports(in: fixture.recorder.sent)
        let shown = Self.readable(reports)
        #expect(reports.filter(Self.isLeftPress).count == 1, "\(transport): presses sent: \(shown)")
        #expect(reports.filter(Self.isLeftRelease).count == 1, "\(transport): releases sent: \(shown)")
        #expect(reports.count == 2, "\(transport): reports sent: \(shown)")
    }
}
