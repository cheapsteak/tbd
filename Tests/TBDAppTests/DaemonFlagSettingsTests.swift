import Foundation
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

/// The Settings toggles for daemon-held feature flags. Each setter writes the
/// gesture through its injected closure and reads the daemon back, and a
/// failed write is surfaced rather than followed by a refresh. The setters
/// share that shape, so one parameterized suite runs every one of them down
/// both branches and the failure path; the contracts only one flag has follow
/// the shared tests.
///
/// Every `AppState` here runs over its own throwaway `UserDefaults` suite —
/// `.standard` on this unbundled executable is the developer's real
/// `TBDApp.plist`.
@MainActor
@Suite("Daemon flag settings")
struct DaemonFlagSettingsTests {
    private func withAppState(_ body: (AppState) async -> Void) async {
        let suite = TestDefaultsSuite("tbd-daemon-flag-settings")
        let defaults = suite.defaults
        await body(AppState(userDefaults: defaults))
        suite.tearDown()
    }

    // MARK: - The shared setter shape

    @Test(arguments: DaemonFlagToggle.allCases)
    func setterPersistsOnAndRefreshesCapabilities(_ flag: DaemonFlagToggle) async {
        await withAppState { state in
            var written: [Bool] = []
            var refreshes = 0
            flag.installSetter(on: state) { @MainActor enabled in written.append(enabled) }
            state.daemonCapabilitiesFetcher = { @MainActor in
                refreshes += 1
                return flag.capabilities(reporting: true)
            }

            await flag.set(true, on: state)

            #expect(written == [true])
            #expect(refreshes == 1, "the toggle must read the daemon back, not its own guess")
            #expect(flag.reported(by: state.daemonCapabilities) == true)
        }
    }

    /// The off branch is its own test rather than a second assertion: a setter
    /// that ignored its argument would pass the on-only test.
    @Test(arguments: DaemonFlagToggle.allCases)
    func setterPersistsOffAndRefreshesCapabilities(_ flag: DaemonFlagToggle) async {
        await withAppState { state in
            var written: [Bool] = []
            flag.installSetter(on: state) { @MainActor enabled in written.append(enabled) }
            state.daemonCapabilitiesFetcher = { @MainActor in
                flag.capabilities(reporting: false)
            }

            await flag.set(false, on: state)

            #expect(written == [false])
            #expect(flag.reported(by: state.daemonCapabilities) == false)
        }
    }

    /// A write the daemon refused must not be followed by a read-back, and must
    /// not leave the toggle showing a state nothing persisted.
    @Test(arguments: DaemonFlagToggle.allCases)
    func setterSurfacesAFailureAndLeavesCapabilitiesAlone(_ flag: DaemonFlagToggle) async {
        struct Boom: Error {}
        await withAppState { state in
            var refreshes = 0
            flag.installSetter(on: state) { @MainActor _ in throw Boom() }
            state.daemonCapabilitiesFetcher = { @MainActor in
                refreshes += 1
                return nil
            }

            await flag.set(true, on: state)

            #expect(refreshes == 0, "a failed write must not be followed by a refresh")
            #expect(state.daemonCapabilities == nil)
            #expect(state.alertMessage != nil)
        }
    }

    // MARK: - Contracts one flag has

    @Test func sessionModUsageFlagFollowsCapabilities() async {
        await withAppState { state in
            #expect(state.daemonCapabilities == nil)
            #expect(state.sessionModUsageEnabled == false)
            state.daemonCapabilities = DaemonFlagToggle.sessionModUsage.capabilities(reporting: true)
            #expect(state.sessionModUsageEnabled == true)
            state.daemonCapabilities = DaemonFlagToggle.sessionModUsage.capabilities(reporting: false)
            #expect(state.sessionModUsageEnabled == false)
        }
    }

    /// Before capabilities arrive the flag reads the shipped default, the
    /// value an install that never chose resolves to.
    @Test func transcriptPromptAnswerFlagFollowsCapabilities() async {
        await withAppState { state in
            let beforeLoad = state.transcriptPromptAnswerEnabled
            #expect(state.daemonCapabilities == nil)
            #expect(beforeLoad == Config.transcriptPromptAnswerDefault)
            state.daemonCapabilities = DaemonFlagToggle.transcriptPromptAnswer.capabilities(reporting: true)
            #expect(state.transcriptPromptAnswerEnabled == true)
            state.daemonCapabilities = DaemonFlagToggle.transcriptPromptAnswer.capabilities(reporting: false)
            #expect(state.transcriptPromptAnswerEnabled == false)
        }
    }

