import Foundation
import Testing

@testable import TBDCLI

/// Records what the injected closures saw, in order. A class so that the
/// notice closure and the listing closure can append to one log.
private final class CallLog {
    var entries: [String] = []
}

/// Tier 1, except the three real-lister tests at the end, which are tier 2:
/// they list temp folders on the real filesystem. Everything else drives the
/// check through an injected environment and listing function.
@Suite("DownloadsAccessCheck")
struct DownloadsAccessCheckTests {
    private static let downloadsPath = "/Users/me/Downloads"
    private static let tbdTerminal = ["TBD_WORKTREE_ID": "00000000-0000-0000-0000-000000000001"]
    private static let settingsLink =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
    /// The width of doctor's `Label:` column, where every value starts.
    private static let valueColumn = String(repeating: " ", count: 21)

    /// Run the check in a TBD terminal with a lister that returns `code`.
    private static func outcome(listing code: Int32) -> DownloadsAccessCheck.Outcome {
        DownloadsAccessCheck.run(
            environment: tbdTerminal,
            downloadsPath: downloadsPath,
            list: { _ in code }
        )
    }

    // MARK: - The TBD terminal gate

    @Test func outsideATBDTerminalItSkipsAndNeverLists() {
        let log = CallLog()
        let outcome = DownloadsAccessCheck.run(
            environment: ["HOME": "/Users/me", "TERM": "xterm-256color"],
            downloadsPath: Self.downloadsPath,
            beforeListing: { log.entries.append("notice") },
            list: { path in
                log.entries.append("list \(path)")
                return 0
            }
        )
        #expect(outcome == .skipped)
        #expect(log.entries.isEmpty)
    }

    @Test func anEmptyWorktreeIDCountsAsOutsideATBDTerminal() {
        let log = CallLog()
        let outcome = DownloadsAccessCheck.run(
            environment: ["TBD_WORKTREE_ID": ""],
            downloadsPath: Self.downloadsPath,
            list: { path in
                log.entries.append("list \(path)")
                return 0
            }
        )
        #expect(outcome == .skipped)
        #expect(log.entries.isEmpty)
    }

    @Test func inATBDTerminalItListsTheGivenPathOnce() {
        let log = CallLog()
        let outcome = DownloadsAccessCheck.run(
            environment: Self.tbdTerminal,
            downloadsPath: Self.downloadsPath,
            list: { path in
                log.entries.append("list \(path)")
                return 0
            }
        )
        #expect(outcome == .ok)
        #expect(log.entries == ["list \(Self.downloadsPath)"])
    }

    @Test func theNoticeComesBeforeTheListing() {
        let log = CallLog()
        _ = DownloadsAccessCheck.run(
            environment: Self.tbdTerminal,
            downloadsPath: Self.downloadsPath,
            beforeListing: { log.entries.append("notice") },
            list: { path in
                log.entries.append("list \(path)")
                return 0
            }
        )
        #expect(log.entries == ["notice", "list \(Self.downloadsPath)"])
    }

    // MARK: - Mapping the listing's result

    @Test func successIsOK() {
        #expect(Self.outcome(listing: 0) == .ok)
    }

    @Test func epermIsDenied() {
        #expect(Self.outcome(listing: EPERM) == .denied)
    }

    @Test func enoentIsNoFolder() {
        #expect(Self.outcome(listing: ENOENT) == .noFolder)
    }

    /// `EACCES` comes from ordinary file permissions, not from macOS privacy
    /// controls, so it must not read as DENIED.
    @Test func eaccesIsUnknownWithItsMessage() {
        let expected = String(cString: strerror(EACCES))
        #expect(Self.outcome(listing: EACCES) == .unknown(expected))
    }

    // MARK: - Output lines

    @Test func okIsOneLine() {
        let lines = DownloadsAccessCheck.lines(for: .ok, downloadsPath: Self.downloadsPath, helperLaunch: false)
        #expect(lines == ["Downloads access:    OK"])
    }

    @Test(arguments: [false, true])
    func deniedLinesGiveTheFixAndTheDeepLink(helperLaunch: Bool) throws {
        let lines = DownloadsAccessCheck.lines(
            for: .denied, downloadsPath: Self.downloadsPath, helperLaunch: helperLaunch)
        let first = try #require(lines.first)
        #expect(first.hasPrefix("Downloads access:    DENIED"))

        let text = lines.joined(separator: "\n")
        #expect(text.contains(Self.settingsLink))
        #expect(text.contains("Files and Folders"))
        #expect(text.contains("Downloads Folder"))
        #expect(text.contains("sandbox"))

        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(trimmed.contains("open \"\(Self.settingsLink)\""))
    }

