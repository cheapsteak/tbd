import AppKit
import Testing
@testable import TBDApp

/// `NSFontManager.shared` is shared by the whole test process, so these tests
/// run one at a time and give the manager back its target when they finish.
/// None of them shows the font panel: `begin` sets up everything `show` does
/// except bringing the panel to the front.
@MainActor
@Suite("FontPickerCoordinator", .serialized)
struct FontPickerCoordinatorTests {
    @Test("every pick made while the panel stays open reaches the completion")
    func everyPickReachesTheCompletion() throws {
        let savedTarget = NSFontManager.shared.target
        defer { NSFontManager.shared.target = savedTarget }
        let monaco = try #require(NSFont(name: "Monaco", size: 12))
        let coordinator = FontPickerCoordinator()
        var received: [NSFont] = []
        coordinator.begin(current: monaco) { received.append($0) }

        coordinator.changeFont(NSFontManager.shared)
        coordinator.changeFont(NSFontManager.shared)

        #expect(received.count == 2, "The second pick must not be dropped")
    }

    @Test("a pick becomes the selected font, so the next pick starts from it")
    func aPickBecomesTheSelectedFont() throws {
        let savedTarget = NSFontManager.shared.target
        defer { NSFontManager.shared.target = savedTarget }
        let monaco = try #require(NSFont(name: "Monaco", size: 12))
        let menlo = try #require(NSFont(name: "Menlo", size: 14))
        let coordinator = FontPickerCoordinator()
        var received: [NSFont] = []
        coordinator.begin(current: monaco) { received.append($0) }

        // A pick that changed the font to Menlo 14.
        coordinator.apply(menlo, using: NSFontManager.shared)
        let first = try #require(received.last)
        let selected = try #require(NSFontManager.shared.selectedFont)
        #expect(selected.fontName == first.fontName)
        #expect(selected.pointSize == first.pointSize)

        // A later pick that changes nothing must convert from Menlo 14, not
        // from the Monaco 12 the panel opened with.
        coordinator.changeFont(NSFontManager.shared)
        #expect(received.count == 2)
        let second = try #require(received.last)
        #expect(second.fontName == menlo.fontName)
        #expect(second.pointSize == 14)
        #expect(NSFontManager.shared.selectedFont?.fontName == second.fontName)
        #expect(NSFontManager.shared.selectedFont?.pointSize == second.pointSize)
    }

    @Test("closing the font panel drops the completion and the target")
    func closingThePanelDropsTheCompletionAndTarget() throws {
        let savedTarget = NSFontManager.shared.target
        defer { NSFontManager.shared.target = savedTarget }
        let monaco = try #require(NSFont(name: "Monaco", size: 12))
        let coordinator = FontPickerCoordinator()
        var received: [NSFont] = []
        coordinator.begin(current: monaco) { received.append($0) }
        #expect(NSFontManager.shared.target === coordinator)

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: NSFontPanel.shared)
        coordinator.changeFont(NSFontManager.shared)

        #expect(received.isEmpty, "No pick may reach the completion after the panel closes")
        #expect(NSFontManager.shared.target !== coordinator)
    }

    @Test("closing the font panel leaves a target that belongs to someone else")
    func closingThePanelLeavesAnotherTarget() throws {
        let savedTarget = NSFontManager.shared.target
        defer { NSFontManager.shared.target = savedTarget }
        let monaco = try #require(NSFont(name: "Monaco", size: 12))
        let coordinator = FontPickerCoordinator()
        coordinator.begin(current: monaco) { _ in }
        let other = NSObject()
        NSFontManager.shared.target = other

        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: NSFontPanel.shared)

        #expect(NSFontManager.shared.target === other)
    }
}
