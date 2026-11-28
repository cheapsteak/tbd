import Foundation
import TBDKernel

/// How the running daemon was launched, read once from the environment its
/// launcher gave it. Empty values read as nil.
public struct DaemonLaunchInfo: Equatable, Sendable {
    public let launchMode: String?
    public let launchFallbackReason: String?
    public let helperVersion: String?

    public init(environment: [String: String]) {
        func value(_ key: String) -> String? {
            guard let raw = environment[key], !raw.isEmpty else { return nil }
            return raw
        }
        launchMode = value(HelperLaunchEnvironment.mode)
        launchFallbackReason = value(HelperLaunchEnvironment.fallbackReason)
        helperVersion = value(HelperLaunchEnvironment.helperVersion)
    }
}
