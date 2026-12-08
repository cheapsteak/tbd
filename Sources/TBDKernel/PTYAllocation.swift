import Darwin

/// Retries a pty allocation that answered `ENXIO` because the pty number it
/// picked was still being revoked.
///
/// `openpty` takes the lowest free pty number, and `forkpty` opens its pty
/// through `openpty` before it forks. A number whose last holder has just
/// closed it can be handed out again while the kernel is still revoking it,
/// and the open of its slave then fails with `ENXIO` ("Device not
/// configured"). Nothing is exhausted when that happens. CI recorded it twice
/// with the machine far from its limit: `kern.tty.ptmx_max` 511 and 31
/// `/dev/ttys*` devices in both readings. A later attempt succeeds once the
/// revoke has finished.
///
/// **Only `ENXIO` is retried, and only a few times.** Every other errno is
/// returned from the first attempt. When every attempt answers `ENXIO`, the
/// last one's result is returned, so the caller fails exactly as it would
/// have without the retry.
///
/// **A failed attempt has not forked.** `forkpty` returns -1 only before its
/// `fork` or from a `fork` that made no child, so every retry, pause and
/// report here happens in the parent, before any child exists. A child that
/// `forkpty` did make gets 0 from `allocate` and returns at the loop's
/// `guard`, calling and allocating nothing on the way, which keeps this safe
/// to run between `fork` and `execve`.
///
/// **Each retry waits first.** A failed attempt closes the number it took,
/// and the next attempt takes the lowest free number again, most likely that
/// same one, so a retry made at once can meet the same unfinished revoke.
/// The pause is a real sleep: the revoke is a kernel-side transition that
/// nothing in the process can hurry, and the callers are synchronous. The
/// holder's spawn runs before any thread exists, the app starts a pty from
/// main-actor code with no suspension point, and the daemon opens one inside
/// a continuation's body. So the pause is an injected closure rather than a
/// clock, because a clock's `sleep` is `async`. It runs only after an
/// `ENXIO`, so an allocation that succeeds at once never waits.
public enum PTYAllocation {
    /// Attempts in all, the first included. The race is one revoke wide: the
    /// number is free again by a later attempt, or the machine has a different
    /// problem, which the caller's error then reports.
    public static let attempts = 3

    /// The pause before each retry.
    public static let pauseMicroseconds: useconds_t = 10_000

    /// Calls `allocate` until it succeeds, fails with an errno other than
    /// `ENXIO`, or has answered `ENXIO` `attempts` times, and returns its last
    /// result.
    ///
    /// - Parameters:
    ///   - allocate: One `forkpty` or `openpty` call. Returns the call's
    ///     result, negative on failure, and the `errno` that failure set.
    ///   - attempts: The most calls to make.
    ///   - pause: Runs before each retry.
    ///   - onRetry: Runs before each pause, with the number of the attempt
    ///     that answered `ENXIO`, counting from 1.
    public static func retryingENXIO(
        _ allocate: () -> (result: Int32, errno: Int32),
        attempts: Int = PTYAllocation.attempts,
        pause: () -> Void = { usleep(PTYAllocation.pauseMicroseconds) },
        onRetry: (_ failedAttempt: Int) -> Void = { _ in }
    ) -> (result: Int32, errno: Int32) {
        var attempt = 1
        while true {
            let outcome = allocate()
            guard outcome.result < 0, outcome.errno == ENXIO, attempt < attempts else {
                return outcome
            }
            onRetry(attempt)
            pause()
            attempt += 1
        }
    }
}
