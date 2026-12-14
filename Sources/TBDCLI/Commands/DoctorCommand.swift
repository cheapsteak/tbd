import ArgumentParser
import Foundation
import TBDShared

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check Downloads access, and diagnose and repair the tbd CLI install",
        discussion: """
        Runs two checks.

        Downloads access: in a TBD terminal, lists ~/Downloads to see whether
        macOS lets programs in TBD terminals read it. If you have not answered
        the Downloads prompt yet, macOS may ask while this runs. When access is
        denied, prints how to turn it on in System Settings and exits 6, unless
        the CLI install check also fails: its exit code, 2 to 5, takes
        precedence. Outside a TBD terminal this check is skipped.

        CLI install: verifies that ~/.local/bin/tbd is a hard link to the
        TBDCLI binary sibling to the running daemon. Repairs a missing, stale,
        or legacy symlink install in place. Use --dry-run to inspect without
        writing.

        Hard links require the install path and the source binary to be on the
        same filesystem. If they aren't (e.g. your project lives on a separate
        volume from your home directory), repair will fail with a cross-device
        error and you'll need to move the project or change the install location.

        `tbd doctor sessions` reports whether each live session is protected
        from a GUI app quitting, and what sessions can reach under macOS privacy.
        """,
        subcommands: [DoctorSessionsCommand.self]
    )

    @Flag(name: .long, help: "Inspect only; do not modify anything")
    var dryRun = false

    mutating func run() async throws {
        // Runs first and needs no daemon, so an unreachable daemon does not
        // hide it. It only reads, so it runs under --dry-run too.
        let downloadsPath = NSHomeDirectory() + "/Downloads"
        let environment = ProcessInfo.processInfo.environment
        let downloads = DownloadsAccessCheck.run(
            environment: environment,
            downloadsPath: downloadsPath,
            beforeListing: {
                print(DownloadsAccessCheck.promptNotice)
                fflush(stdout)
            },
            list: DownloadsAccessCheck.listDirectory
        )
        for line in DownloadsAccessCheck.lines(
            for: downloads, downloadsPath: downloadsPath,
            helperLaunch: DownloadsAccessCheck.isHelperLaunch(environment)
        ) {
            print(line)
        }

        // The CLI install's exit codes, 2 to 5, win over Downloads'.
        try await checkCLIInstall()

        if let code = DownloadsAccessCheck.failureExitCode(for: downloads) {
            throw ExitCode(code)
        }
    }

    /// Checks, and unless --dry-run repairs, the ~/.local/bin/tbd hard link.
    /// Throws `ExitCode` 2 to 5 on failure.
    private func checkCLIInstall() async throws {
        let client = SocketClient()
        let status: DaemonStatusResult
        do {
            status = try client.call(
                method: RPCMethod.daemonStatus,
                resultType: DaemonStatusResult.self
            )
        } catch {
            print("error: cannot reach TBD daemon: \(error)")
            throw ExitCode(2)
        }

        guard let daemonExec = status.executablePath, !daemonExec.isEmpty else {
            print("error: daemon did not report executablePath (older daemon? run scripts/restart.sh)")
            throw ExitCode(2)
        }

        let expected = CLIInstaller.cliPath(forDaemonExecutable: daemonExec)
        let installer = CLIInstaller()
        let state = installer.currentState(expectedTarget: expected)

        print("Daemon executable:   \(daemonExec)")
        print("Expected TBDCLI:     \(expected)")
        print("Install path:        \(installer.installPath)")

        let daemonSiblingExists = FileManager.default.fileExists(atPath: expected)
        if !daemonSiblingExists {
            print("Status:              ERROR — expected TBDCLI binary does not exist at \(expected)")
            print("                     The running daemon's worktree may have been deleted.")
            print("                     Run scripts/restart.sh from a live worktree, then re-run `tbd doctor`.")
            throw ExitCode(3)
        }

        switch state {
        case .installed(let target):
            print("Status:              OK (hard link -> \(target))")
            return
        case .notInstalled:
            print("Status:              NOT INSTALLED")
        case .stale(let current):
            print("Status:              STALE (current -> \(current))")
        case .unexpectedFileType:
            // install() refuses to recursively delete a directory, and other
            // non-file entries (sockets, devices) are unsafe to clobber blind.
            // Surface a clear next step instead of letting install() throw a
            // low-level error that looks like a partial repair.
            print("Status:              UNEXPECTED FILE TYPE — a directory or other non-file occupies \(installer.installPath)")
            print("                     Remove it manually and re-run `tbd doctor`.")
            throw ExitCode(5)
        }

        if dryRun {
            print("--dry-run: would install hard link -> \(expected)")
            return
        }

        do {
            let result = try await installer.install(target: expected)
            print("Repaired: \(result.installPath) -> \(result.target)")
            if !result.onPath {
                if let rc = result.suggestedShellRC, let line = result.exportLine {
                    print("Note: \(rc.replacingOccurrences(of: "~", with: NSHomeDirectory()))'s PATH does not include \((result.installPath as NSString).deletingLastPathComponent).")
                    print("      Add to \(rc):  \(line)")
                }
            }
        } catch {
            print("error: install failed: \(error.localizedDescription)")
            throw ExitCode(4)
        }
    }
}
