import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import TBDApp
@testable import TBDGhosttyTerminal
import TestSupport

/// Input that must reach the pty the same way whichever engine draws the
/// terminal: Option as Meta, and the wheel through the panel's scroll monitor.
///
/// **The wheel.** A holder panel's scroll monitor is an `NSEvent` local
/// monitor, which AppKit runs before it dispatches a wheel event to any view,
/// so a claimed event never reaches the engine's view, whichever view that is.
/// The monitor's decision is `Coordinator.consumeScrollWheel`, driven here
/// directly, because a local monitor sees only events the run loop dequeues.
/// The ghostty-only control then hands the same wheel to the view itself, to
/// show that the claim is what keeps its arrow-key fallback off the pty.
@MainActor
@Suite("Terminal engine input", .fastPassBounded)
struct TerminalEngineInputTests {

    // MARK: - Option as Meta

    /// The engine is not told what Option does:
    /// `GhosttyTerminalView.optionAsMeta` defaults to true, and this pins
    /// that the engine leaves it there. The libghostty view reads keys
    /// through a fixed layout and an input method that commits what it is
    /// handed, because no input method runs in a test process and the
    /// machine's layout is not the test's business.
    @Test("Option-b sends ESC b", arguments: TerminalEngineFactory.availableKinds)
    func optionBSendsEscapeB(kind: TerminalEngineKind) async throws {
        let fixture = try EngineUnderTest(kind: kind, label: "EngineInput.OptionMeta")
        defer { fixture.tearDown() }
        let view = fixture.engine.view
        let window = EngineTestSupport.mount(view)
        defer { EngineTestSupport.unmount(window) }
        if let ghosttyView = view as? GhosttyTerminalView {
            ghosttyView.inputController.layout = optionBLayout
            ghosttyView.inputController.inputMethod = { event, view in
                view.insertText(event.characters ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
        window.makeFirstResponder(view)
        await EngineTestSupport.settle()
        fixture.recorder.reset()

        let optionB = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "∫", charactersIgnoringModifiers: "b",
            isARepeat: false, keyCode: 0x0B))
        view.keyDown(with: optionB)
        let sent = await EngineTestSupport.waitUntil(
            "Option-b to reach send", observed: { fixture.recorder.summary }
        ) {
            !fixture.recorder.sent.isEmpty
        }
        guard sent else { return }
        await EngineTestSupport.settle()
        #expect(fixture.recorder.sent == [0x1B, UInt8(ascii: "b")],
                "\(kind): Option-b sent \(EngineTestSupport.describe(fixture.recorder.sent))")
    }

    // MARK: - Text-editing shortcuts

    /// The macOS text-editing shortcuts the terminal turns into shell line
    /// editing, iTerm2's Natural Text Editing, in `performKeyEquivalent`,
    /// which AppKit offers a key before any menu. On the primary screen, where
    /// a shell prompt is, ⌘← and ⌘→ are Ctrl-A and Ctrl-E, ⌥← and ⌥→ are
    /// `ESC b` and `ESC f`, ⌘⌫ is Ctrl-U, and ⌥⌫ and ⌥⌦ delete a word back and
    /// forward.
    @Test("The text-editing shortcuts send the same bytes", arguments: TerminalEngineFactory.availableKinds)
    func textEditingShortcutsSendTheSameBytes(kind: TerminalEngineKind) async throws {
        let fixture = try EngineUnderTest(kind: kind, label: "EngineInput.TextEditing")
        defer { fixture.tearDown() }
        let view = fixture.engine.view
        let window = EngineTestSupport.mount(view)
        defer { EngineTestSupport.unmount(window) }
        window.makeFirstResponder(view)
        await EngineTestSupport.settle()
        fixture.recorder.reset()

        let arrows: NSEvent.ModifierFlags = [.function, .numericPad]
        let shortcuts: [TextEditingShortcut] = [
            TextEditingShortcut(name: "⌘←", keyCode: 0x7B, characters: "\u{F702}",
                                flags: arrows.union(.command), bytes: [0x01]),
            TextEditingShortcut(name: "⌘→", keyCode: 0x7C, characters: "\u{F703}",
                                flags: arrows.union(.command), bytes: [0x05]),
            TextEditingShortcut(name: "⌥←", keyCode: 0x7B, characters: "\u{F702}",
                                flags: arrows.union(.option), bytes: [0x1B, 0x62]),
            TextEditingShortcut(name: "⌥→", keyCode: 0x7C, characters: "\u{F703}",
                                flags: arrows.union(.option), bytes: [0x1B, 0x66]),
            TextEditingShortcut(name: "⌘⌫", keyCode: 0x33, characters: "\u{7F}", flags: .command, bytes: [0x15]),
            TextEditingShortcut(name: "⌥⌫", keyCode: 0x33, characters: "\u{7F}", flags: .option, bytes: [0x1B, 0x7F]),
            TextEditingShortcut(name: "⌥⌦", keyCode: 0x75, characters: "\u{F728}",
                                flags: [.option, .function], bytes: [0x1B, 0x64]),
        ]
        try await expectShortcutsSendTheirBytes(
            shortcuts, to: view, in: window, recorder: fixture.recorder, kind: kind, screen: "the primary screen")
    }

