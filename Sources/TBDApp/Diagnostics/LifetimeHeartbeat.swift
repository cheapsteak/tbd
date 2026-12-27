import AppKit
import os

/// The periodic log line that dates a silent disappearance of TBD's windows or
/// Dock tile.
///
/// The activation policy is read on a queue of its own because the read is a
/// synchronous request to Launch Services, which can take many seconds to
/// answer on a busy Mac. That is a wait the main thread must never make, and a
/// dedicated dispatch queue rather than a `Task` keeps it from holding one of
/// the few threads Swift's cooperative pool has.
final class LifetimeHeartbeat: Sendable {
    /// What the main thread can read about the app without leaving the process.
    struct WindowState: Equatable, Sendable {
        let windows: Int
        let active: Bool
        let keyWindow: Bool
    }

    struct Line: Equatable, Sendable {
        /// The raw `NSApplication.ActivationPolicy`, or nil when an earlier
        /// tick's query had not been answered yet.
        let policy: Int?
        let state: WindowState
    }

    private let queue = DispatchQueue(label: "com.tbd.app.lifetime-heartbeat", qos: .utility)
    private let queryInFlight = OSAllocatedUnfairLock(initialState: false)
    private let queryPolicy: @Sendable () -> Int
    private let emit: @Sendable (Line) -> Void

    init(
        // Not `NSApp.activationPolicy()`: `NSApp` is main-actor-isolated, while
        // `NSRunningApplication` is documented as thread-safe.
        queryPolicy: @escaping @Sendable () -> Int = {
            NSRunningApplication.current.activationPolicy.rawValue
        },
        emit: @escaping @Sendable (Line) -> Void = LifetimeHeartbeat.log
    ) {
        self.queryPolicy = queryPolicy
        self.emit = emit
    }

    /// Logs one line without waiting for the policy. The line follows once the
    /// policy is known, or is logged at once as pending when an earlier query
    /// is still running, so a slow answer never queues up further queries.
    func tick(_ state: WindowState) {
        let startsQuery = queryInFlight.withLock { inFlight in
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        guard startsQuery else {
            emit(Line(policy: nil, state: state))
            return
        }
        queue.async { [self] in
            let policy = queryPolicy()
            queryInFlight.withLock { $0 = false }
            emit(Line(policy: policy, state: state))
        }
    }

    static let log: @Sendable (Line) -> Void = { line in
        let policy = line.policy.map(String.init) ?? "pending"
        lifecycleLogger.info("heartbeat policy=\(policy, privacy: .public) windows=\(line.state.windows, privacy: .public) active=\(line.state.active, privacy: .public) keyWindow=\(line.state.keyWindow, privacy: .public)")
    }
}
