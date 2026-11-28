import Darwin
import Foundation
import TBDShared
import os

/// The same subsystem and category as the handover's own logger in
/// `DaemonHandover.swift`, which is private to that file.
private let handoverLogger = Logger(subsystem: "com.tbd.daemon", category: "handover")

/// The single-instance gate as a compare-and-set: everything from the stale-file cleanup to the
/// claim's write runs under an exclusive flock on `<pid file path>.lock` (`tbdd.pid.lock`).
///
/// **Why a lock.** Without one the gate reads the pid file, decides, and writes it as three
/// separate steps, so two daemons that reach it together both read the same contents. That is
/// harmless for an ordinary start, where the loser's write is overwritten and the socket bind
/// sorts them out, but not during a handover: two successors that both carry
/// `TBD_HANDOVER_FROM_PID` naming the same live predecessor both decide `.takeOver`, both claim
/// the file and both go on to retire the predecessor. A late helper-started daemon and the
/// launcher's direct fallback are exactly such a pair. Under the lock they pass one at a time,
/// and the second reads the first's pid: a live daemon that is not the predecessor it was sent
/// to replace, so it is refused.
///
/// **The lock file** is one fixed file beside the pid file, per `TBD_HOME`. It is never removed,
/// so nothing accumulates and no reconciler is needed for it. It holds no data; only the lock on
/// it matters.
///
/// **A lock that cannot be opened or taken** is logged and the gate runs unlocked, as it did
/// before the lock existed. Refusing to start would leave the user with no daemon at all, which
/// is worse than the rare race the lock closes.
public struct PIDFileGate: Sendable {
    public static let lockFileSuffix = ".lock"

    let pidFile: PIDFile
    let lockPath: String
    private let ownPID: pid_t
    private let isLiveDaemon: @Sendable (pid_t) -> Bool
    private let afterDecision: @Sendable (HandoverDecision) -> Void

    /// - Parameters:
    ///   - lockPath: `nil` means the pid file's path plus ``lockFileSuffix``.
    ///   - ownPID: The pid the claim writes.
    ///   - isLiveDaemon: Whether a pid is a live `TBDDaemon`. Used for both the stale-file
    ///     cleanup and the decision.
    ///   - afterDecision: A test seam. It runs under the lock, after the decision and before any
    ///     write.
    public init(
        pidFile: PIDFile,
        lockPath: String? = nil,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        isLiveDaemon: @escaping @Sendable (pid_t) -> Bool = {
            ProcessLiveness.isLiveNamedProcess(pid: $0, name: ProcessLiveness.daemonExecutableName)
        },
        afterDecision: @escaping @Sendable (HandoverDecision) -> Void = { _ in }
    ) {
        self.pidFile = pidFile
        self.lockPath = lockPath ?? pidFile.path + Self.lockFileSuffix
        self.ownPID = ownPID
        self.isLiveDaemon = isLiveDaemon
        self.afterDecision = afterDecision
    }

    /// Takes the lock, runs `cleanupIfStale`, reads the pid file, decides, and for `.normal` and
    /// `.takeOver` writes `ownPID`. Releases the lock before it returns, so before the caller
    /// retires any predecessor. `.refuse` writes nothing.
    ///
    /// Blocks while another daemon holds the lock, so call it from a thread that may block. The
    /// hold is short: no other daemon keeps the lock past its own claim.
    ///
    /// - Throws: Only when the claim's write fails.
    public func pass(handoverEnv: String?) throws -> HandoverDecision {
        let lockFD = Self.takeLock(at: lockPath)
        defer {
            if let lockFD {
                Self.releaseLock(lockFD)
            }
        }

        // `PIDFile.cleanupIfStale`, with this gate's liveness check, so a test's injected one
        // governs the cleanup as well as the decision.
        if pidFile.isStale(isLiveDaemon: isLiveDaemon) {
            pidFile.remove()
        }

        let decision = HandoverDecision.decide(
            pidFileContents: pidFile.read(),
            handoverEnv: handoverEnv,
            isLiveDaemon: isLiveDaemon)
        afterDecision(decision)

        switch decision {
        case .normal, .takeOver:
            try pidFile.write(pid: ownPID)
        case .refuse:
            break
        }
        return decision
    }

    /// Opens the lock file and takes an exclusive lock on it, blocking until it is free.
    ///
    /// Returns the descriptor that holds the lock, or `nil` when the file cannot be opened or
    /// locked, after logging why.
    private static func takeLock(at path: String) -> Int32? {
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            handoverLogger.error("pid-file gate: cannot open the lock file \(path, privacy: .public): \(reason, privacy: .public); running the gate unlocked")
            return nil
        }
        // Set the mode explicitly: `open`'s mode applies only to a file it creates, and even then
        // the umask can strip the owner's write bit, which would turn every later `O_RDWR` open
        // away. This descriptor locks whatever the mode, so a failure here is only logged.
        if fchmod(fd, 0o600) != 0 {
            let reason = String(cString: strerror(errno))
            handoverLogger.error("pid-file gate: cannot set mode 0600 on the lock file \(path, privacy: .public): \(reason, privacy: .public); keeping the lock")
        }
        while flock(fd, LOCK_EX) != 0 {
            let err = errno
            if err == EINTR { continue }
            let reason = String(cString: strerror(err))
            handoverLogger.error("pid-file gate: cannot lock \(path, privacy: .public): \(reason, privacy: .public); running the gate unlocked")
            close(fd)
            return nil
        }
        return fd
    }

    /// Unlocks and closes. Closing alone would release the lock, but only once every descriptor
    /// sharing the open file description is closed, and a child forked before its exec briefly
    /// holds one; the explicit unlock releases it for all of them.
    private static func releaseLock(_ fd: Int32) {
        _ = flock(fd, LOCK_UN)
        close(fd)
    }
}
