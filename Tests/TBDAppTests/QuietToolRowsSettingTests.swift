import Foundation
import Testing
@testable import TBDApp
import TestSupport

/// Tier 1. The "Quieter tool rows" setting is an app-only `UserDefaults` key
/// that Settings and the three transcript panes read through `@AppStorage`
/// with `AppState.quietToolRowsDefault`
/// (`docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.1).
///
/// Every test reads an isolated `TestDefaultsSuite`, never `.standard`: the
/// unbundled app's `.standard` domain is the developer's real `TBDApp.plist`.
@MainActor
@Suite("Quiet tool rows setting")
struct QuietToolRowsSettingTests {
    /// What `@AppStorage(AppState.quietToolRowsKey)` initialised with
    /// `AppState.quietToolRowsDefault` yields: the stored Bool, or the default
    /// when the key is unset.
    private func appStorageRead(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: AppState.quietToolRowsKey) as? Bool ?? AppState.quietToolRowsDefault
    }

    @Test("the setting lives under the key the toggle and the panes name")
    func keyName() {
        #expect(AppState.quietToolRowsKey == "quietToolRows")
    }

    @Test("the shipped default is on")
    func defaultIsOn() {
        #expect(AppState.quietToolRowsDefault == true)
    }

    @Test("an unset key reads as the default")
    func unsetReadsDefault() {
        withTestDefaults("QuietToolRows.unset") { defaults in
            #expect(defaults.object(forKey: AppState.quietToolRowsKey) == nil)
            #expect(appStorageRead(defaults) == AppState.quietToolRowsDefault)
        }
    }

    /// An explicit off is stored as a value, not as the absence of one, so it
    /// is told apart from "never chose" and survives a relaunch.
    @Test("an explicit off is kept and is not read as unset")
    func explicitOffIsKept() {
        let suite = TestDefaultsSuite("QuietToolRows.relaunch")
        defer { suite.tearDown() }
        suite.defaults.set(false, forKey: AppState.quietToolRowsKey)

        let relaunched = suite.reopen()
        #expect(relaunched.object(forKey: AppState.quietToolRowsKey) as? Bool == false)
        #expect(appStorageRead(relaunched) == false)
    }
}
