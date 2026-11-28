import Darwin
import Foundation

/// The process macOS holds responsible for another (the one whose privacy
/// grants and local-network permission it inherits).
public enum ResponsibleProcess {
    /// `responsibility_get_pid_responsible_for_pid` is private SPI, looked up at
    /// runtime so a system that lacks it reads as unavailable, not a crash.
    private typealias Function = @convention(c) (pid_t) -> pid_t

    private static let function: Function? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(symbol, to: Function.self)
    }()

    /// Whether the private symbol was found on this system.
    public static var isReadable: Bool { function != nil }

    /// The pid responsible for `pid`, or nil when the symbol is missing or the
    /// lookup returns 0 or less.
    public static func pid(responsibleFor pid: pid_t) -> pid_t? {
        guard pid > 0, let function else { return nil }
        let result = function(pid)
        return result > 0 ? result : nil
    }
}