    /// On the alternate screen ⌘← and ⌘→ are Home and End, in the form the
    /// program's cursor-key mode asks for, because the programs that run there
    /// give Ctrl-A a meaning of its own: tmux's and GNU screen's prefix, vim's
    /// increment. ⌥← and ⌥→ stay `ESC b` and `ESC f`. Both engines send the
    /// same bytes.
    @Test("On the alternate screen ⌘← and ⌘→ send Home and End in the program's cursor-key form",
          arguments: TerminalEngineFactory.availableKinds)
    func commandArrowsSendHomeAndEndOnTheAlternateScreen(kind: TerminalEngineKind) async throws {
        let fixture = try EngineUnderTest(kind: kind, label: "EngineInput.AlternateHomeEnd")
        defer { fixture.tearDown() }
        let view = fixture.engine.view
        let window = EngineTestSupport.mount(view)
        defer { EngineTestSupport.unmount(window) }
        window.makeFirstResponder(view)
        fixture.feed("\u{1b}[?1049h")
        await EngineTestSupport.settle()
        let alternate = fixture.engine.withScreen { $0.isAlternateScreen }
        try #require(alternate, "\(kind): the fixture did not reach the alternate screen")
        fixture.recorder.reset()

        let arrows: NSEvent.ModifierFlags = [.function, .numericPad]
        let normal: [TextEditingShortcut] = [
            TextEditingShortcut(name: "⌘←", keyCode: 0x7B, characters: "\u{F702}",
                                flags: arrows.union(.command), bytes: Array("\u{1b}[H".utf8)),
            TextEditingShortcut(name: "⌘→", keyCode: 0x7C, characters: "\u{F703}",
                                flags: arrows.union(.command), bytes: Array("\u{1b}[F".utf8)),
            TextEditingShortcut(name: "⌥←", keyCode: 0x7B, characters: "\u{F702}",
                                flags: arrows.union(.option), bytes: [0x1B, 0x62]),
            TextEditingShortcut(name: "⌥→", keyCode: 0x7C, characters: "\u{F703}",
                                flags: arrows.union(.option), bytes: [0x1B, 0x66]),
        ]
        try await expectShortcutsSendTheirBytes(
            normal, to: view, in: window, recorder: fixture.recorder, kind: kind, screen: "the alternate screen")

        fixture.feed("\u{1b}[?1h")
        await EngineTestSupport.settle()
        fixture.recorder.reset()
        let application: [TextEditingShortcut] = [
            TextEditingShortcut(name: "⌘←", keyCode: 0x7B, characters: "\u{F702}",
                                flags: arrows.union(.command), bytes: Array("\u{1b}OH".utf8)),
            TextEditingShortcut(name: "⌘→", keyCode: 0x7C, characters: "\u{F703}",
                                flags: arrows.union(.command), bytes: Array("\u{1b}OF".utf8)),
        ]
        try await expectShortcutsSendTheirBytes(
            application, to: view, in: window, recorder: fixture.recorder, kind: kind,
            screen: "the alternate screen under DECCKM")
    }

