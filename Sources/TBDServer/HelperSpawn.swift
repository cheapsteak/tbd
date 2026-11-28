import Darwin

/// Spawning with responsibility disclaimed: the call `--job` uses to start
/// `--serve` as its own responsible process.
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

    /// `RTLD_DEFAULT`, which Swift does not import: `dlsym` then searches
    /// every image loaded into the process.
    private static var defaultSymbolScope: UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(bitPattern: -2)
    }
}
