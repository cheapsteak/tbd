import Darwin
import Foundation

/// One run of a child process to its exit, or to a limit on a clock, whichever
/// comes first, collecting what it writes to stdout and stderr.
///
/// A child still running at the limit is killed with SIGKILL, and so is one
/// whose caller is cancelled first. Either way the call returns only after the
/// child has exited, so no child outlives it. TBD Server runs `launchctl`
/// through it, which is why it lives in the kernel; the daemon runs
/// `launchctl` and `lsregister` through it too.
public enum BoundedRun {
    public enum Outcome: Sendable, Equatable {
        /// `status` is the exit status, or 128 plus the signal that ended it.
        case exited(status: Int32, output: String, errorOutput: String)
        /// Still running at the limit, or when the caller was cancelled, and
        /// killed; or exited with a stream still held open by something it
        /// left behind.
        case cutOff
        case spawnFailed(String)
    }

    public static func run(executable: String, arguments: [String], limit: Duration,
                           clock: any Clock<Duration>) async -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let exited = ChildSignal()
        // Drained as the child writes, so a chatty child cannot fill a pipe
        // and stall before it exits.
        let streams = ChildStreams(openStreams: 2)
        streams.drain(outputPipe.fileHandleForReading, into: .output)
        streams.drain(errorPipe.fileHandleForReading, into: .errorOutput)
        process.terminationHandler = { _ in exited.fire() }

        // A caller cancelled before the spawn starts nothing.
        guard !Task.isCancelled else {
            stopDraining(outputPipe, errorPipe)
            return .cutOff
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            stopDraining(outputPipe, errorPipe)
            return .spawnFailed(error.localizedDescription)
        }
        let pid = process.processIdentifier

        // Finished means exited with both streams at end of file. The limit
        // races it, and a cancelled caller ends both.
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await exited.wait()
                await streams.closed.wait()
                return !Task.isCancelled
            }
            group.addTask {
                do { try await clock.sleep(for: limit) } catch {}
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        guard finished else {
            if process.isRunning {
                kill(pid, SIGKILL)
            }
            // SIGKILL cannot be caught, so the exit follows. Waiting for it
            // whatever the caller's cancellation keeps the child from
            // outliving the call.
            await exited.waitIgnoringCancellation()
            stopDraining(outputPipe, errorPipe)
            return .cutOff
        }
        let status = process.terminationReason == .exit
            ? process.terminationStatus : 128 + process.terminationStatus
        let (output, errorOutput) = streams.snapshot()
        return .exited(status: status, output: String(bytes: output, encoding: .utf8) ?? "",
                       errorOutput: String(bytes: errorOutput, encoding: .utf8)
                           ?? String(bytes: errorOutput, encoding: .isoLatin1) ?? "")
    }

    private static func stopDraining(_ pipes: Pipe...) {
        for pipe in pipes { pipe.fileHandleForReading.readabilityHandler = nil }
    }
}

/// A one-shot event a task can await.
private final class ChildSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func fire() {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return
        }
        fired = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }

    /// Returns once `fire()` has run, or once the calling task is cancelled.
    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                // `Task.isCancelled` is already true when `onCancel` runs, so
                // a cancellation that came first is seen here.
                if fired || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume()
        }
    }

    /// Returns once `fire()` has run, whether or not the task is cancelled.
    func waitIgnoringCancellation() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters[UUID()] = continuation
            lock.unlock()
        }
    }
}

/// Collects a child's piped streams until each reaches end of file.
private final class ChildStreams: @unchecked Sendable {
    enum Stream { case output, errorOutput }

    /// Fires once every stream has reached end of file.
    let closed = ChildSignal()
    private let lock = NSLock()
    private var output = Data()
    private var errorOutput = Data()
    private var openStreams: Int

    init(openStreams: Int) {
        self.openStreams = openStreams
        if openStreams == 0 { closed.fire() }
    }

    func drain(_ handle: FileHandle, into stream: Stream) {
        handle.readabilityHandler = { [self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                close()
            } else {
                append(data, to: stream)
            }
        }
    }

    func snapshot() -> (Data, Data) {
        lock.lock()
        defer { lock.unlock() }
        return (output, errorOutput)
    }

    private func append(_ data: Data, to stream: Stream) {
        lock.lock()
        defer { lock.unlock() }
        switch stream {
        case .output: output.append(data)
        case .errorOutput: errorOutput.append(data)
        }
    }

    private func close() {
        lock.lock()
        openStreams -= 1
        let allClosed = openStreams == 0
        lock.unlock()
        if allClosed { closed.fire() }
    }
}
