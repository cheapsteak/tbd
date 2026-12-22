import Testing
import Foundation
@testable import TBDDaemonLib
import TestSupport

/// Unit tests for the copy-if-newer transcript sync unit. Pure temp-dir
/// filesystem tests — no TBD_HOME, no ~/.claude, no daemon state.
@Suite("TranscriptProjectDirSync", .clockDriven)
struct TranscriptProjectDirSyncTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, to url: URL, mtime: Date? = nil) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if let mtime {
            try FileManager.default.setAttributes(
                [.modificationDate: mtime], ofItemAtPath: url.path)
        }
    }

    private func contents(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    /// Every name in `dir`, hidden ones included, so a stray temporary shows.
    private func entries(of dir: URL) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private func message(_ uuid: String) -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","message":{"content":"text"}}"# + "\n"
    }

    private func metadata(_ title: String) -> String {
        #"{"type":"custom-title","customTitle":"\#(title)"}"# + "\n"
    }

    private var stale: Date { Date(timeIntervalSinceNow: -600) }

    // MARK: - derivedProjectDir

    @Test func derivedProjectDirMungesSlashesAndDots() throws {
        let root = URL(fileURLWithPath: "/tmp/projects", isDirectory: true)
        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: "/Users/dev/my.app/wt", projectsRoot: root)
        #expect(derived.lastPathComponent == "-Users-dev-my-app-wt")
        #expect(derived.deletingLastPathComponent().path == "/tmp/projects")
    }

    // MARK: - copyIfNewer

    @Test func copyIfNewerCopiesWhenDestinationMissing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.jsonl")
        let dest = dir.appendingPathComponent("dst/a.jsonl")
        try write("hello", to: source)

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .copied)
        #expect(contents(dest) == "hello")
    }

    /// A file that is no transcript goes by mtime alone, whatever it held.
    @Test func copyIfNewerOverwritesStalePlainFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.md")
        let dest = dir.appendingPathComponent("dst/a.md")
        try write("new content", to: source, mtime: Date())
        try write("old content", to: dest, mtime: Date(timeIntervalSinceNow: -600))

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .copied)
        #expect(contents(dest) == "new content")
        #expect(entries(of: dest.deletingLastPathComponent()) == ["a.md"])
    }

    @Test func copyIfNewerLeavesFresherDestinationIntact() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.jsonl")
        let dest = dir.appendingPathComponent("dst/a.jsonl")
        try write("stale snapshot", to: source, mtime: Date(timeIntervalSinceNow: -600))
        try write("fresher work", to: dest, mtime: Date())

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .fresh)
        #expect(contents(dest) == "fresher work")
    }

    @Test func copyIfNewerLeavesEquallyFreshDestinationIntact() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stamp = Date(timeIntervalSinceNow: -60)
        let source = dir.appendingPathComponent("src/a.jsonl")
        let dest = dir.appendingPathComponent("dst/a.jsonl")
        try write("source", to: source, mtime: stamp)
        try write("destination", to: dest, mtime: stamp)

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .fresh)
        #expect(contents(dest) == "destination")
    }

    @Test func copyIfNewerNoopsOnMissingSource() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/missing.jsonl")
        let dest = dir.appendingPathComponent("dst/missing.jsonl")

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .failed)
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }

    // MARK: - Transcript divergence

    /// Copies `source` over an older `destination`, both named `name`, and
    /// returns what the destination holds afterwards.
    private func destinationAfterCopy(
        name: String = "sess-1.jsonl", source: String, destination: String
    ) throws -> String? {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceURL = dir.appendingPathComponent("src/\(name)")
        let destinationURL = dir.appendingPathComponent("dst/\(name)")
        try write(source, to: sourceURL, mtime: Date())
        try write(destination, to: destinationURL, mtime: stale)
        TranscriptProjectDirSync.copyIfNewer(from: sourceURL, to: destinationURL)
        #expect(entries(of: destinationURL.deletingLastPathComponent()) == [name])
        return contents(destinationURL)
    }

    @Test func anEarlierCopyIsReplaced() throws {
        let source = message("u1") + metadata("t") + message("u2")
        #expect(try destinationAfterCopy(source: source, destination: message("u1")) == source)
        // Cut mid-record, as a copy that raced an append would be.
        #expect(try destinationAfterCopy(
            source: source, destination: message("u1") + #"{"type":"cus"#) == source)
    }

    @Test func aDivergedTranscriptIsKeptAlthoughOlder() throws {
        let diverged = message("u1") + message("new-path")
        #expect(try destinationAfterCopy(
            source: message("u1") + message("old-path-1") + message("old-path-2"),
            destination: diverged) == diverged)
    }

    @Test func metadataOnlyExtrasDoNotCountAsDivergence() throws {
        let source = message("u1") + message("u2") + message("u3")
        #expect(try destinationAfterCopy(
            source: source,
            destination: message("u1") + metadata("resumed") + message("u2")) == source)
    }

    /// Resuming in the new path and leaving without a prompt writes rows that
    /// carry a `uuid` and hold no conversation.
    @Test func bookkeepingRecordsWithAUUIDDoNotCountAsDivergence() throws {
        let source = message("u1") + message("u2")
        let bookkeeping = [
            #"{"type":"attachment","uuid":"h1","attachment":{"type":"hook_success","hookName":"SessionStart:resume","hookEvent":"SessionStart"}}"#,
            #"{"type":"attachment","uuid":"h2","attachment":{"type":"hook_additional_context","hookName":"SessionStart"}}"#,
            #"{"type":"system","subtype":"stop_hook_summary","uuid":"s1"}"#,
            #"{"type":"system","subtype":"turn_duration","uuid":"s2"}"#,
            #"{"type":"attachment","uuid":"h3","attachment":{"type":"async_hook_response","hookEvent":"SessionStart"}}"#,
            #"{"type":"system","subtype":"informational","uuid":"s3","content":"notice"}"#
        ]
        for record in bookkeeping {
            #expect(try destinationAfterCopy(
                source: source, destination: message("u1") + record + "\n") == source)
        }
    }

    @Test func otherAttachmentAndSystemRecordsCountAsConversation() throws {
        let records = [
            #"{"type":"attachment","uuid":"q1","attachment":{"type":"queued_command","prompt":"typed"}}"#,
            #"{"type":"system","subtype":"compact_boundary","uuid":"s1"}"#,
            #"{"type":"system","subtype":"not_yet_known","uuid":"s2"}"#
        ]
        for record in records {
            let destination = message("u1") + record + "\n"
            #expect(try destinationAfterCopy(
                source: message("u1") + message("u2"), destination: destination) == destination)
        }
    }

    /// A line longer than the read chunk is still one record.
    @Test func aRecordSpanningReadChunksIsCompared() throws {
        let padding = String(repeating: "x", count: 3 << 20)
        let long = #"{"padding":"\#(padding)","uuid":"long"}"# + "\n"
        let source = message("u1") + long + message("u2")
        #expect(try destinationAfterCopy(
            source: source, destination: metadata("first") + long) == source)
        let diverged = metadata("first") + long
        #expect(try destinationAfterCopy(
            source: message("u1") + message("u2"), destination: diverged) == diverged)
    }

    @Test func anUnparseableExtraLineKeepsTheDestination() throws {
        let destination = metadata("t") + "not json\n"
        #expect(try destinationAfterCopy(
            source: message("u1"), destination: destination) == destination)
        let source = message("u1") + "not json\n"
        #expect(try destinationAfterCopy(source: source, destination: destination) == source)
    }

    @Test func anUnreadableDestinationTranscriptIsKept() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.jsonl")
        let dest = dir.appendingPathComponent("dst/a.jsonl")
        try write(message("u1") + message("u2"), to: source, mtime: Date())
        try write(message("u1"), to: dest, mtime: stale)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dest.path)

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .failed)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        #expect(contents(dest) == message("u1"))
    }

    @Test func aDivergedSubagentTranscriptIsKept() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = dir.appendingPathComponent("old-slug", isDirectory: true)
        let destDir = dir.appendingPathComponent("new-slug", isDirectory: true)
        let agent = "sess-1/subagents/agent-x.jsonl"
        let jsonl = sourceDir.appendingPathComponent("sess-1.jsonl")
        try write(message("u1"), to: jsonl)
        try write(message("a1") + message("old-path"),
                  to: sourceDir.appendingPathComponent(agent), mtime: Date())
        let diverged = message("a1") + message("new-path")
        try write(diverged, to: destDir.appendingPathComponent(agent), mtime: stale)

        TranscriptProjectDirSync.syncSession(jsonl: jsonl, intoProjectDir: destDir)

        #expect(contents(destDir.appendingPathComponent("sess-1.jsonl")) == message("u1"))
        #expect(contents(destDir.appendingPathComponent(agent)) == diverged)
    }

    // MARK: - Failed replacement

    @Test func aFailedCopyLeavesTheDestination() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.md")
        let dest = dir.appendingPathComponent("dst/a.md")
        try write("new content", to: source, mtime: Date())
        try write("old content", to: dest, mtime: stale)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .failed)
        #expect(contents(dest) == "old content")
        #expect(entries(of: dest.deletingLastPathComponent()) == ["a.md"])
    }

    /// The copy succeeds and the rename fails: a file cannot replace a
    /// directory.
    @Test func aFailedRenameLeavesNoTemporaryFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.md")
        let dest = dir.appendingPathComponent("dst/a.md", isDirectory: true)
        try write("new content", to: source, mtime: Date())
        try write("inside", to: dest.appendingPathComponent("inner.txt"))
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: dest.path)

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest)

        #expect(verdict == .failed)
        #expect(contents(dest.appendingPathComponent("inner.txt")) == "inside")
        #expect(entries(of: dest.deletingLastPathComponent()) == ["a.md"])
    }

    // MARK: - Replacement

    @Test func aDestinationThatChangesDuringTheCopyIsKept() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.jsonl")
        let dest = dir.appendingPathComponent("dst/a.jsonl")
        try write(message("u1") + message("u2"), to: source, mtime: Date())
        try write(message("u1"), to: dest, mtime: stale)
        let grown = message("u1") + message("live")

        let verdict = TranscriptProjectDirSync.copyIfNewer(from: source, to: dest) {
            try? grown.write(to: dest, atomically: false, encoding: .utf8)
        }

        #expect(verdict == .failed)
        #expect(contents(dest) == grown)
        #expect(entries(of: dest.deletingLastPathComponent()) == ["a.jsonl"])
    }

    @Test func aReplacedMirrorStaysPrivate() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("src/a.jsonl")
        let dest = dir.appendingPathComponent("dst/a.jsonl")
        try write(message("u1") + message("u2"), to: source, mtime: Date())
        try write(message("u1"), to: dest, mtime: stale)
        for url in [source, dest] {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        #expect(TranscriptProjectDirSync.copyIfNewer(from: source, to: dest) == .copied)

        let attributes = try FileManager.default.attributesOfItem(atPath: dest.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    /// A daemon killed between the copy and the rename leaves its temporary
    /// file; the next sync into the directory removes it, even one that copies
    /// nothing. One whose process still runs belongs to a sync in progress.
    @Test func aSyncRemovesTemporariesOfDeadProcessesOnly() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let jsonl = dir.appendingPathComponent("src/sess-1.jsonl")
        let subagents = "sess-1/subagents"
        let destDir = dir.appendingPathComponent("dst", isDirectory: true)
        let destSubagents = destDir.appendingPathComponent(subagents, isDirectory: true)
        let prefix = TranscriptProjectDirSync.temporaryPrefix
        // Above any pid the kernel hands out.
        let dead = "\(prefix)\(Int32.max)-x"
        let live = "\(prefix)\(getpid())-x"
        try write(message("u1"), to: jsonl)
        try write(message("a1"), to: jsonl.deletingLastPathComponent()
            .appendingPathComponent("\(subagents)/agent-x.jsonl"))
        TranscriptProjectDirSync.syncSession(jsonl: jsonl, intoProjectDir: destDir)
        for directory in [destDir, destSubagents] {
            try write("stranded", to: directory.appendingPathComponent(dead))
            try write("in progress", to: directory.appendingPathComponent(live))
        }

        let verdict = TranscriptProjectDirSync.syncSession(jsonl: jsonl, intoProjectDir: destDir)

        #expect(verdict == .fresh)
        #expect(entries(of: destDir) == [live, "sess-1", "sess-1.jsonl"])
        #expect(entries(of: destSubagents) == [live, "agent-x.jsonl"])
    }

    @Test func aDirectorySyncSkipsTemporaries() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = dir.appendingPathComponent("src", isDirectory: true)
        let destDir = dir.appendingPathComponent("dst", isDirectory: true)
        try write("content", to: sourceDir.appendingPathComponent("a.md"))
        try write("partial", to: sourceDir.appendingPathComponent(
            "\(TranscriptProjectDirSync.temporaryPrefix)\(getpid())-x"))

        TranscriptProjectDirSync.syncDirectoryContents(from: sourceDir, to: destDir)

        #expect(entries(of: destDir) == ["a.md"])
    }

    // MARK: - Turn-end catch-up

    /// The first line to land can be metadata, so one growth does not end the
    /// catch-up; the bound does.
    @Test func catchUpCopiesEachGrowthAndThenStops() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("old-slug/sess-1.jsonl")
        let destDir = dir.appendingPathComponent("new-slug", isDirectory: true)
        let mirror = destDir.appendingPathComponent("sess-1.jsonl")
        try write(message("u1"), to: source, mtime: Date(timeIntervalSinceNow: -60))
        TranscriptProjectDirSync.syncSession(jsonl: source, intoProjectDir: destDir)
        let copiedSize = TranscriptProjectDirSync.transcriptSize(source)
        let interval = TranscriptProjectDirSync.catchUpInterval
        let clock = EventDrivenTestClock()

        let catchUp = Task {
            await TranscriptProjectDirSync.catchUpSession(
                jsonl: source, intoProjectDir: destDir, copiedSize: copiedSize, clock: clock)
        }

        // Each re-armed sleep means the look before it, copy included, is done.
        let withMetadata = message("u1") + metadata("t")
        try await clock.requireSleeperArmed()
        try write(withMetadata, to: source, mtime: Date(timeIntervalSinceNow: -40))
        try await clock.requireAdvanceWhenArmed(by: interval)
        try await clock.requireSleeperArmed()
        #expect(contents(mirror) == withMetadata)

        let withReply = withMetadata + message("reply")
        try write(withReply, to: source, mtime: Date(timeIntervalSinceNow: -20))
        try await clock.requireAdvanceWhenArmed(by: interval)
        try await clock.requireSleeperArmed()
        #expect(contents(mirror) == withReply)

        for _ in 2..<TranscriptProjectDirSync.catchUpAttempts {
            try await clock.requireAdvanceWhenArmed(by: interval)
        }
        #expect(await catchUp.value == TranscriptProjectDirSync.catchUpAttempts)
        #expect(!clock.hasSleeper)
    }

    /// Time is stepped until the catch-up ends, so one that failed to stop
    /// reports its extra looks here rather than hanging.
    @Test func catchUpStopsOnADivergedMirror() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("old-slug/sess-1.jsonl")
        let destDir = dir.appendingPathComponent("new-slug", isDirectory: true)
        let mirror = destDir.appendingPathComponent("sess-1.jsonl")
        let diverged = message("u1") + message("new-path")
        try write(message("u1") + message("old-path"), to: source, mtime: Date())
        try write(diverged, to: mirror, mtime: stale)
        let clock = EventDrivenTestClock()
        let looks = FireRecorder<Int>()

        let catchUp = Task {
            looks.record(await TranscriptProjectDirSync.catchUpSession(
                jsonl: source, intoProjectDir: destDir, copiedSize: nil, clock: clock))
        }
        defer { catchUp.cancel() }
        try await clock.advanceUntil(
            "the catch-up ends", by: TranscriptProjectDirSync.catchUpInterval,
            maxSteps: TranscriptProjectDirSync.catchUpAttempts
        ) { !looks.values.isEmpty }

        #expect(looks.values == [1])
        #expect(contents(mirror) == diverged)
    }

    /// The source does not grow between the failed look and the next.
    @Test func catchUpRetriesAFailedCopy() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("old-slug/sess-1.jsonl")
        let destDir = dir.appendingPathComponent("new-slug", isDirectory: true)
        let mirror = destDir.appendingPathComponent("sess-1.jsonl")
        try write(message("u1"), to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: source.path)
        let clock = EventDrivenTestClock()

        let catchUp = Task {
            await TranscriptProjectDirSync.catchUpSession(
                jsonl: source, intoProjectDir: destDir, copiedSize: nil, clock: clock)
        }
        defer { catchUp.cancel() }
        try await clock.requireAdvanceWhenArmed(by: TranscriptProjectDirSync.catchUpInterval)
        try await clock.requireSleeperArmed()
        #expect(contents(mirror) == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        try await clock.requireAdvanceWhenArmed(by: TranscriptProjectDirSync.catchUpInterval)
        try await clock.requireSleeperArmed()
        #expect(contents(mirror) == message("u1"))
    }

    // MARK: - syncDirectoryContents

    @Test func syncDirectoryContentsRecursesAndPreservesNewerDestination() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = dir.appendingPathComponent("src", isDirectory: true)
        let destDir = dir.appendingPathComponent("dst", isDirectory: true)
        try write("s1", to: sourceDir.appendingPathComponent("s1.jsonl"))
        try write("memory", to: sourceDir.appendingPathComponent("memory/MEMORY.md"))
        try write("agent", to: sourceDir.appendingPathComponent("s1/subagents/agent-a.jsonl"))
        // Destination already has fresher work for one file.
        try write("stale s2", to: sourceDir.appendingPathComponent("s2.jsonl"),
                  mtime: Date(timeIntervalSinceNow: -600))
        try write("fresh s2", to: destDir.appendingPathComponent("s2.jsonl"), mtime: Date())

        TranscriptProjectDirSync.syncDirectoryContents(from: sourceDir, to: destDir)

        #expect(contents(destDir.appendingPathComponent("s1.jsonl")) == "s1")
        #expect(contents(destDir.appendingPathComponent("memory/MEMORY.md")) == "memory")
        #expect(contents(destDir.appendingPathComponent("s1/subagents/agent-a.jsonl")) == "agent")
        #expect(contents(destDir.appendingPathComponent("s2.jsonl")) == "fresh s2")
    }

    // MARK: - syncSession

    @Test func syncSessionCopiesJsonlAndSubagents() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = dir.appendingPathComponent("old-slug", isDirectory: true)
        let destDir = dir.appendingPathComponent("new-slug", isDirectory: true)
        let jsonl = sourceDir.appendingPathComponent("sess-1.jsonl")
        try write("transcript", to: jsonl)
        try write("sub", to: sourceDir.appendingPathComponent("sess-1/subagents/agent-x.jsonl"))

        TranscriptProjectDirSync.syncSession(jsonl: jsonl, intoProjectDir: destDir)

        #expect(contents(destDir.appendingPathComponent("sess-1.jsonl")) == "transcript")
        #expect(contents(destDir.appendingPathComponent("sess-1/subagents/agent-x.jsonl")) == "sub")
    }

    // MARK: - ensureSessionResumable

    @Test func ensureSessionResumableCopiesFromStoredPathWhenDestinationMissing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        let worktreePath = dir.appendingPathComponent("wt").path
        let stored = dir.appendingPathComponent("elsewhere/sess-1.jsonl")
        try write("stored transcript", to: stored)

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: root, storedTranscriptPath: stored.path)

        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: root)
        #expect(contents(derived.appendingPathComponent("sess-1.jsonl")) == "stored transcript")
    }

    @Test func ensureSessionResumableOverwritesStaleDestination() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        let worktreePath = dir.appendingPathComponent("wt").path
        let stored = dir.appendingPathComponent("elsewhere/sess-1.jsonl")
        try write(message("u1") + message("u2"), to: stored, mtime: Date())
        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: root)
        try write(message("u1"), to: derived.appendingPathComponent("sess-1.jsonl"),
                  mtime: Date(timeIntervalSinceNow: -600))

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: root, storedTranscriptPath: stored.path)

        #expect(contents(derived.appendingPathComponent("sess-1.jsonl")) == message("u1") + message("u2"))
    }

    @Test func ensureSessionResumableLeavesFresherDestinationIntact() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        let worktreePath = dir.appendingPathComponent("wt").path
        let stored = dir.appendingPathComponent("elsewhere/sess-1.jsonl")
        try write("older stored", to: stored, mtime: Date(timeIntervalSinceNow: -600))
        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: root)
        try write("newer derived", to: derived.appendingPathComponent("sess-1.jsonl"), mtime: Date())

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: root, storedTranscriptPath: stored.path)

        #expect(contents(derived.appendingPathComponent("sess-1.jsonl")) == "newer derived")
    }

    /// The resume opens the diverged mirror without the stored file's own
    /// turns, because another live session may be writing the mirror.
    @Test func ensureSessionResumableKeepsADivergedMirror() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        let worktreePath = dir.appendingPathComponent("wt").path
        let stored = dir.appendingPathComponent("elsewhere/sess-1.jsonl")
        let storedText = message("u1") + message("old-path")
        try write(storedText, to: stored, mtime: Date())
        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: root)
        let mirrorText = message("u1") + message("new-path")
        try write(mirrorText, to: derived.appendingPathComponent("sess-1.jsonl"), mtime: stale)

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: root, storedTranscriptPath: stored.path)

        #expect(contents(derived.appendingPathComponent("sess-1.jsonl")) == mirrorText)
        #expect(contents(stored) == storedText)
        #expect(entries(of: derived) == ["sess-1.jsonl"])
    }

    // MARK: - locateSessionTranscript

    @Test func locateSessionTranscriptFindsNewestCopyAcrossProjectDirs() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        try write("stale copy", to: root.appendingPathComponent("-old-slug-a/sess-1.jsonl"),
                  mtime: Date(timeIntervalSinceNow: -600))
        try write("fresh copy", to: root.appendingPathComponent("-old-slug-b/sess-1.jsonl"),
                  mtime: Date())
        try write("other session", to: root.appendingPathComponent("-old-slug-b/sess-2.jsonl"))

        let located = TranscriptProjectDirSync.locateSessionTranscript(
            sessionID: "sess-1", projectsRoot: root)
        #expect(contents(try #require(located)) == "fresh copy")
    }

    /// The profile-bound resume case: a model profile's config dir mirrors the
    /// host store by symlinking its `projects` slot
    /// (`~/tbd/profiles/<id>/claude/projects -> ~/.claude/projects`).
    /// `FileManager.contentsOfDirectory(at:)` lists a symlinked directory URL
    /// as EMPTY, so this scan used to find nothing and every profile-bound
    /// resume silently started a fresh conversation.
    @Test func locateSessionTranscriptFindsSessionThroughSymlinkedProjectsRoot() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostRoot = dir.appendingPathComponent("host-projects", isDirectory: true)
        try write("archived transcript", to: hostRoot.appendingPathComponent("-old-slug/sess-1.jsonl"))
        let profileRoot = dir.appendingPathComponent("profile/projects", isDirectory: true)
        try FileManager.default.createDirectory(
            at: profileRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: profileRoot, withDestinationURL: hostRoot)

        let located = TranscriptProjectDirSync.locateSessionTranscript(
            sessionID: "sess-1", projectsRoot: profileRoot)

        #expect(contents(try #require(located)) == "archived transcript")
    }

    /// Same defect, one layer up: the by-ID scan through a symlinked root has
    /// to end with the transcript mirrored into the derived project dir, which
    /// is itself addressed *through* the symlink.
    @Test func ensureSessionResumableMirrorsThroughSymlinkedProjectsRoot() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostRoot = dir.appendingPathComponent("host-projects", isDirectory: true)
        try write("archived transcript", to: hostRoot.appendingPathComponent("-old-slug/sess-1.jsonl"))
        let profileRoot = dir.appendingPathComponent("profile/projects", isDirectory: true)
        try FileManager.default.createDirectory(
            at: profileRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: profileRoot, withDestinationURL: hostRoot)
        let worktreePath = dir.appendingPathComponent("wt-new-location").path

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: profileRoot, storedTranscriptPath: nil)

        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: profileRoot)
        #expect(contents(derived.appendingPathComponent("sess-1.jsonl")) == "archived transcript")
        // The mirror landed in the host store the symlink points at, not in a
        // shadow directory beside it.
        let hostDerived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: hostRoot)
        #expect(contents(hostDerived.appendingPathComponent("sess-1.jsonl")) == "archived transcript")
    }

    /// `syncDirectoryContents` shares the blindness: a symlinked `sourceDir`
    /// (e.g. a `subagents/` slot mirrored elsewhere) listed as empty and the
    /// whole subtree was silently skipped.
    @Test func syncDirectoryContentsFollowsSymlinkedSourceDirectory() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realDir = dir.appendingPathComponent("real", isDirectory: true)
        try write("agent", to: realDir.appendingPathComponent("agent-a.jsonl"))
        try write("nested", to: realDir.appendingPathComponent("deeper/agent-b.jsonl"))
        let linkedSource = dir.appendingPathComponent("linked-src", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkedSource, withDestinationURL: realDir)
        let destDir = dir.appendingPathComponent("dst", isDirectory: true)

        TranscriptProjectDirSync.syncDirectoryContents(from: linkedSource, to: destDir)

        #expect(contents(destDir.appendingPathComponent("agent-a.jsonl")) == "agent")
        #expect(contents(destDir.appendingPathComponent("deeper/agent-b.jsonl")) == "nested")
    }

    @Test func locateSessionTranscriptReturnsNilWhenSessionAbsent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        try write("other session", to: root.appendingPathComponent("-slug/sess-2.jsonl"))

        #expect(TranscriptProjectDirSync.locateSessionTranscript(
            sessionID: "sess-1", projectsRoot: root) == nil)
    }

    /// The moved-while-archived revive case: no terminal row survived to
    /// store a transcript path, and the OLD munged dir doesn't resolve from
    /// the worktree's CURRENT path — the by-session-ID scan must still find
    /// and mirror the transcript.
    @Test func ensureSessionResumableFallsBackToByIDScanWithoutStoredPath() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        let worktreePath = dir.appendingPathComponent("wt-new-location").path
        try write("archived transcript", to: root.appendingPathComponent("-old-slug/sess-1.jsonl"))

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: root, storedTranscriptPath: nil)

        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: root)
        #expect(contents(derived.appendingPathComponent("sess-1.jsonl")) == "archived transcript")
    }

    @Test func ensureSessionResumableNoopsWithoutAnySource() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let worktreePath = dir.appendingPathComponent("wt").path

        TranscriptProjectDirSync.ensureSessionResumable(
            sessionID: "sess-1", worktreePath: worktreePath,
            projectsRoot: root, storedTranscriptPath: nil)

        let derived = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktreePath, projectsRoot: root)
        #expect(!FileManager.default.fileExists(
            atPath: derived.appendingPathComponent("sess-1.jsonl").path))
    }
}
