import Darwin
import Foundation
import os
import TBDKernel
import TBDShared

private let logger = Logger(subsystem: "com.tbd.daemon", category: "gc")

/// Which executables the current user's TBD Server processes are running, read
/// so `OrphanGC` never removes a helper version directory a process executes
/// from.
enum HelperProcessUse: Equatable, Sendable {
    /// The process table, or a TBD Server's executable path, could not be
    /// read. Every version directory then counts as in use.
    case unknown
    /// The executable path of every TBD Server process this user runs.
    case known(executablePaths: [String])

    static func read() -> HelperProcessUse {
        read(table: ProcessTableSnapshot.read(), userID: getuid()) { ProcessLiveness.executablePath(pid: $0) }
    }

    /// Only processes whose kernel command name (`p_comm`) is TBD Server's
    /// executable name count. `p_comm` is the last component of the path a
    /// process was executed from, so nothing else can be executing from a
    /// version directory, and judging every unreadable process on the machine
    /// would keep every version forever.
    static func read(
        table: ProcessTableSnapshot?, userID: uid_t, executablePath: (pid_t) -> String?
    ) -> HelperProcessUse {
        guard let table else { return .unknown }
        let name = Array(KernelPaths.helperExecutableName.utf8)
        var paths: [String] = []
        for (pid, entry) in table.entries.sorted(by: { $0.key < $1.key })
        where entry.realUserID == userID && entry.command == name {
            guard let path = executablePath(pid) else { return .unknown }
            paths.append(path)
        }
        return .known(executablePaths: paths)
    }
}

/// Removes a helper bundle's LaunchServices record. An install registers each
/// version with `lsregister -f`, and removing the directory leaves the record
/// behind. Returns nil on success, or why it failed.
public protocol LaunchServicesUnregistering: Sendable {
    func unregister(bundleAt path: String) async -> String?
}

/// Runs `lsregister -u <path>` through the kernel's bounded run, killing a
/// wedged `lsregister` at `timeout`. The record goes even when the bundle has
/// already been renamed away from `path`.
public struct SystemLaunchServicesUnregistering: LaunchServicesUnregistering {
    static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/"
        + "LaunchServices.framework/Versions/A/Support/lsregister"
    static let timeout: Duration = .seconds(10)

    let clock: any Clock<Duration>

    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    public func unregister(bundleAt path: String) async -> String? {
        switch await BoundedRun.run(executable: Self.lsregister, arguments: ["-u", path],
                                    limit: Self.timeout, clock: clock) {
        case .exited(0, _, _):
            return nil
        case .exited(let status, _, let errorOutput):
            let firstLine = errorOutput.split(whereSeparator: \.isNewline).first.map(String.init)
            return "lsregister exited \(status)" + (firstLine.map { ": \($0)" } ?? "")
        case .cutOff:
            return "lsregister did not finish within \(Self.timeout)"
        case .spawnFailed(let reason):
            return reason
        }
    }
}

/// The named reconciler for what TBD Server leaves behind
/// (`docs/specs/2026-11-22-daemon-launch-helper-design.md`, "Durable resources
/// and their reconcilers"):
///
/// - **The job arm** – `com.github.cheapsteak.tbd.daemon.<uuid>` launchd
///   registrations and `<helperBase>/launches/<uuid>/` directories that a
///   `--launch` killed partway left behind. It runs only with a `launchctl`
///   runner.
/// - **The version arm** – `<helperBase>/<version>/` directories, and the
///   `.install-*` temporaries an interrupted install leaves, once no TBD Server
///   process executes from them and their `last-used` stamp is
///   `versionRetention` old. The directory named for `HelperVersion.current` is
///   never reclaimed, stamped or not: with the flag off nothing stamps it, and
///   turning the flag on would otherwise find it gone. Before it removes a version, it unregisters the
///   bundle from LaunchServices when it was given a way to.
///
/// Every doubt keeps. No `ReapRecord` is written: nothing here can be
/// restored that a launch or an install would not recreate.
struct LaunchHelperCollector: Sendable {
    static let versionRetention: TimeInterval = 30 * 24 * 60 * 60
    /// How long one of the sweep's `launchctl` calls may run before it is killed.
    static let launchctlTimeout: Duration = .seconds(10)

