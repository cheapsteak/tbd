import Foundation
import Darwin
import os

private let logger = Logger(subsystem: "com.tbd.app", category: "fileWatcher")

/// Observes a single file on disk and yields a debounced (~150ms) `Void`
/// each time the file changes. Survives atomic saves (rename/delete) by
/// re-opening the watcher on the same path after a small delay.
///
/// ## Why `AsyncStream` rather than a callback
///
/// An earlier `@StateObject` + `@MainActor ObservableObject` + `@Published`
/// design crashed during view teardown (Combine subscription release on a
/// non-main thread). The fix that shipped in PR #108 reduced the watcher to
/// a plain `Sendable` reference type with an `onChange` callback, owned via
/// `@State` on the host view. That works, but the lifetime story is
/// imperative — the host has to wire `onChange` and call `observe` /
/// `stop` itself, and the watcher stays alive across `.task` cancellations.
///
/// This refinement, modeled on Point-Free's `FileStorage` PersistenceKey
/// pattern, ties the file descriptor's lifetime to a single
/// `AsyncStream<Void>`:
///
/// - Each call to `changes(for:)` opens its own FD, builds its own
///   dispatch source, and returns a fresh stream. No shared state, no
///   `observe`/`stop` API.
/// - When the consuming `.task` is cancelled (path change, view teardown)
///   the stream's iterator is dropped, which fires
///   `continuation.onTermination`. That cancels the dispatch source, whose
///   cancel handler closes the FD exactly once.
/// - Atomic saves (vim `:w`, prettier, etc.) on the watched inode trigger a
///   re-open of the same path after ~50ms. The old source is cancelled
///   (closing its FD) before the new one starts, so we never leak.
///
/// ## Lifecycle invariants
///
/// 1. `open(path, O_EVTONLY)` — read-only event subscription, no other modes.
/// 2. `close(fd)` is called exactly once per opened FD, only from the
///    dispatch source's cancel handler.
/// 3. All exit paths funnel through `continuation.onTermination`:
///    - Consumer drops the iterator (`break` out of `for await`).
///    - Consuming `.task` is cancelled (host view torn down, `.task(id:)`
///      identity changes).
///    - The watcher itself calls `continuation.finish()` (re-open failed).
///    Each of those cancels the current dispatch source, which closes the
///    FD via its cancel handler.
/// 4. The dispatch event handler holds a weak reference to the per-stream
///    `StreamState` box. When the stream terminates, the box is released,
///    and any in-flight handler call becomes a no-op.
public final class FileWatcher: Sendable {

    /// Trailing-edge debounce window for `.write` / `.extend` events.
    /// Public (not private) so tests assert against the production value
    /// instead of duplicating the literal.
    public static let debounceInterval: Duration = .milliseconds(150)

    /// Delay before re-opening the watched path after an atomic save
    /// (`.delete` / `.rename` / `.revoke` on the watched inode).
    public static let reopenDelay: Duration = .milliseconds(50)

    private let clock: any Clock<Duration>

    /// - Parameter clock: seam for the two delays above (`Duration` is
    ///   behavior). Defaulted, so the single production call site is
    ///   unchanged and the seam is behavior-preserving by construction.
    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    /// Yields a debounced (~150ms trailing-edge) `Void` each time `path`
    /// changes on disk. The stream's lifetime owns the file descriptor: when
    /// the consuming `.task` is cancelled (or the iterator is dropped), the
    /// continuation's onTermination callback cancels the dispatch source,
    /// which closes the FD via its cancel handler.
    ///
    /// Atomic-save aware: a `.delete` / `.rename` / `.revoke` event on the
    /// watched inode triggers a re-open of the same path after ~50ms. If
    /// the re-open fails (file genuinely gone) the stream is finished.
    public func changes(for path: String) -> AsyncStream<Void> {
        makeStream(for: path).stream
    }

