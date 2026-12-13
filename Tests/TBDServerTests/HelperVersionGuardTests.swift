import CryptoKit
import Foundation
import TBDKernel
import Testing

/// Pins TBD Server's sources to `HelperVersion.current`.
///
/// A helper version is installed once at `$TBD_HOME/helper/<version>/`, signed
/// there, and never rebuilt in place, and macOS keys a user's privacy and
/// local-network grants to that signed bundle. So a change to the helper's
/// sources that keeps the version number never reaches an installed machine,
/// and one that rebuilt a shipped version in place would cost every user their
/// grants. This test fails on any change to the sources until the version is
/// bumped and the new digest is pinned beside the old ones.
///
/// "The sources" are `Sources/TBDServer` plus the kernel files whose
/// declarations it uses (`kernelContractFiles`): a change to the launch
/// contract changes the helper's behavior as surely as a change to its own
/// files does.
@Suite("Helper version guard")
struct HelperVersionGuardTests {
    /// One digest per helper version, append-only. Each entry records the
    /// sources a shipped version was built from; editing one re-signs that
    /// version in place.
    static let pinned: [Int: String] = [1: "5583080f44e8fd1b36eb35ed9d43d54ec10d758c709ba872ffc1bf13634c4bac"]

    /// The helper's own directory. Every non-hidden regular file under it is
    /// hashed, as SwiftPM ignores hidden files too, so a `.DS_Store` or an
    /// editor's swap file leaves the digest alone.
    static let helperDirectory = "Sources/TBDServer"

    /// The `TBDKernel` files declaring what `Sources/TBDServer` uses, and
    /// nothing the helper does not:
    /// - `HelperLaunchJob.swift`: `HelperLaunchJob`, `HelperLaunchEnvironment`,
    ///   `LaunchctlResult`, `LaunchctlRunning` and `SystemLaunchctl`;
    /// - `BoundedRun.swift`: the bounded child run `SystemLaunchctl` uses;
    /// - `KernelPaths+TBDServer.swift`: the helper's paths;
    /// - `KernelPaths.swift`: `configDir`, which every helper path derives
    ///   from. `claudeHostHome` shares that file because
    ///   `no_home_relative_store_path` admits hand-composed store paths in it
    ///   alone; the holders directory lives in `KernelPaths+Holder.swift`, so
    ///   an edit to it leaves the digest alone;
    /// - `ProcessCoalition.swift`: `ProcessCoalition`.
    ///
    /// A new `TBDServer` use of another kernel file adds that file here
    /// (`Sources/TBDKernel/CLAUDE.md` says so). `HelperVersion.swift` is left
    /// out on purpose: it holds the key the pins are filed under, and bumping
    /// it is the remedy this test asks for.
    static let kernelContractFiles = [
        "Sources/TBDKernel/BoundedRun.swift",
        "Sources/TBDKernel/HelperLaunchJob.swift",
        "Sources/TBDKernel/KernelPaths+TBDServer.swift",
        "Sources/TBDKernel/KernelPaths.swift",
        "Sources/TBDKernel/ProcessCoalition.swift",
    ]

    @Test func theHelperSourcesMatchTheirVersion() throws {
        let files = try Self.hashedFiles()
        let digest = try Self.digest(of: files)
        #expect(Self.pinned[HelperVersion.current] == digest, """
            TBD Server's sources changed: bump HelperVersion.current in Sources/TBDKernel/HelperVersion.swift \
            and add [<new version>: "\(digest)"] to pinned. Editing an existing entry re-signs a shipped \
            version in place, and users lose their grants. Hashed files: \(files.joined(separator: ", "))
            """)
    }

    /// Every file the digest covers, as paths relative to the repository root,
    /// sorted.
    static func hashedFiles() throws -> [String] {
        let helperFiles = try nonHiddenRegularFiles(under: helperDirectory)
        try #require(!helperFiles.isEmpty, "no files under \(helperDirectory)")
        return (helperFiles + kernelContractFiles).sorted()
    }

    /// SHA-256 over `files` in order, each fed as `relativePath + "\0" +
    /// bytes + "\0"`; lowercase hex. A missing file throws.
    static func digest(of files: [String]) throws -> String {
        let root = repositoryRoot()
        var hasher = SHA256()
        for relativePath in files {
            hasher.update(data: Data(relativePath.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: try Data(contentsOf: root.appendingPathComponent(relativePath)))
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The repository-relative paths of every regular file under
    /// `relativeDirectory`, skipping hidden files and directories.
    private static func nonHiddenRegularFiles(under relativeDirectory: String) throws -> [String] {
        let root = repositoryRoot()
        let directory = root.appendingPathComponent(relativeDirectory, isDirectory: true)
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: directory.path])
        }
        var paths: [String] = []
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            try #require(path.hasPrefix(base), "\(path) is not under \(base)")
            paths.append(String(path.dropFirst(base.count)))
        }
        return paths
    }

    /// This file's checkout: three levels above this file, which sits in
    /// `Tests/TBDServerTests/`.
    private static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
