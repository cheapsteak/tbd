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
case .launch:
    writeStandardError("TBDServer: --launch is not built yet\n")
    exit(1)
case .job:
    writeStandardError("TBDServer: --job is not built yet\n")
    exit(1)
case .serve:
    writeStandardError("TBDServer: --serve is not built yet\n")
    exit(1)
}
