import Darwin
import Foundation
import TBDKernel

/// `tbd doctor`'s check that programs in a TBD terminal can read `~/Downloads`.
///
/// macOS charges protected-folder access for every program in a TBD terminal
/// to the app that started the TBD daemon, normally TBD, or to TBD Server when
/// the daemon was launched through it. No public API reads that grant, so the
/// check lists the folder and sees whether macOS refuses.
/// The `tbd` process is charged the same way as an agent only inside a TBD
/// terminal, so the check runs only there (`TBD_WORKTREE_ID` is set).
/// Elsewhere it never touches the folder: that would test, and could prompt
/// for, another app's grant.
///
/// The environment, the path and the listing function are parameters, so
/// tests drive every branch without touching a real folder.
/// Design: docs/specs/2026-12-11-downloads-folder-access-design.md.
enum DownloadsAccessCheck {
    enum Outcome: Equatable {
        /// The listing succeeded.
        case ok
        /// The listing failed with `EPERM`: macOS privacy controls refused it, or a sandbox around this process did.
        case denied
        /// There is no folder at the path (`ENOENT`).
        case noFolder
        /// Any other error, carried as its message.
        case unknown(String)
        /// Not in a TBD terminal, so the folder was not tried.
        case skipped
    }

    /// The System Settings page that lists Files and Folders grants.
    static let settingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"

    /// Printed just before the listing, so a prompt that appears has a
    /// visible cause.
    static let promptNotice =
        "Checking Downloads access. If macOS asks now whether to allow it, click Allow."

    /// The exit status doctor uses when Downloads is denied.
    static let deniedExitCode: Int32 = 6

    /// Matches the `Label:` column of doctor's other lines.
    private static let label = "Downloads access:    "
    private static let indent = String(repeating: " ", count: label.count)

    /// Whether `environment` is a TBD terminal's.
    static func isTBDTerminal(_ environment: [String: String]) -> Bool {
        guard let worktreeID = environment["TBD_WORKTREE_ID"] else { return false }
        return !worktreeID.isEmpty
    }

    /// Whether the daemon that started this terminal's session was launched
    /// through TBD Server, which then holds the session's grants. Such a
    /// daemon runs with `TBD_LAUNCH_MODE=helper`, and every session it starts
    /// inherits it; a direct launch removes it. A session keeps its launch
    /// across a handover, and so does its environment.
    static func isHelperLaunch(_ environment: [String: String]) -> Bool {
        environment[HelperLaunchEnvironment.mode] == HelperLaunchEnvironment.helperModeValue
    }

    /// Run the check. `list` gets `downloadsPath` and returns 0 on success or
    /// an `errno`. `beforeListing` runs just before `list`; neither runs
    /// outside a TBD terminal.
    static func run(
        environment: [String: String],
        downloadsPath: String,
        beforeListing: () -> Void = {},
        list: (String) -> Int32
    ) -> Outcome {
        guard isTBDTerminal(environment) else { return .skipped }
        beforeListing()
        switch list(downloadsPath) {
        case 0:
            return .ok
        case EPERM:
            return .denied
        case ENOENT:
            return .noFolder
        case let code:
            return .unknown(String(cString: strerror(code)))
        }
    }

    /// Doctor's output for `outcome`, in its `Label:    value` layout, with
    /// continuation lines starting at the value column. `helperLaunch` names
    /// TBD Server as the app holding the grant (`isHelperLaunch`).
    static func lines(for outcome: Outcome, downloadsPath: String, helperLaunch: Bool) -> [String] {
        switch outcome {
        case .ok:
            return [label + "OK"]
        case .denied:
            let grantHolder = helperLaunch
                ? [
                    indent + "under TBD Server, the app that launched the TBD daemon for this terminal, in",
                ]
                : [
                    indent + "under the app that started the TBD daemon (TBD, or the terminal app that ran",
                    indent + "scripts/restart.sh or tbd update) in",
                ]
            return [
                label + "DENIED — listing \(downloadsPath) failed: Operation not permitted.",
                indent + "Usually macOS privacy controls refused it. To fix it, turn on Downloads Folder",
            ] + grantHolder + [
                indent + "System Settings > Privacy & Security > Files and Folders.",
                indent + "To open that page, paste this line:",
                indent + "open \"\(settingsURL)\"",
                indent + "A sandbox refuses the same way. If this ran in an agent's sandboxed shell,",
                indent + "run `tbd doctor` in a TBD terminal's own shell to be sure.",
            ]
        case .noFolder:
            return [label + "NO FOLDER — there is no folder at \(downloadsPath) to check."]
        case .unknown(let message):
            return [label + "UNKNOWN — could not list \(downloadsPath): \(message)"]
        case .skipped:
            return [
                label + "SKIPPED — this is not a TBD terminal.",
                indent + "Run `tbd doctor` in a TBD terminal to check it.",
            ]
        }
    }

    /// The exit status `outcome` asks for, or nil when it is not a failure.
    static func failureExitCode(for outcome: Outcome) -> Int32? {
        outcome == .denied ? deniedExitCode : nil
    }

    /// Open `path` and read one entry. Returns 0 on success or the `errno` of
    /// the call that failed. A directory with no entries is a success.
    static func listDirectory(_ path: String) -> Int32 {
        guard let directory = opendir(path) else { return errno }
        defer { closedir(directory) }
        errno = 0
        return readdir(directory) == nil ? errno : 0
    }
}
