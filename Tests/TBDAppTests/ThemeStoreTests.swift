import Foundation
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

@MainActor
@Suite("ThemeStore")
struct ThemeStoreTests {
    /// Returns a fresh, isolated themes directory for each test.
    /// Creates the directory on disk and returns its URL directly,
    /// with no setenv — so parallel tests never race on TBD_HOME.
    private func makeIsolatedThemesDir() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-themestore-tests-\(UUID().uuidString)")
            .appendingPathComponent("terminal-themes")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Returns a themes-directory URL under a unique temp path that nothing
    /// creates, for tests that never touch the disk, so they leave nothing
    /// behind.
    private func missingThemesDir() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-themestore-tests-\(UUID().uuidString)")
            .appendingPathComponent("terminal-themes")
    }

    @Test("returns empty when the themes dir doesn't exist yet")
    func emptyWhenDirMissing() async {
        // Pass a URL that doesn't exist — ThemeStore should handle it silently.
        let nonExistent = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-themestore-tests-\(UUID().uuidString)")
            .appendingPathComponent("terminal-themes")
        let store = ThemeStore(themesDirectory: nonExistent)
        store.reloadFromDisk()
        #expect(store.userThemes.isEmpty)
    }

    @Test("loads all valid JSON theme files")
    func loadsValidThemes() async throws {
        let themesDir = try makeIsolatedThemesDir()

        let theme = UserTerminalTheme(
            schemaVersion: 1, id: "my-test", displayName: "My Test",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        let data = try JSONEncoder().encode(theme)
        try data.write(to: themesDir.appendingPathComponent("my-test.json"))

        let store = ThemeStore(themesDirectory: themesDir)
        store.reloadFromDisk()
        #expect(store.userThemes.count == 1)
        #expect(store.userThemes.first?.id == "my-test")
    }

    @Test("skips malformed JSON files and records the error")
    func skipsMalformed() async throws {
        let themesDir = try makeIsolatedThemesDir()
        try "{ not json".write(
            to: themesDir.appendingPathComponent("bad.json"),
            atomically: true, encoding: .utf8
        )

        let store = ThemeStore(themesDirectory: themesDir)
        store.reloadFromDisk()
        #expect(store.userThemes.isEmpty)
        #expect(store.loadErrors.count == 1)
        #expect(store.loadErrors.first?.filename == "bad.json")
    }

    @Test("ignores files that aren't .json")
    func ignoresNonJSON() async throws {
        let themesDir = try makeIsolatedThemesDir()
        try "ignored".write(
            to: themesDir.appendingPathComponent("foo.toml"),
            atomically: true, encoding: .utf8
        )

        let store = ThemeStore(themesDirectory: themesDir)
        store.reloadFromDisk()
        #expect(store.userThemes.isEmpty)
        #expect(store.loadErrors.isEmpty)
    }

    @Test("saveAs slugifies the display name and writes JSON")
    func saveAsSlugifies() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)

        let id = try store.saveAs(
            UserTerminalTheme(
                schemaVersion: 1, id: "", displayName: "My Cool Theme!",
                ansi: Array(repeating: "#000000", count: 16),
                foreground: "#ffffff", background: "#000000",
                cursor: "#ffffff", selection: "#505050"
            ),
            suggestedDisplayName: "My Cool Theme!"
        )
        #expect(id == "my-cool-theme")
        let file = themesDir.appendingPathComponent("my-cool-theme.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("saveAs deduplicates by appending -2, -3 etc.")
    func saveAsDedupes() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)
        let draft = UserTerminalTheme(
            schemaVersion: 1, id: "", displayName: "Gruvbox Dark Copy",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        let id1 = try store.saveAs(draft, suggestedDisplayName: "Gruvbox Dark Copy")
        let id2 = try store.saveAs(draft, suggestedDisplayName: "Gruvbox Dark Copy")
        let id3 = try store.saveAs(draft, suggestedDisplayName: "Gruvbox Dark Copy")
        #expect(id1 == "gruvbox-dark-copy")
        #expect(id2 == "gruvbox-dark-copy-2")
        #expect(id3 == "gruvbox-dark-copy-3")
    }

    @Test("saveAs refuses ids that collide with bundled schemes")
    func saveAsRefusesBundledCollision() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)
        let draft = UserTerminalTheme(
            schemaVersion: 1, id: "", displayName: "Gruvbox Dark",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        #expect(throws: ThemeStore.SaveError.self) {
            try store.saveAs(draft, suggestedDisplayName: "Gruvbox Dark")
        }
    }

    @Test("save overwrites the existing file for the same id")
    func saveOverwrites() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)
        let draft = UserTerminalTheme(
            schemaVersion: 1, id: "", displayName: "Foo",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        let id = try store.saveAs(draft, suggestedDisplayName: "Foo")

        let edited = UserTerminalTheme(
            schemaVersion: 1, id: id, displayName: "Foo",
            ansi: Array(repeating: "#ff0000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        try store.save(edited)
        store.reloadFromDisk()
        #expect(store.userThemes.first?.ansi[0].red == UInt16(0xff) * 257)
    }

    @Test("delete moves the file into .trash/ with a timestamp suffix")
    func deleteSoftDeletes() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)
        let draft = UserTerminalTheme(
            schemaVersion: 1, id: "", displayName: "Throwaway",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        let id = try store.saveAs(draft, suggestedDisplayName: "Throwaway")

        try store.delete(id: id)

        let originalPath = themesDir.appendingPathComponent("\(id).json")
        #expect(!FileManager.default.fileExists(atPath: originalPath.path))

        let trashDir = themesDir.appendingPathComponent(".trash")
        let trashed = try FileManager.default.contentsOfDirectory(atPath: trashDir.path)
        #expect(trashed.count == 1)
        #expect(trashed[0].hasPrefix("\(id)-"))
    }

    // MARK: - Watching
    //
    // These tests never wait on a watcher. A test that needs a change
    // reported calls the watcher's callback itself, on a watcher from
    // `FakeWatcherFactory` or on the app's watcher made without starting it,
    // and none takes the app's watcher further than start and stop. The
    // watcher the app runs is an FSEvents stream, whose events come from
    // `fseventsd`, a daemon outside the test process: on a loaded CI runner
    // it took up to 88 s to deliver and sometimes delivered nothing in 120 s.
    // Tier 1, except that `watcherReloadsOnExternalAdd` writes a theme file
    // to a temp directory, and `fsEventsWatcherCreatesItsDirectoryAndStopsTwice`
    // creates one and starts a stream on it.

    @Test("startWatching starts one watcher, on the themes directory, however often it is called")
    func startWatchingStartsOneWatcherOnTheThemesDirectory() {
        let themesDir = missingThemesDir()
        let factory = FakeWatcherFactory()
        let store = ThemeStore(themesDirectory: themesDir, makeWatcher: { factory.make($0) })
        #expect(factory.made.isEmpty, "a store made a watcher before startWatching")

        store.startWatching()
        store.startWatching()
        defer { store.stopWatching() }

        #expect(factory.made.count == 1)
        let started = factory.made.first?.startedDirectories
        #expect(started == [themesDir])
    }

    @Test("a theme file added to the directory loads when the watcher reports a change, not before")
    func watcherReloadsOnExternalAdd() throws {
        let themesDir = try makeIsolatedThemesDir()
        let factory = FakeWatcherFactory()
        let store = ThemeStore(themesDirectory: themesDir, makeWatcher: { factory.make($0) })
        store.startWatching()
        defer { store.stopWatching() }
        let watcher = try #require(factory.made.first)

        let theme = UserTerminalTheme(
            schemaVersion: 1, id: "ext", displayName: "Ext",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        try JSONEncoder().encode(theme)
            .write(to: themesDir.appendingPathComponent("ext.json"))
        #expect(store.userThemes.isEmpty, "the file loaded before the watcher reported a change")

        watcher.onChange()

        let loaded = store.userThemes.map(\.id)
        #expect(loaded == ["ext"])
    }

    @Test("stopWatching stops the watcher, and a later startWatching starts a new one")
    func stopWatchingStopsTheWatcher() throws {
        let themesDir = missingThemesDir()
        let factory = FakeWatcherFactory()
        let store = ThemeStore(themesDirectory: themesDir, makeWatcher: { factory.make($0) })
        store.startWatching()
        let first = try #require(factory.made.first)

        store.stopWatching()
        #expect(first.stopCount == 1)

        store.startWatching()
        defer { store.stopWatching() }
        #expect(factory.made.count == 2)
        let restarted = factory.made.last?.startedDirectories
        #expect(restarted == [themesDir])
    }

    @Test("the watcher's callback does not keep the store alive, and does nothing once it is gone")
    func watcherCallbackHoldsTheStoreWeakly() throws {
        let themesDir = missingThemesDir()
        let factory = FakeWatcherFactory()
        var store: ThemeStore? = ThemeStore(themesDirectory: themesDir, makeWatcher: { factory.make($0) })
        store?.startWatching()
        let watcher = try #require(factory.made.first)
        weak var released = store

        store = nil

        let wasReleased = released == nil
        #expect(wasReleased, "the watcher's callback kept the store alive")
        // Holding the store `unowned` instead of `weak` traps here.
        watcher.onChange()
    }

    @Test("a store built without a factory makes the FSEvents watcher and hands it the change callback")
    func defaultFactoryMakesTheFSEventsWatcher() throws {
        let store = ThemeStore()
        let calls = CallCount()

        // Makes the watcher without starting it, so no FSEvents stream exists.
        let made = store.makeWatcher { calls.value += 1 }
        let watcher = try #require(made as? ThemeDirectoryWatcher)
        watcher.onChange()

        #expect(calls.value == 1)
    }

    /// Goes only as far as starting and stopping a stream, and asserts no file
    /// event: events come from `fseventsd`, whose delivery a test cannot bound.
    /// Starting and stopping one is safe in the test process, where every
    /// `AppState()` starts one through `ThemeStore.startWatching()`.
    @Test("the FSEvents watcher creates a missing directory on start, and stopping it twice is safe")
    func fsEventsWatcherCreatesItsDirectoryAndStopsTwice() {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-themestore-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("terminal-themes")
        let watcher = ThemeDirectoryWatcher(onChange: {})

        watcher.start(directory: dir)
        let created = FileManager.default.fileExists(atPath: dir.path)
        #expect(created, "start(directory:) did not create the missing directory")

        // `stopStream()` clears the stream it releases, so a second stop, and
        // the stop in `deinit`, find nothing to release.
        watcher.stop()
        watcher.stop()
    }

    @Test("saveAs rejects display names that slugify to empty")
    func saveAsRejectsEmptySlug() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)
        let draft = UserTerminalTheme(
            schemaVersion: 1, id: "", displayName: "!!!",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        #expect(throws: ThemeStore.SaveError.self) {
            try store.saveAs(draft, suggestedDisplayName: "!!!")
        }
    }

    @Test("save throws when called for an id that has no file on disk")
    func saveThrowsForUnknownID() async throws {
        let themesDir = try makeIsolatedThemesDir()
        let store = ThemeStore(themesDirectory: themesDir)
        let theme = UserTerminalTheme(
            schemaVersion: 1, id: "ghost", displayName: "Ghost",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        #expect(throws: ThemeStore.SaveError.self) {
            try store.save(theme)
        }
    }

    @Test("save refuses to overwrite a file whose id collides with a bundled scheme")
    func saveRefusesBundledCollision() async throws {
        let themesDir = try makeIsolatedThemesDir()

        // Plant a stray JSON named after a bundled scheme (simulates a manual cp
        // or a future import path) so the fileExists guard would otherwise pass.
        let stray = UserTerminalTheme(
            schemaVersion: 1, id: "gruvbox-dark", displayName: "Stray",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        try JSONEncoder().encode(stray)
            .write(to: themesDir.appendingPathComponent("gruvbox-dark.json"))

        let store = ThemeStore(themesDirectory: themesDir)
        do {
            try store.save(stray)
            Issue.record("expected SaveError.bundledIDCollision")
        } catch let ThemeStore.SaveError.bundledIDCollision(id) {
            #expect(id == "gruvbox-dark")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("when the active theme file vanishes, the schemeID reverts to default")
    func activeThemeVanishesFallsBack() async throws {
        let themesDir = try makeIsolatedThemesDir()

        let suite = TestDefaultsSuite("tbd.test.fallback")
        let defaults = suite.defaults
        defer { suite.tearDown() }
        let appearance = AppearanceSettings(defaults: defaults)
        let store = ThemeStore(themesDirectory: themesDir)
        appearance.themeStore = store

        // Create a user theme and select it.
        let theme = UserTerminalTheme(
            schemaVersion: 1, id: "ephemeral", displayName: "Ephemeral",
            ansi: Array(repeating: "#000000", count: 16),
            foreground: "#ffffff", background: "#000000",
            cursor: "#ffffff", selection: "#505050"
        )
        try JSONEncoder().encode(theme)
            .write(to: themesDir.appendingPathComponent("ephemeral.json"))
        store.reloadFromDisk()
        appearance.schemeID = "ephemeral"
        appearance.draftSchemeOverride = ColorSchemes.scheme(forID: "tango")

        // Externally delete the file (simulates `rm`).
        try FileManager.default.removeItem(at: themesDir.appendingPathComponent("ephemeral.json"))
        store.reloadFromDisk()
        appearance.reconcileWithStore()

        #expect(appearance.schemeID == ColorSchemes.defaultScheme.id)
        #expect(appearance.draftSchemeOverride == nil)
    }
}

// MARK: - Local helpers

/// Stands in for `ThemeDirectoryWatcher`: records what `ThemeStore` asks of it
/// and keeps the change callback, so a test reports a change by calling it.
@MainActor
private final class FakeThemeDirectoryWatcher: ThemeDirectoryWatching {
    let onChange: @MainActor () -> Void
    private(set) var startedDirectories: [URL] = []
    private(set) var stopCount = 0

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    func start(directory: URL) {
        startedDirectories.append(directory)
    }

    func stop() {
        stopCount += 1
    }
}

/// The factory the watching tests hand `ThemeStore`: makes a fake for each
/// call and keeps them in the order it made them.
@MainActor
private final class FakeWatcherFactory {
    private(set) var made: [FakeThemeDirectoryWatcher] = []

    func make(_ onChange: @escaping @MainActor () -> Void) -> any ThemeDirectoryWatching {
        let watcher = FakeThemeDirectoryWatcher(onChange: onChange)
        made.append(watcher)
        return watcher
    }
}

/// Counts calls to a change callback. A class, so the callback and the test
/// share one counter by reference instead of the callback capturing a local
/// `var`.
@MainActor
private final class CallCount {
    var value = 0
}