    #if DEBUG
    /// `changes(for:)`, plus a function that delivers an event straight to
    /// that stream's event handler. For tests that assert exact virtual-time
    /// boundaries on an injected clock.
    ///
    /// Why it exists: a kernel event's delivery cannot be awaited. One
    /// `write(2)` usually reaches the handler as two invocations (`.write`,
    /// then `.extend`), and nothing a test does after the write returns can
    /// prove that the last of them has been handled. An invocation handled
    /// after the test has moved virtual time arms its timer from the later
    /// time, so an exact deadline passes with no notification, or one
    /// notification too many lands after it.
    ///
    /// `deliver(mask)` runs the same `handleEvent(mask:)` the dispatch
    /// source's event handler calls, on the stream's own serial queue with
    /// `queue.sync`, and returns when the handler has finished. So when it
    /// returns, a superseded timer has been cancelled and its replacement
    /// task created and installed. The replacement has not necessarily
    /// reached its sleep yet; a test waits for that on its clock.
    ///
    /// The stream is built by the same code as `changes(for:)`: a real
    /// `open`, a real dispatch source and the same teardown. Only the
    /// kernel's delivery of the event is bypassed.
    ///
    /// `deliver` holds the stream's state weakly, and a terminated stream
    /// ignores events, so delivering to an ended stream does nothing.
    /// **Never call it from the stream's own queue**: `queue.sync` there
    /// would deadlock, so `deliver` traps instead.
    ///
    /// DEBUG only, like the lifecycle counters below.
    public func changesAndEventDelivery(
        for path: String
    ) -> (changes: AsyncStream<Void>, deliver: @Sendable (DispatchSource.FileSystemEvent) -> Void) {
        let (stream, state) = makeStream(for: path)
        let deliver: @Sendable (DispatchSource.FileSystemEvent) -> Void = { [weak state] mask in
            state?.deliver(mask: mask)
        }
        return (changes: stream, deliver: deliver)
    }
    #endif

    /// The one construction path behind `changes(for:)` and the DEBUG
    /// `changesAndEventDelivery(for:)`, so the two cannot drift. `state` is
    /// returned for the DEBUG seam only; `changes(for:)` drops it, and the
    /// continuation's `onTermination` closure keeps it alive.
    private func makeStream(for path: String) -> (stream: AsyncStream<Void>, state: StreamState) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let box = StreamState(path: path, continuation: continuation, clock: clock)

        #if DEBUG
        Self.adjustLiveStreamCount(forPath: path, by: 1)
        #endif

        // First open. If it fails, finish the stream right away.
        // (We still register onTermination so the DEBUG counter is
        // balanced and `finish()` is idempotent.)
        continuation.onTermination = { _ in
            box.terminate()
            #if DEBUG
            Self.adjustLiveStreamCount(forPath: path, by: -1)
            #endif
        }