    // MARK: - Wheel

    @Test("On the alternate screen with mouse reporting off, the scroll monitor claims the wheel and nothing reaches the pty; with reporting on, it sends reports",
          arguments: TerminalEngineFactory.availableKinds)
    func alternateScreenWheelWithReportingOffSendsNothing(kind: TerminalEngineKind) async throws {
        let fixture = try EngineUnderTest(kind: kind, label: "EngineInput.Wheel")
        defer { fixture.tearDown() }
        let view = fixture.engine.view
        let window = EngineTestSupport.mount(view)
        defer { EngineTestSupport.unmount(window) }
        let coordinator = TerminalPanelRepresentable.Coordinator()

        fixture.feed("\u{1b}[?1049h")
        await EngineTestSupport.settle()
        fixture.recorder.reset()
        let modes = fixture.engine.withScreen { (alternate: $0.isAlternateScreen, reporting: $0.mouseReporting) }
        try #require(modes.alternate, "the fixture did not reach the alternate screen")
        try #require(!modes.reporting, "a new terminal reports the mouse, so this proves nothing")

        let location = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        var claims: [Bool] = []
        for step in 0..<3 {
            let wheelDown = ScrollWheelAccumulator.Event(
                deltaY: -3, precise: false, phase: .unphased, timestamp: 1 + Double(step))
            claims.append(coordinator.consumeScrollWheel(
                wheelDown, atWindowLocation: location, inWindow: ObjectIdentifier(window), on: fixture.engine))
        }
        await EngineTestSupport.settle()
        #expect(claims == [true, true, true], "\(kind): the monitor passed a wheel through to the view: \(claims)")
        #expect(fixture.recorder.sent.isEmpty,
                "\(kind): a claimed wheel reached the pty as \(EngineTestSupport.describe(fixture.recorder.sent))")

