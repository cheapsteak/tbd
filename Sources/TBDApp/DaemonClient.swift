import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import TBDShared
import os

private let daemonClientLogger = Logger(subsystem: "com.tbd.app", category: "DaemonClient")
private let perfTranscriptLog = Logger(subsystem: "com.tbd.app", category: "perf-transcript")

/// Errors from the DaemonClient.
enum DaemonClientError: Error, CustomStringConvertible, LocalizedError, Sendable {
    case daemonNotRunning
    case connectionFailed(String)
    case sendFailed(String)
    case receiveFailed(String)
    case invalidResponse
    case rpcError(String, code: String?)
    case attachUnavailable(String)

    var description: String {
        switch self {
        case .daemonNotRunning:
            return "TBD daemon is not running"
        case .connectionFailed(let msg):
            return "Connection failed: \(msg)"
        case .sendFailed(let msg):
            return "Send failed: \(msg)"
        case .receiveFailed(let msg):
            return "Receive failed: \(msg)"
        case .invalidResponse:
            return "Invalid response from daemon"
        case .rpcError(let msg, _):
            return "RPC error: \(msg)"
        case .attachUnavailable(let status):
            return "Attach unavailable (status: \(status))"
        }
    }

    var errorDescription: String? { description }

    /// The daemon-attached `RPCErrorCode` raw value, when present.
    var rpcCode: String? {
        if case .rpcError(_, let code) = self { return code }
        return nil
    }
}

