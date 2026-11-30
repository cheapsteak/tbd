import Testing
@testable import TBDApp
import TestSupport

/// Tier 1: virtual time only. Input events are recorded by hand; no web view,
/// no window.
///
/// The tracker is what lets an HTML page leave the pane: once, and only
/// within one second of a real click or key press. The clock only moves `now`
/// here, with no sleeper armed, so a bare `advance` is the right call.
@Suite("User activation tracker")
struct UserActivationTrackerTests {

    @Test("inactive before any input event")
    func inactiveBeforeInput() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        #expect(!tracker.isActive)
        await clock.advance(by: .seconds(5))
        #expect(!tracker.isActive)
    }

    @Test("active right after an input event, and until one second has passed")
    func activeAfterInput() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordInput()
        #expect(tracker.isActive)
        await clock.advance(by: .milliseconds(999))
        #expect(tracker.isActive)
    }

    @Test("inactive once the clock passes one second")
    func inactiveAfterOneSecond() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordInput()
        await clock.advance(by: .seconds(1))
        #expect(!tracker.isActive)
        await clock.advance(by: .seconds(60))
        #expect(!tracker.isActive)
    }

    @Test("a later input event starts the second again")
    func laterInputRenews() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordInput()
        await clock.advance(by: .milliseconds(800))
        tracker.recordInput()
        await clock.advance(by: .milliseconds(800))
        #expect(tracker.isActive)
        await clock.advance(by: .milliseconds(200))
        #expect(!tracker.isActive)
    }

    @Test("an exit uses the activation up, inside the second")
    func consumeUsesActivationUp() {
        // One click allows one exit: a script on a timer must not turn it
        // into a browser tab every few milliseconds.
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        tracker.recordInput()
        #expect(tracker.isActive)
        tracker.consume()
        #expect(!tracker.isActive)
    }

    @Test("a new input event after an exit activates again")
    func inputAfterConsumeActivates() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordInput()
        tracker.consume()
        await clock.advance(by: .milliseconds(100))
        #expect(!tracker.isActive)
        tracker.recordInput()
        #expect(tracker.isActive)
    }
}
