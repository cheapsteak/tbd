import CryptoKit
import Foundation
import TBDKernel
import Testing

/// Pins `Sources/TBDServer` to `HelperVersion.current`.
///
/// A helper version is installed once at `$TBD_HOME/helper/<version>/`, signed
/// there, and never rebuilt in place, and macOS keys a user's privacy and
/// local-network grants to that signed bundle. So a change to the helper's
/// sources that keeps the version number never reaches an installed machine,
/// and one that rebuilt a shipped version in place would cost every user their
/// grants. This test fails on any change to the sources until the version is
/// bumped and the new digest is pinned beside the old ones.
@Suite("Helper version guard")
struct HelperVersionGuardTests {
    /// One digest per helper version, append-only. Each entry records the
    /// sources a shipped version was built from; editing one re-signs that
    /// version in place.
    static let pinned: [Int: String] = [1: "54454cbe6ade770e998930e4061f8b7bb04cf1c8830a5fcf93c2a0b7631569f9"]

    @Test func theHelperSourcesMatchTheirVersion() throws {
        let digest = try Self.sourcesDigest()
        #expect(Self.pinned[HelperVersion.current] == digest, "Sources/TBDServer changed: bump HelperVersion.current in Sources/TBDKernel/HelperVersion.swift and add [<new version>: \"\(digest)\"] to pinned. Editing an existing entry re-signs a shipped version in place, and users lose their grants.")
    }

    /// SHA-256 over every regular file under `Sources/TBDServer`, sorted by
    /// path relative to that directory, each fed as
    /// `relativePath + "\0" + bytes + "\0"`; lowercase hex.
    static func sourcesDigest() throws -> String {
        let directory = repositoryRoot().appendingPathComponent("Sources/TBDServer", isDirectory: true)
        let files = try regularFiles(under: directory)
        try #require(!files.isEmpty, "no files under \(directory.path)")
        var hasher = SHA256()
        for relativePath in files {
            hasher.update(data: Data(relativePath.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: try Data(contentsOf: directory.appendingPathComponent(relativePath)))
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The relative paths of every regular file under `directory`, hidden ones
    /// included, sorted.
    private static func regularFiles(under directory: URL) throws -> [String] {
        let base = directory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: []) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: directory.path])
        }
        var paths: [String] = []
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            try #require(path.hasPrefix(base), "\(path) is not under \(base)")
            paths.append(String(path.dropFirst(base.count)))
        }
        return paths.sorted()
    }

    /// This file's checkout: two directories above `Tests/TBDServerTests/`.
    private static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