        if !box.startWatching() {
            continuation.finish()
        }
        return (stream: stream, state: box)
    }

    // MARK: DEBUG lifecycle counters
    //
    // Both counters are keyed by the watched path rather than kept as one
    // process-wide number. Every suite in the test process runs alongside every
    // other, and any of them can open and close a watcher (a mounted file
    // viewer owns one), so a process-wide count moves under a test that did
    // nothing. A test that watches a path only it uses reads counts that only
    // its own streams move.
    #if DEBUG
    /// Live streams for `path`: incremented when a stream is created,
    /// decremented when its `onTermination` fires (consumer dropped the
    /// iterator, `.task` was cancelled, or `finish()` was called).
    ///
    /// A path's entry is removed when its count returns to zero, so the table
    /// holds only paths with a live stream, and a path watched again later
    /// counts from zero again.
    nonisolated public static func liveStreamCount(forPath path: String) -> Int {
        _liveStreamCounts.withLock { $0[path] ?? 0 }
    }

    /// FDs actually closed for `path`, incremented inside the dispatch
    /// source's cancel handler next to `close(fd)`. `liveStreamCount(forPath:)`
    /// can only observe that `onTermination` *fired* — it is decremented on a
    /// line independent of `box.terminate()`, so deleting `src?.cancel()` from
    /// `terminate()` would leak every FD with the whole suite still green.
    /// This is what makes lifecycle invariant #2 assertable.
    ///
    /// Cumulative: it never returns to zero, so its entries are kept, one per
    /// distinct path ever watched. That grows with the number of files
    /// watched, not with the number of streams or re-opens.
    nonisolated public static func closedFDCount(forPath path: String) -> Int {
        _closedFDCounts.withLock { $0[path] ?? 0 }
    }

    nonisolated private static let _liveStreamCounts = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
    nonisolated private static let _closedFDCounts = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    nonisolated private static func adjustLiveStreamCount(forPath path: String, by delta: Int) {
        _liveStreamCounts.withLock { counts in
            let updated = counts[path, default: 0] + delta
            // A negative count is kept, not dropped: it would mean one
            // stream's `onTermination` ran twice, and a test should see that.
            counts[path] = updated == 0 ? nil : updated
        }
    }

    /// `fileprivate` because the increment lives in `StreamState`'s cancel
    /// handler.
    nonisolated fileprivate static func recordClosedFD(forPath path: String) {
        _closedFDCounts.withLock { $0[path, default: 0] += 1 }
    }
    #endif
}

// MARK: - StreamState (per-stream lifetime box)

/// Mutable state for a single in-flight `changes(for:)` stream. Guarded by
/// `OSAllocatedUnfairLock` so the dispatch event handler (running on the
/// stream's own serial utility queue) and the `onTermination` callback
/// (running on whatever thread released the iterator) can both touch it
/// safely.
///
/// The box's one lasting strong reference is the continuation's
/// `onTermination` closure, which the stream's storage holds until the
/// stream terminates. The dispatch source's event handler, the debounce
/// and re-open tasks, and in DEBUG the `deliver` closure capture it weakly,
/// holding it only while one call runs. On termination the storage calls
/// `onTermination` once and then releases it: `terminate()` cancels the
/// source, whose cancel handler closes the FD, and the box becomes eligible
/// for deallocation.
private final class StreamState: @unchecked Sendable {
    fileprivate struct Inner {
        var source: DispatchSourceFileSystemObject?
        var debounceTask: Task<Void, Never>?
        var reopenTask: Task<Void, Never>?
        /// Set once `terminate()` has run; further events are ignored.
        var terminated: Bool = false
    }

    private let inner = OSAllocatedUnfairLock<Inner>(initialState: Inner())
    private let path: String
    /// One serial queue per stream, shared by every epoch's dispatch source.
    ///
    /// Deliberately not `DispatchQueue.global(qos: .utility)`. A global queue
    /// is a *constrained* (non-overcommit) root: the kernel workqueue gives it
    /// a thread only while the process is not already running about one
    /// thread per core at that QoS or above. In a process whose higher-QoS
    /// threads keep every core busy, the source's cancel handler — the only
    /// place the FD is closed — then waits for as long as that lasts, and the
    /// FD stays open after its stream ended. A serial queue created with no
    /// target sits on the overcommit root of its QoS, which always gets a
    /// thread. It also runs one stream's event and cancel handlers in order
    /// rather than concurrently.
    private let queue: DispatchQueue
    private let continuation: AsyncStream<Void>.Continuation
    private let clock: any Clock<Duration>

    init(path: String,
         continuation: AsyncStream<Void>.Continuation,
         clock: any Clock<Duration>) {
        self.path = path
        self.continuation = continuation
        self.clock = clock
        self.queue = DispatchQueue(label: "com.tbd.app.fileWatcher", qos: .utility)
    }

