import Darwin
import Foundation

/// Why `HelperSpawn.spawn` started nothing: `posix_spawn <path> failed:
/// <strerror>`, or the reason a call that sets the spawn up failed.
struct HelperSpawnFailure: LocalizedError, Equatable {
    let reason: String

    var errorDescription: String? { reason }
}

/// Spawning with responsibility disclaimed: the call `--job` uses to start
/// `--serve` as its own responsible process, and `--serve` uses, without the
/// disclaim, to start the daemon.
enum HelperSpawn {
    /// The private libsystem call that marks a spawn's process as its own
    /// responsible process. It is looked up at run time because no SDK header
    /// declares it.
    static let disclaimSymbol = "responsibility_spawnattrs_setdisclaim"

    /// Whether this macOS exports the disclaim call. `--launch` checks it
    /// before submitting a job, so a system without it falls back before
    /// anything is created.
    static var disclaimIsAvailable: Bool {
        dlsym(defaultSymbolScope, disclaimSymbol) != nil
    }

    struct Options: Equatable, Sendable {
        /// `POSIX_SPAWN_SETSID`: the child leads a new session and process
        /// group, with no controlling terminal.
        var newSession: Bool
        /// `responsibility_spawnattrs_setdisclaim(attrs, 1)`: the child is its
        /// own responsible process rather than inheriting this one's.
        var disclaimResponsibility: Bool
    }

    /// Spawns `path` with argv `[path] + arguments` and exactly `environment`.
    ///
    /// The child gets stdin from `/dev/null`, stdout and stderr on `outputFD`
    /// (or `/dev/null` when nil), and no other descriptor of this process:
    /// `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every one a file action does not
    /// name. It also starts with an empty signal mask and every signal at its
    /// default action. A spawn can run on a Swift-concurrency worker thread,
    /// and those block SIGTERM, SIGINT and SIGHUP among others (measured in
    /// `HolderSpawner`); a mask survives `execve`, so without the reset the
    /// daemon, and every holder and agent after it, would start deaf to them.
    static func spawn(path: String, arguments: [String], environment: [String: String],
                      outputFD: Int32?, options: Options) -> Result<pid_t, HelperSpawnFailure> {
        var attributes: posix_spawnattr_t?
        var code = posix_spawnattr_init(&attributes)
        guard code == 0 else { return .failure(callFailure("posix_spawnattr_init", code)) }
        defer { posix_spawnattr_destroy(&attributes) }

        var actions: posix_spawn_file_actions_t?
        code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { return .failure(callFailure("posix_spawn_file_actions_init", code)) }
        defer { posix_spawn_file_actions_destroy(&actions) }

        if let failure = configure(&attributes, options: options) {
            return .failure(failure)
        }
        if let failure = addStandardDescriptors(&actions, outputFD: outputFD) {
            return .failure(failure)
        }

        guard var argv = cStringVector([path] + arguments) else {
            return .failure(copyFailure("arguments", path: path))
        }
        defer { for entry in argv { free(entry) } }
        // Sorted only so the environment reads the same in any diagnostic;
        // the child cannot observe the order.
        let entries: [String] = environment.map { "\($0.key)=\($0.value)" }.sorted()
        guard var envp = cStringVector(entries) else {
            return .failure(copyFailure("environment", path: path))
        }
        defer { for entry in envp { free(entry) } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, path, &actions, &attributes, &argv, &envp)
        guard status == 0 else {
            return .failure(HelperSpawnFailure(reason: "posix_spawn \(path) failed: \(String(cString: strerror(status)))"))
        }
        return .success(pid)
    }

    /// `strings` as a C vector, each one copied by `duplicate` and the whole
    /// ended by nil, as `posix_spawn` takes argv and envp; nil when any copy
    /// fails, having handed every copy already made to `release`.
    ///
    /// A failed `strdup` would otherwise put its nil inside the vector, and
    /// `posix_spawn` would read that as the end: the child would start with
    /// arguments or environment silently cut short.
    static func cStringVector(
        _ strings: [String],
        duplicate: (String) -> UnsafeMutablePointer<CChar>? = { strdup($0) },
        release: (UnsafeMutablePointer<CChar>) -> Void = { free($0) }
    ) -> [UnsafeMutablePointer<CChar>?]? {
        var vector: [UnsafeMutablePointer<CChar>?] = []
        vector.reserveCapacity(strings.count + 1)
        for string in strings {
            guard let copy = duplicate(string) else {
                for case let made? in vector { release(made) }
                return nil
            }
            vector.append(copy)
        }
        vector.append(nil)
        return vector
    }

    // MARK: - Private

    /// The disclaim call's C signature: `int (posix_spawnattr_t *, bool)`.
    private typealias DisclaimFunction = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>?, Int32) -> Int32

    /// Flags, the signal reset, then the disclaim. `posix_spawnattr_setflags`
    /// assigns rather than ORs, so it goes first: nothing set before it can be
    /// overwritten by it.
    private static func configure(_ attributes: inout posix_spawnattr_t?, options: Options) -> HelperSpawnFailure? {
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        if options.newSession {
            flags |= POSIX_SPAWN_SETSID
        }
        var code = posix_spawnattr_setflags(&attributes, Int16(flags))
        guard code == 0 else { return callFailure("posix_spawnattr_setflags", code) }

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        code = posix_spawnattr_setsigmask(&attributes, &emptyMask)
        guard code == 0 else { return callFailure("posix_spawnattr_setsigmask", code) }
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        code = posix_spawnattr_setsigdefault(&attributes, &everySignal)
        guard code == 0 else { return callFailure("posix_spawnattr_setsigdefault", code) }

        if options.disclaimResponsibility {
            guard let symbol = dlsym(defaultSymbolScope, disclaimSymbol) else {
                return HelperSpawnFailure(reason: "\(disclaimSymbol) is unavailable")
            }
            let disclaim = unsafeBitCast(symbol, to: DisclaimFunction.self)
            code = disclaim(&attributes, 1)
            guard code == 0 else { return callFailure(disclaimSymbol, code) }
        }
        return nil
    }

    /// stdout and stderr first, then stdin: should `outputFD` itself be 0, it
    /// reaches 1 and 2 before `/dev/null` replaces it.
    private static func addStandardDescriptors(_ actions: inout posix_spawn_file_actions_t?,
                                               outputFD: Int32?) -> HelperSpawnFailure? {
        for target: Int32 in [1, 2] {
            if let outputFD {
                let code = posix_spawn_file_actions_adddup2(&actions, outputFD, target)
                guard code == 0 else { return callFailure("posix_spawn_file_actions_adddup2", code) }
            } else {
                let code = posix_spawn_file_actions_addopen(&actions, target, "/dev/null", O_WRONLY, 0)
                guard code == 0 else { return callFailure("posix_spawn_file_actions_addopen", code) }
            }
        }
        let code = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        guard code == 0 else { return callFailure("posix_spawn_file_actions_addopen", code) }
        return nil
    }

    /// `strdup` fails only for want of memory.
    private static func copyFailure(_ what: String, path: String) -> HelperSpawnFailure {
        HelperSpawnFailure(reason: "could not copy the \(what) for \(path): \(String(cString: strerror(ENOMEM)))")
    }

    private static func callFailure(_ call: String, _ code: Int32) -> HelperSpawnFailure {
        HelperSpawnFailure(reason: "\(call) failed: \(String(cString: strerror(code)))")
    }

    /// `RTLD_DEFAULT`, which Swift does not import: `dlsym` then searches
    /// every image loaded into the process.
    private static var defaultSymbolScope: UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(bitPattern: -2)
    }
}
