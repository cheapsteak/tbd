import Darwin
import Foundation
import TBDKernel

// TBDServer — the helper app that launches the daemon outside any GUI app's
// coalition. See ServerMode for the argument grammar.
//
// Exit codes: 0 ok, 1 a mode failed, 2 usage. Diagnostics go to stderr rather
// than `print()`, which `no_print_in_sources` forbids in this target;
// `--helper-version` writes its answer to stdout the same way.

func writeStandardError(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

let mode: ServerMode
do {
    mode = try ServerMode.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    writeStandardError("TBDServer: \(error.localizedDescription)\n")
    writeStandardError(ServerMode.usage)
    exit(2)
}

switch mode {
case .helperVersion:
    FileHandle.standardOutput.write(Data("\(HelperVersion.current)\n".utf8))
    exit(0)
case .launch(let daemonPath, let logPath):
    // The job runs this same executable as `--job`. Inside the bundle that is
    // `Contents/MacOS/TBDServer`; in a bare SwiftPM build, the binary itself.
    guard let helperExecutable = Bundle.main.executablePath else {
        writeStandardError("TBDServer: cannot find its own executable\n")
        exit(1)
    }
    let command = LaunchCommand(
        daemonPath: daemonPath,
        logPath: logPath,
        environment: ProcessInfo.processInfo.environment,
        helperExecutable: helperExecutable,
        processContext: JobPlist.currentProcessContext()
    )
    switch await command.run() {
    case .launched(let pid):
        FileHandle.standardOutput.write(Data("\(pid)\n".utf8))
        exit(0)
    case .failed(let reason):
        writeStandardError("TBDServer: \(reason)\n")
        exit(1)
    }
case .job(let launchDirectory, let daemonPath, let logPath):
    // `--serve` is this same executable, like `--job` itself.
    guard let helperExecutable = Bundle.main.executablePath else {
        exit(JobCommand.fail("TBD Server cannot find its own executable", launchDirectory: launchDirectory))
    }
    exit(JobCommand.run(launchDirectory: launchDirectory, daemonPath: daemonPath, logPath: logPath,
                        helperExecutable: helperExecutable))
case .serve(let launchDirectory, let daemonPath, let logPath):
    exit(await ServeCommand.run(launchDirectory: launchDirectory, daemonPath: daemonPath, logPath: logPath))
}
