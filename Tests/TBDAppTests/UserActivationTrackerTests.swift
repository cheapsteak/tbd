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
        tracker.recordKeyDown()
        #expect(tracker.isActive)
        await clock.advance(by: .milliseconds(999))
        #expect(tracker.isActive)
    }

    @Test("inactive once the clock passes one second")
    func inactiveAfterOneSecond() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordKeyDown()
        await clock.advance(by: .seconds(1))
        #expect(!tracker.isActive)
        await clock.advance(by: .seconds(60))
        #expect(!tracker.isActive)
    }

    @Test("a later input event starts the second again")
    func laterInputRenews() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordKeyDown()
        await clock.advance(by: .milliseconds(800))
        tracker.recordKeyDown()
        await clock.advance(by: .milliseconds(800))
        #expect(tracker.isActive)
        await clock.advance(by: .milliseconds(200))
        #expect(!tracker.isActive)
    }

    // MARK: - One exit per click or key press

    @Test("a key down grants one exit, which the exit uses up inside the second")
    func keyDownGrantsOneExit() {
        // A script on a timer must not turn one key press into a browser tab
        // every few milliseconds.
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        tracker.recordKeyDown()
        #expect(tracker.isActive)
        tracker.consume()
        #expect(!tracker.isActive)
    }

    @Test("a new key down after an exit activates again")
    func keyDownAfterConsumeActivates() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordKeyDown()
        tracker.consume()
        await clock.advance(by: .milliseconds(100))
        #expect(!tracker.isActive)
        tracker.recordKeyDown()
        #expect(tracker.isActive)
    }

    @Test("a mouse up does not renew a press whose activation an exit used")
    func mouseUpAfterUsedUpPressStaysInactive() {
        // A page that navigates on `mousedown` uses the click's one exit; the
        // release must not hand a timer a second.
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        tracker.recordMouseDown()
        #expect(tracker.isActive)
        tracker.consume()
        tracker.recordMouseUp()
        #expect(!tracker.isActive)
    }

    @Test("a click with no exit is active after its mouse up, even when held past the second")
    func clickWithoutExitIsActive() async {
        let clock = EventDrivenTestClock()
        let tracker = UserActivationTracker(clock: clock)
        tracker.recordMouseDown()
        tracker.recordMouseUp()
        #expect(tracker.isActive)

        // The click fires on release, so a long press still gets its exit.
        tracker.recordMouseDown()
        await clock.advance(by: .seconds(2))
        #expect(!tracker.isActive)
        tracker.recordMouseUp()
        #expect(tracker.isActive)
    }

    @Test("a fresh mouse down after a used-up click activates again")
    func freshMouseDownActivatesAgain() {
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        tracker.recordMouseDown()
        tracker.consume()
        tracker.recordMouseUp()
        #expect(!tracker.isActive)

        tracker.recordMouseDown()
        #expect(tracker.isActive)
        // This press's activation is unused, so its release keeps it.
        tracker.recordMouseUp()
        #expect(tracker.isActive)
    }

    @Test("a repeated key down grants nothing; a fresh one grants one exit")
    func repeatedKeyDownGrantsNothing() {
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        tracker.recordKeyDown(isRepeat: true)
        #expect(!tracker.isActive)

        tracker.recordKeyDown(isRepeat: false)
        #expect(tracker.isActive)
        tracker.consume()
        tracker.recordKeyDown(isRepeat: true)
        #expect(!tracker.isActive)
    }

    @Test("another button's release does not renew a used-up press")
    func chordGivesOneExit() {
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        tracker.recordMouseDown(button: 0)
        tracker.consume()
        tracker.recordMouseDown(button: 2)
        tracker.consume()
        tracker.recordMouseUp(button: 2)
        tracker.recordMouseUp(button: 0)
        #expect(!tracker.isActive)
    }

    @Test("a left click and a middle click each grant an exit")
    func eachButtonClickWorks() {
        let tracker = UserActivationTracker(clock: EventDrivenTestClock())
        for button in [0, 2] {
            tracker.recordMouseDown(button: button)
            tracker.recordMouseUp(button: button)
            #expect(tracker.isActive)
            tracker.consume()
            #expect(!tracker.isActive)
        }
    }
}
