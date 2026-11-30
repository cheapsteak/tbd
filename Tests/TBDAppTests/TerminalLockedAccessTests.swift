import AppKit
import Foundation
import Testing
@testable import TBDApp
import TestSupport

/// A read under the engine's lock, and the holder that hands the engine to the
/// IO thread.
///
/// Everything here goes through the production `feed` path, with no hand-built
/// terminal state. Runs only where libghostty can start.
///
/// **One test carries `.fastPassBounded`.** It awaits a continuation that a
/// broken holder never resumes, which is a hang rather than a red, so it needs
/// a limit; the limit is a hang guard and takes the shared dial. See
/// `.fastPassBounded` in `Tests/TestSupport/ClockTestSupport.swift`.
@MainActor
@Suite("Locked terminal access",
       .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
struct TerminalLockedAccessTests {

    /// A libghostty engine from the factory. Isolated defaults:
    /// `AppearanceSettings` must never read or write the developer's real
    /// TBDApp.plist.
    private func withEngine(_ body: (GhosttyEngine) throws -> Void) throws {
        let suite = TestDefaultsSuite("TBDAppTests.LockedAccess")
        defer { suite.tearDown() }
        let engine = try EngineTestSupport.makeGhosttyEngine(
            appearance: AppearanceSettings(defaults: suite.defaults),
            frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        try body(engine)
    }

    // MARK: - OSC 8 round-trip

    @Test("An OSC 8 link fed through feed() is read under the lock at its cells, and only there")
    func osc8PayloadRoundTrip() throws {
        try withEngine { engine in
            // Anchor text "LINK" carries the link; " plain" after the closing
            // OSC 8 does not.
            let bytes = "\u{1B}]8;;https://example.com/doc\u{07}LINK\u{1B}]8;;\u{07} plain"
            engine.feed(Array(bytes.utf8)[...])

            // A cell inside the anchor text.
            let inside = engine.withScreen { $0.hyperlink(column: 1, row: 0) }
            #expect(inside == "https://example.com/doc")
            // A cell in the plain trailing text: this is what makes the test
            // discriminate the link's presence rather than pass on any answer.
            let outside = engine.withScreen { $0.hyperlink(column: 8, row: 0) }
            #expect(outside == nil)
        }
    }

    // MARK: - Holder teardown

    @Test("holder: set → withEngine sees the engine; clear → withEngine returns nil")
    func holderTeardown() throws {
        try withEngine { engine in
            let holder = TerminalViewHolder()
            #expect(holder.withEngine { _ in true } == nil)
            holder.set(engine)
            #expect(holder.withEngine { $0 === engine } == true)
            holder.clear()
            #expect(holder.withEngine { _ in true } == nil)
        }
    }

    @Test("holder: concurrent withEngine racing clear neither crashes nor resurrects the engine",
          .fastPassBounded)
    func holderConcurrentClearIsSafe() async throws {
        let suite = TestDefaultsSuite("TBDAppTests.LockedAccess")
        defer { suite.tearDown() }
        let engine = try EngineTestSupport.makeGhosttyEngine(
            appearance: AppearanceSettings(defaults: suite.defaults))
        let holder = TerminalViewHolder()
        holder.set(engine)
        await withCheckedContinuation { continuation in
            let group = DispatchGroup()
            for _ in 0..<4 {
                group.enter()
                DispatchQueue.global().async {
                    for _ in 0..<2_000 {
                        holder.withEngine { _ in () }
                    }
                    group.leave()
                }
            }
            group.enter()
            DispatchQueue.global().async {
                holder.clear()
                group.leave()
            }
            group.notify(queue: .main) { continuation.resume() }
        }
        #expect(holder.withEngine { _ in true } == nil)
    }
}
