import AppKit
import Foundation
import Testing
@testable import TBDApp
import TestSupport

/// File URLs dropped onto the terminal synthesize shell-quoted path text. This
/// pins where `TerminalEngine.deliverDroppedText` (split from
/// `performDragOperation`, whose `NSDraggingInfo` is not constructible
/// headlessly) sends it: the local keystroke path, byte for byte.
@MainActor
@Suite("Drag-drop paste routing")
struct DragDropPasteRoutingTests {

    @Test("a drop rides send() unchanged",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func dropUsesLocalPath() throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "DragDropRouting")
        defer { fixture.tearDown() }
        fixture.recorder.reset()

        fixture.engine.deliverDroppedText("'/tmp/a file.txt' /tmp/b.txt")

        #expect(fixture.recorder.sent == [UInt8]("'/tmp/a file.txt' /tmp/b.txt".utf8))
        #expect(fixture.recorder.calls == ["send"], "the drop went out as \(fixture.recorder.calls)")
    }
}
