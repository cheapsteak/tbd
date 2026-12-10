import Foundation
import Testing
@testable import TBDApp
import TestSupport

/// Tier 1. The "Quieter tool rows" setting is an app-only `UserDefaults` key
/// read through `AppState.quietToolRows(in:)` and, in Settings and the three
/// transcript panes, through `@AppStorage` with `AppState.quietToolRowsDefault`
/// (`docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.1).
///
/// Every test reads an isolated `TestDefaultsSuite`, never `.standard`: the
/// unbundled app's `.standard` domain is the developer's real `TBDApp.plist`.
@MainActor
@Suite("Quiet tool rows setting")
struct QuietToolRowsSettingTests {
    @Test("the setting lives under the key the toggle and the panes name")
    func keyName() {
        #expect(AppState.quietToolRowsKey == "quietToolRows")
    }

    @Test("an unset key reads as the default, which is on")
    func unsetReadsDefault() {
        withTestDefaults("QuietToolRows.unset") { defaults in
            #expect(defaults.object(forKey: AppState.quietToolRowsKey) == nil)
            #expect(AppState.quietToolRowsDefault == true)
            #expect(AppState.quietToolRows(in: defaults) == AppState.quietToolRowsDefault)
        }
    }

    @Test("an explicit choice reads back, on and off", arguments: [true, false])
    func explicitChoiceReadsBack(choice: Bool) {
        withTestDefaults("QuietToolRows.explicit") { defaults in
            defaults.set(choice, forKey: AppState.quietToolRowsKey)
            #expect(AppState.quietToolRows(in: defaults) == choice)
        }
    }

    /// An explicit off is stored as a value, not as the absence of one, so it
    /// is told apart from "never chose" and survives a relaunch.
    @Test("an explicit off survives a relaunch and is not read as unset")
    func explicitOffSurvivesRelaunch() {
        let suite = TestDefaultsSuite("QuietToolRows.relaunch")
        defer { suite.tearDown() }
        suite.defaults.set(false, forKey: AppState.quietToolRowsKey)

        let relaunched = suite.reopen()
        #expect(relaunched.object(forKey: AppState.quietToolRowsKey) as? Bool == false)
        #expect(AppState.quietToolRows(in: relaunched) == false)
    }
}
