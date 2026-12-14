import Foundation
import Testing
@testable import TBDServer

@Suite("Server mode")
struct ServerModeTests {
    @Test func parsesLaunch() throws {
        let mode = try ServerMode.parse(["--launch", "/x/TBDDaemon", "/tmp/tbdd.log"])
        #expect(mode == .launch(daemonPath: "/x/TBDDaemon", logPath: "/tmp/tbdd.log"))
    }

    @Test func parsesJob() throws {
        let mode = try ServerMode.parse(["--job", "/acme/dir", "/x/TBDDaemon", "/tmp/tbdd.log"])
        #expect(mode == .job(launchDirectory: "/acme/dir", daemonPath: "/x/TBDDaemon", logPath: "/tmp/tbdd.log"))
    }

    @Test func parsesServe() throws {
        let mode = try ServerMode.parse(["--serve", "/acme/dir", "/x/TBDDaemon", "/tmp/tbdd.log"])
        #expect(mode == .serve(launchDirectory: "/acme/dir", daemonPath: "/x/TBDDaemon", logPath: "/tmp/tbdd.log"))
    }

    @Test func parsesHelperVersion() throws {
        #expect(try ServerMode.parse(["--helper-version"]) == .helperVersion)
    }

    @Test(arguments: [
        [],
        ["--launch", "/x"],
        ["--tbd-release-smoke-invalid-argument"],
        ["--launch", "a", "b", "c"],
    ] as [[String]])
    func rejectsMalformedArguments(arguments: [String]) {
        #expect(throws: ServerUsageError.self) {
            try ServerMode.parse(arguments)
        }
    }

    @Test func infoPlistNamesTheBundle() throws {
        let plist = try Self.plist(at: "Sources/TBDServer/Info.plist")
        #expect(plist["CFBundleIdentifier"] as? String == "com.github.cheapsteak.tbd.server")
        #expect(plist["LSUIElement"] as? Bool == true)
        #expect(plist["CFBundleExecutable"] as? String == "TBDServer")
        #expect(!((plist["NSLocalNetworkUsageDescription"] as? String) ?? "").isEmpty)
        // TBD Server is the responsible app for every session's microphone
        // request, and macOS denies one silently without this key.
        #expect(!((plist["NSMicrophoneUsageDescription"] as? String) ?? "").isEmpty)
    }

    /// Under a helper launch TBD Server is the responsible app for every
    /// session, so the prompts for the protected folders and the microphone
    /// name it, and say why in the same words TBD.app's do.
    @Test func infoPlistCarriesTBDAppsPurposeStrings() throws {
        let server = try Self.plist(at: "Sources/TBDServer/Info.plist")
        let app = try Self.plist(at: "Resources/TBDApp.Info.plist")
        for key in [
            "NSDesktopFolderUsageDescription",
            "NSDocumentsFolderUsageDescription",
            "NSDownloadsFolderUsageDescription",
            "NSMicrophoneUsageDescription",
        ] {
            let appString = try #require(app[key] as? String, "TBDApp.Info.plist has no \(key)")
            #expect(!appString.isEmpty)
            #expect(server[key] as? String == appString, "\(key) differs from TBD.app's")
        }
    }

    private static func plist(at relativePath: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        return try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
    }
}