        if let ghosttyView = view as? GhosttyTerminalView {
            // Control: the view by itself turns the same wheel into an arrow
            // key, so the claim above is what kept one off the pty.
            let wheel = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
            let event = try #require(NSEvent(cgEvent: wheel))
            ghosttyView.scrollWheel(with: event)
            let typed = await EngineTestSupport.waitUntil(
                "the libghostty view's own wheel to type an arrow key", observed: { fixture.recorder.summary }
            ) {
                !fixture.recorder.sent.isEmpty
            }
            guard typed else { return }
            #expect(fixture.recorder.sent.first == 0x1B,
                    "the view's own wheel sent \(EngineTestSupport.describe(fixture.recorder.sent))")
            await EngineTestSupport.settle()
            fixture.recorder.reset()
        }

        // Control: with reporting on, the same path claims the wheel and sends
        // a wheel-down report through the engine's reader.
        fixture.feed("\u{1b}[?1000h\u{1b}[?1006h")
        await EngineTestSupport.settle()
        let reporting = fixture.engine.withScreen { $0.mouseReporting }
        try #require(reporting, "?1000h ?1006h did not turn mouse reporting on")
        let wheelDown = ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 10)
        let claimed = coordinator.consumeScrollWheel(
            wheelDown, atWindowLocation: location, inWindow: ObjectIdentifier(window), on: fixture.engine)
        #expect(claimed, "\(kind): the monitor passed a wheel through with reporting on")
        let reported = await EngineTestSupport.waitUntil(
            "a wheel report to reach send", observed: { fixture.recorder.summary }
        ) {
            !fixture.recorder.sent.isEmpty
        }
        guard reported else { return }
        #expect(fixture.recorder.sent.starts(with: Array("\u{1b}[<65;".utf8)),
                "\(kind): with reporting on the wheel sent \(EngineTestSupport.describe(fixture.recorder.sent))")
    }

    /// The scroll monitor is app-wide, and an event's location is in its own
    /// window's coordinates, so a scroll in the Settings window, a sheet or a
    /// popover can map to a point inside the terminal. With mouse reporting
    /// on, where any wheel over the terminal is claimed, the monitor still
    /// passes through an event from another window, or from no window, and
    /// sends nothing; the same event from the terminal's own window is the
    /// control.
    @Test("A wheel from another window passes through the scroll monitor even at a point over the terminal",
          arguments: TerminalEngineFactory.availableKinds)
    func wheelFromAnotherWindowPassesThrough(kind: TerminalEngineKind) async throws {
        let fixture = try EngineUnderTest(kind: kind, label: "EngineInput.WheelOtherWindow")
        defer { fixture.tearDown() }
        let view = fixture.engine.view
        let window = EngineTestSupport.mount(view)
        defer { EngineTestSupport.unmount(window) }
        // Stands in for the Settings window: a window of its own, built as
        // `EngineTestSupport.mount` builds the terminal's, with no content.
        let otherWindow = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 600),
            styleMask: [.borderless], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }
        let coordinator = TerminalPanelRepresentable.Coordinator()

        fixture.feed("\u{1b}[?1000h\u{1b}[?1006h")
        await EngineTestSupport.settle()
        let reporting = fixture.engine.withScreen { $0.mouseReporting }
        try #require(reporting, "?1000h ?1006h did not turn mouse reporting on")
        fixture.recorder.reset()

        let location = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let fromOtherWindow = coordinator.consumeScrollWheel(
            ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 1),
            atWindowLocation: location, inWindow: ObjectIdentifier(otherWindow), on: fixture.engine)
        #expect(!fromOtherWindow, "\(kind): the monitor claimed a wheel from another window")
        let fromNoWindow = coordinator.consumeScrollWheel(
            ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 2),
            atWindowLocation: location, inWindow: nil, on: fixture.engine)
        #expect(!fromNoWindow, "\(kind): the monitor claimed a wheel from no window")
        await EngineTestSupport.settle()
        #expect(fixture.recorder.sent.isEmpty,
                "\(kind): a wheel from another window reached the pty as \(EngineTestSupport.describe(fixture.recorder.sent))")

        // Control: the same wheel from the terminal's own window is claimed
        // and sends a wheel-down report.
        let fromOwnWindow = coordinator.consumeScrollWheel(
            ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 3),
            atWindowLocation: location, inWindow: ObjectIdentifier(window), on: fixture.engine)
        #expect(fromOwnWindow, "\(kind): the monitor passed through a wheel from the terminal's own window")
        let reported = await EngineTestSupport.waitUntil(
            "a wheel report to reach send", observed: { fixture.recorder.summary }
        ) {
            !fixture.recorder.sent.isEmpty
        }
        guard reported else { return }
        #expect(fixture.recorder.sent.starts(with: Array("\u{1b}[<65;".utf8)),
                "\(kind): from its own window the wheel sent \(EngineTestSupport.describe(fixture.recorder.sent))")
    }

    /// An inactive worktree keeps its terminal view alive but detached, so
    /// the view has no window, while its monitor still sees every wheel in
    /// the app and a window point still converts into its bounds. With mouse
    /// reporting on, a wheel from the window the view left, or from no
    /// window, passes through and sends nothing; the same wheel once the view
    /// is back in its window is the control.
    @Test("A detached terminal's scroll monitor claims no wheel",
          arguments: TerminalEngineFactory.availableKinds)
    func detachedTerminalClaimsNoWheel(kind: TerminalEngineKind) async throws {
        let fixture = try EngineUnderTest(kind: kind, label: "EngineInput.WheelDetached")
        defer { fixture.tearDown() }
        let view = fixture.engine.view
        let window = EngineTestSupport.mount(view)
        defer { EngineTestSupport.unmount(window) }
        let coordinator = TerminalPanelRepresentable.Coordinator()

        fixture.feed("\u{1b}[?1000h\u{1b}[?1006h")
        await EngineTestSupport.settle()
        let reporting = fixture.engine.withScreen { $0.mouseReporting }
        try #require(reporting, "?1000h ?1006h did not turn mouse reporting on")

        let location = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let ground = try #require(view.superview, "the mounted view has no superview")
        view.removeFromSuperview()
        try #require(view.window == nil, "the detached view still has a window")
        fixture.recorder.reset()

        let fromFormerWindow = coordinator.consumeScrollWheel(
            ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 1),
            atWindowLocation: location, inWindow: ObjectIdentifier(window), on: fixture.engine)
        #expect(!fromFormerWindow, "\(kind): a detached terminal claimed a wheel from the window it left")
        let fromNoWindow = coordinator.consumeScrollWheel(
            ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 2),
            atWindowLocation: location, inWindow: nil, on: fixture.engine)
        #expect(!fromNoWindow, "\(kind): a detached terminal claimed a wheel from no window")
        await EngineTestSupport.settle()
        #expect(fixture.recorder.sent.isEmpty,
                "\(kind): a wheel over a detached terminal reached the pty as \(EngineTestSupport.describe(fixture.recorder.sent))")

        // Control: back in its window, the terminal claims the same wheel
        // and sends a wheel-down report.
        ground.addSubview(view)
        let reattached = coordinator.consumeScrollWheel(
            ScrollWheelAccumulator.Event(deltaY: -3, precise: false, phase: .unphased, timestamp: 3),
            atWindowLocation: location, inWindow: ObjectIdentifier(window), on: fixture.engine)
        #expect(reattached, "\(kind): the reattached terminal passed through a wheel from its own window")
        let reported = await EngineTestSupport.waitUntil(
            "a wheel report to reach send", observed: { fixture.recorder.summary }
        ) {
            !fixture.recorder.sent.isEmpty
        }
        guard reported else { return }
        #expect(fixture.recorder.sent.starts(with: Array("\u{1b}[<65;".utf8)),
                "\(kind): back in its window the wheel sent \(EngineTestSupport.describe(fixture.recorder.sent))")
    }
}