    /// Open `self.path` and start a dispatch source for it. Returns `false`
    /// if `open()` failed (caller should `continuation.finish()`).
    func startWatching() -> Bool {
        // A local `let`, so the cancel handler below captures the path (a
        // `String`) and not `self`.
        let path = self.path
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else {
            logger.debug("FileWatcher: open(\(path, privacy: .public)) failed errno=\(errno)")
            return false
        }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: self.queue
        )

        // Capture the source weakly via a local — the source is kept alive
        // by `inner.source` plus its own GCD-side retain. Capture self
        // weakly so the box is not kept alive by the dispatch source past
        // the consumer dropping the stream (after which the source is
        // already cancelled and the handler will not fire again).
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            let mask = src.data
            self.handleEvent(mask: mask)
        }

        src.setCancelHandler {
            // FD closed exactly once, here, regardless of who triggered
            // cancellation (terminate / atomic-save reopen / stream
            // consumer dropping the iterator).
            close(fd)
            #if DEBUG
            FileWatcher.recordClosedFD(forPath: path)
            #endif
        }

        // Install the new source under the lock, returning either the
        // previous epoch's source (so we can cancel it below) or — if
        // terminate() already ran — the freshly-built `src` itself, so
        // the same teardown step closes its FD.
        let previousSource: DispatchSourceFileSystemObject? = inner.withLock { i -> DispatchSourceFileSystemObject? in
            if i.terminated {
                return src
            }
            let prev = i.source
            i.source = src
            return prev
        }

        // Always cancel any previous epoch's source AND resume `src`. The
        // resume is the load-bearing detail: per GCD docs, "if a source
        // was suspended at the time `dispatch_source_cancel()` was called,
        // the cancellation handler will be submitted after the source is
        // resumed." Without resume() on every path, a path where another
        // thread cancels `src` while it's still suspended (race with
        // terminate(), or the `terminated`-at-install case above) would
        // never run the cancel handler — leaking the FD.
        //
        // Resuming an already-cancelled source is harmless: GCD dispatches
        // the cancel handler and delivers no events.
        previousSource?.cancel()
        src.resume()
        return true
    }

    #if DEBUG
    /// Runs `handleEvent(mask:)` on `queue`, where the dispatch source's
    /// event handler runs it, and returns once it has finished. Calling this
    /// from `queue` itself would deadlock, so that traps instead. See
    /// `FileWatcher.changesAndEventDelivery(for:)`.
    func deliver(mask: DispatchSource.FileSystemEvent) {
        dispatchPrecondition(condition: .notOnQueue(queue))
        queue.sync { handleEvent(mask: mask) }
    }
    #endif

    /// Called by the dispatch source's event handler, and in DEBUG by
    /// `deliver(mask:)`. Either caller holds a strong reference to the box
    /// for the duration of the call, so touching `inner` here is safe.
    private func handleEvent(mask: DispatchSource.FileSystemEvent) {
        // Atomic save: vim/VS Code/Prettier write a temp file then rename
        // it over the original. The original inode is now gone even though
        // the path still resolves to a file.
        if mask.contains(.delete) || mask.contains(.rename) || mask.contains(.revoke) {
            scheduleReopen()
            return
        }
        // Write/extend: trailing-edge debounce a notification.
        scheduleDebouncedNotify()
    }

    private func scheduleDebouncedNotify() {
        let clock = self.clock
        // Cancel, then create, in one critical section, so at most one
        // uncancelled debounce timer exists at any moment: a replacement is
        // never live alongside the timer it replaces.
        //
        // The invariant is for a caller that watches real events on an
        // injected clock and moves time once it sees the replacement sleeping.
        // Were the replacement created first, it could be seen sleeping while
        // the timer it replaces was still uncancelled — this queue runs at
        // utility QoS, and its thread can sit descheduled between the two
        // steps for a long time — and moving time would then fire the
        // superseded timer. In this tree `FileWatcherTests.writeUntilArmed`
        // and the stylesheet-watcher tests in `MarkdownStylesheetTests` wait
        // on that signal. A test that delivers its events through
        // `changesAndEventDelivery(for:)` has both steps done before `deliver`
        // returns, so it does not depend on the order.
        //
        // On the wall clock the order changes nothing a consumer can observe.
        // A handler that runs late lets the old deadline pass before its
        // cancel whichever step comes first, and that notification is
        // correct: a late handler is indistinguishable from a late event.
        //
        // Holding the lock across both steps also keeps `terminate()` out of
        // the gap, so a terminated stream creates no task.
        //
        // Both steps are fine under the lock: `cancel()` sets a flag and runs
        // at most the clock's cancellation handler for the pending sleep, and
        // creating a `Task` only enqueues it. Neither blocks nor re-enters
        // `inner`; the new task takes `inner` only later, from its own thread,
        // in `yieldIfActive()`. That call re-checks `terminated` because a
        // timer can pass its guard just before `terminate()` runs.
        inner.withLock { i in
            guard !i.terminated else { return }
            i.debounceTask?.cancel()
            i.debounceTask = Task { [weak self] in
                try? await clock.sleep(for: FileWatcher.debounceInterval)
                // The `Task.isCancelled` re-check is load-bearing, not
                // belt-and-braces: `try?` swallows the `CancellationError` and
                // falls through, and a sleep that already *resumed* can no
                // longer throw at all. So cancelling the superseded task is not
                // by itself enough to stop it — this guard is the only thing
                // that keeps a replaced debounce from firing a stale
                // notification. Removing it re-introduces notify-per-write.
                guard !Task.isCancelled, let self else { return }
                self.yieldIfActive()
            }
        }
    }

    private func scheduleReopen() {
        let clock = self.clock
        // Cancel, then create, in one critical section, for the reason given
        // in `scheduleDebouncedNotify`: at most one uncancelled re-open timer
        // exists at any moment. Holding the lock across both steps also means
        // a terminated stream creates no task. `performReopen()` re-checks
        // `terminated` under the lock because a timer can pass its guard just
        // before `terminate()` runs.
        inner.withLock { i in
            guard !i.terminated else { return }
            i.reopenTask?.cancel()
            i.reopenTask = Task { [weak self] in
                try? await clock.sleep(for: FileWatcher.reopenDelay)
                // Same reasoning as `scheduleDebouncedNotify`: `try?` swallows
                // cancellation and a resumed sleep cannot throw, so this
                // guard — not the `cancel()` itself — is what stops a
                // superseded re-open from opening a second FD for the same
                // stream.
                guard !Task.isCancelled, let self else { return }
                self.performReopen()
            }
        }
    }

    private func performReopen() {
        // Bail out fast if the stream is already gone.
        if inner.withLock({ $0.terminated }) { return }

        if startWatching() {
            // Successful re-open — surface a single event so consumers
            // (e.g. file viewers) re-load the freshly-saved content.
            yieldIfActive()
        } else {
            // File genuinely gone (or unreadable). Finish the stream.
            // `terminate()` will run via `onTermination` and clean up.
            continuation.finish()
        }
    }

    private func yieldIfActive() {
        let active = inner.withLock { !$0.terminated }
        guard active else { return }
        continuation.yield()
    }

    /// Called from `continuation.onTermination`. Cancels the dispatch
    /// source (which closes the FD via its cancel handler) and any
    /// outstanding tasks. Safe to call from any thread; idempotent.
    func terminate() {
        let (src, debounce, reopen): (DispatchSourceFileSystemObject?, Task<Void, Never>?, Task<Void, Never>?) =
            inner.withLock { i in
                if i.terminated {
                    return (nil, nil, nil)
                }
                i.terminated = true
                let trio = (i.source, i.debounceTask, i.reopenTask)
                i.source = nil
                i.debounceTask = nil
                i.reopenTask = nil
                return trio
            }
        debounce?.cancel()
        reopen?.cancel()
        src?.cancel()
    }
}