    /// The help string carries promises the operator acts on: a change
    /// applies to sessions started after it, only where Claude Code loads
    /// TBD's mod, and the setting is on unless turned off. Pinned so a rewrite
    /// that drops any of them has to be deliberate.
    @Test func transcriptStreamingHelpStatesWhenTheChangeAppliesAndWhatItNeeds() {
        #expect(
            AppState.transcriptStreamingHelp.contains(
                "Applies to sessions started after a change, and only where Claude Code loads TBD's mod."))
        #expect(AppState.transcriptStreamingHelp.contains("On by default."))
    }

    @Test("the remote transcript live sync toggle help names the hint requirement")
    func remoteTranscriptLiveSyncHelpNamesTheHintRequirement() {
        #expect(GeneralSettingsTab.remoteTranscriptLiveSyncHelp.contains("transcript hint"))
    }

    /// The caption is the toggle's whole explanation, and it carries the promise
    /// that a hibernated session stays asleep.
    @Test("the session restore caption says who comes back and who stays asleep")
    func sessionRestoreCaptionStatesItsPromise() {
        #expect(GeneralSettingsTab.sessionRestoreCaption == "When TBD starts, agent sessions that were "
            + "running come back, a few at a time. Hibernated sessions stay asleep.")
    }

    @Test("a daemon that does not report session restore reads it as the shipped default")
    func unreportedSessionRestoreReadsTheDefault() throws {
        let decoded = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: Data(#"{"controlModeEnabled":false}"#.utf8))
        #expect(decoded.sessionRestoreEnabled == Config.sessionRestoreDefault)
        #expect(Config.sessionRestoreDefault == false, "the flag ships off while it soaks")
    }

    @Test("a daemon that does not report the --chrome preference reads it as on")
    func unreportedClaudeChromeReadsOn() throws {
        let decoded = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: Data(#"{"controlModeEnabled":false}"#.utf8))
        #expect(decoded.claudeChromeEnabled == Config.claudeChromeEnabledDefault)
        #expect(Config.claudeChromeEnabledDefault == true, "the preference ships on")
    }

    /// The help is the toggle's whole explanation. It carries what each
    /// position does and when a change takes effect, so a rewrite that drops
    /// any of them has to be deliberate.
    @Test("the --chrome toggle help says what on and off do and when a change applies")
    func claudeChromeHelpStatesBothPositionsAndWhenAChangeApplies() {
        let help = GeneralSettingsTab.claudeChromeHelp
        #expect(help.contains("adds --chrome to every Claude session it starts or resumes"))
        #expect(help.contains("Off: TBD adds nothing"))
        #expect(help.contains("Enabled by default"))
        #expect(help.contains("applies from the next start"))
        #expect(help.contains("On by default."))
    }

    /// The help text says what the toggle covers and when a change lands:
    /// every Claude session TBD starts or resumes, from its next start.
    @Test("the skip-permissions help says it covers every Claude start and resume, from the next start")
    func claudeSkipPermissionsHelpStatesItsScope() {
        let help = GeneralSettingsTab.claudeSkipPermissionsHelp
        #expect(help.contains("every Claude session TBD starts or resumes"))
        #expect(help.contains("from its next start"))
        #expect(help.contains("On by default."))
    }

    @Test("a daemon that does not report skip-permissions reads it as the shipped default, on")
    func unreportedClaudeSkipPermissionsReadsTheDefault() throws {
        let decoded = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: Data(#"{"controlModeEnabled":false}"#.utf8))
        #expect(decoded.claudeSkipPermissionsEnabled == Config.claudeSkipPermissionsEnabledDefault)
        #expect(Config.claudeSkipPermissionsEnabledDefault == true, "every install has launched with the flag")
    }

    @Test("a daemon that does not report the account-dialog setting reads it as the shipped default, on")
    func unreportedClaudeCrossAccountResumeReadsTheDefault() throws {
        let decoded = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: Data(#"{"controlModeEnabled":false}"#.utf8))
        #expect(decoded.claudeCrossAccountResumeEnabled == Config.claudeCrossAccountResumeEnabledDefault)
        #expect(Config.claudeCrossAccountResumeEnabledDefault == true, "the preference ships on")
    }

    /// The help is where the user learns what the missing prompt means: the
    /// other account gets the conversation and the files Claude read.
    @Test("the account-dialog help says what is shared, what off does and when a change applies")
    func claudeCrossAccountResumeHelpStatesWhatIsShared() {
        let help = GeneralSettingsTab.claudeCrossAccountResumeHelp
        #expect(help.contains(
            "conversation, including files Claude read, is shared with the new account without a prompt"))
        #expect(help.contains("picked by you or by TBD"))
        #expect(help.contains("Off: Claude asks."))
        #expect(help.contains("applies from the next start"))
        #expect(help.contains("On by default."))
    }

    @Test("a daemon that does not report remote transcript live sync reads it as off")
    func unreportedRemoteTranscriptLiveSyncReadsOff() throws {
        let decoded = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: Data(#"{"controlModeEnabled":false}"#.utf8))
        #expect(decoded.remoteTranscriptLiveSyncEnabled == false)
        #expect(Config.remoteTranscriptLiveSyncEnabledDefault == false, "the flag ships off while it soaks")
    }
}

/// One case per daemon flag whose Settings toggle goes through the shared
/// write-then-read-back setter shape. Adding a flag with that shape is a case
/// here and an arm in each switch, and the three shared tests cover it.
enum DaemonFlagToggle: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case prPollSchedule
    case sessionModUsage
    case transcriptPromptAnswer
    case transcriptStreaming
    case remoteTranscriptLiveSync
    case sessionRestore
    case claudeChrome
    case claudeSkipPermissions
    case claudeCrossAccountResume

    var testDescription: String { rawValue }

    /// Replace the closure this flag's setter writes the gesture through.
    @MainActor
    func installSetter(on state: AppState, _ setter: @escaping @MainActor (Bool) async throws -> Void) {
        switch self {
        case .prPollSchedule: state.prPollScheduleFlagSetter = setter
        case .sessionModUsage: state.sessionModUsageFlagSetter = setter
        case .transcriptPromptAnswer: state.transcriptPromptAnswerFlagSetter = setter
        case .transcriptStreaming: state.transcriptStreamingFlagSetter = setter
        case .remoteTranscriptLiveSync: state.remoteTranscriptLiveSyncFlagSetter = setter
        case .sessionRestore: state.sessionRestoreFlagSetter = setter
        case .claudeChrome: state.claudeChromeFlagSetter = setter
        case .claudeSkipPermissions: state.claudeSkipPermissionsSetter = setter
        case .claudeCrossAccountResume: state.claudeCrossAccountResumeSetter = setter
        }
    }

    /// The toggle's gesture: the setter under test.
    @MainActor
    func set(_ enabled: Bool, on state: AppState) async {
        switch self {
        case .prPollSchedule: await state.setPRPollScheduleEnabled(enabled)
        case .sessionModUsage: await state.setSessionModUsageEnabled(enabled)
        case .transcriptPromptAnswer: await state.setTranscriptPromptAnswerEnabled(enabled)
        case .transcriptStreaming: await state.setTranscriptStreamingEnabled(enabled)
        case .remoteTranscriptLiveSync: await state.setRemoteTranscriptLiveSyncEnabled(enabled)
        case .sessionRestore: await state.setSessionRestoreEnabled(enabled)
        case .claudeChrome: await state.setClaudeChromeEnabled(enabled)
        case .claudeSkipPermissions: await state.setClaudeSkipPermissionsEnabled(enabled)
        case .claudeCrossAccountResume: await state.setClaudeCrossAccountResumeEnabled(enabled)
        }
    }

    /// A capabilities reply that reports this flag as `enabled`.
    func capabilities(reporting enabled: Bool) -> DaemonCapabilitiesResult {
        var result = DaemonCapabilitiesResult()
        switch self {
        case .prPollSchedule: result.prPollScheduleEnabled = enabled
        case .sessionModUsage: result.sessionModUsageEnabled = enabled
        case .transcriptPromptAnswer: result.transcriptPromptAnswerEnabled = enabled
        case .transcriptStreaming: result.transcriptStreamingEnabled = enabled
        case .remoteTranscriptLiveSync: result.remoteTranscriptLiveSyncEnabled = enabled
        case .sessionRestore: result.sessionRestoreEnabled = enabled
        case .claudeChrome: result.claudeChromeEnabled = enabled
        case .claudeSkipPermissions: result.claudeSkipPermissionsEnabled = enabled
        case .claudeCrossAccountResume: result.claudeCrossAccountResumeEnabled = enabled
        }
        return result
    }

    /// What `capabilities` reports for this flag, or nil when there is no reply.
    func reported(by capabilities: DaemonCapabilitiesResult?) -> Bool? {
        guard let capabilities else { return nil }
        switch self {
        case .prPollSchedule: return capabilities.prPollScheduleEnabled
        case .sessionModUsage: return capabilities.sessionModUsageEnabled
        case .transcriptPromptAnswer: return capabilities.transcriptPromptAnswerEnabled
        case .transcriptStreaming: return capabilities.transcriptStreamingEnabled
        case .remoteTranscriptLiveSync: return capabilities.remoteTranscriptLiveSyncEnabled
        case .sessionRestore: return capabilities.sessionRestoreEnabled
        case .claudeChrome: return capabilities.claudeChromeEnabled
        case .claudeSkipPermissions: return capabilities.claudeSkipPermissionsEnabled
        case .claudeCrossAccountResume: return capabilities.claudeCrossAccountResumeEnabled
        }
    }
}
