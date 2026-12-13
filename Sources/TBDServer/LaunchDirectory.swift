import Darwin
import Foundation
import TBDKernel

/// What a launch directory's `pid` file says.
enum PidFileContents: Equatable {
    /// `--serve` spawned the daemon.
    case pid(pid_t)
    /// `--job` or `--serve` failed; the reason follows `error: `.
    case error(String)
    /// Anything else. A reader keeps waiting for a well-formed result.
    case malformed

    static let errorPrefix = "error: "

    static func parse(_ text: String) -> PidFileContents {
        var body = Substring(text)
        if body.hasSuffix("\n") { body = body.dropLast() }
        if body.hasPrefix(errorPrefix) {
            return .error(String(body.dropFirst(errorPrefix.count)))
        }
        guard !body.isEmpty,
              body.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
              let pid = pid_t(body), pid > 0 else {
            return .malformed
        }
        return .pid(pid)
    }
}

/// Who holds a launch, from one attempt to create its `claim` file.
enum ClaimOutcome: Equatable {
    /// This caller created `claim`: the launch is its to finish or abandon.
    case claimed
    /// `claim` already existed: the other side holds the launch.
    case alreadyClaimed
    /// The launch directory no longer exists.
    case directoryGone
    /// The attempt failed for another reason; whether either side holds the
    /// launch is unknown.
    case failed(String)
}

/// A launch directory could not be created or written.
struct LaunchDirectoryError: LocalizedError, Equatable {
    let message: String

    var errorDescription: String? { message }

    init(_ action: String, _ path: String, errno code: Int32) {
        message = "could not \(action) \(path): \(String(cString: strerror(code)))"
    }
}

/// One launch's private directory, `$TBD_HOME/helper/launches/<uuid>/`, where
/// `--launch`, `--job` and `--serve` meet.
///
/// It holds `job.plist`, `claim` and `pid`. The plist carries the launcher's
/// environment, which can hold tokens, so the directory is `0700` and every
/// file in it `0600`. Each mode is set with `chmod`/`fchmod` after creation,
/// so the creating process's umask can neither loosen nor break it.
enum LaunchDirectory {
    static let directoryMode: mode_t = 0o700
    static let fileMode: mode_t = 0o600
    static let claimFileName = "claim"
    /// The `pid` file is written here first, then renamed, so a reader never
    /// sees half of it.
    static let pidTemporaryName = "pid.tmp"
    /// A `pid` file longer than this is malformed, whatever it holds, so
    /// `writeError` keeps its record within it.
    static let pidFileReadLimit = 4096

    /// Creates `launches` if it is missing, then `<id.uuidString>` inside it.
    ///
    /// The directory's name is the label's suffix, `daemonLabelPrefix +
    /// <dirname>`, which is how `OrphanGC` pairs a directory with its job.
    static func create(id: UUID, in launches: URL) throws -> URL {
        try makeDirectory(launches, allowExisting: true)
        let directory = launches.appendingPathComponent(id.uuidString, isDirectory: true)
        try makeDirectory(directory, allowExisting: false)
        return directory
    }

    /// Writes `job.plist`, mode `0600`, into a fresh launch directory.
    static func writeJobPlist(_ data: Data, in directory: URL) throws {
        let url = directory.appendingPathComponent(HelperLaunchJob.jobPlistName)
        try writeFile(data, to: url, flags: O_EXCL)
    }

    /// `open(claim, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600)`: EEXIST is
    /// `.alreadyClaimed`, ENOENT `.directoryGone`.
    static func claim(in directory: URL) -> ClaimOutcome {
        let path = directory.appendingPathComponent(claimFileName).path
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, fileMode)
        guard fd >= 0 else {
            let code = errno
            switch code {
            case EEXIST: return .alreadyClaimed
            case ENOENT: return .directoryGone
            default: return .failed(LaunchDirectoryError("create", path, errno: code).message)
            }
        }
        // The claim is held by the file existing, so a failed fchmod cannot
        // undo it; the empty file's mode is hygiene only.
        _ = fchmod(fd, fileMode)
        close(fd)
        return .claimed
    }

    /// The `pid` file's contents, or nil while there is no `pid` file.
    static func readPid(in directory: URL) -> PidFileContents? {
        let path = directory.appendingPathComponent(HelperLaunchJob.pidFileName).path
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            return errno == ENOENT ? nil : .malformed
        }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: pidFileReadLimit + 1)
        var count = 0
        while count < bytes.count {
            let read = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress! + count, buffer.count - count)
            }
            if read < 0 {
                if errno == EINTR { continue }
                return .malformed
            }
            if read == 0 { break }
            count += read
        }
        guard count <= pidFileReadLimit else { return .malformed }
        return .parse(String(bytes: bytes[..<count], encoding: .utf8) ?? "")
    }

    /// Writes `<pid>\n` to `pid.tmp`, mode `0600`, then renames it to `pid`.
    static func writePid(_ pid: pid_t, in directory: URL) throws {
        try writeResult("\(pid)\n", in: directory)
    }

    /// Writes `errorRecord(reason)` the same way as `writePid`.
    static func writeError(_ reason: String, in directory: URL) throws {
        try writeResult(errorRecord(reason), in: directory)
    }

    /// `error: <reason>\n`, with `reason` cut short where the whole record
    /// would pass `pidFileReadLimit` bytes, which `readPid` reads as
    /// malformed: a reason naming a long path would otherwise leave the
    /// launcher waiting out its deadline instead of reporting the failure.
    /// The cut falls between Unicode scalars, so the record stays UTF-8.
    static func errorRecord(_ reason: String) -> String {
        let budget = pidFileReadLimit - PidFileContents.errorPrefix.utf8.count - 1
        var kept = String.UnicodeScalarView()
        var used = 0
        for scalar in reason.unicodeScalars {
            let width = UTF8.width(scalar)
            if used + width > budget { break }
            kept.append(scalar)
            used += width
        }
        return PidFileContents.errorPrefix + String(kept) + "\n"
    }

    // MARK: - Private

    private static func writeResult(_ text: String, in directory: URL) throws {
        let temporary = directory.appendingPathComponent(pidTemporaryName)
        let final = directory.appendingPathComponent(HelperLaunchJob.pidFileName)
        try writeFile(Data(text.utf8), to: temporary, flags: O_TRUNC)
        guard rename(temporary.path, final.path) == 0 else {
            let code = errno
            unlink(temporary.path)
            throw LaunchDirectoryError("rename to", final.path, errno: code)
        }
    }

    private static func makeDirectory(_ url: URL, allowExisting: Bool) throws {
        guard mkdir(url.path, directoryMode) == 0 else {
            let code = errno
            if code == EEXIST && allowExisting { return }
            throw LaunchDirectoryError("create", url.path, errno: code)
        }
        guard chmod(url.path, directoryMode) == 0 else {
            let code = errno
            rmdir(url.path)
            throw LaunchDirectoryError("set the mode of", url.path, errno: code)
        }
    }

    private static func writeFile(_ data: Data, to url: URL, flags: Int32) throws {
        let path = url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC | flags, fileMode)
        guard fd >= 0 else { throw LaunchDirectoryError("create", path, errno: errno) }
        defer { close(fd) }
        guard fchmod(fd, fileMode) == 0 else { throw LaunchDirectoryError("set the mode of", path, errno: errno) }
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw LaunchDirectoryError("write", path, errno: errno)
                }
                offset += written
            }
        }
    }
}