/// Actor that communicates with the TBD daemon over a Unix domain socket.
/// Uses one-shot POSIX socket connections per RPC call (same approach as the CLI).
actor DaemonClient {
    private let socketPath: String
    /// Where the FD sidecar connects. Resolved once, at init, like
    /// `socketPath`.
    private let vendSocketPath: String
    private(set) var connected: Bool = false
    /// Paces `reconnectSidecarIfDown`.
    private var sidecarReconnectBackoff = SidecarReconnectBackoff()
    /// How far the injected clock has moved since init: the timestamps
    /// `sidecarReconnectBackoff` paces on.
    private let elapsed: @Sendable () -> Duration

    /// Sidecar for receiving vended pty fds. Connected eagerly right after
    /// the RPC socket, so the daemon's accept has completed long before the
    /// first attach needs it. Failure is non-fatal: a holder attach reconnects
    /// it before sending its request (`reconnectSidecarIfDown`).
    let fdSidecar = FDSidecarClient()

    /// Upper bound a single one-shot RPC waits for the daemon's response
    /// before failing. Generous so legitimately slow handlers (model-profile
    /// add → Anthropic round-trip; worktree create/revive with blocking
    /// preSession hooks) still complete — it exists only to convert a
    /// half-dead-daemon hang into a bounded failure instead of a permanently
    /// parked background thread. Per-recv granularity is SO_RCVTIMEO (1s).
    /// 300s is deliberately generous: worktree create/revive can run a blocking
    /// preSession hook (e.g. `npm install`) that legitimately exceeds 2 minutes,
    /// so a shorter bound risks failing real work. The frequent poll path
    /// returns in milliseconds and never approaches this ceiling.
    nonisolated static let rpcRecvDeadlineSeconds: TimeInterval = 300

    /// Where `sendRawAsync` runs its blocking round trip. `nil`, the
    /// production value, means the cooperative pool. This exists for tests
    /// only: a test whose fake daemon holds a reply open passes `GateExecutor`,
    /// so the `recv` waiting on that reply blocks a thread the test owns
    /// instead of one of the pool's (three on CI). See `ShutdownLatch` in the
    /// daemon for the same seam.
    private let rpcExecutor: (any TaskExecutor)?

    /// How a daemon found not running is started: directly, or through TBD
    /// Server, as the daemon's `--launch-mode` says. Both of the app's launch
    /// paths reach it through `launchDaemon(at:logPath:)`.
    private let daemonLauncher: DaemonLauncher

    /// The launch `launchDaemon(at:logPath:)` is running, which a second
    /// caller joins rather than starting another. nil when none is.
    private var inFlightLaunch: Task<DaemonLaunchOutcome, Never>?

    /// How many callers joined a launch already in flight rather than
    /// starting one. Tests read it to know a second caller has joined.
    private(set) var joinedLaunchCount = 0

    init(
        socketPath: String? = nil, vendSocketPath: String? = nil,
        rpcExecutor: (any TaskExecutor)? = nil,
        daemonLauncher: DaemonLauncher = DaemonLauncher(),
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        // See HookResolver — resolve here, not at the caller's site.
        self.socketPath = socketPath ?? TBDConstants.socketPath
        self.vendSocketPath = vendSocketPath ?? TBDConstants.vendSocketPath
        self.rpcExecutor = rpcExecutor
        self.daemonLauncher = daemonLauncher
        self.elapsed = ClockStopwatch.start(on: clock)
    }

    // MARK: - Connection

    /// Attempt to connect to the daemon (verifies socket exists and is reachable).
    /// If the daemon is not running, tries to find and launch `tbdd` automatically.
    func connect() async -> Bool {
        // A reconnect to the daemon is a fresh start for the sidecar too: the
        // run of reconnects `reconnectSidecarIfDown` was pacing, if any, was
        // about a connection this one replaces.
        sidecarReconnectBackoff = SidecarReconnectBackoff()
        // First try to connect directly
        if tryConnect() {
            connectSidecar()
            return true
        }

        // Daemon not running — try to auto-start it
        daemonClientLogger.info("Daemon not running, attempting auto-start...")
        if let tbddPath = findTbddBinary() {
            daemonClientLogger.info("Found tbdd at \(tbddPath), launching...")
            await launchDaemon(at: tbddPath)

            // Wait for daemon to start (up to 4 seconds, polling every 0.5s)
            for attempt in 1...8 {
                // swiftlint:disable:next no_raw_task_sleep - legacy sleep, see docs/specs/2026-07-24-test-hardening-design.md
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
                if tryConnect() {
                    daemonClientLogger.info("Connected to daemon after \(attempt) attempts")
                    connectSidecar()
                    return true
                }
            }
            daemonClientLogger.warning("Daemon launched but could not connect")
        } else {
            daemonClientLogger.warning("Could not find tbdd binary")
        }

        connected = false
        return false
    }

    /// Connect the FD-vending sidecar right after the RPC socket comes up.
    /// Eager (not lazy-on-first-attach) so the daemon's accept has completed
    /// long before any `attach.request` needs `send()` to work. Best-effort:
    /// on failure `reconnectSidecarIfDown` tries again. Idempotent — `FDSidecarClient.connect` no-ops when already
    /// connected, so reconnect retries are safe.
    private func connectSidecar() {
        do {
            try fdSidecar.connect(path: vendSocketPath)
        } catch {
            daemonClientLogger.warning(
                "FD sidecar connect failed (holder attach unavailable): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Reconnect the FD sidecar if it is down, paced for `caller` by
    /// `SidecarReconnectBackoff`: the poll tick and a holder attach about to
    /// send its request each on an escalating backoff of their own, so a
    /// burst of panels cannot use up the poll's.
    ///
    /// `connect()` runs only while the app believes itself disconnected, so
    /// it never sees a sidecar that drops on its own while the app stays
    /// connected: the daemon handing it to a second app instance, the frame
    /// scanner desyncing, or a daemon restart quick enough that no RPC failed
    /// in between. Until something reconnects it, every new holder tab fails
    /// to attach.
    ///
    /// - Returns: Whether the sidecar is connected afterwards.
    @discardableResult
    func reconnectSidecarIfDown(_ caller: SidecarReconnectBackoff.Caller) -> Bool {
        let now = elapsed()
        if fdSidecar.isConnected {
            sidecarReconnectBackoff.noteConnected(at: now)
            return true
        }
        guard sidecarReconnectBackoff.allowsReconnect(caller, at: now) else { return false }
        connectSidecar()
        let connected = fdSidecar.isConnected
        sidecarReconnectBackoff.noteReconnect(caller, at: now)
        let reconnects = caller == .poll
            ? sidecarReconnectBackoff.reconnects : sidecarReconnectBackoff.attachReconnects
        let outcome = connected ? "succeeded" : "failed"
        let asker = caller == .poll ? "the poll tick" : "a holder attach"
        daemonClientLogger.info("""
            FD sidecar was down; reconnect \(reconnects, privacy: .public) of this run for \
            \(asker, privacy: .public) \(outcome, privacy: .public)
            """)
        return connected
    }

    /// A holder attach was delivered: the run of attach-time sidecar
    /// reconnects, if any, is over — a reconnect another instance keeps
    /// taking away never gets this far.
    func noteHolderAttachDelivered() {
        sidecarReconnectBackoff.noteAttachDelivered()
    }

    /// Try a single connection attempt (non-async).
    private func tryConnect() -> Bool {
        do {
            try sendRaw(RPCRequest(method: RPCMethod.daemonStatus)).finish()
            connected = true
            return true
        } catch {
            connected = false
            return false
        }
    }

    /// Find the TBDDaemon binary by checking sibling and source-worktree locations.
    private func findTbddBinary() -> String? {
        let sourceWorktreePath = SourceWorktreePathResolver.resolve(
            bundleURL: Bundle.main.bundleURL,
            executablePath: Bundle.main.executablePath
        )
        let candidates = DaemonCandidateFinder.daemonCandidatePaths(
            appExecutablePath: Bundle.main.executablePath,
            sourceWorktreePath: sourceWorktreePath
        )

        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }

        return nil
    }

    /// Build the (unstarted) `Process` that launches the daemon.
    ///
    /// Deliberately sets no `qualityOfService`. On macOS a `Process` QoS is a
    /// clamp every descendant inherits and cannot raise, so `.utility` here would
    /// pin the daemon, every holder, every agent and every build they run to the
    /// efficiency cores. Internal rather than private so a test can pin that.
    nonisolated static func makeDaemonProcess(executablePath: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// Launch the tbdd daemon as its `--launch-mode` says: as a child of the
    /// app, or through TBD Server, falling back to a direct launch when TBD
    /// Server cannot launch it. Logs the outcome and returns it.
    ///
    /// One launch at a time. `connect()`'s auto-start and
    /// `AppState.startDaemonAndConnect()` can both find the daemon missing
    /// together, and a launch suspends for up to 20 s before any daemon exists
    /// (the `--launch-mode` probe, then TBD Server's `--launch`). So a caller
    /// that arrives while a launch is in flight awaits that launch's outcome
    /// instead of starting a second daemon, and the joined launch keeps the
    /// first caller's `path` and `logPath`. The next call after it completes
    /// starts a fresh launch.
    ///
    /// - Parameter logPath: where the daemon's output goes; see
    ///   `DaemonLauncher.launch(daemonPath:logPath:)`. nil keeps no log.
    @discardableResult
    func launchDaemon(at path: String, logPath: String? = nil) async -> DaemonLaunchOutcome {
        if let inFlightLaunch {
            joinedLaunchCount += 1
            daemonClientLogger.info("A daemon launch is already in flight; waiting for its outcome")
            return await inFlightLaunch.value
        }
        let launcher = daemonLauncher
        let launch = Task { await launcher.launch(daemonPath: path, logPath: logPath) }
        inFlightLaunch = launch
        let outcome = await launch.value
        if inFlightLaunch == launch { inFlightLaunch = nil }
        Self.logLaunchOutcome(outcome)
        return outcome
    }

    private static func logLaunchOutcome(_ outcome: DaemonLaunchOutcome) {
        switch outcome {
        case .direct(let pid):
            daemonClientLogger.info("Launched tbdd (pid: \(pid, privacy: .public))")
        case .helper(let pid):
            daemonClientLogger.info("Launched tbdd through TBD Server (pid: \(pid, privacy: .public))")
        case .fallback(let pid, let reason):
            daemonClientLogger.warning("""
                TBD Server could not launch tbdd (\(reason, privacy: .public)); \
                launched it directly (pid: \(pid, privacy: .public))
                """)
        case .failed(let message):
            daemonClientLogger.error("Failed to launch tbdd: \(message, privacy: .public)")
        }
    }

    // MARK: - Low-level socket communication

    /// Create a connected Unix domain socket to the daemon.
    /// Caller is responsible for closing the returned file descriptor.
    ///
    /// Internal rather than private so `AppSocketInheritanceTests` can call it
    /// against a listener of its own and read the flags back off the returned
    /// descriptor. The fd otherwise never escapes this file.
    nonisolated func makeConnectedSocket() throws -> Int32 {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            throw DaemonClientError.daemonNotRunning
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DaemonClientError.connectionFailed("Could not create socket")
        }
        // Close-on-exec, set here rather than after `connect` because `connect`
        // can block and this app forks throughout: the git and PR-status tools
        // it shells out to, and a `PTYProcess` `forkpty` for every
        // remote-attach and sign-in terminal, whose child holds the app's
        // descriptors until it closes them just before its `execve`. A child
        // that execs with this socket holds the daemon's end of it open for as
        // long as it lives, and the daemon's only app-death trigger is EOF on
        // the app's sidecar connection — there is no periodic liveness sweep —
        // so an inherited copy delays seizing a crashed app's sessions until
        // the last one exits. The same defect was fixed on the daemon's end of
        // this connection; this is the app's end of it.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        // A daemon that dies (or is restarted) between this `connect` and the
        // `Darwin.send` every caller does next leaves the write landing on a
        // closed peer, which raises a process-killing SIGPIPE instead of the
        // `EPIPE`/short-send that `sendRaw` and `subscribe` already report as
        // `sendFailed`. Per-socket, not the daemon's process-wide
        // `signal(SIGPIPE, SIG_IGN)`: see `SocketSIGPIPE` for why the app in
        // particular must not set that disposition (`PTYProcess`'s `forkpty`
        // children would inherit it).
        //
        // Set before `connect`, never after: XNU refuses `setsockopt` with
        // EINVAL once the peer has closed, so set afterwards it would be lost
        // in exactly that case — a daemon gone before this line ran.
        //
        // Covered by `AppSocketInheritanceTests.connectedSocketSuppressesSIGPIPE`,
        // which stands up a listener on a socket path of its own and reads the
        // option back off the descriptor this returns. Deleting this line
        // reddens that row.
        //
        // So if you are refactoring this function: the symptom of losing this
        // line is TBDApp vanishing on every `scripts/restart.sh`, which will
        // read as an unrelated crash. Keep it.
        SocketSIGPIPE.suppress(on: fd)

        // Bound every blocking recv() on this socket. Without this, a
        // half-dead daemon (connection stays ESTABLISHED with no FIN — e.g.
        // live tmux-server death) parks the reading thread in recv() forever,
        // saturating the cooperative pool and freezing the app↔daemon loop.
        // SO_RCVTIMEO makes recv() return -1/EAGAIN ~every second so callers
        // can re-check Task cancellation and overall deadlines. Set before
        // `connect` for the same reason as `SO_NOSIGPIPE` above.
        var recvTimeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            throw DaemonClientError.connectionFailed("Socket path too long")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard connectResult == 0 else {
            close(fd)
            throw DaemonClientError.daemonNotRunning
        }

        return fd
    }

    /// An `RPCResponse` paired with the still-open `RPCVolumeProbe`
    /// measurement of the frame that carried it.
    ///
    /// The envelope decode in `sendRaw` is only the first half of a response's
    /// cost: `RPCResponse.result` is a JSON *string*, so `decodeResult` runs a
    /// SECOND full decode over the whole payload, and that second decode is
    /// the expensive one this diagnostic exists to rank. Closing the
    /// measurement in `sendRaw` would report the string unescape and miss the
    /// structured parse entirely. So the measurement rides out to the caller
    /// and `finish()` closes it — after the typed decode where there is one,
    /// immediately where there is not (an error response, or a void call).
    private struct MeasuredResponse: Sendable {
        let response: RPCResponse
        let method: String
        let bytes: Int
        let start: UInt64?

        func finish() {
            RPCVolumeProbe.shared.record(
                start: start, kind: .response, type: method, bytes: bytes)
        }
    }

    /// Send an RPCRequest over a fresh POSIX Unix socket and return the RPCResponse.
    /// Wrapped in autoreleasepool to ensure ObjC-bridged objects (from JSON coding,
    /// FileManager, etc.) are freed immediately — prevents accumulation across
    /// the 2-second polling cycle.
    private nonisolated func sendRaw(_ request: RPCRequest) throws -> MeasuredResponse {
        // The app is the operator's hand: every request it makes is declared
        // `{"kind":"app"}` at this one encode chokepoint rather than at each
        // of the ~200 call sites.
        let request = request.stamping(actor: .app)
        return try autoreleasepool {
            let fd = try makeConnectedSocket()
            defer { close(fd) }

            // Encode request as JSON + newline
            let encoder = JSONEncoder()
            let requestData = try encoder.encode(request)
            var message = requestData
            message.append(contentsOf: [0x0A]) // newline delimiter

            // Send
            let sent = message.withUnsafeBytes { buffer in
                Darwin.send(fd, buffer.baseAddress!, buffer.count, 0)
            }
            guard sent == message.count else {
                throw DaemonClientError.sendFailed("Sent \(sent) of \(message.count) bytes")
            }

            // Read response until newline or connection closes.
            // NewlineFrameScanner scans only the just-received bytes for 0x0A
            // via memchr, avoiding the O(n²/chunk) re-scan that the previous
            // Data.contains call performed on the entire accumulated buffer.
            var scanner = NewlineFrameScanner()
            let bufferSize = 65536
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }

            let deadline = Date().addingTimeInterval(Self.rpcRecvDeadlineSeconds)
            while true {
                let bytesRead = recv(fd, buffer, bufferSize, 0)
                if bytesRead < 0 {
                    let savedErrno = errno
                    // EINTR: signal interruption (GCD timers, Combine) while a
                    // long daemon handler runs. EAGAIN/EWOULDBLOCK: SO_RCVTIMEO
                    // idle tick. Both mean "no data yet, not an error" — keep
                    // waiting until the overall deadline so a wedged daemon
                    // can't park this background thread indefinitely.
                    if savedErrno == EINTR || savedErrno == EAGAIN || savedErrno == EWOULDBLOCK {
                        if Date() >= deadline {
                            throw DaemonClientError.receiveFailed(
                                "recv timed out after \(Int(Self.rpcRecvDeadlineSeconds))s (daemon unresponsive)"
                            )
                        }
                        continue
                    }
                    throw DaemonClientError.receiveFailed(
                        "recv failed with errno \(savedErrno) (\(String(cString: strerror(savedErrno))))"
                    )
                }
                if bytesRead == 0 {
                    break
                }
                scanner.append(buffer, count: bytesRead)
                if scanner.hasNewline {
                    break
                }
            }

            // frameData is everything before the first newline; falls back to
            // the full buffer when no newline was received (connection closed).
            let responseData = scanner.frameData

            guard !responseData.isEmpty else {
                throw DaemonClientError.invalidResponse
            }

            // Probe is default-off; when off `startMeasurement()` reads no
            // clock and `record` returns on the nil start. The measurement is
            // NOT closed here — see `MeasuredResponse`.
            let started = RPCVolumeProbe.shared.startMeasurement()
            let decoder = JSONDecoder()
            let response = try decoder.decode(RPCResponse.self, from: responseData)
            return MeasuredResponse(
                response: response,
                method: request.method,
                bytes: responseData.count,
                start: started
            )
        }
    }

    /// Send an RPC request with typed params and decode a typed result.
    private func call<P: Encodable, R: Decodable>(
        method: String, params: P, resultType: R.Type
    ) throws -> R {
        let request = try RPCRequest(method: method, params: params)
        let measured = try sendRaw(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        return try response.decodeResult(resultType)
    }

    /// Send an RPC request with typed params that returns no meaningful result.
    private func callVoid<P: Encodable>(method: String, params: P) throws {
        let request = try RPCRequest(method: method, params: params)
        let measured = try sendRaw(request)
        measured.finish()   // no typed result to wait for
        guard measured.response.success else {
            throw DaemonClientError.rpcError(
                measured.response.error ?? "Unknown error", code: measured.response.errorCode)
        }
    }

    /// Send an RPC request with no params and decode a typed result.
    private func callNoParams<R: Decodable>(method: String, resultType: R.Type) throws -> R {
        let request = RPCRequest(method: method)
        let measured = try sendRaw(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        return try response.decodeResult(resultType)
    }

    // MARK: - Async RPC helpers (run blocking recv off this actor)

    /// Wraps the blocking `sendRaw` in a detached task, so a slow reply does
    /// not hold this actor. A detached task still runs on the cooperative
    /// pool unless `rpcExecutor` says otherwise, and `sendRaw` keeps its
    /// thread in `recv` until the reply arrives.
    private func sendRawAsync(_ request: RPCRequest) async throws -> MeasuredResponse {
        // Swift 6.2's executor-preference initializer crashes with nil on the
        // macOS 15 concurrency runtime (see `ShutdownLatch`), so the
        // production default keeps the plain detached task.
        if let rpcExecutor {
            return try await Task.detached(executorPreference: rpcExecutor, priority: .userInitiated) { [self] in
                try self.sendRaw(request)
            }.value
        }
        return try await Task.detached(priority: .userInitiated) { [self] in
            try self.sendRaw(request)
        }.value
    }

    private func callVoidAsync<P: Encodable>(method: String, params: P) async throws {
        let request = try RPCRequest(method: method, params: params)
        let measured = try await sendRawAsync(request)
        measured.finish()   // no typed result to wait for
        guard measured.response.success else {
            throw DaemonClientError.rpcError(
                measured.response.error ?? "Unknown error", code: measured.response.errorCode)
        }
    }

    private func callAsync<P: Encodable, R: Decodable>(
        method: String, params: P, resultType: R.Type
    ) async throws -> R {
        let request = try RPCRequest(method: method, params: params)
        let measured = try await sendRawAsync(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        return try response.decodeResult(resultType)
    }

    private func callNoParamsAsync<R: Decodable>(method: String, resultType: R.Type) async throws -> R {
        let request = RPCRequest(method: method)
        let measured = try await sendRawAsync(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        return try response.decodeResult(resultType)
    }

    // MARK: - Typed RPC Methods

    /// Add a repository by path.
    func addRepo(path: String) async throws -> Repo {
        connected = true
        return try await callAsync(
            method: RPCMethod.repoAdd,
            params: RepoAddParams(path: path),
            resultType: Repo.self
        )
    }

    /// Remove a repository.
    func removeRepo(repoID: UUID, force: Bool = false) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoRemove,
            params: RepoRemoveParams(repoID: repoID, force: force)
        )
    }

    /// Relocate a repository to a new on-disk path.
    func relocateRepo(repoID: UUID, newPath: String) async throws -> RepoRelocateResult {
        return try await callAsync(
            method: RPCMethod.repoRelocate,
            params: RepoRelocateParams(repoID: repoID, newPath: newPath),
            resultType: RepoRelocateResult.self
        )
    }

    /// Rename a repo's display name.
    func renameRepo(id: UUID, displayName: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoRename,
            params: RepoRenameParams(repoID: id, displayName: displayName)
        )
    }

    /// Toggle whether a repo is hidden from the sidebar by default.
    func setRepoHidden(id: UUID, hidden: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoSetHidden,
            params: RepoSetHiddenParams(repoID: id, hidden: hidden)
        )
    }

    /// Toggle whether a repo section is expanded in the sidebar.
    func setRepoExpanded(id: UUID, expanded: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoSetExpanded,
            params: RepoSetExpandedParams(repoID: id, expanded: expanded)
        )
    }

    /// Set whether a repo's lists hide registry-provider sessions
    /// (`repo.setRegistryRemoteHidden`), the setting the Mac sidebar and the
    /// phone share.
    func setRepoRegistryRemoteHidden(id: UUID, hidden: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoSetRegistryRemoteHidden,
            params: RepoSetRegistryRemoteHiddenParams(repoID: id, hidden: hidden)
        )
    }

    /// Update per-repo instruction fields.
    func repoUpdateInstructions(repoID: UUID, renamePrompt: String?, customInstructions: String?) async throws -> Repo {
        return try await callAsync(
            method: RPCMethod.repoUpdateInstructions,
            params: RepoUpdateInstructionsParams(repoID: repoID, renamePrompt: renamePrompt, customInstructions: customInstructions),
            resultType: Repo.self
        )
    }

    /// List all repositories.
    func listRepos() async throws -> [Repo] {
        return try await callNoParamsAsync(method: RPCMethod.repoList, resultType: [Repo].self)
    }

    /// Create a new worktree in a repo.
    /// When `useExistingBranch` is true, `branch` MUST be set to an existing
    /// ref name (local like `foo` or remote like `origin/foo`) — the daemon
    /// checks it out instead of creating a new `tbd/*` branch.
    func createWorktree(repoID: UUID, folder: String? = nil, branch: String? = nil, displayName: String? = nil, cols: Int? = nil, rows: Int? = nil, parentWorktreeID: UUID? = nil, useExistingBranch: Bool = false, profileID: UUID? = nil, model: String? = nil, primaryAgentPreference: PrimaryAgentPreference? = nil, prNumber: Int? = nil, checkoutPRHead: Bool? = nil) async throws -> Worktree {
        return try await callAsync(
            method: RPCMethod.worktreeCreate,
            params: WorktreeCreateParams(repoID: repoID, folder: folder, branch: branch, displayName: displayName, cols: cols, rows: rows, parentWorktreeID: parentWorktreeID, useExistingBranch: useExistingBranch, profileID: profileID, model: model, primaryAgentPreference: primaryAgentPreference, prNumber: prNumber, checkoutPRHead: checkoutPRHead),
            resultType: Worktree.self
        )
    }

    func fetchCodexUsage() async throws -> CodexUsageResult {
        try await callNoParamsAsync(
            method: RPCMethod.codexUsageFetch,
            resultType: CodexUsageResult.self
        )
    }

    /// Create a repo-less scratch worktree.
    func createScratch(name: String? = nil) async throws -> Worktree {
        return try await callAsync(
            method: RPCMethod.scratchCreate,
            params: ScratchCreateParams(name: name),
            resultType: Worktree.self
        )
    }

    /// Delete a scratch worktree: closes its terminals and moves its folder to Trash.
    func deleteScratch(worktreeID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.scratchDelete,
            params: ScratchDeleteParams(worktreeID: worktreeID)
        )
    }

    /// Archive a scratch worktree: closes its terminals, leaves the folder on disk.
    func archiveScratch(worktreeID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.scratchArchive,
            params: ScratchArchiveParams(worktreeID: worktreeID)
        )
    }

    /// Revive an archived scratch worktree. Errors if its folder no longer exists on disk.
    func reviveScratch(worktreeID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.scratchRevive,
            params: ScratchReviveParams(worktreeID: worktreeID)
        )
    }

    /// List local + `origin/*` branches for a repo. Used by the existing-
    /// branch picker on the sidebar `+` button.
    func listBranches(repoID: UUID) async throws -> [BranchInfo] {
        let result = try await callAsync(
            method: RPCMethod.repoListBranches,
            params: RepoListBranchesParams(repoID: repoID),
            resultType: RepoListBranchesResult.self
        )
        return result.branches
    }

    /// List open PRs for a repo (branch picker, two-phase load). Degrades to
    /// `[]` daemon-side on any `gh`/GraphQL failure — never an RPC error.
    func listOpenPRs(repoID: UUID) async throws -> [OpenPRInfo] {
        let result = try await callAsync(
            method: RPCMethod.repoListOpenPRs,
            params: RepoListOpenPRsParams(repoID: repoID),
            resultType: RepoListOpenPRsResult.self
        )
        return result.prs
    }

    /// List worktrees, optionally filtered by repo and/or status, with optional pagination.
    /// Pass `excludeArchived: true` to skip archived rows (used by the 2 s poll so
    /// the 87 % of payload that is immediately dropped client-side never crosses the wire).
    /// Pass `scratchOnly: true` to restrict the result to repo-less (scratch)
    /// worktrees — otherwise `repoID: nil` means "no repo filter" (i.e. every
    /// repo plus scratch), not "scratch only".
    func listWorktrees(
        repoID: UUID? = nil,
        status: WorktreeStatus? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        excludeArchived: Bool = false,
        scratchOnly: Bool = false,
        includeSessionCounts: Bool? = nil,
        nameQuery: String? = nil
    ) async throws -> [Worktree] {
        return try await callAsync(
            method: RPCMethod.worktreeList,
            params: WorktreeListParams(
                repoID: repoID,
                status: status,
                limit: limit,
                offset: offset,
                excludeArchived: excludeArchived,
                scratchOnly: scratchOnly,
                includeSessionCounts: includeSessionCounts,
                nameQuery: nameQuery
            ),
            resultType: [Worktree].self
        )
    }

    /// Archive a worktree. `force`, `discardUncommittedChanges` and
    /// `moveNestedUp` carry `WorktreeArchiveParams`' meanings; the app sends
    /// the second once the user confirms deleting a local worktree's
    /// uncommitted changes, and the third when the user chose to move the
    /// row's nested worktrees into its place. A `false` `moveNestedUp` is sent
    /// as an absent field, as a client that predates it would send it.
    func archiveWorktree(
        id: UUID, force: Bool = false, discardUncommittedChanges: Bool = false,
        moveNestedUp: Bool = false
    ) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(
                worktreeID: id, force: force,
                discardUncommittedChanges: discardUncommittedChanges,
                moveNestedUp: moveNestedUp ? true : nil)
        )
    }

    /// Re-run the worktree's `preSession` hook in a fresh, non-focused tab.
    /// Returns as soon as the tab exists; the hook itself runs on in the daemon.
    func rerunPreSessionHook(worktreeID: UUID, cols: Int? = nil, rows: Int? = nil) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeRerunPreSession,
            params: WorktreeRerunPreSessionParams(worktreeID: worktreeID, cols: cols, rows: rows)
        )
    }

    /// Revive an archived worktree. Returns the revived worktree as the daemon
    /// sees it when the RPC completes — still `.creating` while a blocking
    /// `preSession` hook runs, `.active` otherwise.
    func reviveWorktree(id: UUID, cols: Int? = nil, rows: Int? = nil, preferredSessionID: String? = nil, preferredSession: AgentSessionIdentity? = nil) async throws -> Worktree {
        try await callAsync(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: id, cols: cols, rows: rows, preferredSessionID: preferredSession?.agentKind == .claude ? preferredSession?.sessionID : preferredSessionID, preferredSession: preferredSession),
            resultType: Worktree.self
        )
    }

    /// Revive an archived conversation in a newly created worktree branch.
    func reviveConversationOnFreshBranch(
        worktreeID: UUID,
        sessionID: String,
        cols: Int? = nil,
        rows: Int? = nil
    ) async throws -> WorktreeReviveConversationFreshResult {
        try await callAsync(
            method: RPCMethod.worktreeReviveConversationFresh,
            params: WorktreeReviveConversationFreshParams(
                archivedWorktreeID: worktreeID,
                sessionID: sessionID,
                cols: cols,
                rows: rows
            ),
            resultType: WorktreeReviveConversationFreshResult.self
        )
    }

    func reviveConversationOnFreshBranch(
        worktreeID: UUID, identity: AgentSessionIdentity, cols: Int? = nil, rows: Int? = nil
    ) async throws -> WorktreeReviveConversationFreshResult {
        try await callAsync(
            method: RPCMethod.worktreeReviveConversationFresh,
            params: WorktreeReviveConversationFreshParams(
                archivedWorktreeID: worktreeID, sessionID: identity.sessionID,
                identity: identity, cols: cols, rows: rows),
            resultType: WorktreeReviveConversationFreshResult.self)
    }

    /// Rename a worktree's display name.
    func renameWorktree(id: UUID, displayName: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeRename,
            params: WorktreeRenameParams(worktreeID: id, displayName: displayName)
        )
    }

    /// Move a worktree to a new parent (or top-level) and sortOrder.
    func moveWorktree(worktreeID: UUID, newParentID: UUID?, newSortOrder: Int) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeMove,
            params: WorktreeMoveParams(
                worktreeID: worktreeID,
                newParentID: newParentID,
                newSortOrder: newSortOrder
            )
        )
    }

    /// Move several worktrees to one destination group, all or nothing
    /// (`worktree.moveMany`). Returns once the daemon has committed; the
    /// resulting group order arrives as a `worktreeSiblingsReordered` delta
    /// carrying `params.moveID`, which may land before or after this returns.
    func moveWorktrees(_ params: WorktreeMoveManyParams) async throws {
        try await callVoidAsync(method: RPCMethod.worktreeMoveMany, params: params)
    }

    /// Set or clear the pin on a terminal.
    func setTerminalPin(id: UUID, pinned: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalSetPin,
            params: TerminalSetPinParams(terminalID: id, pinned: pinned)
        )
    }

    /// Create a terminal in a worktree.
    func createTerminal(worktreeID: UUID, cmd: String? = nil, type: TerminalCreateType? = nil, resumeSessionID: String? = nil, overrideProfileID: UUID? = nil, loginSession: Bool? = nil, cols: Int? = nil, rows: Int? = nil, colorFgBg: String? = nil) async throws -> Terminal {
        return try await callAsync(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: worktreeID, cmd: cmd, type: type, resumeSessionID: resumeSessionID, overrideProfileID: overrideProfileID, loginSession: loginSession, cols: cols, rows: rows, colorFgBg: colorFgBg),
            resultType: Terminal.self
        )
    }

    /// Import one Claude terminal's native transcript into Codex and open the
    /// returned thread as an ordinary Codex terminal.
    func continueInCodex(terminalID: UUID) async throws
        -> TerminalContinueInCodexResult {
        try await callAsync(
            method: RPCMethod.terminalContinueInCodex,
            params: TerminalContinueInCodexParams(terminalID: terminalID),
            resultType: TerminalContinueInCodexResult.self)
    }

    /// List terminals, optionally filtered by worktree.
    func listTerminals(worktreeID: UUID? = nil) async throws -> [Terminal] {
        return try await callAsync(
            method: RPCMethod.terminalList,
            params: TerminalListParams(worktreeID: worktreeID),
            resultType: [Terminal].self
        )
    }

    /// Ask the daemon to recreate a terminal's window (preserves terminal ID).
    /// For a row on tmux this probes the row's tmux server: the daemon parks
    /// the row once that server has stopped, and refuses while it runs.
    func recreateTerminalWindow(terminalID: UUID, cols: Int? = nil, rows: Int? = nil) async throws -> Terminal {
        return try await callAsync(
            method: RPCMethod.terminalRecreateWindow,
            params: TerminalRecreateWindowParams(terminalID: terminalID, cols: cols, rows: rows),
            resultType: Terminal.self
        )
    }

    /// Tell the daemon the app's main terminal area has been resized, so
    /// sessions no panel is attached to keep sane cell dims; an attached
    /// panel sets its own session's size.
    func setMainAreaSize(cols: Int, rows: Int) async throws {
        try await callVoidAsync(
            method: RPCMethod.setMainAreaSize,
            params: SetMainAreaSizeParams(cols: cols, rows: rows)
        )
    }

    /// Delete a terminal (kills tmux window and removes DB record).
    func deleteTerminal(terminalID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalDelete,
            params: TerminalDeleteParams(terminalID: terminalID)
        )
    }

    /// Send text to a terminal.
    func sendToTerminal(terminalID: UUID, text: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalSend,
            params: TerminalSendParams(terminalID: terminalID, text: text)
        )
    }

    /// Send a composed message: an ordered parts list, the dispatch envelope
    /// suppressed, and the awaiting-input gate opted in. Distinct from
    /// `sendToTerminal` so the composer's contract is one call site rather than
    /// five defaulted arguments spread across every caller of a shared verb.
    ///
    /// Note what asking for suppression does and does not do. The daemon honors
    /// it only on a connection it has authenticated as this app's — the peer pid
    /// the kernel reports for the socket, matched against the pid the FD-vending
    /// sidecar recorded and then re-verified. Nothing about this call asserts
    /// anything; it asks, on a socket that already belongs to us.
    func sendComposerMessage(_ params: TerminalSendParams) async throws {
        try await callVoidAsync(method: RPCMethod.terminalSend, params: params)
    }

    /// Send a notification.
    func notify(worktreeID: UUID?, type: NotificationType, message: String? = nil,
                terminalID: UUID? = nil) async throws {
        try await callVoidAsync(
            method: RPCMethod.notify,
            params: NotifyParams(worktreeID: worktreeID, type: type, message: message,
                                 terminalID: terminalID)
        )
    }

    /// Get daemon status.
    func daemonStatus() async throws -> DaemonStatusResult {
        return try await callNoParamsAsync(method: RPCMethod.daemonStatus, resultType: DaemonStatusResult.self)
    }

    /// Resolve a filesystem path to a repo/worktree.
    func resolvePath(_ path: String) async throws -> ResolvedPathResult {
        return try await callAsync(
            method: RPCMethod.resolvePath,
            params: ResolvePathParams(path: path),
            resultType: ResolvedPathResult.self
        )
    }

    /// Unread summaries grouped by worktree (highest-severity type + most-recent
    /// unread timestamp). Falls back to a synthesized summary with
    /// `Date.distantPast` if the daemon is an older build that only returns
    /// the legacy `notifications` field.
    func listNotifications() async throws -> [UUID: UnreadSummary] {
        let result = try await callNoParamsAsync(
            method: RPCMethod.notificationsList,
            resultType: NotificationsListResult.self
        )
        if let summaries = result.summaries {
            return summaries
        }
        return result.notifications.mapValues {
            UnreadSummary(type: $0, mostRecentAt: .distantPast)
        }
    }

    /// Mark notifications as read for a worktree.
    func markNotificationsRead(worktreeID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.notificationsMarkRead,
            params: NotificationsMarkReadParams(worktreeID: worktreeID)
        )
    }

    /// Fetch the daemon's PR snapshot: the cached values, and the outcome of
    /// the last attempt to learn each. Both halves are returned because they
    /// disagree — a value the last attempt failed to reconfirm is still the
    /// newest anyone has, and a worktree with no value may have no PR or may be
    /// one nobody could ask about.
    func listPRStatuses() async throws -> (statuses: [UUID: PRStatus], observations: [UUID: PRObservation]) {
        let result = try await callNoParamsAsync(method: RPCMethod.prList, resultType: PRListResult.self)
        return (result.statuses, result.observations)
    }

    /// Fetch EVERY worktree's live PR bindings (tombstoned ones are excluded by
    /// the daemon), each with a count of how many of its bindings ARE
    /// tombstoned, in a single round trip — the app's poll.
    ///
    /// Deliberately not a per-worktree call fanned out. The app has no way to
    /// name the worktrees worth asking about: a hook-bound PR on a branch the
    /// worktree never checked out appears in no branch-derived status cache, so
    /// a targeted fetch reaches only worktrees already known to have PRs and the
    /// hook-bound case stays invisible. One call also has one outcome, which is
    /// what lets a failure keep the previous map wholesale.
    ///
    /// The whole result is returned rather than just the bindings, because an
    /// empty list means two different things and only the tombstone count
    /// separates them — see `PRBindingsResult.detachedCount`. The per-worktree
    /// `pr.bindings` remains for `tbd pr list`.
    func listAllPRBindings() async throws -> PRBindingsAllResult {
        try await callNoParamsAsync(
            method: RPCMethod.prBindingsAll,
            resultType: PRBindingsAllResult.self
        )
    }

    // MARK: - Dev servers

    func listDevServers(worktreeID: UUID, runStatusCommands: Bool) async throws -> DevServerListResult {
        try await callAsync(
            method: RPCMethod.serverList,
            params: DevServerListParams(worktreeID: worktreeID, runStatusCommands: runStatusCommands),
            resultType: DevServerListResult.self)
    }

    func startDevServers(worktreeID: UUID, names: [String]) async throws -> DevServerActionResult {
        try await callAsync(
            method: RPCMethod.serverStart,
            params: DevServerActionParams(worktreeID: worktreeID, names: names),
            resultType: DevServerActionResult.self)
    }

    func stopDevServers(worktreeID: UUID, names: [String]) async throws -> DevServerActionResult {
        try await callAsync(
            method: RPCMethod.serverStop,
            params: DevServerActionParams(worktreeID: worktreeID, names: names),
            resultType: DevServerActionResult.self)
    }

    func devServerSummary() async throws -> DevServerSummaryResult {
        try await callNoParamsAsync(method: RPCMethod.serverSummary, resultType: DevServerSummaryResult.self)
    }

    /// Untrack one PR from one worktree — the same tombstoning `tbd pr detach`
    /// performs, so the app inherits its durability rather than inventing one:
    /// a delete would be undone by the next poll or hook fire.
    ///
    /// The PR is named by **URL, with its number as the fallback**. A status-bar
    /// chip can be synthetic — lifted from a cached `Worktree.prStatus` with no
    /// row behind it — so there is no binding id to name, and the daemon
    /// tombstones by identity whether or not a row matched.
    ///
    /// Both are sent because a legacy cached status can carry a url that does
    /// not parse (or none at all), and a control that quietly declines is the
    /// thing this gesture exists to replace. `resolvePRRef` prefers a non-empty
    /// url and resolves a bare number against the worktree's own repo, so the
    /// pair costs nothing when the url is good and saves the click when it is
    /// not.
    ///
    /// `source` is `manual` because the gesture records nothing but a user's
    /// decision, and that is what makes `pr.attach` able to reverse it.
    ///
    /// `detached: false` in the result is NOT a failure: it means the PR was
    /// already tombstoned. Only a thrown error is.
    func detachPR(worktreeID: UUID, url: String?, number: Int) async throws -> PRDetachResult {
        try await callAsync(
            method: RPCMethod.prDetach,
            params: PRBindingRefParams(
                worktreeID: worktreeID,
                url: url,
                number: number,
                source: PRBindingSource.manual.rawValue
            ),
            resultType: PRDetachResult.self
        )
    }

    /// Push the user's Claude spawn-env setting overrides to the daemon.
    func setClaudeSpawnPreferences(_ preferences: ClaudeSpawnPreferences) async throws {
        try await callVoidAsync(
            method: RPCMethod.claudeSetSpawnPreferences,
            params: preferences
        )
    }

    /// Push the global free-form env overrides to the daemon.
    func setGlobalEnvOverrides(_ overrides: [String: String]) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetEnvOverrides,
            params: SetGlobalEnvOverridesParams(overrides: overrides)
        )
    }

    /// Push the machine-wide remote create-param defaults to the daemon.
    func setGlobalRemoteCreateDefaults(_ defaults: [String: String]) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetRemoteCreateDefaults,
            params: SetGlobalRemoteCreateDefaultsParams(defaults: defaults)
        )
    }

    /// Set or clear a repo's remote create-param defaults.
    func setRepoRemoteCreateDefaults(repoID: UUID, defaults: [String: String]) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoSetRemoteCreateDefaults,
            params: SetRepoRemoteCreateDefaultsParams(repoID: repoID, defaults: defaults)
        )
    }

    /// Set the per-worktree auto-archive-on-PR-merge override.
    func setWorktreeAutoArchive(id: UUID, enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeSetAutoArchive,
            params: WorktreeSetAutoArchiveParams(worktreeID: id, enabled: enabled)
        )
    }

    /// Set the global default for auto-archive-on-PR-merge.
    func setAutoArchiveOnMergeDefault(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoArchiveOnMergeDefault,
            params: ConfigSetAutoArchiveDefaultParams(enabled: enabled)
        )
    }

    /// Set the per-worktree auto-hibernate-on-PR-merge override.
    func setWorktreeAutoHibernate(id: UUID, enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeSetAutoHibernate,
            params: WorktreeSetAutoHibernateParams(worktreeID: id, enabled: enabled)
        )
    }

    /// Pin or unpin a worktree for the sidebar dock.
    func setWorktreePin(id: UUID, pinned: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeSetPin,
            params: WorktreeSetPinParams(worktreeID: id, pinned: pinned)
        )
    }

    /// Persist a new order for the sidebar dock's pinned worktrees.
    func reorderPinnedWorktrees(worktreeIDs: [UUID]) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeReorderPins,
            params: WorktreeReorderPinsParams(worktreeIDs: worktreeIDs)
        )
    }

    /// Set the global default for auto-hibernate-on-PR-merge.
    func setAutoHibernateOnMergeDefault(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoHibernateOnMergeDefault,
            params: ConfigSetAutoHibernateDefaultParams(enabled: enabled)
        )
    }

    /// Set the global session-limit auto-resume gate.
    func setAutoResumeOnLimitReset(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoResumeOnLimitReset,
            params: ConfigSetAutoResumeOnLimitResetParams(enabled: enabled)
        )
    }

    /// Set the global transient-API-error auto-continue gate.
    func setAutoResumeOnApiError(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoResumeOnApiError,
            params: ConfigSetAutoResumeOnApiErrorParams(enabled: enabled)
        )
    }

    /// Set the global scratch-space system-prompt override. Nil or blank resets to the built-in default.
    func setScratchInstructions(_ instructions: String?) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetScratchInstructions,
            params: ConfigSetScratchInstructionsParams(instructions: instructions)
        )
    }

    /// Set the global scratch-space rename-nudge override. Nil or blank resets to the built-in default.
    func setScratchRenamePrompt(_ value: String?) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetScratchRenamePrompt,
            params: ConfigSetScratchRenamePromptParams(renamePrompt: value)
        )
    }

    /// Fetch the global daemon config (used to read the current effective scratch-instructions override).
    func getConfig() async throws -> Config {
        try await callNoParamsAsync(method: RPCMethod.configGet, resultType: Config.self)
    }

    /// List reaped `ReapRecord`s from the orphan GC, optionally scoped to one
    /// repo's path (`nil` == every repo, including scratch reap records).
    func listReapRecords(repoPath: String?) async throws -> [ReapRecord] {
        try await callAsync(
            method: RPCMethod.gcList,
            params: GCListParams(repoPath: repoPath),
            resultType: [ReapRecord].self
        )
    }

    /// Restore a swept `ReapRecord` (agent worktrees only — snapshot-first).
    func restoreReap(recordID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.gcRestore,
            params: GCRestoreParams(recordID: recordID)
        )
    }

    /// Set the orphan-GC master switch.
    func setGCEnabled(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetGCEnabled,
            params: ConfigSetGCEnabledParams(enabled: enabled)
        )
    }

    /// Set one opt-in orphan-GC collector's switch, through the same RPC its
    /// `tbd gc <collector>` subcommand calls. The method and params come from
    /// `GCCollector.mapping`.
    func setGCCollectorEnabled(method: String, params: any Encodable & Sendable) async throws {
        try await callVoidAsync(method: method, params: params)
    }

    /// Ask the daemon to run one update check now and answer with the result.
    ///
    /// In `auto` mode this is not merely a question: a check that finds the
    /// build behind launches the same unattended `update.sh --auto` the hourly
    /// timer would, exactly once per newly seen commit. In `off` and `check`
    /// it is one `git ls-remote` and nothing moves. It runs in every mode,
    /// because an explicit question is not what that flag gates.
    func checkForUpdate() async throws -> UpdateStatus {
        return try await callNoParamsAsync(
            method: RPCMethod.daemonCheckForUpdate, resultType: UpdateStatus.self)
    }

    /// Persist the update mode (`off`, `check`, `auto`). Takes effect at the
    /// daemon's next check.
    func setUpdateMode(_ mode: UpdateMode) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetUpdateMode,
            params: ConfigSetUpdateModeParams(mode: mode)
        )
    }

    /// Persist the profile balancing gate (default OFF, soaking) — the launch
    /// policy that spreads new sessions across the profiles with the most room
    /// (design 2026-09-05 §6).
    func setProfileBalancing(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetProfileBalancingEnabled,
            params: ConfigSetProfileBalancingEnabledParams(enabled: enabled)
        )
    }

    /// Persist the schedule-based PR polling gate (default OFF, soaking). The
    /// daemon applies it at once, swapping its PR driver without a restart.
    func setPRPollSchedule(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetPRPollScheduleEnabled,
            params: ConfigSetPRPollScheduleEnabledParams(enabled: enabled)
        )
    }

    /// Persist the transcript prompt-answer gate (default ON). New
    /// sessions pick up the hooks.
    func setTranscriptPromptAnswer(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetTranscriptPromptAnswerEnabled,
            params: ConfigSetPromptAnswerParams(enabled: enabled)
        )
    }

    /// Persist the composer draft gate (default ON). Sessions started
    /// afterwards save drafts.
    func setComposerDraft(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetComposerDraftEnabled,
            params: ConfigSetComposerDraftEnabledParams(enabled: enabled)
        )
    }

    /// Persist the session usage gate (default OFF, soaking). Sessions started
    /// afterwards record their usage.
    func setSessionModUsage(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetSessionModUsageEnabled,
            params: ConfigSetSessionModUsageEnabledParams(enabled: enabled)
        )
    }

    /// Persist the live remote transcript sync gate (default OFF, soaking).
    /// The daemon reads it at every decision, so it applies from the next sync.
    func setRemoteTranscriptLiveSync(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetRemoteTranscriptLiveSyncEnabled,
            params: ConfigSetRemoteLiveSyncEnabledParams(enabled: enabled)
        )
    }

    /// Persist the setup-tab auto-close switch (default ON). Applies to
    /// the next worktree creation.
    func setAutoCloseSetup(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoCloseSetup,
            params: ConfigSetAutoCloseSetupParams(enabled: enabled)
        )
    }

    /// Persist the queued-prompt soak flag (default OFF). Read fresh at spawn
    /// time and on every `worktree.setPendingPrompt`, so no daemon restart is
    /// needed; sending either value is an explicit gesture that survives a
    /// later change to the shipped default.
    func setQueuedPrompt(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetQueuedPrompt,
            params: ConfigSetQueuedPromptParams(enabled: enabled)
        )
    }

    /// Persist the session restore flag (default OFF). The restore pass reads
    /// it at startup and before each later batch, so no daemon restart is
    /// needed; sending either value is an explicit gesture that survives a
    /// later change to the shipped default.
    func setSessionRestore(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetSessionRestore,
            params: ConfigSetSessionRestoreParams(enabled: enabled)
        )
    }

    /// Persist the holder claim-reconcile gate (default OFF, soaking).
    /// `holder.reconcileClaims` reads it on every sweep, so it applies from
    /// the next poll tick. While it is off, a sweep only logs what it would
    /// take back.
    func setHolderClaimReconcileEnabled(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetHolderClaimReconcileEnabled,
            params: ConfigSetHolderClaimReconcileParams(enabled: enabled)
        )
    }

    // MARK: - Phone control (app-only; the daemon refuses any other caller)

    /// The phone bridge's status: the settings, the relay, the connected
    /// phones and any pairing offer.
    func phoneStatus() async throws -> PhoneStatusResult {
        try await callNoParamsAsync(method: RPCMethod.phoneStatus, resultType: PhoneStatusResult.self)
    }

    /// Every paired phone.
    func phoneDevices() async throws -> [PhoneDevice] {
        try await callNoParamsAsync(
            method: RPCMethod.phoneDevices, resultType: PhoneDeviceListResult.self
        ).devices
    }

    /// Starts a pairing offer, replacing any live one, and returns it with
    /// its link.
    func phonePairStart() async throws -> PhonePairingStatus {
        try await callNoParamsAsync(method: RPCMethod.phonePairStart, resultType: PhonePairingStatus.self)
    }

    /// The user clicked Allow: the daemon stores the phone and returns it.
    func phonePairAllow(offerID: UUID) async throws -> PhoneDevice {
        try await callAsync(
            method: RPCMethod.phonePairAllow,
            params: PhonePairOfferParams(offerID: offerID),
            resultType: PhoneDevice.self
        )
    }

    /// The user clicked Deny, or closed the pairing sheet while the offer
    /// was live.
    func phonePairDeny(offerID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.phonePairDeny,
            params: PhonePairOfferParams(offerID: offerID)
        )
    }

    /// Unpairs a phone.
    func phoneRevoke(deviceID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.phoneRevoke,
            params: PhoneRevokeParams(deviceID: deviceID)
        )
    }

    /// Persist the "Phone control" setting (default OFF); the bridge starts
    /// or stops at once.
    func setPhoneControlEnabled(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetPhoneControlEnabled,
            params: ConfigSetPhoneControlEnabledParams(enabled: enabled)
        )
    }

    /// Persist the relay URL, after the daemon has checked it; nil removes it.
    func setPhoneRelayURL(_ url: String?) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetPhoneRelayURL,
            params: ConfigSetPhoneURLParams(url: url)
        )
    }

    /// Persist the loader URL override; nil goes back to the default.
    func setPhoneLoaderURL(_ url: String?) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetPhoneLoaderURL,
            params: ConfigSetPhoneURLParams(url: url)
        )
    }

    /// Persist the transcript-streaming gate (default ON), which decides
    /// whether the transcript renders a provisional assistant row while the
    /// model streams. Applies to sessions started after the call.
    func setTranscriptStreamingEnabled(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetTranscriptStreamingEnabled,
            params: ConfigSetTranscriptStreamingParams(enabled: enabled)
        )
    }

    /// Persist the Claude cloud sessions gate (default OFF). The daemon builds
    /// its provider manager only at boot, so this takes effect on the next
    /// daemon restart rather than the next gesture.
    func setClaudeCloud(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetClaudeCloud,
            params: ConfigSetClaudeCloudParams(enabled: enabled)
        )
    }

    /// Park the prompt composed while a worktree was still being created, to be
    /// delivered to its primary agent whenever that agent turns up. `text: nil`
    /// unparks. A second call replaces the first — one prompt per worktree, not
    /// a queue.
    func setPendingPrompt(
        worktreeID: UUID, text: String?, submit: Bool
    ) async throws -> WorktreeSetPendingPromptResult {
        try await callAsync(
            method: RPCMethod.worktreeSetPendingPrompt,
            params: WorktreeSetPendingPromptParams(
                worktreeID: worktreeID, text: text, submit: submit),
            resultType: WorktreeSetPendingPromptResult.self
        )
    }

    /// Persist the worktree auto-trust switch (default ON). Applies to the
    /// next Claude spawn or wake.
    func setAutoTrustWorktrees(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoTrustWorktrees,
            params: ConfigSetAutoTrustWorktreesParams(enabled: enabled)
        )
    }

    /// Persist whether Claude launches with `--dangerously-skip-permissions`
    /// (default ON). Applies to each Claude session's next start or resume.
    func setClaudeSkipPermissionsEnabled(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetClaudeSkipPermissionsEnabled,
            params: ConfigSetClaudeSkipPermissionsParams(enabled: enabled)
        )
    }

    /// Persist whether every Claude command TBD builds carries `--chrome`
    /// (default ON). Applies to the next Claude start or resume.
    func setClaudeChromeEnabled(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetClaudeChromeEnabled,
            params: ConfigSetClaudeChromeEnabledParams(enabled: enabled)
        )
    }

    /// Persist whether a Claude session resumed under another account continues
    /// without Claude Code's account dialog (default ON). Applies to each
    /// Claude session's next start or resume.
    func setClaudeCrossAccountResumeEnabled(_ enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetClaudeCrossAccountResumeEnabled,
            params: ConfigSetClaudeCrossAccountResumeParams(enabled: enabled)
        )
    }

    /// Set or clear a repo's free-form env overrides.
    func setRepoEnvOverrides(repoID: UUID, overrides: [String: String]) async throws {
        try await callVoidAsync(
            method: RPCMethod.repoSetEnvOverrides,
            params: SetRepoEnvOverridesParams(repoID: repoID, overrides: overrides)
        )
    }

    /// Set or clear a model profile's free-form env overrides.
    func setProfileEnvOverrides(profileID: UUID, overrides: [String: String]) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileSetEnvOverrides,
            params: SetProfileEnvOverridesParams(profileID: profileID, overrides: overrides)
        )
    }

    // MARK: - Remote agent backends

    /// List every registered remote-agent provider's negotiated contract + current health.
    func remoteProviders() async throws -> RemoteProvidersResult {
        try await callNoParamsAsync(method: RPCMethod.remoteProviders, resultType: RemoteProvidersResult.self)
    }

    /// List the daemon's remote-session mirror across all providers, without
    /// the ended sessions nothing needs any more
    /// (`RemoteSessionsParams.excludeRetired`). They are most of a long-lived
    /// mirror, and the app holds and walks this list on the main actor.
    func remoteSessions() async throws -> RemoteSessionsResult {
        try await callAsync(
            method: RPCMethod.remoteSessions, params: RemoteSessionsParams(excludeRetired: true),
            resultType: RemoteSessionsResult.self)
    }

    /// Create a new remote session via `provider`. `paramsJSON` is the raw JSON
    /// object of create-form values, passed through to the provider verbatim.
    ///
    /// `parentWorktreeID` is the worktree whose nested `+` started this — a
    /// TBD-local request to file the resulting lane under that row. It is not
    /// part of the provider contract and never reaches the provider; the daemon
    /// applies it when it adopts the created session.
    func remoteCreate(
        provider: String, paramsJSON: String, parentWorktreeID: UUID? = nil
    ) async throws -> RemoteSessionPayload {
        try await callAsync(
            method: RPCMethod.remoteCreate,
            params: RemoteCreateParams(
                provider: provider, paramsJSON: paramsJSON,
                parentWorktreeID: parentWorktreeID),
            resultType: RemoteSessionPayload.self
        )
    }

    /// Stop a remote session.
    func remoteStop(provider: String, sessionID: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.remoteStop,
            params: RemoteStopParams(provider: provider, sessionID: sessionID)
        )
    }

    /// Send text input to a remote session.
    func remoteSend(provider: String, sessionID: String, text: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.remoteSend,
            params: RemoteSendParams(provider: provider, sessionID: sessionID, text: text)
        )
    }

    /// Bring a remote session's local transcript cache up to date and say
    /// where it is (`remote.transcriptSync`). The app reads `result.path`
    /// directly; a changed `generation` means discard and reread from the
    /// start. Refused by the daemon unless the provider declares
    /// `transcript.read`.
    func remoteTranscriptSync(
        provider: String, sessionID: String
    ) async throws -> RemoteTranscriptSyncResult {
        try await callAsync(
            method: RPCMethod.remoteTranscriptSync,
            params: RemoteTranscriptSyncParams(provider: provider, sessionID: sessionID),
            resultType: RemoteTranscriptSyncResult.self
        )
    }

    /// Prepend one page of earlier history to a remote session's transcript
    /// cache (`remote.transcriptLoadEarlier`). Refused by the daemon with
    /// `remote_transcript_live_sync_enabled` off, without `transcript.tail`,
    /// for a dismissed session, or when nothing is recorded above the cache.
    func remoteTranscriptLoadEarlier(
        provider: String, sessionID: String
    ) async throws -> RemoteTranscriptLoadEarlierResult {
        try await callAsync(
            method: RPCMethod.remoteTranscriptLoadEarlier,
            params: RemoteTranscriptLoadEarlierParams(provider: provider, sessionID: sessionID),
            resultType: RemoteTranscriptLoadEarlierResult.self
        )
    }

    /// Submit `text` as one message to a remote session
    /// (`remote.sendMessage` → `send <id> --submit`). Unlike `remoteSend`, the
    /// text is a message, not keystrokes: the provider pastes it and presses
    /// Enter. Refused by the daemon unless the provider declares `send-submit`.
    ///
    /// Returns `.sent` or `.unknown`; "not sent" (the provider exited non-zero)
    /// throws with the provider's message. `.unknown` means the message may
    /// have been delivered — never resubmit it automatically.
    func remoteSendMessage(
        provider: String, sessionID: String, text: String
    ) async throws -> RemoteSendOutcome {
        try await callAsync(
            method: RPCMethod.remoteSendMessage,
            params: RemoteSendMessageParams(provider: provider, sessionID: sessionID, text: text),
            resultType: RemoteSendMessageResult.self
        ).outcome
    }

    /// Answer a remote session's pending prompt (`remote.answer`). Returns the
    /// outcome; `.unknown` means the answer may have arrived — never resubmit
    /// it automatically. Refusals (flag off, no `answer` capability, an answer
    /// that does not fit the prompt) throw.
    func remoteAnswer(
        provider: String, sessionID: String, promptID: String, answer: PromptAnswer
    ) async throws -> PromptAnswerResult {
        try await callAsync(
            method: RPCMethod.remoteAnswer,
            params: RemoteAnswerParams(
                provider: provider, sessionID: sessionID, promptID: promptID, answer: answer),
            resultType: PromptAnswerResult.self
        )
    }

    /// Answer a local terminal's pending prompt (`prompt.answer`). Returns once
    /// the hook acknowledged delivery, `already_resolved`, or `unknown` when no
    /// acknowledgement came back in time — never resubmit that automatically.
    /// A hook that is
    /// reconnecting, the flag being off, and an answer that does not fit the
    /// prompt all throw.
    func promptAnswer(
        terminalID: UUID, promptID: String, answer: PromptAnswer
    ) async throws -> PromptAnswerResult {
        try await callAsync(
            method: RPCMethod.promptAnswer,
            params: PromptAnswerParams(terminalID: terminalID, promptID: promptID, answer: answer),
            resultType: PromptAnswerResult.self
        )
    }

    /// Fetch recent log lines for a remote session. `lines` nil == provider default.
    func remoteLog(provider: String, sessionID: String, lines: Int? = nil) async throws -> RemoteLogResult {
        try await callAsync(
            method: RPCMethod.remoteLog,
            params: RemoteLogParams(provider: provider, sessionID: sessionID, lines: lines),
            resultType: RemoteLogResult.self
        )
    }

    /// Push a display-name rename to a provider that declares the `rename`
    /// capability (docs/remote-provider-contract.md § `rename`). Callers must
    /// check the capability themselves (`AppState.pushRemoteRenameIfSupported`)
    /// before calling — this method, like `remoteSend`/`remoteLog`, does not
    /// re-check it.
    func remoteRename(provider: String, sessionID: String, title: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.remoteRename,
            params: RemoteRenameParams(provider: provider, sessionID: sessionID, title: title)
        )
    }

    /// The retain and import receipts TBD holds, newest first, optionally
    /// filtered to one provider.
    ///
    /// Local-only: it reads the daemon's own rows and invokes no provider verb,
    /// so it needs no capability and works for a provider that has gone
    /// unhealthy. Nothing in the contract lets a caller enumerate the keys a
    /// provider issued, which is why TBD's record is the only enumeration
    /// there is.
    func remoteRetainedList(provider: String? = nil) async throws -> [RetainedTranscript] {
        try await callAsync(
            method: RPCMethod.remoteRetainedList,
            params: RemoteRetainedListParams(provider: provider),
            resultType: RemoteRetainedListResult.self
        ).transcripts
    }

    /// Destroy a provider-hosted session
    /// (`docs/remote-provider-contract.md` § `delete <id> [--retain]`).
    ///
    /// Gated daemon-side by `config.remoteDeleteEnabled` and by the provider's
    /// `delete` capability — both refuse before anything is spawned, so a
    /// caller that has not checked gets a refusal naming what is missing rather
    /// than a destroyed session.
    ///
    /// `retain` asks the provider to keep the transcript first, and needs the
    /// `transcript.retain` capability as well. The returned `RemoteDeleteResult` carries a
    /// receipt exactly when it was asked for, and `deleted: false` — nothing
    /// was there to destroy — is a success, not an error.
    func remoteDelete(
        provider: String, sessionID: String, retain: Bool = false
    ) async throws -> RemoteDeleteResult {
        try await callAsync(
            method: RPCMethod.remoteDelete,
            params: RemoteDeleteParams(
                provider: provider, sessionID: sessionID, retain: retain),
            resultType: RemoteDeleteResult.self
        )
    }

    /// Dismiss a gone/errored remote session from the mirror.
    func remoteDismiss(provider: String, sessionID: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.remoteDismiss,
            params: RemoteDismissParams(provider: provider, sessionID: sessionID)
        )
    }

    /// Pin or unpin a remote session for the sidebar's pinned dock. The
    /// `pinnedAt` timestamp is stamped daemon-side, so pin ORDER is
    /// server-assigned — the client only says whether it wants the pin on or
    /// off (mirrors `setWorktreePin`).
    func setRemoteSessionPin(provider: String, sessionID: String, pinned: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.remoteSetPin,
            params: RemoteSetPinParams(provider: provider, sessionID: sessionID, pinned: pinned)
        )
    }

    /// Report the exit code of an `attach` process this app spawned, so the
    /// daemon can correlate an auth-class exit with provider health. The
    /// daemon ignores every non-auth class (transport failures are already
    /// handled app-side by reconnect backoff) — see
    /// `RemoteProviderManager.recordAttachExit`.
    func reportRemoteAttachExit(provider: String, sessionID: String, exitCode: Int32) async throws {
        try await callVoidAsync(
            method: RPCMethod.remoteReportAttachExit,
            params: RemoteReportAttachExitParams(provider: provider, sessionID: sessionID, exitCode: exitCode)
        )
    }

    /// Set the remote-agent-backends master switch.
    func setRemoteBackends(enabled: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetRemoteBackends,
            params: ConfigSetRemoteBackendsParams(enabled: enabled)
        )
    }

    /// Request an attach for one holder-backed session; the fd arrives
    /// separately on the sidecar (see `HolderAttachClient.attach`).
    ///
    /// `terminalID` is what names a HOLDER session: its `paneID`, `windowID`
    /// and server are the empty string by construction, so nothing else in
    /// these params can identify the row the daemon must branch on.
    ///
    /// `grid` is the size of the terminal a holder snapshot will be fed into;
    /// see `AttachRequestParams.cols`.
    func attachRequest(
        worktreeID: UUID, paneID: String, windowID: String, attachID: UUID,
        terminalID: UUID, attachSeq: UInt64? = nil,
        grid: (cols: Int, rows: Int)? = nil
    ) async throws -> AttachRequestResult {
        try await callAsync(
            method: RPCMethod.attachRequest,
            params: AttachRequestParams(
                worktreeID: worktreeID, paneID: paneID, windowID: windowID, attachID: attachID,
                terminalID: terminalID, attachSeq: attachSeq,
                cols: grid?.cols, rows: grid?.rows),
            resultType: AttachRequestResult.self
        )
    }

    /// Tell the daemon which holder sessions this app holds
    /// (`holder.reconcileClaims`), so it can take back the viewer claims this
    /// app owns on every other session. `held` and `throughSeq` are one
    /// `HolderHandbackLedger.reconcileSnapshot()`. `appPID` is the claim owner
    /// the daemon compares against, and defaults to this process.
    func reconcileHolderClaims(
        held: [UUID], throughSeq: UInt64, appPID: Int32 = getpid()
    ) async throws -> HolderReconcileClaimsResult {
        try await callAsync(
            method: RPCMethod.holderReconcileClaims,
            params: HolderReconcileClaimsParams(appPID: appPID, held: held, throughSeq: throughSeq),
            resultType: HolderReconcileClaimsResult.self
        )
    }

    /// Ack that the app's reader is draining the vended fd, which transfers
    /// ownership of the pty to this viewer.
    ///
    /// `terminalID` names the holder-backed session the way it does on
    /// `attachRequest`, and the ack is REFUSED without a generation —
    /// there would be nothing to check the ack against, and confirming the
    /// wrong attach would release a reader a live attach depends on.
    func attachReady(
        worktreeID: UUID, paneID: String, generation: UInt64? = nil, terminalID: UUID
    ) async throws {
        try await callVoidAsync(
            method: RPCMethod.attachReady,
            params: AttachReadyParams(
                worktreeID: worktreeID, paneID: paneID, generation: generation,
                terminalID: terminalID)
        )
    }

    /// Tell the daemon this session is no longer rendered.
    ///
    /// `terminalID` names a holder-backed session, which has no pipe and no
    /// pane: the detach is a *handback* — the daemon takes the pty back and
    /// puts a drain on it — and `snapshotPreamble` is the screen the viewer
    /// was showing, so the session's model is not left frozen at the instant
    /// the viewer arrived.
    func paneDetach(
        worktreeID: UUID, paneID: String, generation: UInt64? = nil,
        terminalID: UUID, snapshotPreamble: Data? = nil
    ) async throws {
        try await callVoidAsync(
            method: RPCMethod.paneDetach,
            params: PaneDetachParams(
                worktreeID: worktreeID, paneID: paneID, generation: generation,
                terminalID: terminalID, snapshotPreamble: snapshotPreamble)
        )
    }

    /// Tell the daemon the size of one holder-backed session's viewer.
    /// Debounced by the caller. Fire-and-forget from the app's view: errors
    /// are dropped because the resize is re-fired repeatedly and the next tick
    /// self-heals.
    /// `terminalID` names the session, which has no window to key on.
    func paneResize(
        worktreeID: UUID, windowID: String, cols: Int, rows: Int, terminalID: UUID
    ) async throws {
        try await callVoidAsync(
            method: RPCMethod.paneResize,
            params: PaneResizeParams(
                worktreeID: worktreeID, windowID: windowID, cols: cols, rows: rows,
                terminalID: terminalID)
        )
    }

    /// Fetch daemon feature flags. The app cannot read the daemon's env itself — it is launched via
    /// `open`, which drops shell env.
    func daemonCapabilities() async throws -> DaemonCapabilitiesResult {
        try await callNoParamsAsync(
            method: RPCMethod.daemonCapabilities,
            resultType: DaemonCapabilitiesResult.self
        )
    }

    /// Read daemon-owned panel-surface state for a worktree (ungated —
    /// spec C §10.2). `tabID` narrows to one tab; nil returns every tab.
    func panelGet(worktreeID: UUID, tabID: UUID? = nil) async throws -> PanelGetResult {
        try await callAsync(
            method: RPCMethod.panelGet,
            params: PanelGetParams(worktreeID: worktreeID, tabID: tabID),
            resultType: PanelGetResult.self
        )
    }

    /// Apply one panel operation to a tab's daemon-owned surface. The reply
    /// carries the tab's full surface after the operation; `replayed` is true
    /// when the daemon had already committed this operation ID.
    func panelApply(_ envelope: PanelOperationEnvelope) async throws -> PanelApplyResult {
        try await callAsync(
            method: RPCMethod.panelApply,
            params: PanelApplyParams(envelope: envelope),
            resultType: PanelApplyResult.self
        )
    }

    /// Send every workspace tab of one worktree, in tab-bar order. The daemon
    /// imports a listed tab that has no surface, updates order, labels and
    /// primaries, and deletes the surface of any tab not listed — so callers
    /// must send only a worktree whose tab list is loaded.
    func panelSyncTabs(_ params: PanelSyncTabsParams) async throws -> PanelSyncTabsResult {
        try await callAsync(
            method: RPCMethod.panelSyncTabs,
            params: params,
            resultType: PanelSyncTabsResult.self
        )
    }

    /// Manually hibernate one Claude terminal (kill its process, keep the
    /// tmux window). Honors the running/permission rails.
    func terminalHibernate(terminalID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalHibernate,
            params: TerminalHibernateParams(terminalID: terminalID)
        )
    }

    /// Wake a hibernated terminal: respawn `claude --resume` in its window.
    /// Idempotent — a double-call collapses to one respawn daemon-side.
    ///
    /// `prompt` is delivered as a trailing argv on `claude --resume`, atomic with
    /// the respawn, so it reaches ONLY a session this call actually woke. On the
    /// idempotent no-op paths (already awake, wake already in flight) the daemon
    /// returns `woken: false` and delivers nothing — which is what makes the
    /// parameter safe to pass from a UI that may be racing a background wake.
    func terminalWake(
        terminalID: UUID, cols: Int? = nil, rows: Int? = nil,
        fallbackToDefaultProfile: Bool = false, prompt: String? = nil
    ) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalWake,
            params: TerminalWakeParams(
                terminalID: terminalID, cols: cols, rows: rows,
                fallbackToDefaultProfile: fallbackToDefaultProfile, prompt: prompt)
        )
    }

    /// Wake a terminal and read back what the daemon answered.
    ///
    /// The same RPC `terminalWake` calls. A separate method only because that
    /// one is `callVoidAsync` and its existing callers all want it to stay that
    /// way — the composer is the only caller that needs the result, because it
    /// is the only one that scopes a wait to the spawn this call made.
    func terminalWakeReporting(
        terminalID: UUID, cols: Int? = nil, rows: Int? = nil, prompt: String
    ) async throws -> TerminalWakeResult {
        try await callAsync(
            method: RPCMethod.terminalWake,
            params: TerminalWakeParams(
                terminalID: terminalID, cols: cols, rows: rows, prompt: prompt),
            resultType: TerminalWakeResult.self
        )
    }

    /// Pin/unpin a terminal against auto-hibernation.
    func terminalSetKeepWarm(terminalID: UUID, keepWarm: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalSetKeepWarm,
            params: TerminalSetKeepWarmParams(terminalID: terminalID, keepWarm: keepWarm)
        )
    }

    /// Set the auto-hibernate master switch + idle-timeout (minutes).
    func setAutoHibernate(enabled: Bool, idleMinutes: Int) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetAutoHibernate,
            params: ConfigSetAutoHibernateParams(enabled: enabled, idleMinutes: idleMinutes)
        )
    }

    /// Cancel a terminal's pending session-limit auto-resume.
    func cancelScheduledResume(terminalID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalCancelScheduledResume,
            params: CancelScheduledResumeParams(terminalID: terminalID)
        )
    }

    /// Trigger an immediate PR status refresh for one worktree.
    ///
    /// A nil `status` is not "no PR": it means nothing is cached, which the
    /// accompanying `observation` disambiguates (the forge said there is none,
    /// versus nobody could get an answer).
    func refreshPRStatus(worktreeID: UUID) async throws -> (status: PRStatus?, observation: PRObservation?) {
        let result = try await callAsync(
            method: RPCMethod.prRefresh,
            params: PRRefreshParams(worktreeID: worktreeID),
            resultType: PRRefreshResult.self
        )
        return (result.status, result.observation)
    }

    // MARK: - State Subscription

    typealias DeltaHandler = @Sendable (StateDelta) -> Void

    /// Open a persistent socket that receives state deltas from the daemon.
    /// Runs in a loop until the socket disconnects or the task is cancelled.
    ///
    /// `onConnected` runs once, on the first line that decodes as the
    /// daemon's successful acknowledgment or as a delta broadcast ahead of it,
    /// so an attempt that never reaches a live daemon never calls it, and
    /// neither does an error response or a line this build cannot decode.
    /// The daemon registers the subscriber before it queues the ack, and only
    /// a registered subscriber receives deltas, so either line proves the
    /// registration: from then on every delta it broadcasts reaches this
    /// stream, and a fetch issued after `onConnected` cannot miss a change,
    /// which lands either in the fetch's reply or in a later delta.
    nonisolated func subscribe(
        onDelta: @escaping DeltaHandler,
        onConnected: @escaping @Sendable () -> Void = {}
    ) async {
        guard let fd = try? makeConnectedSocket() else { return }

        // Send subscribe request
        let request = RPCRequest(method: RPCMethod.stateSubscribe)
        guard let requestData = try? JSONEncoder().encode(request) else {
            close(fd)
            return
        }
        var message = requestData
        message.append(contentsOf: [0x0A])
        let sent = message.withUnsafeBytes { buffer in
            Darwin.send(fd, buffer.baseAddress!, buffer.count, 0)
        }
        guard sent == message.count else {
            daemonClientLogger.warning("subscribe: partial send (\(sent)/\(message.count) bytes)")
            close(fd)
            return
        }

        // Read loop
        let bufferSize = 65536
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer {
            buffer.deallocate()
            close(fd)
        }

        var accumulated = Data()
        let decoder = JSONDecoder()
        let probe = RPCVolumeProbe.shared
        var announcedConnect = false
        func announceConnect() {
            guard !announcedConnect else { return }
            announcedConnect = true
            onConnected()
        }

        while !Task.isCancelled {
            let bytesRead = recv(fd, buffer, bufferSize, 0)
            if bytesRead < 0 {
                let e = errno
                // SO_RCVTIMEO idle tick (EAGAIN/EWOULDBLOCK) or signal (EINTR):
                // not a disconnect. Looping re-checks Task.isCancelled so a
                // cancelled/reconnecting subscription unwinds and closes its fd
                // (via the defer) instead of parking this thread in recv()
                // forever on a half-dead daemon socket.
                if e == EAGAIN || e == EWOULDBLOCK || e == EINTR { continue }
                break   // genuine socket error → disconnect; AppState reconnects
            }
            if bytesRead == 0 { break }   // EOF → daemon closed the stream

            accumulated.append(buffer, count: bytesRead)

            while let newlineIndex = accumulated.firstIndex(of: 0x0A) {
                let lineData = accumulated[accumulated.startIndex..<newlineIndex]
                accumulated = accumulated[accumulated.index(after: newlineIndex)...]

                // Measured from here so the recorded cost is the WHOLE frame's
                // decode, including the ack probe below that fails on every
                // real delta. That failed attempt is a genuine per-delta cost
                // of this path and hiding it would understate the total.
                let started = probe.startMeasurement()

                // Skip the initial ack from SocketServer's subscription handler.
                // This is the only RPC that sends an RPCResponse with success=true
                // and no result — all other RPCs include a result payload.
                if let response = try? decoder.decode(RPCResponse.self, from: Data(lineData)),
                   response.success && response.result == nil {
                    probe.record(start: started, kind: .delta, type: "(ack)", bytes: lineData.count)
                    announceConnect()
                    continue
                }

                if let delta = try? decoder.decode(StateDelta.self, from: Data(lineData)) {
                    probe.record(
                        start: started,
                        kind: .delta,
                        type: delta.rpcVolumeTypeName,
                        bytes: lineData.count
                    )
                    announceConnect()
                    onDelta(delta)
                } else {
                    // Bytes that cost two failed decodes and are then dropped:
                    // a delta case this app build does not know, or a response
                    // that carries a result. Counting them keeps the probe's
                    // byte total equal to what the socket actually delivered.
                    probe.record(start: started, kind: .delta, type: "(undecodable)", bytes: lineData.count)
                }
            }
        }
    }

    // MARK: - Notes

    /// Create a new note in a worktree, titled `title`, or with the daemon's
    /// default title when it is nil.
    func createNote(worktreeID: UUID, title: String? = nil) async throws -> Note {
        return try await callAsync(
            method: RPCMethod.noteCreate,
            params: NoteCreateParams(worktreeID: worktreeID, title: title),
            resultType: Note.self
        )
    }

    /// Get a note by ID.
    func getNote(noteID: UUID) async throws -> Note {
        return try await callAsync(
            method: RPCMethod.noteGet,
            params: NoteGetParams(noteID: noteID),
            resultType: Note.self
        )
    }

    /// Update a note's title and/or content.
    func updateNote(noteID: UUID, title: String? = nil, content: String? = nil) async throws -> Note {
        return try await callAsync(
            method: RPCMethod.noteUpdate,
            params: NoteUpdateParams(noteID: noteID, title: title, content: content),
            resultType: Note.self
        )
    }

    /// Delete a note.
    func deleteNote(noteID: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.noteDelete,
            params: NoteDeleteParams(noteID: noteID)
        )
    }

    // MARK: - Tabs

    /// List per-tab metadata + stored tab order for a worktree.
    func listTabs(worktreeID: UUID) async throws -> TabListResponse {
        return try await callAsync(
            method: RPCMethod.tabList,
            params: TabListParams(worktreeID: worktreeID),
            resultType: TabListResponse.self
        )
    }

    /// Set or clear a tab's custom label. `label = nil` clears the override.
    func setTabLabel(tabID: UUID, worktreeID: UUID, label: String?) async throws {
        try await callVoidAsync(
            method: RPCMethod.tabSetLabel,
            params: TabSetLabelParams(tabID: tabID, worktreeID: worktreeID, label: label)
        )
    }

    /// Set the stored tab order for a worktree.
    func setTabOrder(worktreeID: UUID, tabIDs: [UUID]) async throws {
        try await callVoidAsync(
            method: RPCMethod.tabSetOrder,
            params: TabSetOrderParams(worktreeID: worktreeID, tabIDs: tabIDs)
        )
    }

    /// Persist the worktree's active tab so it survives app restart.
    /// `tabID = nil` clears the stored selection.
    func setActiveTab(worktreeID: UUID, tabID: UUID?) async throws {
        try await callVoidAsync(
            method: RPCMethod.worktreeSetActiveTab,
            params: WorktreeSetActiveTabParams(worktreeID: worktreeID, tabID: tabID)
        )
    }

    /// List note METADATA, optionally filtered by worktree and/or an explicit
    /// set of worktrees. Deliberately returns `NoteSummary`, not `Note`: the
    /// daemon performs no filesystem work at all to answer this. Note content
    /// is file-backed and the app reads it directly — same rule as
    /// `TerminalHistoryEntry`.
    func listNotes(worktreeID: UUID? = nil,
                   worktreeIDs: [UUID]? = nil) async throws -> [NoteSummary] {
        return try await callAsync(
            method: RPCMethod.noteList,
            params: NoteListParams(worktreeID: worktreeID, worktreeIDs: worktreeIDs),
            resultType: [NoteSummary].self
        )
    }

    /// List closed-terminal capture metadata for a worktree (newest first).
    /// Captured content is read directly from the file at
    /// `TBDConstants.terminalHistoryPath` — not fetched over RPC.
    func listTerminalHistory(worktreeID: UUID) async throws -> [TerminalHistoryEntry] {
        return try await callAsync(
            method: RPCMethod.terminalHistoryList,
            params: TerminalHistoryListParams(worktreeID: worktreeID),
            resultType: [TerminalHistoryEntry].self
        )
    }

    /// Revive a closed terminal from its history entry into a new terminal in
    /// the same worktree. Returns the created terminal.
    func reviveTerminalHistory(worktreeID: UUID, id: UUID, cols: Int? = nil, rows: Int? = nil) async throws -> Terminal {
        return try await callAsync(
            method: RPCMethod.terminalHistoryRevive,
            params: TerminalHistoryReviveParams(worktreeID: worktreeID, id: id, cols: cols, rows: rows),
            resultType: Terminal.self
        )
    }

    // MARK: - Model Profiles
    //
    // IMPORTANT: never log raw secret bytes. The `addModelProfile` wrapper is
    // the only place a secret crosses the actor boundary in the app process —
    // keep it out of any logger / print statement.

    /// List all model profiles with cached usage and the global default ID.
    func listModelProfiles() async throws -> ModelProfileListResult {
        return try await callNoParamsAsync(method: RPCMethod.modelProfileList, resultType: ModelProfileListResult.self)
    }

    /// Add a model profile. The raw secret string MUST NOT be logged.
    func addModelProfile(name: String,
                         kind: ModelProfileAddKind? = nil,
                         token: String? = nil,
                         baseURL: String? = nil,
                         model: String? = nil,
                         awsRegion: String? = nil,
                         awsProfile: String? = nil,
                         fallbackModels: [String]? = nil) async throws -> ModelProfileAddResult {
        return try await callAsync(
            method: RPCMethod.modelProfileAdd,
            params: ModelProfileAddParams(name: name, kind: kind, token: token, baseURL: baseURL, model: model, awsRegion: awsRegion, awsProfile: awsProfile, fallbackModels: fallbackModels),
            resultType: ModelProfileAddResult.self
        )
    }

    /// Delete a model profile by ID.
    func deleteModelProfile(id: UUID) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileDelete,
            params: ModelProfileDeleteParams(id: id)
        )
    }

    /// Rename a model profile.
    func renameModelProfile(id: UUID, name: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileRename,
            params: ModelProfileRenameParams(id: id, name: name)
        )
    }

    /// Update a model profile's proxy endpoint (baseURL + model) and fallback list.
    func updateModelProfileEndpoint(id: UUID, baseURL: String?, model: String?,
                                    fallbackModels: [String]? = nil) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileUpdateEndpoint,
            params: ModelProfileUpdateEndpointParams(id: id, baseURL: baseURL, model: model, fallbackModels: fallbackModels)
        )
    }

    /// Replace the stored setup token on a token profile. The raw secret
    /// string MUST NOT be logged.
    func updateModelProfileToken(id: UUID, token: String) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileUpdateToken,
            params: ModelProfileUpdateTokenParams(id: id, token: token)
        )
    }

    /// Update a bedrock model profile's region, awsProfile, model, and fallback list.
    func updateModelProfileBedrock(id: UUID, awsRegion: String, awsProfile: String?, model: String,
                                   fallbackModels: [String]? = nil) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileUpdateBedrock,
            params: ModelProfileUpdateBedrockParams(id: id, awsRegion: awsRegion, awsProfile: awsProfile, model: model, fallbackModels: fallbackModels)
        )
    }

    /// Probe a proxy base URL for reachability.
    func healthCheckProfile(baseURL: String) async throws -> ModelProfileHealthCheckResult {
        return try await callAsync(
            method: RPCMethod.modelProfileHealthCheck,
            params: ModelProfileHealthCheckParams(baseURL: baseURL),
            resultType: ModelProfileHealthCheckResult.self
        )
    }

    /// Set or clear the global default model profile.
    func setDefaultProfile(id: UUID?) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileSetGlobalDefault,
            params: ModelProfileSetGlobalDefaultParams(id: id)
        )
    }

    /// Set the default primary agent used for newly-created worktrees.
    func setPrimaryAgentPreference(_ preference: PrimaryAgentPreference) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileSetPrimaryAgentPreference,
            params: ModelProfileSetAgentPreferenceParams(preference: preference)
        )
    }

    /// Set or clear a per-repo model profile override.
    func setRepoProfileOverride(repoID: UUID, profileID: UUID?) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileSetRepoOverride,
            params: ModelProfileSetRepoOverrideParams(repoID: repoID, profileID: profileID)
        )
    }

    /// Reorder model profiles.
    func reorderModelProfiles(profileIDs: [UUID]) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileReorder,
            params: ModelProfileReorderParams(profileIDs: profileIDs)
        )
    }

    /// Set or clear the global model-profile override applied to scratch terminal spawns.
    func setScratchProfileOverride(_ id: UUID?) async throws {
        try await callVoidAsync(
            method: RPCMethod.configSetScratchProfileOverride,
            params: ConfigSetScratchProfileOverrideParams(profileID: id)
        )
    }

    /// Fetch fresh usage for a single profile (60s server-side dedupe).
    func fetchProfileUsage(id: UUID) async throws -> ModelProfileUsage {
        let result = try await callAsync(
            method: RPCMethod.modelProfileFetchUsage,
            params: ModelProfileFetchUsageParams(id: id),
            resultType: ModelProfileFetchUsageResult.self
        )
        return result.usage
    }

    /// Force an immediate usage sweep of the daemon's in-memory OAuth usage
    /// poller and return the post-sweep snapshots. `id == nil` sweeps every
    /// logged-in OAuth profile (the account picker's open-time refresh).
    func refreshProfileUsage(id: UUID? = nil) async throws -> ModelProfileUsageRefreshResult {
        return try await callAsync(
            method: RPCMethod.modelProfileUsageRefresh,
            params: ModelProfileUsageRefreshParams(id: id),
            resultType: ModelProfileUsageRefreshResult.self
        )
    }

    /// Swap the model profile associated with a running terminal.
    ///
    /// `.inPlace` (default) — seamless "Switch account": the daemon respawns the
    /// SAME tmux window/terminal row under the new profile and returns that
    /// (unchanged-id) row. `.fork` — the daemon forks the conversation into a
    /// NEW tab/terminal row and returns the new one.
    func swapTerminalProfile(
        terminalID: UUID,
        newProfileID: UUID?,
        mode: TerminalSwapMode = .inPlace,
        cols: Int? = nil,
        rows: Int? = nil
    ) async throws -> Terminal {
        return try await callAsync(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(
                terminalID: terminalID, newProfileID: newProfileID,
                cols: cols, rows: rows, mode: mode
            ),
            resultType: Terminal.self
        )
    }

    /// Move one session (or, with `nil`, every session) from the tmux
    /// transport to the pty holder in place.
    func migrateTerminalTransport(terminalID: UUID?) async throws -> TerminalMigrateTransportResult {
        return try await callAsync(
            method: RPCMethod.terminalMigrateTransport,
            params: TerminalMigrateTransportParams(terminalID: terminalID),
            resultType: TerminalMigrateTransportResult.self
        )
    }

    /// List Claude session summaries for a worktree.
    func listSessions(worktreeID: UUID) async throws -> [SessionSummary] {
        return try await callAsync(
            method: RPCMethod.sessionList,
            params: SessionListParams(worktreeID: worktreeID, providerAware: true),
            resultType: [SessionSummary].self
        )
    }

    /// Load full chat messages for a session file.
    ///
    /// The app reads the JSONL here instead of asking the daemon to parse it
    /// and ship the result back over the socket. The RPC body below is the
    /// fallback for a caller with no usable path.
    ///
    /// That read runs detached for the same reason `sendRawAsync` detaches its
    /// blocking recv: a multi-megabyte parse must not hold this actor, or every
    /// other RPC call serializes behind it.
    func sessionMessages(
        summary: SessionSummary, worktreeID: UUID, tailLimit: Int? = nil
    ) async throws -> [TranscriptItem] {
        if TranscriptDetailReader.shouldReadAppSide(summary: summary) {
            if let tailLimit {
                return await sessionMessages(filePath: summary.filePath, tailLimit: tailLimit) ?? []
            }
            return try await sessionMessages(filePath: summary.filePath)
        }
        if summary.identity.agentKind == .claude {
            // Keep the legacy no-path fallback and its no-tail behavior.
            if tailLimit != nil { return [] }
            return try await sessionMessages(filePath: summary.filePath)
        }
        return try await callAsync(
            method: RPCMethod.sessionMessages,
            params: SessionMessagesParams(worktreeID: worktreeID, identity: summary.identity, tailLimit: tailLimit),
            resultType: [TranscriptItem].self)
    }

    /// Older daemons have only terminal.create's Claude resume path. A real
    /// refusal is never retried through another API, and Codex never falls back.
    func resumeSession(
        worktreeID: UUID, identity: AgentSessionIdentity, cols: Int? = nil,
        rows: Int? = nil, colorFgBg: String? = nil
    ) async throws -> Terminal {
        do {
            return try await callAsync(
                method: RPCMethod.sessionResume,
                params: SessionResumeParams(worktreeID: worktreeID, identity: identity,
                    cols: cols, rows: rows, colorFgBg: colorFgBg),
                resultType: Terminal.self)
        } catch DaemonClientError.rpcError(let message, _) where
            identity.agentKind == .claude && message == "Unknown method: session.resume" {
            return try await createTerminal(worktreeID: worktreeID,
                resumeSessionID: identity.sessionID, cols: cols, rows: rows, colorFgBg: colorFgBg)
        }
    }

    func sessionMessages(filePath: String) async throws -> [TranscriptItem] {
        if TranscriptDetailReader.shouldReadAppSide(path: filePath) {
            return await Task.detached(priority: .userInitiated) {
                TranscriptDetailReader.messages(path: filePath)
            }.value
        }
        perfTranscriptLog.debug("client.rpc.start method=sessionMessages")
        let start = ContinuousClock.now
        let request = try RPCRequest(
            method: RPCMethod.sessionMessages,
            params: SessionMessagesParams(filePath: filePath)
        )
        let measured = try await sendRawAsync(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        let bytes = response.result?.utf8.count ?? 0
        let decodeStart = ContinuousClock.now
        let result = try response.decodeResult([TranscriptItem].self)
        let decodeElapsed = ContinuousClock.now - decodeStart
        let totalElapsed = ContinuousClock.now - start
        let ms = Int(totalElapsed.components.seconds * 1000 + totalElapsed.components.attoseconds / 1_000_000_000_000_000)
        let decodeMs = Int(decodeElapsed.components.seconds * 1000 + decodeElapsed.components.attoseconds / 1_000_000_000_000_000)
        perfTranscriptLog.debug("client.rpc.end method=sessionMessages elapsed_ms=\(ms, privacy: .public) bytes=\(bytes, privacy: .public) decode_ms=\(decodeMs, privacy: .public) items=\(result.count, privacy: .public)")
        return result
    }

    /// The last `tailLimit` items of a session file: Session History's first,
    /// small read, so its table mounts on a screenful before the full read
    /// lands (`AppState.loadSessionTranscript`). Detached for the same reason
    /// as `sessionMessages(filePath:)`.
    ///
    /// Nil when the file cannot be read app-side. `session.messages` takes no
    /// tail limit, so such a caller skips straight to the one full read.
    func sessionMessages(filePath: String, tailLimit: Int) async -> [TranscriptItem]? {
        guard TranscriptDetailReader.shouldReadAppSide(path: filePath) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            TranscriptDetailReader.tailMessages(path: filePath, limit: tailLimit)
        }.value
    }

    /// Load the full chat transcript for a terminal's current Claude session.
    /// Returns empty messages and nil sessionID if the terminal has no session yet;
    /// returns empty messages and a sessionID if the session JSONL doesn't exist yet.
    func terminalTranscript(terminalID: UUID, tailLimit: Int? = nil) async throws -> TerminalTranscriptResult {
        perfTranscriptLog.debug("client.rpc.start method=terminalTranscript")
        let start = ContinuousClock.now
        let request = try RPCRequest(
            method: RPCMethod.terminalTranscript,
            params: TerminalTranscriptParams(terminalID: terminalID, tailLimit: tailLimit)
        )
        let measured = try await sendRawAsync(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        let bytes = response.result?.utf8.count ?? 0
        let decodeStart = ContinuousClock.now
        let result = try response.decodeResult(TerminalTranscriptResult.self)
        let decodeElapsed = ContinuousClock.now - decodeStart
        let totalElapsed = ContinuousClock.now - start
        let ms = Int(totalElapsed.components.seconds * 1000 + totalElapsed.components.attoseconds / 1_000_000_000_000_000)
        let decodeMs = Int(decodeElapsed.components.seconds * 1000 + decodeElapsed.components.attoseconds / 1_000_000_000_000_000)
        perfTranscriptLog.debug("client.rpc.end method=terminalTranscript elapsed_ms=\(ms, privacy: .public) bytes=\(bytes, privacy: .public) decode_ms=\(decodeMs, privacy: .public) items=\(result.messages.count, privacy: .public)")
        return result
    }

    /// Fetch the un-truncated body for a single transcript item (for
    /// "Show full output" expansion). Pass `includeBody: false` to fetch only
    /// the injection metadata, leaving a potentially huge body off the wire.
    ///
    /// `path` is the terminal's own `transcriptPath`, and is what lets the
    /// app-side read skip the socket entirely. It defaults to nil so no call
    /// site is forced to change; a site that does not pass one keeps using the
    /// RPC.
    ///
    /// That read runs detached for the same reason `sendRawAsync` detaches its
    /// blocking recv: a multi-megabyte parse must not hold this actor, or every
    /// other RPC call serializes behind it.
    func terminalTranscriptItemFullBody(
        terminalID: UUID, itemID: String, includeBody: Bool = true,
        path: String? = nil
    ) async throws -> TerminalTranscriptItemFullBodyResult {
        if let path, TranscriptDetailReader.shouldReadAppSide(path: path) {
            return await Task.detached(priority: .userInitiated) {
                TranscriptDetailReader.fullBody(
                    path: path, itemID: itemID, includeBody: includeBody)
            }.value
        }
        return try await callAsync(
            method: RPCMethod.terminalTranscriptItemFullBody,
            params: TerminalTranscriptItemFullBodyParams(
                terminalID: terminalID, itemID: itemID, includeBody: includeBody),
            resultType: TerminalTranscriptItemFullBodyResult.self
        )
    }

    /// Tell the daemon that these pending `AskUserQuestion` captures now have a
    /// matching `tool_use` line in the JSONL, so it can drop them from
    /// `PendingPromptStore` and retract them from every subscriber.
    ///
    /// The app's own transcript reader calls this, because it is the party that
    /// parses the file and so the only one that sees the match. For a pane with
    /// no transcript path the daemon's `terminal.transcript` handler still does
    /// the clearing off its own parse.
    func terminalAskUserQuestionSatisfied(terminalID: UUID, toolUseIDs: [String]) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalAskUserQuestionSatisfied,
            params: TerminalAskUserQuestionSatisfiedParams(
                terminalID: terminalID, toolUseIDs: toolUseIDs)
        )
    }

    /// Forward one raw Program Status Protocol (OSC 7501) report the attached
    /// terminal view read off a holder pty. `payload` is the OSC data after
    /// `7501;`. The daemon parses and validates it; a rejection still answers
    /// ok, so there is nothing to retry.
    func terminalProgramStatusReport(
        terminalID: UUID, incarnationID: UUID?, payload: String, observedAt: Date
    ) async throws {
        try await callVoidAsync(
            method: RPCMethod.terminalProgramStatusReport,
            params: TerminalProgramStatusReportParams(
                terminalID: terminalID, incarnationID: incarnationID,
                payload: payload, observedAt: observedAt)
        )
    }

    /// Every terminal's current program-status snapshot.
    func terminalProgramStatusList() async throws -> [ProgramStatusSnapshot] {
        let result = try await callNoParamsAsync(
            method: RPCMethod.terminalProgramStatusList,
            resultType: TerminalProgramStatusListResult.self
        )
        return result.snapshots
    }

    /// What slash commands, skills and subagents this terminal's session knows.
    func terminalCompletions(terminalID: UUID) async throws -> TerminalCompletionsResult {
        try await callAsync(
            method: RPCMethod.terminalCompletions,
            params: TerminalCompletionsParams(terminalID: terminalID),
            resultType: TerminalCompletionsResult.self
        )
    }

    /// Notify the daemon whether the app is in the foreground (drives usage poller).
    func setAppForegroundState(isForeground: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.appSetForegroundState,
            params: AppSetForegroundStateParams(isForeground: isForeground)
        )
    }

    /// Report every terminal whose composer draft is unsent (the whole set).
    func setComposerDrafts(terminalIDs: [UUID]) async throws {
        try await callVoidAsync(
            method: RPCMethod.appSetComposerDrafts,
            params: AppSetComposerDraftsParams(terminalIDs: terminalIDs)
        )
    }

    /// Read-only scan of the user's settings.json files for legacy TBD hook
    /// entries (the ones now superseded by the spawn-time --settings overlay).
    func legacyHooksStatus() async throws -> LegacyHooksStatusResult {
        return try await callNoParamsAsync(
            method: RPCMethod.daemonLegacyHooksStatus,
            resultType: LegacyHooksStatusResult.self
        )
    }

    /// Remove TBD's legacy entries from ~/.claude/settings.json. The daemon
    /// runs the write through SettingsJSONSafety (pristine backup, atomic,
    /// roundtrip-validated). Repo-level files are NEVER auto-modified.
    func removeLegacyGlobalHooks() async throws -> RemoveLegacyGlobalHooksResult {
        let request = RPCRequest(method: RPCMethod.daemonRemoveLegacyGlobalHooks)
        let measured = try await sendRawAsync(request)
        let response = measured.response
        guard response.success else {
            measured.finish()
            throw DaemonClientError.rpcError(response.error ?? "Unknown error", code: response.errorCode)
        }
        defer { measured.finish() }
        return try response.decodeResult(RemoveLegacyGlobalHooksResult.self)
    }

    /// Set whether a profile is excluded from the balancing pool (design
    /// 2026-09-05 §4).
    func setProfilePoolOptOut(id: UUID, optOut: Bool) async throws {
        try await callVoidAsync(
            method: RPCMethod.modelProfileSetPoolOptOut,
            params: ModelProfileSetPoolOptOutParams(id: id, optOut: optOut)
        )
    }
}
