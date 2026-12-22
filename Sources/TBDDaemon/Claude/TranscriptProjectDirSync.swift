import Foundation
import os

private let logger = Logger(subsystem: "com.tbd.daemon", category: "transcript-sync")

/// Copy-if-newer synchronization of Claude session artifacts between
/// `projects/<munged-cwd>/` directories.
///
/// `claude --resume <id>` is cwd-scoped: it only looks for
/// `<projects-root>/<munged-current-cwd>/<id>.jsonl`. When a worktree's path
/// changes after a session's transcript was written — scratch-space promotion
/// moves the folder; the running session keeps appending to the transcript in
/// the OLD munged directory — the resume lookup misses. This unit mirrors
/// transcripts (and their `<id>/subagents/` companions) into the directory
/// derived from the worktree's CURRENT path.
///
/// Invariants:
/// - COPY, never move: live sessions keep appending to the original file, and
///   `terminal.transcriptPath` for a live session is never rewritten.
/// - Copy-if-newer: a destination file that is at least as fresh as the source
///   is left intact.
/// - A `.jsonl` never replaces one that holds conversation it lacks, whatever
///   the mtimes say. Once a session is resumed under the new path, the two
///   files grow apart under one session ID, and a turn ending in the old
///   session makes the old file the newer one. Then the destination stays as
///   it is, and nothing merges the two. This covers session and subagent
///   transcripts and the promote-time directory copy; every other file goes by
///   mtime alone.
/// - Replacement is atomic: a failed copy leaves the destination in place.
/// - Best-effort: all failures are logged and swallowed; callers treat sync as
///   a freshness hint, not a precondition.
enum TranscriptProjectDirSync {

    // MARK: - Path derivation

    /// The munged project directory for `worktreePath` under `projectsRoot`,
    /// using Claude Code's exact encoding (`/` and `.` → `-`). Unlike
    /// `ClaudeProjectDirectory.resolve`, this does NOT require the directory to
    /// exist on disk — it names where the directory WOULD live, which is what a
    /// sync destination needs.
    static func derivedProjectDir(worktreePath: String, projectsRoot: URL) -> URL {
        let munged = worktreePath.map { "/.".contains($0) ? "-" : String($0) }.joined()
        return projectsRoot.appendingPathComponent(munged, isDirectory: true)
    }

    // NOTE: there is deliberately NO `projectsRoot(profileConfigDirPath:)`
    // helper here. Its nil-profile fallback would have to construct a default
    // `ClaudeProfileConfigDirManager()` — the real `~/.claude` — which tests
    // cannot intercept. Callers (`RPCRouter`, `WorktreeLifecycle`,
    // `HibernationCoordinator`) each expose `claudeProjectsRoot(...)` routed
    // through their injectable `configDirManager` instead.

    // MARK: - Copy-if-newer primitives

    private static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// A file's identity and extent, to notice that it changed between two
    /// looks. Nil when there is no file. Follows symlinks.
    private struct FileFingerprint: Equatable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    /// What one `copyIfNewer` did.
    enum CopyVerdict {
        case copied
        /// The destination is as fresh as the source, or is the same file.
        case fresh
        /// The destination holds conversation the source lacks, and was kept.
        case diverged
        /// Nothing was copied, but a later try may succeed: the source is
        /// missing, a file could not be read or written, or the destination
        /// changed during the copy.
        case failed
    }

    /// A copy in progress is `<prefix><pid>-<uuid>`: not a `.jsonl`, so no
    /// transcript scan takes it for a session, and unique, because syncs of one
    /// file overlap.
    static let temporaryPrefix = ".tbd-sync-"

