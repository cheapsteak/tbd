import Foundation

/// The class whose owning bundle anchors the last two candidate containers.
private final class AppResourcesBundleMarker {}

/// Finds files in TBDApp's SwiftPM resource bundle, `TBD_TBDApp.bundle`.
///
/// Deliberately **not** `Bundle.module`. SwiftPM generates that accessor with
/// two candidates only: `Bundle.main.bundleURL` (an .app's *root*, where
/// codesign refuses unsealed content, so the bundle is staged in
/// `Contents/Resources` instead) and an absolute path into the `.build` that
/// compiled the binary. An installed app therefore resolves the accessor only
/// while that build directory exists, and anywhere else the first lookup calls
/// `fatalError`. This searches places relative to what the running binary can
/// see, in the same way as `SQLMigrationLoader` does for the daemon's bundle,
/// and answers nil for a file it cannot find, so a missing resource degrades
/// the one feature that needed it instead of the process.
enum AppResources {
    /// The name SwiftPM gives TBDApp's resource bundle.
    static let bundleName = "TBD_TBDApp.bundle"

    /// Where resources sit inside the bundle. SwiftPM's native build system
    /// emits a flat bundle; the `swiftbuild` backend emits a macOS-style one
    /// with resources under `Contents/Resources`. Neither backend is pinned.
    static let bundleResourceLayouts: [[String]] = [
        [],
        ["Contents", "Resources"],
    ]

    /// Directories that may contain the resource bundle, most specific first.
    /// The parameters exist so a test can describe an installed app; callers
    /// take the defaults, which describe the running process.
    static func candidateContainerURLs(
        mainResourceURL: URL? = Bundle.main.resourceURL,
        mainExecutableURL: URL? = Bundle.main.executableURL,
        ownerBundleURL: URL = Bundle(for: AppResourcesBundleMarker.self).bundleURL
    ) -> [URL] {
        var candidates: [URL] = []
        var seen: Set<String> = []

        func add(_ url: URL?) {
            guard let url else { return }
            if seen.insert(url.standardizedFileURL.path).inserted {
                candidates.append(url)
            }
        }

        // 1. An installed app: `TBD.app/Contents/Resources`, where
        //    `scripts/restart-bundle-lib.sh` stages every resource bundle.
        add(mainResourceURL)
        // 2. The executable's own directory: the app run straight from
        //    `.build/<config>/TBDApp`, beside its resource bundle.
        add(mainExecutableURL?.deletingLastPathComponent())
        // 3. The bundle owning this module's code, and 4. its parent: under the
        //    test harness the resource bundle is a SIBLING of the `.xctest`.
        add(ownerBundleURL)
        add(ownerBundleURL.deletingLastPathComponent())
        return candidates
    }

    /// Every path `url(forResource:withExtension:subdirectory:in:)` checks, in
    /// order.
    static func candidateURLs(
        forResource name: String,
        withExtension ext: String,
        subdirectory: String? = nil,
        in containers: [URL]
    ) -> [URL] {
        let fileName = "\(name).\(ext)"
        return containers.flatMap { container in
            bundleResourceLayouts.map { layout in
                var url = layout.reduce(container.appendingPathComponent(bundleName)) {
                    $0.appendingPathComponent($1)
                }
                if let subdirectory {
                    url.appendPathComponent(subdirectory)
                }
                return url.appendingPathComponent(fileName)
            }
        }
    }

    /// The first regular file named `<name>.<ext>` in the resource bundle, or
    /// nil when no candidate holds one.
    static func url(
        forResource name: String,
        withExtension ext: String,
        subdirectory: String? = nil,
        in containers: [URL] = candidateContainerURLs()
    ) -> URL? {
        candidateURLs(forResource: name, withExtension: ext, subdirectory: subdirectory, in: containers)
            .first { url in
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue
            }
    }
}
