import Foundation
import Dispatch
import os
import TBDDaemonLib
import TBDShared

// `--launch-mode --home <home>`: the launch probe. It runs before anything
// that binds a socket, writes a pid file, opens the real database for
// writing, or logs a startup line. Any failure exits 2, which every launcher
// reads as `direct`.
if CommandLine.arguments.dropFirst().first == "--launch-mode" {
    guard let home = DaemonLaunchMode.parseProbeArguments(Array(CommandLine.arguments.dropFirst())) else {
        FileHandle.standardError.write(Data("usage: TBDDaemon --launch-mode --home <path>\n".utf8))
        exit(2)
    }
    FileHandle.standardOutput.write(Data((LaunchModeReader.mode(home: home).outputLine + "\n").utf8))
    exit(0)
}

private let logger = Logger(subsystem: "com.tbd.daemon", category: "startup")

logger.info("tbdd v\(TBDConstants.version, privacy: .public) starting...")

let daemon = Daemon()

// Set up signal handling using DispatchSource (compatible with Swift 6 concurrency).
// We must ignore the default signal behavior first, then use DispatchSource to handle them.
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
// A raw write to a peer-closed UNIX socket (FDVendingServer's sidecar sends)
// would otherwise raise a process-killing SIGPIPE instead of returning EPIPE
// into FDChannel's error path. Pty writes fail with EIO and never signal,
// but the sidecar socket path needs this.
signal(SIGPIPE, SIG_IGN)

let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigTermSource.setEventHandler {
    Task {
        await daemon.stop()
    }
}
sigTermSource.resume()

let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigIntSource.setEventHandler {
    Task {
        await daemon.stop()
    }
}
sigIntSource.resume()

// Start the daemon
Task {
    do {
        try await daemon.start()
    } catch {
        logger.error("Fatal: \(error.localizedDescription, privacy: .public)")
        Foundation.exit(1)
    }
}

// Keep the process alive
dispatchMain()