    /// Remove the copies a daemon was killed in the middle of. The pid decides:
    /// a copy carries its source's mtime, so its age says nothing. Run once per
    /// destination directory of a sync, not per file.
    private static func removeStrandedTemporaries(in directory: URL) {
        let signaller = ProductionProcessSignaller()
        for entry in SymlinkedDirectoryListing.entries(of: directory) ?? [] {
            let name = entry.lastPathComponent
            guard name.hasPrefix(temporaryPrefix),
                  let pid = name.dropFirst(temporaryPrefix.count)
                    .split(separator: "-").first.flatMap({ Int32($0) }),
                  !signaller.isAlive(pid) else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    /// Copy `source` to `destination` unless the destination is already at
    /// least as fresh (mtime >= source's), or is a `.jsonl` holding
    /// conversation the source lacks. No-ops when source and destination
    /// resolve to the same physical file (symlinked `projects/` roots).
    ///
    /// The copy lands under a temporary name and is renamed into place, so a
    /// reader sees the old file or the new one, and a failure leaves the old.
    ///
    /// The destination is looked at again just before the rename, and a change
    /// since the checks abandons the copy. A writer that appends between that
    /// last look and the rename still loses the append: nothing locks a
    /// transcript, so the window is made small rather than closed.
    ///
    /// `beforeReplace` runs between the copy and that last look, for tests.
    @discardableResult
    static func copyIfNewer(
        from source: URL, to destination: URL, beforeReplace: () -> Void = {}
    ) -> CopyVerdict {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { return .failed }
        let sourceReal = source.resolvingSymlinksInPath().standardizedFileURL.path
        let destinationReal = destination.resolvingSymlinksInPath().standardizedFileURL.path
        guard sourceReal != destinationReal else { return .fresh }

        let checked = FileFingerprint(path: destination.path)
        if checked != nil {
            let sourceDate = modificationDate(source.path) ?? .distantPast
            let destinationDate = modificationDate(destination.path) ?? .distantPast
            guard destinationDate < sourceDate else { return .fresh }
            if destination.pathExtension == "jsonl" {
                do {
                    guard try conversation(of: destination, isContainedIn: source) else {
                        logger.warning("copyIfNewer: kept \(destination.path, privacy: .public): it holds conversation that \(source.path, privacy: .public) lacks")
                        return .diverged
                    }
                } catch {
                    logger.warning("copyIfNewer: kept \(destination.path, privacy: .public): could not compare it with \(source.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    return .failed
                }
            }
        } else {
            try? fm.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        let temporary = destination.deletingLastPathComponent().appendingPathComponent(
            "\(temporaryPrefix)\(getpid())-\(UUID().uuidString)")
        // A no-op after the rename, which leaves nothing under this name.
        defer { try? fm.removeItem(at: temporary) }
        do {
            try fm.copyItem(at: source, to: temporary)
        } catch {
            logger.warning("copyIfNewer: copy failed \(source.path, privacy: .public) -> \(destination.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .failed
        }
        beforeReplace()
        guard FileFingerprint(path: destination.path) == checked else {
            logger.info("copyIfNewer: kept \(destination.path, privacy: .public): it changed during the copy")
            return .failed
        }
        guard rename(temporary.path, destination.path) == 0 else {
            let code = errno
            logger.warning("copyIfNewer: could not replace \(destination.path, privacy: .public): \(String(cString: strerror(code)), privacy: .public)")
            return .failed
        }
        logger.debug("copyIfNewer: \(source.path, privacy: .public) -> \(destination.path, privacy: .public)")
        return .copied
    }

    // MARK: - Divergence

    private static let readChunkSize = 1 << 20

    /// What a transcript line contributes to the divergence test.
    private enum RecordKey: Hashable {
        /// A conversation record, by its `uuid`.
        case conversation(String)
        /// A line that is not a JSON object. Nobody can say what it held, so
        /// it counts as conversation and only the same bytes match it.
        case unparseable(Data)

        /// Nil for a blank line, a record without a `uuid`, and a bookkeeping
        /// record that has one.
        init?(line: Data) {
            guard !line.isEmpty else { return nil }
            guard let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                self = .unparseable(line)
                return
            }
            guard let uuid = record["uuid"] as? String,
                  !Self.isBookkeeping(record) else { return nil }
            self = .conversation(uuid)
        }

        /// Records Claude Code writes about its own hooks and turns, and its own
        /// notices. Resuming a session appends some even when nobody types, and
        /// those must not count as a conversation of its own. Any type not
        /// named here counts as conversation.
        private static func isBookkeeping(_ record: [String: Any]) -> Bool {
            switch record["type"] as? String {
            case "attachment":
                let attachment = record["attachment"] as? [String: Any]
                guard let kind = attachment?["type"] as? String else { return false }
                return kind.hasPrefix("hook_") || kind == "async_hook_response"
            case "system":
                guard let subtype = record["subtype"] as? String else { return false }
                return ["stop_hook_summary", "turn_duration", "informational"].contains(subtype)
            default:
                return false
            }
        }
    }

    /// Whether `source` holds every conversation record `destination` does, so
    /// that replacing the destination loses no message. The usual destination
    /// is an earlier copy, a byte prefix of the append-only source; only one
    /// that is not costs a parse of both files.
    private static func conversation(of destination: URL, isContainedIn source: URL) throws -> Bool {
        if try isPrefix(destination, of: source) { return true }
        var missing = Set<RecordKey>()
        try forEachLine(in: destination) { line in
            if let key = RecordKey(line: line) { missing.insert(key) }
            return true
        }
        guard !missing.isEmpty else { return true }
        try forEachLine(in: source) { line in
            if let key = RecordKey(line: line) { missing.remove(key) }
            return !missing.isEmpty
        }
        return missing.isEmpty
    }

    private static func isPrefix(_ candidate: URL, of whole: URL) throws -> Bool {
        let candidateHandle = try FileHandle(forReadingFrom: candidate)
        defer { try? candidateHandle.close() }
        let wholeHandle = try FileHandle(forReadingFrom: whole)
        defer { try? wholeHandle.close() }
        var verdict: Bool?
        while verdict == nil {
            try autoreleasepool {
                let expected = try candidateHandle.read(upToCount: readChunkSize) ?? Data()
                if expected.isEmpty {
                    verdict = true
                } else if try wholeHandle.read(upToCount: expected.count) != expected {
                    verdict = false
                }
            }
        }
        return verdict == true
    }

    /// Hand `body` each line of `url` without its newline, a final
    /// unterminated one included, until it returns false.
    private static func forEachLine(in url: URL, _ body: (Data) -> Bool) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var line = Data()
        var reading = true
        while reading {
            try autoreleasepool {
                let chunk = try handle.read(upToCount: readChunkSize) ?? Data()
                if chunk.isEmpty {
                    _ = body(line)
                    reading = false
                    return
                }
                // `memchr`, because a byte-wise search of a `Data` is slow in
                // a debug build, and transcripts reach tens of MB.
                chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    guard var start = bytes.baseAddress else { return }
                    let end = start + bytes.count
                    while let newline = memchr(start, 0x0A, end - start) {
                        let length = UnsafeRawPointer(newline) - start
                        line.append(start.assumingMemoryBound(to: UInt8.self), count: length)
                        guard body(line) else {
                            reading = false
                            return
                        }
                        line = Data()
                        start += length + 1
                    }
                    line.append(start.assumingMemoryBound(to: UInt8.self), count: end - start)
                }
            }
        }
    }

    /// Recursively sync the CONTENTS of `sourceDir` into `destDir`: files are
    /// copied with copy-if-newer semantics, subdirectories recurse. Missing or
    /// non-directory sources are a no-op, as is a destination that resolves to
    /// the same physical directory.
    static func syncDirectoryContents(from sourceDir: URL, to destDir: URL) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: sourceDir.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return }
        guard sourceDir.resolvingSymlinksInPath().standardizedFileURL.path
                != destDir.resolvingSymlinksInPath().standardizedFileURL.path else { return }

        removeStrandedTemporaries(in: destDir)
        // Symlink-following listing: a `sourceDir` that IS a symlink lists as
        // empty through `contentsOfDirectory`. See SymlinkedDirectoryListing.
        let entries = SymlinkedDirectoryListing.entries(
            of: sourceDir, includingPropertiesForKeys: [.isDirectoryKey]) ?? []
        for entry in entries where !entry.lastPathComponent.hasPrefix(temporaryPrefix) {
            let destination = destDir.appendingPathComponent(entry.lastPathComponent)
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                syncDirectoryContents(from: entry, to: destination)
            } else {
                copyIfNewer(from: entry, to: destination)
            }
        }
    }

    /// Sync one session's artifacts — the `<id>.jsonl` transcript plus its
    /// sibling `<id>/subagents/` directory — into `destProjectDir`, each with
    /// copy-if-newer semantics. Returns what became of the transcript.
    @discardableResult
    static func syncSession(jsonl source: URL, intoProjectDir destProjectDir: URL) -> CopyVerdict {
        let fileName = source.lastPathComponent                                 // <id>.jsonl
        let sessionDirName = source.deletingPathExtension().lastPathComponent   // <id>
        // Before the copy decides, so a mirror already fresh is swept too.
        removeStrandedTemporaries(in: destProjectDir)
        let verdict = copyIfNewer(
            from: source, to: destProjectDir.appendingPathComponent(fileName))
        let sourceSubagents = source.deletingLastPathComponent()
            .appendingPathComponent(sessionDirName, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
        let destSubagents = destProjectDir
            .appendingPathComponent(sessionDirName, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
        syncDirectoryContents(from: sourceSubagents, to: destSubagents)
        return verdict
    }

    /// Locate `<sessionID>.jsonl` anywhere under `projectsRoot` — one shallow
    /// pass over the munged project directories, `fileExists` per dir. Session
    /// IDs are UUIDs, so any hit IS this session; when copy-if-newer snapshots
    /// have left multiple copies, the newest mtime wins. Used as the last
    /// resort by `ensureSessionResumable` when neither the stored transcript
    /// path nor the current path's resolved project dir has the file — the
    /// moved-while-archived case, where the transcript still sits under a slug
    /// derived from a path that no longer exists.
    static func locateSessionTranscript(sessionID: String, projectsRoot: URL) -> URL? {
        let fm = FileManager.default
        // Symlink-following listing: a profile's `projects` root IS a symlink
        // into the host store, and listing it directly yields zero entries —
        // which used to make every profile-bound resume start fresh. See
        // SymlinkedDirectoryListing.
        guard let dirs = SymlinkedDirectoryListing.entries(
            of: projectsRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
        var best: (url: URL, mtime: Date)?
        for dir in dirs {
            let values = try? dir.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let candidate = dir.appendingPathComponent("\(sessionID).jsonl")
            guard fm.fileExists(atPath: candidate.path) else { continue }
            let mtime = modificationDate(candidate.path) ?? .distantPast
            if best == nil || mtime > best!.mtime {
                best = (candidate, mtime)
            }
        }
        return best?.url
    }

    /// Before a daemon-driven `claude --resume <sessionID>` spawn with cwd
    /// `worktreePath`: bring `<derived-project-dir>/<sessionID>.jsonl` up to
    /// date with the best-known source transcript, when it is missing or stale
    /// and holds nothing the source lacks.
    ///
    /// When the two have diverged, the resume opens the derived file as it is,
    /// without the turns only the source has. Another live session may be
    /// appending to the derived file by path, so swapping the source in would
    /// mix two conversations in one file. Both files stay on disk, and the
    /// warning in the log names them.
    ///
    /// Source resolution, in order:
    /// 1. the stored `terminal.transcriptPath`, when it still exists on disk;
    /// 2. the session file inside the project dir `ClaudeProjectDirectory
    ///    .resolve` finds for the same path (which, when it IS the derived
    ///    dir, makes this a no-op);
    /// 3. a shallow by-session-ID scan across all of `projectsRoot`'s project
    ///    dirs (`locateSessionTranscript`) — covers archived sessions whose
    ///    worktree moved while no terminal row survived to store the path.
    /// With no source at all this is a no-op — the resume simply starts fresh,
    /// exactly as before.
    static func ensureSessionResumable(
        sessionID: String,
        worktreePath: String,
        projectsRoot: URL,
        storedTranscriptPath: String?
    ) {
        let fm = FileManager.default
        let destDir = derivedProjectDir(worktreePath: worktreePath, projectsRoot: projectsRoot)

        var source: URL?
        if let path = storedTranscriptPath, !path.isEmpty, fm.fileExists(atPath: path) {
            source = URL(fileURLWithPath: path)
        } else if let resolved = ClaudeProjectDirectory.resolve(
            worktreePath: worktreePath, projectsBase: projectsRoot
        ), fm.fileExists(atPath: resolved.appendingPathComponent("\(sessionID).jsonl").path) {
            source = resolved.appendingPathComponent("\(sessionID).jsonl")
        } else {
            source = locateSessionTranscript(sessionID: sessionID, projectsRoot: projectsRoot)
        }
        guard let source else { return }
        syncSession(jsonl: source, intoProjectDir: destDir)
    }

    // MARK: - Off-executor variants

    /// The synchronous entry points above do unbounded recursive filesystem
    /// work. Callers running on an actor's serial executor (e.g.
    /// `HibernationCoordinator.wake`) or inside RPC handler tasks must not
    /// block their executor on that walk — this repo has shipped two
    /// hang-class regressions from exactly this pattern. These wrappers hop
    /// to a detached task; awaiting them preserves per-call ordering (the
    /// sync completes before the dependent spawn) without monopolizing the
    /// caller's executor.
    static func ensureSessionResumableDetached(
        sessionID: String,
        worktreePath: String,
        projectsRoot: URL,
        storedTranscriptPath: String?
    ) async {
        await Task.detached {
            ensureSessionResumable(
                sessionID: sessionID,
                worktreePath: worktreePath,
                projectsRoot: projectsRoot,
                storedTranscriptPath: storedTranscriptPath
            )
        }.value
    }

    /// Detached-task variant of `syncDirectoryContents` — see
    /// `ensureSessionResumableDetached`.
    static func syncDirectoryContentsDetached(from sourceDir: URL, to destDir: URL) async {
        await Task.detached {
            syncDirectoryContents(from: sourceDir, to: destDir)
        }.value
    }

    /// Detached-task variant of `syncSession` — see
    /// `ensureSessionResumableDetached`.
    static func syncSessionDetached(
        jsonl source: URL, intoProjectDir destProjectDir: URL
    ) async -> CopyVerdict {
        await Task.detached {
            syncSession(jsonl: source, intoProjectDir: destProjectDir)
        }.value
    }

    // MARK: - Turn-end catch-up

    /// Claude Code runs its Stop hook 0.3-0.5 s before it appends the turn's
    /// last reply, so a copy made at the hook misses it. Same bound as
    /// `tbd hooks stop-failure`'s transcript re-read, for the same race.
    static let catchUpAttempts = 6
    static let catchUpInterval: Duration = .milliseconds(250)

    /// A transcript's size, or nil when there is none.
    static func transcriptSize(_ transcript: URL) -> Int64? {
        FileFingerprint(path: transcript.path)?.size
    }

    /// Sync the session again each time its transcript has grown, for
    /// `catchUpAttempts` looks `catchUpInterval` apart. `copiedSize` is the
    /// transcript's size from before the copy this follows, or nil when that
    /// copy failed, which makes the first look try again.
    ///
    /// It keeps looking after the first growth, because the first line to land
    /// can be metadata with the reply still to come. A failed copy is tried
    /// again at the next look; a diverged one ends the catch-up, since more
    /// growth in the source cannot undo it. Overlapping catch-ups, and
    /// one that runs on into a resume, are safe through `copyIfNewer`'s checks.
    /// Returns how many looks it took.
    @discardableResult
    static func catchUpSession(
        jsonl source: URL,
        intoProjectDir destProjectDir: URL,
        copiedSize: Int64?,
        clock: any Clock<Duration> = ContinuousClock()
    ) async -> Int {
        var syncedSize = copiedSize
        for look in 1...catchUpAttempts {
            do { try await clock.sleep(for: catchUpInterval) } catch { return look - 1 }
            // Read before the sync, so growth during it is seen next time.
            let size = transcriptSize(source)
            guard size != syncedSize else { continue }
            switch syncSession(jsonl: source, intoProjectDir: destProjectDir) {
            case .copied, .fresh: syncedSize = size
            case .failed: continue
            case .diverged: return look
            }
        }
        return catchUpAttempts
    }
}
