import Darwin
import Foundation
import TBDKernel
import Testing
import TestSupport
@testable import TBDServer

/// The permission bits of `path`, or nil when it cannot be stat'ed.
func permissionBits(_ path: String) -> mode_t? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

/// No test here changes the process umask: every suite in the process shares
/// it, so the modes asserted are the ones the code sets with `chmod`/`fchmod`.
@Suite("Launch directory")
struct LaunchDirectoryTests {
    /// A fresh scratch root holding a not-yet-created `launches` directory.
    struct Scratch {
        let root: URL
        var launches: URL { root.appendingPathComponent("launches", isDirectory: true) }

        init() throws {
            root = URL(fileURLWithPath: fencedScratchRoot(prefix: "tbdsd"), isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func theDirectoryAndItsFilesArePrivate() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try LaunchDirectory.create(id: UUID(), in: scratch.launches)
        #expect(permissionBits(directory.path) == 0o700)

        try LaunchDirectory.writeJobPlist(Data("<plist/>".utf8), in: directory)
        #expect(permissionBits(directory.appendingPathComponent("job.plist").path) == 0o600)

        #expect(LaunchDirectory.claim(in: directory) == .claimed)
        #expect(permissionBits(directory.appendingPathComponent("claim").path) == 0o600)

        try LaunchDirectory.writePid(4242, in: directory)
        #expect(permissionBits(directory.appendingPathComponent("pid").path) == 0o600)
    }

    @Test func theDirectoryIsNamedForTheLaunch() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let id = UUID()
        let directory = try LaunchDirectory.create(id: id, in: scratch.launches)
        // OrphanGC pairs a directory with its job as `daemonLabelPrefix + <dirname>`,
        // and the label carries `uuidString`.
        #expect(directory.lastPathComponent == id.uuidString)
        #expect(directory.deletingLastPathComponent().path == scratch.launches.path)
    }

    @Test func writePidLeavesOnlyThePidFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try LaunchDirectory.create(id: UUID(), in: scratch.launches)
        #expect(LaunchDirectory.readPid(in: directory) == nil)

        try LaunchDirectory.writePid(4242, in: directory)
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(entries == ["pid"])
        #expect(LaunchDirectory.readPid(in: directory) == .pid(4242))
    }

    @Test func writeErrorReadsAsItsReason() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try LaunchDirectory.create(id: UUID(), in: scratch.launches)
        try LaunchDirectory.writeError("posix_spawn failed", in: directory)
        #expect(LaunchDirectory.readPid(in: directory) == .error("posix_spawn failed"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["pid"])
    }

    @Test(arguments: ["", "12x", "0"])
    func malformedContentsParseAsMalformed(_ text: String) {
        #expect(PidFileContents.parse(text) == .malformed)
    }

    @Test func theClaimGoesToOneSide() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let directory = try LaunchDirectory.create(id: UUID(), in: scratch.launches)
        #expect(LaunchDirectory.claim(in: directory) == .claimed)
        #expect(LaunchDirectory.claim(in: directory) == .alreadyClaimed)

        try FileManager.default.removeItem(at: directory)
        #expect(LaunchDirectory.claim(in: directory) == .directoryGone)
    }
}