/// Offers each of `shortcuts` to `view` through `performKeyEquivalent`, as
/// AppKit offers a key before any menu, and expects the engine to take it and
/// send its bytes. `screen` names the screen state for the failure messages.
@MainActor
private func expectShortcutsSendTheirBytes(
    _ shortcuts: [TextEditingShortcut], to view: NSView, in window: NSWindow,
    recorder: EngineEventRecorder, kind: TerminalEngineKind, screen: String
) async throws {
    for shortcut in shortcuts {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shortcut.flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: shortcut.characters, charactersIgnoringModifiers: shortcut.characters,
            isARepeat: false, keyCode: shortcut.keyCode))
        let handled = view.performKeyEquivalent(with: event)
        #expect(handled, "\(kind) on \(screen): \(shortcut.name) was left for the menus")
        let sent = await EngineTestSupport.waitUntil(
            "\(shortcut.name) to reach send", observed: { recorder.summary }
        ) {
            !recorder.sent.isEmpty
        }
        guard sent else { return }
        await EngineTestSupport.settle()
        let bytes = recorder.sent
        #expect(bytes == shortcut.bytes,
                "\(kind) on \(screen): \(shortcut.name) sent \(EngineTestSupport.describe(bytes))")
        recorder.reset()
    }
}

/// One text-editing shortcut and the bytes both engines send for it.
private struct TextEditingShortcut {
    let name: String
    let keyCode: UInt16
    /// `characters` and `charactersIgnoringModifiers` both: AppKit gives the
    /// same for these keys.
    let characters: String
    let flags: NSEvent.ModifierFlags
    let bytes: [UInt8]
}

/// What a US layout types for the one key these tests press.
private let optionBLayout = KeyboardLayout { event, modifiers in
    guard event.keyCode == 0x0B else { return nil }
    return modifiers.contains(.option) ? "∫" : "b"
}
