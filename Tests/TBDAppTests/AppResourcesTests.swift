import Foundation
import Testing
@testable import TBDApp

/// `AppResources` finds files in `TBD_TBDApp.bundle` without SwiftPM's
/// generated `Bundle.module`, whose only fallback is the compiling machine's
/// `.build`: an installed app that relies on it aborts at its first lookup
/// once that directory is gone.
@Suite struct AppResourcesTests {

    /// A scratch directory under the process temp dir — never `~/tbd`.
    private static func makeScratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("app-resources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func write(_ contents: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    /// The tripwire for the real bundle going missing. Under the test harness
    /// it resolves through the marker bundle's parent: the resource bundle is
    /// a SIBLING of the `.xctest`, not inside it.
    @Test func resolvesTheShippedResourcesUnderTheTestHarness() throws {
        let css = try #require(AppResources.url(forResource: "markdown-default", withExtension: "css"))
        #expect(css.pathComponents.contains(AppResources.bundleName))
        #expect(AppResources.url(forResource: "markdown-stylesheets", withExtension: "md") != nil)
        let iconsDirectory = css.deletingLastPathComponent().appendingPathComponent("Icons")
        let firstSVG = try FileManager.default.contentsOfDirectory(atPath: iconsDirectory.path)
            .first { $0.hasSuffix(".svg") }
        let anIcon = try #require(firstSVG)
        let iconName = String(anIcon.dropLast(".svg".count))
        #expect(AppResources.url(forResource: iconName, withExtension: "svg", subdirectory: "Icons") != nil)
    }

    /// An installed app is the case `Bundle.module` gets wrong: the bundle is
    /// staged in `TBD.app/Contents/Resources`, the build directory is
    /// nowhere, and the main bundle and the code's bundle are both TBD.app.
    @Test func resolvesFromAnInstalledAppsResources() throws {
        let root = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("TBD.app")
        let resources = app.appendingPathComponent("Contents/Resources")
        let css = resources.appendingPathComponent(AppResources.bundleName)
            .appendingPathComponent("markdown-default.css")
        try Self.write("body {}", to: css)

        let containers = AppResources.candidateContainerURLs(
            mainResourceURL: resources,
            mainExecutableURL: app.appendingPathComponent("Contents/MacOS/TBDApp"),
            ownerBundleURL: app)
        #expect(containers.map(\.path) == [
            resources.path,
            app.appendingPathComponent("Contents/MacOS").path,
            app.path,
            root.path,
        ])
        let found = AppResources.url(forResource: "markdown-default", withExtension: "css", in: containers)
        #expect(found?.standardizedFileURL.path == css.standardizedFileURL.path)
    }

    /// The app run straight from `.build`: no Contents, the executable's
    /// directory holds the bundle, and duplicates collapse.
    @Test func resolvesBesideABareExecutableAndDeduplicates() throws {
        let root = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let buildDirectory = root.appendingPathComponent("debug")
        let css = buildDirectory.appendingPathComponent(AppResources.bundleName)
            .appendingPathComponent("markdown-default.css")
        try Self.write("body {}", to: css)

        let containers = AppResources.candidateContainerURLs(
            mainResourceURL: buildDirectory,
            mainExecutableURL: buildDirectory.appendingPathComponent("TBDApp"),
            ownerBundleURL: buildDirectory)
        #expect(containers.map(\.path) == [buildDirectory.path, root.path])
        let found = AppResources.url(forResource: "markdown-default", withExtension: "css", in: containers)
        #expect(found?.standardizedFileURL.path == css.standardizedFileURL.path)
    }

    /// SwiftPM's native backend emits a flat resource bundle; the `swiftbuild`
    /// backend nests resources under `Contents/Resources`. Both must resolve,
    /// from whichever container holds the bundle.
    @Test(arguments: [[String](), ["Contents", "Resources"]])
    func acceptsEitherBundleLayout(layout: [String]) throws {
        let root = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let resources = layout.reduce(
            root.appendingPathComponent("container").appendingPathComponent(AppResources.bundleName)
        ) { $0.appendingPathComponent($1) }
        let css = resources.appendingPathComponent("markdown-default.css")
        let icon = resources.appendingPathComponent("Icons").appendingPathComponent("pr-open.svg")
        try Self.write("body {}", to: css)
        try Self.write("<svg/>", to: icon)
        let containers = [empty, root.appendingPathComponent("container")]

        let foundCSS = AppResources.url(forResource: "markdown-default", withExtension: "css", in: containers)
        #expect(foundCSS?.standardizedFileURL.path == css.standardizedFileURL.path)
        let foundIcon = AppResources.url(
            forResource: "pr-open", withExtension: "svg", subdirectory: "Icons", in: containers)
        #expect(foundIcon?.standardizedFileURL.path == icon.standardizedFileURL.path)
    }

    /// A missing file answers nil, after every layout in every container was
    /// tried, where `Bundle.module` would have ended the process.
    @Test func answersNilAfterSearchingEveryLayoutInEveryContainer() throws {
        let root = try Self.makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let one = root.appendingPathComponent("one")
        let two = root.appendingPathComponent("two")
        // A directory named like the file is not the file.
        try FileManager.default.createDirectory(
            at: one.appendingPathComponent(AppResources.bundleName).appendingPathComponent("markdown-default.css"),
            withIntermediateDirectories: true)

        #expect(AppResources.url(forResource: "markdown-default", withExtension: "css", in: [one, two]) == nil)
        #expect(AppResources.candidateURLs(forResource: "markdown-default", withExtension: "css", in: [one, two])
            .map(\.path) == [
                one.path + "/TBD_TBDApp.bundle/markdown-default.css",
                one.path + "/TBD_TBDApp.bundle/Contents/Resources/markdown-default.css",
                two.path + "/TBD_TBDApp.bundle/markdown-default.css",
                two.path + "/TBD_TBDApp.bundle/Contents/Resources/markdown-default.css",
            ])
    }

    /// `Bundle.module` is SwiftPM's generated accessor: it finds a resource
    /// bundle only at the main bundle's root or at the compiling machine's
    /// `.build`, and calls `fatalError` otherwise, so any use of it in TBD's
    /// own code is an installed app that aborts once that `.build` is gone.
    /// Resource lookups go through `AppResources` (the app) or
    /// `SQLMigrationLoader.candidateContainerURLs()` (the daemon) instead.
    ///
    /// Pinned against the source text because the failure only shows on a
    /// machine without the build directory, which no test run can be. Lines
    /// that are comments, or the part of a line after ` //`, may mention it.
    @Test("no source in Sources/ reads Bundle.module")
    func noSourceReadsBundleModule() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/TBDAppTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let sources = root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        var offenders: [String] = []
        var scanned = 0

        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            scanned += 1
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("*"), !trimmed.hasPrefix("/*") else { continue }
                let code = trimmed.components(separatedBy: " //").first ?? trimmed
                guard code.range(of: #"Bundle\.module|bundle:\s*\.module"#, options: .regularExpression) != nil else { continue }
                offenders.append("\(file.path.replacingOccurrences(of: root.path + "/", with: "")):\(index + 1): \(trimmed)")
            }
        }

        #expect(scanned > 100, "the source scan found almost nothing to read — it is passing vacuously")
        #expect(
            offenders.isEmpty,
            "these read SwiftPM's generated Bundle.module, which aborts an installed app: \(offenders.joined(separator: "; "))"
        )
    }
}
