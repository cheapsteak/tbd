import Foundation

/// The paths the helper programs resolve. This file holds the two store
/// resolvers, the config directory and the host Claude store, each honoring its
/// environment override; `TBDConstants` forwards its members of the same names
/// here, so the logic exists once. The paths derived from them live beside it:
/// the holders directory in `KernelPaths+Holder.swift`, and TBD Server's paths
/// in `KernelPaths+TBDServer.swift`.
///
/// The two resolvers share this file because `no_home_relative_store_path`
/// admits a hand-composed store path in this one file. TBD Server's helper
/// version guard hashes it, since every helper path derives from `configDir`,
/// so an edit here asks for a `HelperVersion` decision; keep anything else out.
public enum KernelPaths {
    /// Base config directory resolved from the given environment dictionary.
    /// Honors `TBD_HOME`; falls back to `~/tbd` when the key is absent or empty.
    public static func configDir(environment: [String: String]) -> URL {
        if let override = environment["TBD_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("tbd")
    }

    /// The host Claude store — `TBD_CLAUDE_HOST_HOME` when set, `~/.claude`
    /// otherwise — resolved from the given environment dictionary.
    ///
    /// **The single resolution point for that override, package-wide.** It
    /// lives in `TBDKernel` because the peer helper's `ShadowPeerRecordStore`
    /// resolves it, and `TBDConstants` forwards to it for `TBDApp`, which does
    /// not link `TBDDaemonLib`:
    /// `LegacyHookSettingsPath` hand-built `homeDirectoryForCurrentUser/.claude`
    /// for a dialog body, which is display-only today but shows the wrong path
    /// under any override and is the exact shape of the leak
    /// `LegacyHookScanner.globalSettingsPath` had.
    /// `ClaudeProfileConfigDirManager.resolveHostBaseDirectory` delegates here.
    public static func claudeHostHome(environment: [String: String]) -> URL {
        if let override = environment["TBD_CLAUDE_HOST_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
    }
}