    let helperBase: URL
    /// Nil turns the job arm off.
    let launchctl: (any TBDKernel.LaunchctlRunning)?
    /// Nil removes versions without touching LaunchServices.
    let launchServices: (any LaunchServicesUnregistering)?
    let userID: uid_t
    let processUse: @Sendable () -> HelperProcessUse
    let now: @Sendable () -> Date
    /// The version directory the version arm never reclaims.
    let currentVersion: Int

    init(
        helperBase: URL, launchctl: (any TBDKernel.LaunchctlRunning)?,
        launchServices: (any LaunchServicesUnregistering)? = nil, userID: uid_t,
        processUse: @escaping @Sendable () -> HelperProcessUse, now: @escaping @Sendable () -> Date,
        currentVersion: Int = HelperVersion.current
    ) {
        self.helperBase = helperBase
        self.launchctl = launchctl
        self.launchServices = launchServices
        self.userID = userID
        self.processUse = processUse
        self.now = now
        self.currentVersion = currentVersion
    }

    private var launchesBase: URL {
        helperBase.appendingPathComponent(KernelPaths.helperLaunchesDirName, isDirectory: true)
    }

    /// Reads `launchctl list`: a header line, then `PID\tStatus\tLabel` lines,
    /// where a pid of `-` is a job that is not running. Only labels starting
    /// with `prefix` are returned, mapped to whether the job is running.
    static func parseLaunchctlList(_ output: String, prefix: String) -> [String: Bool] {
        var jobs: [String: Bool] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { continue }
            let label = String(columns[2]).trimmingCharacters(in: .whitespaces)
            guard label.hasPrefix(prefix), label.count > prefix.count else { continue }
            let pid = columns[0].trimmingCharacters(in: .whitespaces)
            jobs[label] = pid != "-"
        }
        return jobs
    }

    /// Runs both arms. Returns how many registrations and directories it
    /// removed; a dry run plans every line, removes nothing and returns 0.
    func reclaim(graceSeconds: Int, dryRun: Bool, planned: inout [String]) async -> Int {
        var reaped = 0
        if let launchctl {
            reaped += await reclaimLaunchResidue(
                launchctl: launchctl, graceSeconds: graceSeconds, dryRun: dryRun, planned: &planned)
        }
        reaped += await reclaimVersions(dryRun: dryRun, planned: &planned)
        return reaped
    }

    // MARK: - The job arm

    private func reclaimLaunchResidue(
        launchctl: any TBDKernel.LaunchctlRunning, graceSeconds: Int, dryRun: Bool, planned: inout [String]
    ) async -> Int {
        let prefix = HelperLaunchJob.daemonLabelPrefix
        let listing = await launchctl.run(["list"])
        guard listing.status == 0 else {
            // Without the listing nothing can tell a running job's directory
            // from an abandoned one.
            planned.append("KEEP launchctl-unavailable")
            logger.warning("""
            gc: launchctl list failed (exit \(listing.status, privacy: .public)): \
            \(listing.errorOutput, privacy: .public) — keeping every launch registration and directory
            """)
            return 0
        }
        let jobs = Self.parseLaunchctlList(listing.output, prefix: prefix)
        let grace = TimeInterval(graceSeconds)
        let asOf = now()
        var reaped = 0

        // Registrations first, so a directory whose bootout failed is kept below.
        var failedBootouts: Set<String> = []
        for (label, running) in jobs.sorted(by: { $0.key < $1.key }) {
            if running {
                planned.append("KEEP running \(label)")
                continue
            }
            if let directory = launchDirectory(forLabel: label, prefix: prefix),
               let age = Self.age(ofItemAt: directory.path, asOf: asOf),
               age < grace {
                planned.append("KEEP grace \(label)")
                continue
            }
            if dryRun {
                planned.append("REAP launch-job \(label)")
                continue
            }
            let target = HelperLaunchJob.serviceTarget(label: label, userID: userID)
            let result = await launchctl.run(["bootout", target])
            if result.status == 0 {
                planned.append("REAP launch-job \(label)")
                reaped += 1
                logger.info("gc: booted out stale launch job \(label, privacy: .public)")
            } else {
                failedBootouts.insert(label)
                planned.append("KEEP bootout-failed \(label)")
                logger.warning("""
                gc: could not boot out \(target, privacy: .public) (exit \(result.status, privacy: .public)): \
                \(result.errorOutput, privacy: .public)
                """)
            }
        }

        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: launchesBase.path) else { return reaped }
        for name in names.sorted() {
            let directory = launchesBase.appendingPathComponent(name, isDirectory: true)
            guard Self.isRealDirectory(directory.path) else { continue }
            let label = prefix + name
            if jobs[label] == true { continue }
            guard let age = Self.age(ofItemAt: directory.path, asOf: asOf), age >= grace else {
                planned.append("KEEP grace \(directory.path)")
                continue
            }
            // A registration never outlives its directory by this sweep's hand:
            // the next sweep retries the bootout, then removes the directory.
            if failedBootouts.contains(label) {
                planned.append("KEEP bootout-failed \(directory.path)")
                continue
            }
            planned.append("REAP launch-dir \(directory.path)")
            guard !dryRun else { continue }
            do {
                try fm.removeItem(at: directory)
                reaped += 1
                logger.info("gc: removed stale launch directory \(directory.path, privacy: .public)")
            } catch {
                planned.append("KEEP remove-failed \(directory.path)")
                logger.warning("""
                gc: could not remove \(directory.path, privacy: .public): \
                \(error.localizedDescription, privacy: .public)
                """)
            }
        }
        return reaped
    }

    /// The launch directory a label names, or nil when its suffix cannot be a
    /// directory name inside `launches`.
    private func launchDirectory(forLabel label: String, prefix: String) -> URL? {
        let name = String(label.dropFirst(prefix.count))
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        let directory = launchesBase.appendingPathComponent(name, isDirectory: true)
        return Self.isRealDirectory(directory.path) ? directory : nil
    }

    // MARK: - The version arm

    private enum VersionVerdict {
        case recent
        case unknownAge
        case old
    }

    private func reclaimVersions(dryRun: Bool, planned: inout [String]) async -> Int {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: helperBase.path) else { return 0 }
        var reaped = 0

        // A killed pass's leftovers: renamed aside under the lock, never removed.
        // Nothing else uses the name, so no lock is needed to remove them.
        var versions: [URL] = []
        for name in names.sorted() where name != KernelPaths.helperLaunchesDirName {
            let directory = helperBase.appendingPathComponent(name, isDirectory: true)
            guard Self.isRealDirectory(directory.path) else { continue }
            if name.hasPrefix(KernelPaths.helperReclaimPrefix) {
                planned.append("REAP reclaim-leftover \(directory.path)")
                guard !dryRun else { continue }
                if remove(directory) { reaped += 1 }
                continue
            }
            if name == String(currentVersion) {
                planned.append("KEEP current-version \(directory.path)")
                continue
            }
            versions.append(directory)
        }

        // Only directories old enough to remove are worth a process-table read.
        var old: [URL] = []
        for directory in versions {
            switch verdict(for: directory) {
            case .recent: planned.append("KEEP recent \(directory.path)")
            case .unknownAge: planned.append("KEEP unknown-age \(directory.path)")
            case .old: old.append(directory)
            }
        }
        guard !old.isEmpty else { return reaped }

        let use = processUse()
        var candidates: [URL] = []
        for directory in old {
            if let keep = inUseLine(for: directory, use: use) {
                planned.append(keep)
            } else {
                candidates.append(directory)
            }
        }
        guard !candidates.isEmpty else { return reaped }

        if dryRun {
            for directory in candidates { planned.append("REAP helper-version \(directory.path)") }
            return reaped
        }

        let lockPath = helperBase.appendingPathComponent(KernelPaths.helperVersionsLockName).path
        let fd: Int32
        switch Self.takeExclusiveVersionsLock(at: lockPath) {
        case .held(let held):
            fd = held
        case .busy:
            planned.append("KEEP launch-in-progress")
            logger.info("gc: a TBD Server launch holds \(lockPath, privacy: .public) — skipping helper versions")
            return reaped
        case .failed(let reason):
            planned.append("KEEP lock-failed \(lockPath)")
            logger.warning("gc: could not lock \(lockPath, privacy: .public): \(reason, privacy: .public)")
            return reaped
        }

        // Under the lock no launch can start using a version, so the stamp and
        // the process table read now cannot go stale before the rename.
        var renamed: [(original: URL, aside: URL)] = []
        let useUnderLock = processUse()
        for directory in candidates {
            switch verdict(for: directory) {
            case .recent:
                planned.append("KEEP recent \(directory.path)")
                continue
            case .unknownAge:
                planned.append("KEEP unknown-age \(directory.path)")
                continue
            case .old:
                break
            }
            if let keep = inUseLine(for: directory, use: useUnderLock) {
                planned.append(keep)
                continue
            }
            let aside = helperBase.appendingPathComponent(
                KernelPaths.helperReclaimPrefix + UUID().uuidString, isDirectory: true)
            if rename(directory.path, aside.path) == 0 {
                planned.append("REAP helper-version \(directory.path)")
                renamed.append((original: directory, aside: aside))
            } else {
                let code = errno
                planned.append("KEEP rename-failed \(directory.path)")
                logger.warning("""
                gc: could not rename \(directory.path, privacy: .public) aside: \
                \(String(cString: strerror(code)), privacy: .public)
                """)
            }
        }
        close(fd)

        // After the lock, so a slow `lsregister` never holds up a launch. The
        // record is keyed by the path the install registered, which the rename
        // has already vacated.
        for (original, aside) in renamed {
            await unregister(original)
            if remove(aside) { reaped += 1 }
        }
        return reaped
    }

    /// Unregisters the bundle an install registered in `versionDirectory`. An
    /// `.install-*` temporary was never registered. A failure is logged and
    /// never keeps the directory: the record is harmless, and a version that
    /// could never be removed would be a leak of its own.
    private func unregister(_ versionDirectory: URL) async {
        guard let launchServices, !versionDirectory.lastPathComponent.hasPrefix(".") else { return }
        let bundle = versionDirectory.appendingPathComponent(KernelPaths.helperBundleName, isDirectory: true).path
        if let failure = await launchServices.unregister(bundleAt: bundle) {
            logger.info("""
            gc: could not unregister \(bundle, privacy: .public) from LaunchServices, removing it anyway: \
            \(failure, privacy: .public)
            """)
        }
    }

    /// Dates a version by its `last-used` stamp, or by the directory itself
    /// when the stamp is absent. Read fresh each call: the re-check under the
    /// lock must see a stamp a launch touched since the first read.
    private func verdict(for directory: URL) -> VersionVerdict {
        let stamp = directory.appendingPathComponent(KernelPaths.helperLastUsedName).path
        let asOf = now()
        let age = Self.age(ofItemAt: stamp, asOf: asOf) ?? (
            FileManager.default.fileExists(atPath: stamp) ? nil : Self.age(ofItemAt: directory.path, asOf: asOf))
        guard let age else { return .unknownAge }
        return age < Self.versionRetention ? .recent : .old
    }

    /// The keep line for a version a process may execute from, or nil when
    /// none does. A path is compared against the directory as named and as
    /// `realpath` resolves it, since the kernel reports resolved paths.
    private func inUseLine(for directory: URL, use: HelperProcessUse) -> String? {
        switch use {
        case .unknown:
            return "KEEP unknown \(directory.path)"
        case .known(let paths):
            var prefixes = [directory.path + "/"]
            if let resolved = Self.realPath(directory.path) { prefixes.append(resolved + "/") }
            let inUse = paths.contains { path in prefixes.contains { path.hasPrefix($0) } }
            return inUse ? "KEEP in-use \(directory.path)" : nil
        }
    }

    private func remove(_ directory: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: directory)
            logger.info("gc: removed helper directory \(directory.path, privacy: .public)")
            return true
        } catch {
            // A renamed directory left here is removed as a leftover next sweep.
            logger.warning("""
            gc: could not remove \(directory.path, privacy: .public): \
            \(error.localizedDescription, privacy: .public)
            """)
            return false
        }
    }

    // MARK: - The versions lock

    private enum VersionsLock {
        case held(Int32)
        case busy
        case failed(String)
    }

    /// Opens `versions.lock`, creating it at `0600` when absent, and takes
    /// `flock(LOCK_EX | LOCK_NB)` on it. A launch holds it shared for its whole
    /// run, so a held lock is `busy`. The file is never removed, so no lock is
    /// ever taken on an unlinked file.
    private static func takeExclusiveVersionsLock(at path: String) -> VersionsLock {
        var fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if fd >= 0 {
            _ = fchmod(fd, 0o600)
        } else if errno == EEXIST {
            fd = open(path, O_RDONLY | O_CLOEXEC)
        }
        guard fd >= 0 else { return .failed(String(cString: strerror(errno))) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            if code == EWOULDBLOCK { return .busy }
            return .failed(String(cString: strerror(code)))
        }
        return .held(fd)
    }

    // MARK: - Filesystem reads

    /// True for a directory that is not a symbolic link.
    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// How long ago the item's modification date was, or nil when it cannot
    /// be read.
    private static func age(ofItemAt path: String, asOf: Date) -> TimeInterval? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return asOf.timeIntervalSince(modified)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
