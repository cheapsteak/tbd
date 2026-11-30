/// Whether the user has just clicked or pressed a key in a web view.
///
/// The HTML preview lets a page leave the pane — open a file in it, open a
/// web link, show a file in Finder — only within `window` of a real input
/// event, and only once per event. The events come from AppKit
/// (`ActivationTrackingWebView` records them), which a script in the page
/// cannot reach; WebKit's own "link activated" signal is no proof, since
/// `link.click()` produces it too.
final class UserActivationTracker {
    /// How long one input event counts as user activation.
    static let window: Duration = .seconds(1)

    /// Time since the tracker was made, read from the injected clock.
    private let elapsed: @Sendable () -> Duration
    /// `elapsed` at the last input event, or nil before the first and after
    /// `consume()`.
    private var lastInput: Duration?

    init(clock: any Clock<Duration> = ContinuousClock()) {
        elapsed = ClockStopwatch.start(on: clock)
    }

    /// Notes a real mouse down, mouse up or key down in the web view.
    func recordInput() {
        lastInput = elapsed()
    }

    /// Uses the activation up: the page has left the pane on it, and the next
    /// exit needs a new input event. Without this, a script on a timer could
    /// turn one click into a browser tab every few milliseconds for a second.
    func consume() {
        lastInput = nil
    }

    /// Whether an input event arrived within the last `window` and has not
    /// been used up.
    var isActive: Bool {
        guard let lastInput else { return false }
        return elapsed() - lastInput < Self.window
    }
}
