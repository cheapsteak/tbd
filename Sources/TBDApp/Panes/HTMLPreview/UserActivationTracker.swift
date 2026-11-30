/// Whether the user has just clicked or pressed a key in a web view.
///
/// The HTML preview lets a page leave the pane — open a file in it, open a
/// web link, show a file in Finder — only within `window` of a real input
/// event, and only once per click or key press. The events come from AppKit
/// (`ActivationTrackingWebView` records them), which a script in the page
/// cannot reach; WebKit's own "link activated" signal is no proof, since
/// `link.click()` produces it too.
final class UserActivationTracker {
    /// How long one input event counts as user activation.
    static let window: Duration = .seconds(1)

    /// Where one button's press stands. A button with no entry in `presses`
    /// is up.
    private enum Press {
        /// The button is down, and its activation has not been used.
        case granted
        /// The button is down, and an exit has used its activation up.
        case usedUp
    }

    /// Time since the tracker was made, read from the injected clock.
    private let elapsed: @Sendable () -> Duration
    /// `elapsed` at the last input event, or nil before the first and after
    /// `consume()`.
    private var lastInput: Duration?
    /// The buttons now down, by `NSEvent.buttonNumber`.
    private var presses: [Int: Press] = [:]

    init(clock: any Clock<Duration> = ContinuousClock()) {
        elapsed = ClockStopwatch.start(on: clock)
    }

    /// Notes a real key down in the web view. A repeat, which a held key
    /// sends over and over, is not a new press and grants nothing.
    func recordKeyDown(isRepeat: Bool = false) {
        guard !isRepeat else { return }
        lastInput = elapsed()
    }

    /// Notes a real mouse down of `button` in the web view.
    func recordMouseDown(button: Int = 0) {
        lastInput = elapsed()
        presses[button] = .granted
    }

    /// Notes a real mouse up of `button` in the web view.
    ///
    /// It renews the activation, so a press held past `window` still lets
    /// the click that fires on release leave the pane. But a press whose
    /// activation an exit already used, as a page that navigates on
    /// `mousedown` does, gets nothing back: a click allows one exit, not one
    /// per edge. Each button keeps its own press, so releasing another
    /// button cannot clear this one's used-up mark.
    func recordMouseUp(button: Int = 0) {
        if presses[button] != .usedUp {
            lastInput = elapsed()
        }
        presses[button] = nil
    }

    /// Uses the activation up: the page has left the pane on it, and the next
    /// exit needs a new input event. Without this, a script on a timer could
    /// turn one click into a browser tab every few milliseconds for a second.
    func consume() {
        lastInput = nil
        for (button, press) in presses where press == .granted {
            presses[button] = .usedUp
        }
    }

    /// Whether an input event arrived within the last `window` and has not
    /// been used up.
    var isActive: Bool {
        guard let lastInput else { return false }
        return elapsed() - lastInput < Self.window
    }
}
