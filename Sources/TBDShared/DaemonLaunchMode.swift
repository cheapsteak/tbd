import Foundation

/// How a launcher should start the daemon: itself (`direct`), or through the
/// TBD Server helper app. `TBDDaemon --launch-mode --home <home>` prints one
/// `outputLine`; every launcher parses it with `init(outputLine:)`, which
/// reads anything unexpected as `.direct`.
public enum DaemonLaunchMode: Equatable, Sendable {
    case direct
    case helper(executablePath: String)

    private static let helperPrefix = "helper "

    /// `direct`, or `helper <absolute path>`.
    public var outputLine: String {
        switch self {
        case .direct: return "direct"
        case .helper(let path): return Self.helperPrefix + path
        }
    }

    /// Trims one trailing newline. Anything but `direct` or `helper <absolute
    /// path>` (a single line) is `.direct`.
    public init(outputLine: String) {
        var line = outputLine
        if line.hasSuffix("\n") { line.removeLast() }
        if line.hasPrefix(Self.helperPrefix), !line.contains("\n") {
            let path = String(line.dropFirst(Self.helperPrefix.count))
            if path.hasPrefix("/") {
                self = .helper(executablePath: path)
                return
            }
        }
        self = .direct
    }

    /// A launcher kills a probe still running after this long.
    public static let probeTimeLimit: Duration = .seconds(5)

    public static func probeArguments(home: String) -> [String] {
        ["--launch-mode", "--home", home]
    }

    /// The home for exactly `--launch-mode --home <non-empty>`; nil otherwise.
    public static func parseProbeArguments(_ arguments: [String]) -> String? {
        guard arguments.count == 3, arguments[0] == "--launch-mode",
              arguments[1] == "--home", !arguments[2].isEmpty else { return nil }
        return arguments[2]
    }

    /// `base` minus `TBD_HANDOVER_FROM_PID`, with `TBD_HOME=<fence>/tbd`,
    /// `TBD_SOCKET_PATH=<fence>/s`, `TBD_MOD_SOCKET_PATH=<fence>/m`,
    /// `HOME=<fence>` and `CFFIXED_USER_HOME=<fence>`, so a daemon binary that
    /// predates the probe serves harmlessly in an empty directory until the
    /// launcher kills it. Each socket has its own override that wins over
    /// `TBD_HOME`, so each is fenced by name: an inherited mod socket path
    /// would let that daemon replace the live daemon's mod listener.
    public static func fencedProbeEnvironment(base: [String: String], fence: String) -> [String: String] {
        var env = base
        env.removeValue(forKey: "TBD_HANDOVER_FROM_PID")
        env["TBD_HOME"] = fence + "/tbd"
        env["TBD_SOCKET_PATH"] = fence + "/s"
        env["TBD_MOD_SOCKET_PATH"] = fence + "/m"
        env["HOME"] = fence
        env["CFFIXED_USER_HOME"] = fence
        return env
    }
}