    /// A direct launch charges the app that started the daemon; a helper
    /// launch charges TBD Server, whatever started it.
    @Test func deniedLinesNameTheAppHoldingTheGrant() {
        let direct = DownloadsAccessCheck.lines(
            for: .denied, downloadsPath: Self.downloadsPath, helperLaunch: false).joined(separator: "\n")
        #expect(direct.contains("under the app that started the TBD daemon (TBD, or the terminal app that ran"))
        #expect(!direct.contains("TBD Server"))

        let helper = DownloadsAccessCheck.lines(
            for: .denied, downloadsPath: Self.downloadsPath, helperLaunch: true).joined(separator: "\n")
        #expect(helper.contains("under TBD Server, the app that launched the TBD daemon for this terminal, in"))
        #expect(!helper.contains("started the TBD daemon"))
    }

    @Test func aHelperLaunchIsReadFromTheSessionsEnvironment() {
        #expect(DownloadsAccessCheck.isHelperLaunch(["TBD_LAUNCH_MODE": "helper"]))
        #expect(!DownloadsAccessCheck.isHelperLaunch([:]))
        #expect(!DownloadsAccessCheck.isHelperLaunch(["TBD_LAUNCH_MODE": "direct"]))
        #expect(!DownloadsAccessCheck.isHelperLaunch(["TBD_LAUNCH_FALLBACK_REASON": "TBD Server is not installed"]))
    }

    @Test func noFolderNamesThePath() {
        let lines = DownloadsAccessCheck.lines(for: .noFolder, downloadsPath: Self.downloadsPath, helperLaunch: false)
        let text = lines.joined(separator: "\n")
        #expect(text.hasPrefix("Downloads access:    NO FOLDER"))
        #expect(text.contains(Self.downloadsPath))
    }

    @Test func unknownCarriesTheMessage() {
        let lines = DownloadsAccessCheck.lines(
            for: .unknown("Permission denied"),
            downloadsPath: Self.downloadsPath,
            helperLaunch: false
        )
        let text = lines.joined(separator: "\n")
        #expect(text.hasPrefix("Downloads access:    UNKNOWN"))
        #expect(text.contains("Permission denied"))
        #expect(text.contains(Self.downloadsPath))
    }

    @Test func skippedSaysWhereToRunIt() {
        let lines = DownloadsAccessCheck.lines(for: .skipped, downloadsPath: Self.downloadsPath, helperLaunch: false)
        let text = lines.joined(separator: "\n")
        #expect(text.hasPrefix("Downloads access:    SKIPPED"))
        #expect(text.contains("Run `tbd doctor` in a TBD terminal"))
    }

    @Test func continuationLinesStartAtTheValueColumn() {
        let outcomes: [DownloadsAccessCheck.Outcome] = [.ok, .denied, .noFolder, .unknown("x"), .skipped]
        for outcome in outcomes {
            for helperLaunch in [false, true] {
                let lines = DownloadsAccessCheck.lines(
                    for: outcome, downloadsPath: Self.downloadsPath, helperLaunch: helperLaunch)
                for line in lines.dropFirst() {
                    #expect(line.hasPrefix(Self.valueColumn), "\(outcome), helper \(helperLaunch): \(line)")
                }
            }
        }
    }

    // MARK: - Exit status

    @Test func onlyDeniedAsksForExit6() {
        #expect(DownloadsAccessCheck.failureExitCode(for: .denied) == 6)
        let others: [DownloadsAccessCheck.Outcome] = [.ok, .noFolder, .unknown("x"), .skipped]
        for outcome in others {
            #expect(DownloadsAccessCheck.failureExitCode(for: outcome) == nil, "\(outcome)")
        }
    }

    // MARK: - The real lister, on folders macOS does not protect (tier 2)

    @Test func theRealListerSucceedsOnAFolderWithAFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("file.txt"))

        #expect(DownloadsAccessCheck.listDirectory(dir.path) == 0)
    }

    @Test func theRealListerSucceedsOnAnEmptyFolder() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(DownloadsAccessCheck.listDirectory(dir.path) == 0)
    }

    @Test func theRealListerReportsAMissingFolderAsENOENT() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads-check-missing-\(UUID().uuidString)")
        #expect(DownloadsAccessCheck.listDirectory(missing.path) == ENOENT)
    }
}
