import Foundation

/// What a viewer hands back to the daemon when it lets a session go.
///
/// The engine writes the preamble itself (`TerminalEngine.handbackPreamble`):
/// libghostty's snapshot writer reads the screen, the history and the modes
/// straight from the terminal, so the handback asks the terminal nothing.
enum HolderHandback {
    /// A `DECRQM` query for each mode a handback carries, as one batch.
    ///
    /// The handback itself never sends it. The engine contract suite feeds it
    /// live as a positive control: a live probe is answered through
    /// `engine(_:send:)`, so a handback that sent nothing really kept quiet.
    static let modeProbe: String = {
        let privateModes = [1003, 1002, 1000, 66, 6, 7, 45, 69, 25, 1006, 1004]
        let ansiModes = [4]
        let queries = privateModes.map { "\u{1b}[?\($0)$p" } + ansiModes.map { "\u{1b}[\($0)$p" }
        return queries.joined()
    }()

    /// How much scrollback the viewer hands back.
    ///
    /// The same figure the daemon sends *out* on an attach
    /// (`HolderReader.scrollbackLines`), because the two directions carry the
    /// same screen and a viewer that handed back less would shrink a session's
    /// history a little on every tab close.
    static let handbackScrollbackLines = 5_000
}
