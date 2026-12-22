import AppKit
import SwiftUI
import TBDShared
import UniformTypeIdentifiers

/// The Settings window's tabs. `AppState.settingsTab` holds the selected one,
/// so a menu item or a chip can open Settings on a given tab.
enum SettingsTab: Hashable {
    case general
    case repositories
    case terminal
    case modelProfiles
    case phone
}

struct SettingsView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var appState = appState
        TabView(selection: $appState.settingsTab) {
            GeneralSettingsTab()
                .tabItem {
                    Label("General", systemImage: "gear")
                }
                .tag(SettingsTab.general)

            RepositoriesSettingsTab()
                .tabItem {
                    Label("Repositories", systemImage: "folder")
                }
                .tag(SettingsTab.repositories)

            TerminalSettingsView()
                .tabItem {
                    Label("Terminal", systemImage: "terminal")
                }
                .tag(SettingsTab.terminal)

            ModelProfilesSettingsView()
                .tabItem { Label("Model Profiles", systemImage: "key.fill") }
                .tag(SettingsTab.modelProfiles)

            PhoneSettingsView()
                .tabItem { Label("Phone", systemImage: "iphone") }
                .tag(SettingsTab.phone)
        }
        .frame(width: 500, height: 520)
    }
}

// MARK: - General Tab

struct GeneralSettingsTab: View {
    @Environment(AppState.self) var appState
    @AppStorage("enableNotifications") private var enableNotifications: Bool = true
    @AppStorage(AppState.enableTranscriptKey) private var enableTranscript: Bool = AppState.enableTranscriptDefault
    @AppStorage(AppState.quietToolRowsKey) private var quietToolRows: Bool = AppState.quietToolRowsDefault
    @AppStorage(AppState.showScratchSectionKey) private var showScratchSection: Bool = true
    @AppStorage(AppState.chevronBeforeProjectNameKey)
    private var chevronBeforeProjectName: Bool = AppState.chevronBeforeProjectNameDefault
    @AppStorage(AppState.sidebarWorkflowGroupsKey)
    private var sidebarWorkflowGroups: Bool = AppState.sidebarWorkflowGroupsDefault
    @AppStorage(AppState.sidebarCollapseEndedSessionsKey)
    private var sidebarCollapseEndedSessions: Bool = AppState.sidebarCollapseEndedSessionsDefault
    @AppStorage(QueuedPromptComposer.sendImmediatelyKey)
    private var sendFirstMessageImmediately: Bool = QueuedPromptComposer.sendImmediatelyDefault
    @AppStorage(AppState.showClaudeTabUsageTooltipKey) private var showClaudeTabUsageTooltip: Bool = true
    @AppStorage(AppState.usageResetTimeStyleKey)
    private var usageResetTimeStyle: ProfileUsagePresentation.ResetTimeStyle = .timeOfReset
    @AppStorage("enableNotificationSounds") private var enableSounds: Bool = true
    @AppStorage("notificationSoundName") private var soundName: String = "Blow"
    @AppStorage("notificationSoundCustomPath") private var customPath: String = ""
    @AppStorage("errorNotificationSoundName") private var errorSoundName: String = "Sosumi"
    @AppStorage("errorNotificationSoundCustomPath") private var errorCustomPath: String = ""

    @State private var migrating = false
    @State private var migrationResult: TerminalMigrateTransportResult?
    /// In-progress amount text for the hibernate-idle-threshold field. Kept
    /// separate from the committed `hibernateIdleDuration` so a keystroke
    /// never fires an RPC — only `.onSubmit` / focus-loss / a unit-picker
    /// change commits (see `hibernateIdleThresholdRow`).
    @State private var hibernateIdleAmountText: String = ""
    @State private var hibernateIdleDuration = HibernateIdleDuration(totalMinutes: Config.defaultHibernateIdleMinutes)
    @FocusState private var hibernateIdleFieldFocused: Bool
    /// Bumped on every `applyHibernateIdleDuration` call so a commit's
    /// post-await re-sync can detect a newer commit landed while it was in
    /// flight and skip applying its now-stale response.
    @State private var hibernateIdleCommitGeneration = 0

    private var systemSounds: [String] { NotificationSoundPlayer.systemSoundNames() }
    private let soundPlayer = NotificationSoundPlayer()

    var body: some View {
        Form {
            Section("Notifications") {
                Toggle("Enable macOS notifications", isOn: $enableNotifications)
                    .help("Show system notifications when background tasks complete")
                Toggle("Enable notification sounds", isOn: $enableSounds)
                    .disabled(!enableNotifications)
                    .help("Play a sound with each macOS notification. The sound follows Focus and Do Not Disturb, like the notification itself.")

                if enableNotifications && enableSounds {
                    HStack {
                        Picker("Sound", selection: Binding(
                            get: { customPath.isEmpty ? soundName : "__custom__" },
                            set: { newValue in
                                if newValue == "__custom__" {
                                    pickCustomSound()
                                } else {
                                    soundName = newValue
                                    customPath = ""
                                }
                            }
                        )) {
                            ForEach(systemSounds, id: \.self) { name in
                                Text(name).tag(name)
                            }
                            Divider()
                            Text("Custom…").tag("__custom__")
                            if !customPath.isEmpty {
                                Text(URL(fileURLWithPath: customPath).lastPathComponent)
                                    .tag("__custom__")
                            }
                        }
                        .frame(maxWidth: 200)

                        Button("Test") {
                            soundPlayer.playTest()
                        }
                        .controlSize(.small)
                    }

                    HStack {
                        Picker("Error sound", selection: Binding(
                            get: { errorCustomPath.isEmpty ? errorSoundName : "__custom__" },
                            set: { newValue in
                                if newValue == "__custom__" {
                                    pickErrorCustomSound()
                                } else {
                                    errorSoundName = newValue
                                    errorCustomPath = ""
                                }
                            }
                        )) {
                            ForEach(systemSounds, id: \.self) { name in
                                Text(name).tag(name)
                            }
                            Divider()
                            Text("Custom…").tag("__custom__")
                            if !errorCustomPath.isEmpty {
                                Text(URL(fileURLWithPath: errorCustomPath).lastPathComponent)
                                    .tag("__custom__")
                            }
                        }
                        .frame(maxWidth: 200)

                        Button("Test") {
                            soundPlayer.playTestError()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("Agents") {
                Picker("Default primary agent", selection: primaryAgentPreferenceBinding) {
                    Text("Claude Code").tag(PrimaryAgentPreference.claude)
                    Text("Codex").tag(PrimaryAgentPreference.codex)
                }
                .pickerStyle(.segmented)
                .help("Used when TBD needs to choose the primary agent for a worktree and there is no prior agent state to restore.")
            }

            Section("Worktrees") {
                Toggle("Auto-archive worktrees when their PR merges", isOn: Binding(
                    get: { appState.autoArchiveOnMergeDefault },
                    set: { newValue in Task { await appState.setAutoArchiveOnMergeDefault(newValue) } }
                ))
                .help("Default for new worktrees. While a worktree is armed, its status-bar chip turns this off for that worktree.")

                Toggle("Auto-hibernate sessions when their PR merges", isOn: Binding(
                    get: { appState.autoHibernateOnMergeDefault },
                    set: { newValue in Task { await appState.setAutoHibernateOnMergeDefault(newValue) } }
                ))
                .help("Default for new worktrees. Parks each idle Claude session (freeing its memory, keeping the frozen screen and resumability) instead of archiving the worktree.")

                prPollScheduleToggle

                Toggle("Show Scratch section", isOn: $showScratchSection)
                    .help("Hide the repo-less Scratch section. Existing scratch spaces and their terminals keep running.")

                Toggle("Put the project chevron before the name", isOn: $chevronBeforeProjectName)
                    .help("Off: each project's expand/collapse chevron trails its name, appearing on hover alongside the row's +, so its position shifts with the length of each name. On: the chevron leads the name in the same column on every row, always visible, and the sidebar's titles and rows shift right to clear that column.")

                Toggle("Group hibernated, remote and exited worktrees", isOn: $sidebarWorkflowGroups)
                    .help("Off: every worktree and remote session stays in its usual place in the sidebar. On: remote and exited work files under a collapsible Remote group, and wholly parked worktrees under a Hibernated group, in each project and in Scratch, and remote workers nested under a worktree file under a Remote group beneath it. Groups you expand stay expanded across restarts.")

                Toggle("Collapse ended remote sessions", isOn: $sidebarCollapseEndedSessions)
                    .help("Off: every remote session stays inline in its project or provider. On: sessions that exited or that their provider no longer reports move under one collapsed Ended row at the end of each project and provider, so a long history of finished sessions does not slow the sidebar. Has no effect while worktrees are grouped.")

                Toggle("Send first messages immediately", isOn: $sendFirstMessageImmediately)
                    .help("Default for first messages you write while a new worktree is coming up. On: TBD presses Return, and the agent starts working the moment the message is in. Off: the text waits in the composer for you to read and send. The \"Send immediately\" checkbox in that creation sheet changes this too; the identical-looking checkbox on an already-parked message edits only that message.")

                autoCloseSetupToggle
            }

            Section("Cleanup") {
                Toggle("Automatically clean up orphaned agent worktrees", isOn: Binding(
                    get: { appState.gcEnabled },
                    set: { newValue in Task { await appState.setGCEnabled(newValue) } }
                ))
                .help("Reaps Claude agent worktrees whose run has ended, snapshot-first. Restore from History → Reclaimed.")

                ForEach(GCCollector.allCases, id: \.self) { collector in
                    gcCollectorToggle(collector)
                }

                GCKeepListRow()
            }

            Section("Claude") {
                claudeSkipPermissionsToggle
                claudeChromeToggle
                claudeCrossAccountResumeToggle
                autoTrustWorktreesToggle
                Toggle("Auto-resume Claude sessions when the usage limit resets",
                       isOn: Binding(
                    get: { appState.autoResumeOnLimitReset },
                    set: { newValue in Task { await appState.setAutoResumeOnLimitReset(newValue) } }
                ))
                .help("When a session hits the usage limit, TBD schedules a resume for the reset time and types \"continue\" into the pane. Off by default; detection and notifications run regardless.")
                Toggle("Auto-continue after transient API errors",
                       isOn: Binding(
                    get: { appState.autoResumeOnApiError },
                    set: { newValue in Task { await appState.setAutoResumeOnApiError(newValue) } }
                ))
                .help("When a turn dies on a transient API error (connection drop, server error, overload), TBD types \"continue\" after a backoff (60s, 2m, 5m, 10m) and gives up after 4 straight failures. Off by default. Auth and billing errors are never retried.")
                Toggle("Live transcript pane", isOn: $enableTranscript)
                    .help("Show a chat-style live transcript pane for Claude sessions, following the session's conversation as it streams. On by default; turn it off to keep the pane out of new tabs.")
                Toggle("Quieter tool rows", isOn: $quietToolRows)
                    .help("Draw tool activity in the transcript as plain gray lines: a group's title counts only tool calls, a failed step shows as red text and leaves its group closed, and the rows inside drop their box, time and Bash or Agent prefix. Applies to the live, history and remote transcripts. Claude's messages also sit closer together, without their extra vertical padding. Turn it off for boxed rows with times and pills and the original spacing.")
                transcriptStreamingToggle
                transcriptPromptAnswerToggle
                Toggle("Show usage tooltip on Claude tabs", isOn: $showClaudeTabUsageTooltip)
                    .help("Show a hover card on Claude tabs with the session's account, profile, 5h/weekly usage, and spawn time.")
                Picker("Usage reset times", selection: $usageResetTimeStyle) {
                    Text("Time of reset").tag(ProfileUsagePresentation.ResetTimeStyle.timeOfReset)
                    Text("Time until reset").tag(ProfileUsagePresentation.ResetTimeStyle.timeUntilReset)
                }
                .help("How usage-window resets are shown: the wall-clock time they reset (\"at 7:59pm\", \"at Fri 7pm\") or the time remaining (\"in 2h 10m\", \"in 4d 2h\").")
            }

            Section("Session Hibernation") {
                Toggle("Auto-hibernate idle Claude sessions", isOn: Binding(
                    get: { appState.autoHibernateEnabled },
                    set: { newValue in
                        Task { await appState.setAutoHibernate(
                            enabled: newValue, idleMinutes: appState.hibernateIdleMinutes) }
                    }
                ))
                .help("Kill the claude process of a session idle at rest, keeping its tab alive. It respawns automatically on focus. The prompt cache has already expired by then, so resume is cheap. Never touches a running turn, a permission prompt, or a keep-warm session.")

                if appState.autoHibernateEnabled {
                    hibernateIdleThresholdRow
                }

                composerDraftToggle
                sessionRestoreToggle
            }

            Section("Remote Sessions") {
                remoteBackendsToggle
                claudeCloudToggle
                remoteTranscriptLiveSyncToggle
                remoteProvidersRegistryRow
                RemoteCreateDefaultsEditor(
                    scope: .global,
                    providers: appState.remoteProviders,
                    initial: appState.globalRemoteCreateDefaults
                ) { await appState.setGlobalRemoteCreateDefaults($0) }
            }

            MarkdownSettingsSection()

            Section {
                EnvOverridesEditor(
                    initial: appState.globalEnvOverrides,
                    caption: "Applied to every spawned Claude/Codex session. Repo and model-profile overrides take precedence."
                ) { await appState.setGlobalEnvOverrides($0) }
            }

            Section("Experimental") {
                holderTransportRow
                holderClaimReconcileToggle
                sessionModUsageToggle
                queuedPromptToggle
                updateModePicker
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    /// The pty-holder transport's row. Every new session opens on a holder, so
    /// there is nothing to switch: when the daemon can start a holder, the row
    /// moves the tmux sessions that already exist onto it; when it cannot, the
    /// caption names the missing `TBDHolder` helper. Unfetched capabilities
    /// read as unsupported.
    @ViewBuilder
    private var holderTransportRow: some View {
        let supported = appState.daemonCapabilities?.ptyHolderSupported ?? false
        if supported {
            transportMigrationRow
        } else {
            Text(AppState.ptyHolderUnsupportedCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Holder viewer-claim reconcile. Reads `daemon.capabilities`, writes
    /// `config.setHolderClaimReconcileEnabled`. Off by default (soaking). The
    /// app sweeps on every poll tick in either position; the flag decides
    /// whether the daemon takes back what a sweep finds or only logs it.
    @ViewBuilder
    private var holderClaimReconcileToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Reclaim sessions after a lost handback", isOn: Binding(
            get: { capabilities?.holderClaimReconcileEnabled ?? Config.holderClaimReconcileEnabledDefault },
            set: { newValue in Task { await appState.setHolderClaimReconcileEnabled(newValue) } }
        ))
        .help(Self.holderClaimReconcileHelp)
    }

    static let holderClaimReconcileHelp = "Lets the daemon take back a session the app has stopped showing "
        + "when the handback to the daemon was lost, and is off by default while it soaks."

    /// Moves the sessions that already exist onto the holder. The report
    /// keeps skips and refusals apart: a skip names
    /// a state to change before retrying, a refusal waits on a fact.
    @ViewBuilder
    private var transportMigrationRow: some View {
        HStack {
            Button("Move existing sessions to the holder") {
                Task {
                    migrating = true
                    migrationResult = await appState.migrateAllTerminalsToHolder()
                    migrating = false
                }
            }
            .disabled(migrating)
            if migrating { ProgressView().controlSize(.small) }
        }
        .help("Moves sessions an earlier version of TBD left on tmux onto the holder in place. A session still running in tmux is refused until its tmux server ends; busy sessions are skipped and can be retried.")
        if let result = migrationResult {
            let report = TransportMigrationMenu.report(
                result, label: { appState.transportMigrationLabel(for: $0) })
            Text(report.headline)
                .font(.caption)
                .foregroundStyle(.secondary)
            transportMigrationLines(report.movedNotResumedHeading, report.movedNotResumed)
            transportMigrationLines(report.skippedHeading, report.skipped)
            transportMigrationLines(report.refusedHeading, report.refused)
        }
    }

    @ViewBuilder
    private func transportMigrationLines(
        _ heading: String, _ lines: [TransportMigrationMenu.Line]
    ) -> some View {
        if !lines.isEmpty {
            Text(heading).font(.caption).fontWeight(.medium)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text("\(line.label) — \(line.reason)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Transcript streaming, on by default. Reads the persisted flag from
    /// `daemon.capabilities` and writes via `config.setTranscriptStreamingEnabled`.
    /// The stream comes from the session mod's `transcript-stream` feature, on
    /// both terminal transports.
    @ViewBuilder
    private var transcriptStreamingToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Stream assistant text into the transcript", isOn: Binding(
            get: { capabilities?.transcriptStreamingEnabled ?? Config.transcriptStreamingDefault },
            set: { newValue in Task { await appState.setTranscriptStreamingEnabled(newValue) } }
        ))
        .help(AppState.transcriptStreamingHelp)
    }

    /// Ask for a first message when creating a worktree. Reads the persisted
    /// flag from `daemon.capabilities` and writes via `config.setQueuedPrompt`.
    /// Off by default (soaking).
    @ViewBuilder
    private var queuedPromptToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Ask for a first message when creating a worktree", isOn: Binding(
            get: { capabilities?.queuedPromptEnabled ?? false },
            set: { newValue in Task { await appState.setQueuedPromptEnabled(newValue) } }
        ))
        .help("Opens a prompt sheet right after creation starts, and hands the text to the agent whenever it comes up — so you don't wait out a preSession hook before saying what you want. While it's on, the inline rename field no longer opens on create. Off by default (soaking).")
    }

    /// How TBD updates itself. Reads the persisted mode from
    /// `daemon.capabilities` and writes via `config.setUpdateMode`. Off by
    /// default — `check` makes a periodic network call and `auto` rebuilds and
    /// replaces the whole installation, so neither happens without a gesture.
    ///
    /// A picker rather than a toggle because the middle state is the one worth
    /// having: watching for updates and installing them are different
    /// decisions, and most people want the first without the second.
    @ViewBuilder
    private var updateModePicker: some View {
        let capabilities = appState.daemonCapabilities
        let mode = capabilities?.updateMode ?? Config.updateModeDefault
        VStack(alignment: .leading, spacing: 4) {
            Picker("Automatic updates", selection: Binding(
                get: { mode },
                set: { newValue in Task { await appState.setUpdateMode(newValue) } }
            )) {
                Text("Off").tag(UpdateMode.off)
                Text("Check only").tag(UpdateMode.check)
                Text("Check and install").tag(UpdateMode.auto)
            }
            Text(UpdateNotice.modeCaption(mode, update: appState.daemonUpdateStatus))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// One opt-in orphan-GC collector. Reads the daemon `Config` mirror and
    /// writes the same RPC as its `tbd gc` subcommand. Disabled while the
    /// master switch is off, since the daemon reads each one on top of it.
    @ViewBuilder
    private func gcCollectorToggle(_ collector: GCCollector) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(collector.label, isOn: Binding(
                get: { appState.gcCollectorEnabled(collector) },
                set: { newValue in Task { await appState.setGCCollectorEnabled(collector, newValue) } }
            ))
            .help(collector.help)
            Text(Self.gcCollectorCaption(collector, cleanupEnabled: appState.gcEnabled))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!appState.gcEnabled)
    }

    static func gcCollectorCaption(_ collector: GCCollector, cleanupEnabled: Bool) -> String {
        cleanupEnabled
            ? collector.caption
            : "\(collector.caption) Requires automatic cleanup to be on."
    }

    /// Answer Claude's question and permission dialogs from the transcript.
    /// Reads `daemon.capabilities`, writes `config.setTranscriptPromptAnswerEnabled`.
    /// On by default. New sessions pick up the hooks.
    @ViewBuilder
    private var transcriptPromptAnswerToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Answer Claude's prompts from the transcript", isOn: Binding(
            get: { capabilities?.transcriptPromptAnswerEnabled ?? Config.transcriptPromptAnswerDefault },
            set: { newValue in Task { await appState.setTranscriptPromptAnswerEnabled(newValue) } }
        ))
        .help(Self.transcriptPromptAnswerHelp)
    }

    static let transcriptPromptAnswerHelp = "Shows question and permission dialogs as cards you can answer in the "
        + "transcript. The terminal dialog stays live, and whichever answers first wins. Applies to sessions "
        + "started after a change."

    /// Save and restore the unsent text in a Claude session's prompt box.
    /// Reads `daemon.capabilities`, writes `config.setComposerDraftEnabled`.
    /// On by default. New sessions pick it up. While automatic parking is on
    /// the daemon holds the feature on, so the toggle reads on, is greyed, and
    /// says why; what the person stored comes back once automatic parking is
    /// off.
    @ViewBuilder
    private var composerDraftToggle: some View {
        let capabilities = appState.daemonCapabilities
        let requiredByAutoPark = appState.composerDraftRequiredByAutoPark
        Toggle("Save and restore composer drafts", isOn: Binding(
            get: {
                requiredByAutoPark
                    || (capabilities?.composerDraftEnabled ?? Config.composerDraftDefault)
            },
            set: { newValue in Task { await appState.setComposerDraftEnabled(newValue) } }
        ))
        .help(Self.composerDraftHelp)
        .disabled(requiredByAutoPark)
        if requiredByAutoPark {
            Text(AppState.composerDraftRequiredByAutoParkCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    static let composerDraftHelp = "Saves what you type in a Claude session's prompt box and puts it back "
        + "when a hibernated session wakes. It is the only thing that keeps hibernating from losing unsent "
        + "text, so it stays on while auto-hibernation is on. If TBD can't confirm a draft is saved, such "
        + "as one holding a large paste, automatic hibernation skips the session; hibernating it yourself "
        + "goes ahead. Applies to sessions started after a change."

    /// Restart the Claude sessions a startup found dead. Reads the persisted
    /// flag from `daemon.capabilities` and writes via
    /// `config.setSessionRestore`. Off by default (soaking).
    @ViewBuilder
    private var sessionRestoreToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Restart running sessions after a reboot", isOn: Binding(
            get: { capabilities?.sessionRestoreEnabled ?? Config.sessionRestoreDefault },
            set: { newValue in Task { await appState.setSessionRestoreEnabled(newValue) } }
        ))
        Text(Self.sessionRestoreCaption)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    static let sessionRestoreCaption = "When TBD starts, agent sessions that were running come back, "
        + "a few at a time. Hibernated sessions stay asleep."

    /// Record each Claude session's context window, rate limits and cost
    /// through the session mod. Reads `daemon.capabilities`, writes
    /// `config.setSessionModUsageEnabled`. Off by default (soaking). New
    /// sessions pick it up.
    @ViewBuilder
    private var sessionModUsageToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Record session usage", isOn: Binding(
            get: { capabilities?.sessionModUsageEnabled ?? Config.sessionModUsageDefault },
            set: { newValue in Task { await appState.setSessionModUsageEnabled(newValue) } }
        ))
        .help(Self.sessionModUsageHelp)
    }

    static let sessionModUsageHelp =
        "Saves each Claude session's context window, rate limits and cost to its session folder."

    /// Schedule-based PR polling. Reads the persisted flag from
    /// `daemon.capabilities` and writes via `config.setPRPollScheduleEnabled`,
    /// which the daemon applies at once. Off by default (soaking).
    @ViewBuilder
    private var prPollScheduleToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Poll PRs on a schedule", isOn: Binding(
            get: { capabilities?.prPollScheduleEnabled ?? Config.prPollScheduleDefault },
            set: { newValue in Task { await appState.setPRPollScheduleEnabled(newValue) } }
        ))
        .help(Self.prPollScheduleHelp)
    }

    static let prPollScheduleHelp = "Checks each pull request as often as its status needs, and keeps TBD's "
        + "GitHub API use under a fifth of your hourly budget. Off: checks every worktree every 30 seconds "
        + "while TBD is in front, and every 5 minutes otherwise."

    /// Auto-close the setup-hook tab after a clean run. Reads the persisted
    /// flag from `daemon.capabilities` and writes via
    /// `config.setAutoCloseSetup`. On by default.
    @ViewBuilder
    private var autoCloseSetupToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Auto-close the setup tab on success", isOn: Binding(
            get: { capabilities?.autoCloseSetupEnabled ?? Config.autoCloseSetupDefault },
            set: { newValue in Task { await appState.setAutoCloseSetupEnabled(newValue) } }
        ))
        .help("When a repo's setup hook exits cleanly, close its tab automatically. A failed hook keeps the tab open with a shell for debugging. On by default. Applies to newly created worktrees.")
    }

    /// Whether TBD launches Claude with `--dangerously-skip-permissions`. Reads
    /// the persisted setting from `daemon.capabilities` and writes via
    /// `config.setClaudeSkipPermissionsEnabled`. On by default. The daemon
    /// reads it on every Claude spawn path, so it covers every Claude session
    /// TBD starts or resumes, from the next start.
    @ViewBuilder
    private var claudeSkipPermissionsToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Launch claude with --dangerously-skip-permissions", isOn: Binding(
            get: { capabilities?.claudeSkipPermissionsEnabled ?? Config.claudeSkipPermissionsEnabledDefault },
            set: { newValue in Task { await appState.setClaudeSkipPermissionsEnabled(newValue) } }
        ))
        .help(Self.claudeSkipPermissionsHelp)
    }

    static let claudeSkipPermissionsHelp = "Skip Claude's interactive permission prompts. Covers every "
        + "Claude session TBD starts or resumes \u{2014} new tabs, wakes from hibernation, revives, "
        + "profile switches and forks \u{2014} from its next start; a running session keeps the mode it "
        + "started in. Turn it off to have Claude ask before it acts, as it does when run by hand. On by default."

    /// Whether every Claude session TBD starts or resumes gets `--chrome`.
    /// Reads the persisted value from `daemon.capabilities` and writes via
    /// `config.setClaudeChromeEnabled`. On by default.
    @ViewBuilder
    private var claudeChromeToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Launch claude with --chrome", isOn: Binding(
            get: { capabilities?.claudeChromeEnabled ?? Config.claudeChromeEnabledDefault },
            set: { newValue in Task { await appState.setClaudeChromeEnabled(newValue) } }
        ))
        .help(Self.claudeChromeHelp)
    }

    static let claudeChromeHelp =
        "On: TBD adds --chrome to every Claude session it starts or resumes, so each one opens "
        + "with Claude in Chrome whichever profile it runs under. Off: TBD adds nothing, and each "
        + "profile's own \u{201C}Enabled by default\u{201D} Chrome setting decides. A change "
        + "applies from the next start; running sessions keep what they started with. On by default."

    /// Whether a Claude session resumed under another account continues without
    /// Claude Code's "This session belongs to another account" dialog. Reads
    /// the persisted value from `daemon.capabilities` and writes via
    /// `config.setClaudeCrossAccountResumeEnabled`. On by default.
    @ViewBuilder
    private var claudeCrossAccountResumeToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Continue sessions on another account without asking", isOn: Binding(
            get: {
                capabilities?.claudeCrossAccountResumeEnabled
                    ?? Config.claudeCrossAccountResumeEnabledDefault
            },
            set: { newValue in Task { await appState.setClaudeCrossAccountResumeEnabled(newValue) } }
        ))
        .help(Self.claudeCrossAccountResumeHelp)
    }

    static let claudeCrossAccountResumeHelp =
        "On: when you switch a Claude session to a profile on another account, it continues there "
        + "without Claude's \u{201C}This session belongs to another account\u{201D} prompt. The "
        + "conversation, including files Claude read, is shared with the new account without a "
        + "prompt. The first reply may be slower and use more tokens. Off: TBD adds nothing, and "
        + "Claude asks. A change applies from the next start; running sessions keep what they "
        + "started with. On by default."

    /// Pre-accept Claude's folder-trust dialog for the worktrees of registered
    /// repos. Reads the persisted flag from `daemon.capabilities` and writes via
    /// `config.setAutoTrustWorktrees`. ON by default — the trust question has
    /// a known answer for a worktree TBD made from a repo you registered (and
    /// for that repo's own checkout, which you registered deliberately), and
    /// the dialog blocks before any hook fires, so a stalled session is
    /// invisible to TBD. Worktrees checked out from a PR head are excluded:
    /// their contents may be fork-authored, which is what the prompt gates.
    @ViewBuilder
    private var autoTrustWorktreesToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Trust repos you add and the worktrees TBD makes in them", isOn: Binding(
            get: { capabilities?.autoTrustWorktrees ?? true },
            set: { newValue in Task { await appState.setAutoTrustWorktrees(newValue) } }
        ))
        .help("Answer Claude's \u{201C}do you trust the files in this folder?\u{201D} prompt ahead of time for worktrees TBD created and for the checkout of each repo you added. You registered the repo and TBD made the worktree, so the answer is already known \u{2014} and the prompt blocks before any Claude hook fires, so a session waiting on it looks idle to TBD instead of stuck. Worktrees checked out from a pull request head are never pre-trusted, on or off: their files may come from someone else's fork, which is exactly what the prompt is for. On by default. Turning it off stops any further pre-trusting, including for worktrees that already exist; nothing already trusted is undone, and TBD's own scratch spaces are always trusted.")
    }

    /// Amount + unit control for `Config.hibernateIdleMinutes`, replacing a
    /// `Stepper` that was capped at 240 minutes / 5-minute steps (48 clicks
    /// for a day, impossible past 4 hours). Never fires an RPC per keystroke:
    /// the amount commits on `.onSubmit` or focus loss, the unit commits
    /// immediately on picker change. `HibernateIdleDuration` (its own file)
    /// holds the pure amount/unit math; this view owns only the SwiftUI
    /// commit timing.
    @ViewBuilder
    private var hibernateIdleThresholdRow: some View {
        HStack {
            Text("Idle before hibernating:")
            TextField("", text: $hibernateIdleAmountText)
                .frame(width: 56)
                .multilineTextAlignment(.trailing)
                .focused($hibernateIdleFieldFocused)
                .onSubmit { commitHibernateIdleAmount() }
            Picker("", selection: hibernateIdleUnitBinding) {
                ForEach(HibernateIdleDuration.Unit.allCases) { unit in
                    Text(unit.displayName(count: hibernateIdleDisplayAmount).capitalized)
                        .tag(unit)
                }
            }
            .labelsHidden()
            .frame(width: 100)
        }
        .help("How long a Claude session must sit idle before it's hibernated. Accepts 1 minute to 99 days. Below about 5 minutes, the prompt cache may not have expired yet, so resume can cost more.")
        .onAppear { syncHibernateIdleFromAppState() }
        .onChange(of: appState.hibernateIdleMinutes) { _, _ in syncHibernateIdleFromAppState() }
        .onChange(of: hibernateIdleFieldFocused) { _, focused in
            if !focused { commitHibernateIdleAmount() }
        }
    }

    /// The amount used to pluralize the unit-picker labels: the in-progress
    /// typed value when it parses, otherwise the last committed amount — so
    /// "1" -> "Minute" updates live as the user types, without waiting for
    /// commit.
    private var hibernateIdleDisplayAmount: Int {
        Int(hibernateIdleAmountText.trimmingCharacters(in: .whitespaces)) ?? hibernateIdleDuration.amount
    }

    /// Unit-picker binding. Changing the unit commits immediately (unlike the
    /// amount field), reinterpreting the currently-typed amount in the new
    /// unit — 2 + hours -> Days means 2 days, not an equivalent-total
    /// conversion. Uses the same resolve rule as `commitHibernateIdleAmount`
    /// (see `HibernateIdleDuration.resolveAmount(fromText:targetUnit:)`).
    private var hibernateIdleUnitBinding: Binding<HibernateIdleDuration.Unit> {
        Binding(
            get: { hibernateIdleDuration.unit },
            set: { newUnit in
                let amount = hibernateIdleDuration.resolveAmount(fromText: hibernateIdleAmountText, targetUnit: newUnit)
                applyHibernateIdleDuration(HibernateIdleDuration(amount: amount, unit: newUnit))
            }
        )
    }

    /// Re-sync the field from the daemon's current value. Called on appear,
    /// whenever `appState.hibernateIdleMinutes` changes externally (a config
    /// delta from another window/session), and — with `force: true` — after
    /// this view's own commit RPC settles (`applyHibernateIdleDuration` —
    /// success or failure).
    ///
    /// The focus guard exists only to stop an *external* delta from stomping
    /// an in-progress edit; it is skipped when `force` is true. That
    /// distinction matters because `.onSubmit` does not resign first
    /// responder on macOS: pressing Return leaves the field focused while
    /// its own commit RPC is in flight, so a non-forced sync would silently
    /// swallow the revert-on-failure this view relies on, leaving an
    /// unpersisted value on screen until the user happens to click away.
    /// This view reconciling its own settled write is not an external
    /// delta, so it always applies regardless of focus.
    ///
    /// The decision itself lives in the pure, view-free
    /// `HibernateIdleDuration.syncing(current:persistedMinutes:isFocused:force:)`
    /// (unit-tested in `HibernateIdleDurationTests`): amount+unit re-derive
    /// from the persisted total only on a genuine external delta (so a
    /// same-total round-trip does not renormalize "120 Minutes" to
    /// "2 Hours"), but the displayed text always refreshes from the
    /// resulting amount whenever the focus guard allows a sync at all —
    /// including when the total didn't change, which is what keeps the
    /// field populated on first appearance instead of rendering blank for
    /// the whole view lifetime when the persisted value already equals this
    /// view's `@State` default (the shipped 30-minute default, for most
    /// users).
    private func syncHibernateIdleFromAppState(force: Bool = false) {
        guard let result = HibernateIdleDuration.syncing(
            current: hibernateIdleDuration,
            persistedMinutes: appState.hibernateIdleMinutes,
            isFocused: hibernateIdleFieldFocused,
            force: force
        ) else { return }
        hibernateIdleDuration = result.duration
        hibernateIdleAmountText = result.amountText
    }

    /// Commit the typed amount for the current unit. See
    /// `HibernateIdleDuration.resolveAmount(fromText:targetUnit:)` for the
    /// revert-vs-clamp rule, shared with `hibernateIdleUnitBinding`.
    private func commitHibernateIdleAmount() {
        let amount = hibernateIdleDuration.resolveAmount(fromText: hibernateIdleAmountText, targetUnit: hibernateIdleDuration.unit)
        applyHibernateIdleDuration(HibernateIdleDuration(amount: amount, unit: hibernateIdleDuration.unit))
    }

    /// Commit a validated duration: update local state immediately (so the
    /// field/picker reflect it without waiting on the RPC round-trip),
    /// persist via the same `setAutoHibernate` path the master-switch toggle
    /// uses, and then force a re-sync from `appState` once the RPC settles —
    /// `force: true` because this is the view reconciling its own settled
    /// write, not an external delta, so the focus guard in
    /// `syncHibernateIdleFromAppState` must not apply here (see that
    /// method's doc comment). On success the force-sync re-applies the same
    /// amount/text this method already set locally — the persisted total
    /// now matches, so `HibernateIdleDuration.syncing` skips re-deriving
    /// amount+unit and the chosen unit survives, while the text it writes
    /// is identical to what is already on screen; on failure
    /// `appState.hibernateIdleMinutes` never moved, so the re-sync reverts
    /// the field to what is actually persisted instead of stranding an
    /// unsaved value that silently looks committed.
    ///
    /// The amount commit and the unit-picker commit can each land in this
    /// method while the other's RPC is still in flight. `hibernateIdleCommitGeneration`
    /// tags each call so a response that settles after a newer commit was
    /// already issued skips its re-sync instead of clobbering the newer
    /// commit's local state with a stale round-trip.
    private func applyHibernateIdleDuration(_ duration: HibernateIdleDuration) {
        hibernateIdleDuration = duration
        hibernateIdleAmountText = String(duration.amount)
        hibernateIdleCommitGeneration += 1
        let generation = hibernateIdleCommitGeneration
        Task {
            await appState.setAutoHibernate(enabled: appState.autoHibernateEnabled, idleMinutes: duration.totalMinutes)
            guard generation == hibernateIdleCommitGeneration else { return }
            syncHibernateIdleFromAppState(force: true)
        }
    }

    /// Remote agent sessions master switch. Reads the persisted flag from
    /// `daemon.capabilities` and writes via `config.setRemoteBackends`
    /// (`AppState.setRemoteBackendsEnabled`). The caption below the toggle
    /// distinguishes "on" from "on and actually polling" — the daemon only
    /// constructs its provider manager at boot, so a fresh toggle needs a
    /// restart before anything happens (see `AppState.remoteBackendsStatusCaption`).
    @ViewBuilder
    private var remoteBackendsToggle: some View {
        let capabilities = appState.daemonCapabilities
        let enabled = capabilities?.remoteBackendsEnabled ?? false
        let live = capabilities?.remoteBackendsLive ?? false
        Toggle("Enable remote agent sessions", isOn: Binding(
            get: { enabled },
            set: { newValue in Task { await appState.setRemoteBackendsEnabled(newValue) } }
        ))
        .help("Providers are registered in the file below. The daemon only builds its provider manager at boot, so turning this on requires a daemon restart before polling starts.")
        Text(AppState.remoteBackendsStatusCaption(enabled: enabled, live: live))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// Claude cloud sessions. A second gate INSIDE the remote-sessions switch
    /// above, never a bypass — cloud is reached through the same `remote.*`
    /// verbs, so it requires both. Reads the persisted flag from
    /// `daemon.capabilities` and writes via `config.setClaudeCloud`.
    @ViewBuilder
    private var claudeCloudToggle: some View {
        let capabilities = appState.daemonCapabilities
        let enabled = capabilities?.claudeCloudEnabled ?? false
        let live = capabilities?.claudeCloudLive ?? false
        let remoteEnabled = capabilities?.remoteBackendsEnabled ?? false
        Toggle("Enable Claude cloud sessions", isOn: Binding(
            get: { enabled },
            set: { newValue in Task { await appState.setClaudeCloudEnabled(newValue) } }
        ))
        .disabled(!AppState.claudeCloudToggleOperable(remoteBackendsEnabled: remoteEnabled))
        .help("Creates and watches Claude Code sessions running on Anthropic's hosted infrastructure. Requires remote agent sessions above, and a daemon restart before anything is polled. Off by default (soaking).")
        Text(AppState.claudeCloudStatusCaption(enabled: enabled, live: live, remoteBackendsEnabled: remoteEnabled))
            .font(.caption)
            .foregroundStyle(.secondary)
        Text(AppState.claudeCloudScopeCaption)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// Live remote transcript sync (`remote_transcript_live_sync_enabled`).
    /// Reads `daemon.capabilities`, writes
    /// `config.setRemoteTranscriptLiveSyncEnabled`. Off by default (soaking).
    @ViewBuilder
    private var remoteTranscriptLiveSyncToggle: some View {
        let capabilities = appState.daemonCapabilities
        Toggle("Keep remote transcripts up to date in the background", isOn: Binding(
            get: {
                capabilities?.remoteTranscriptLiveSyncEnabled
                    ?? Config.remoteTranscriptLiveSyncEnabledDefault
            },
            set: { newValue in Task { await appState.setRemoteTranscriptLiveSyncEnabled(newValue) } }
        ))
        .help(Self.remoteTranscriptLiveSyncHelp)
    }

    static let remoteTranscriptLiveSyncHelp =
        "Opens remote transcripts at their latest messages and loads earlier ones as you scroll up. "
        + "Background sync fetches only from providers that report a transcript hint. "
        + "Off by default (soaking)."

    /// The registry file row — tilde-abbreviated path + copy-path button,
    /// copying the exact row implementation style `RepoHooksSettingsView`
    /// uses for every other file-backed settings surface (repo convention:
    /// user-authored blobs get a path+copy editor, not a DB column). The
    /// file may not exist yet; when providers ARE loaded, list them with
    /// their health so the user can see whether their JSON took effect
    /// without leaving Settings.
    @ViewBuilder
    private var remoteProvidersRegistryRow: some View {
        let path = TBDConstants.agentProvidersPath
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Copy full path")

                Spacer()
            }

            if appState.remoteProviders.isEmpty {
                Text("No providers loaded yet. Add entries to the file above, then restart the daemon.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(appState.remoteProviders) { provider in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Self.healthColor(provider.health))
                            .frame(width: 6, height: 6)
                        Text(provider.config.name)
                            .font(.caption)
                        Text(Self.healthLabel(provider.health))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// Short human label for a provider's health, as reported by
    /// `remote.providers`. Presentation-only — not behavior-gating, so no
    /// dedicated test per the repo's branching-conditional rule.
    private static func healthLabel(_ health: ProviderHealth) -> String {
        switch health {
        case .ok: return "OK"
        case .stale: return "Stale"
        case .needsAuth: return "Needs auth"
        case .error: return "Error"
        }
    }

    private static func healthColor(_ health: ProviderHealth) -> Color {
        switch health {
        case .ok: return .green
        case .stale: return .yellow
        case .needsAuth: return .orange
        case .error: return .red
        }
    }

    private var primaryAgentPreferenceBinding: Binding<PrimaryAgentPreference> {
        Binding(
            get: { appState.primaryAgentPreference },
            set: { newValue in
                Task { await appState.setPrimaryAgentPreference(newValue) }
            }
        )
    }

    private func pickCustomSound() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = NotificationSoundPlayer.notificationCenterSoundExtensions.sorted()
            .compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a notification sound"

        if panel.runModal() == .OK, let url = panel.url {
            customPath = url.path
        }
    }

    private func pickErrorCustomSound() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = NotificationSoundPlayer.notificationCenterSoundExtensions.sorted()
            .compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose an error notification sound"

        if panel.runModal() == .OK, let url = panel.url {
            errorCustomPath = url.path
        }
    }
}

// MARK: - Repositories Tab

struct RepositoriesSettingsTab: View {
    @Environment(AppState.self) var appState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if appState.repos.isEmpty {
                VStack {
                    Spacer()
                    Text("No repositories added yet.")
                        .foregroundStyle(.secondary)
                    Text("Use the + button in the sidebar to add a repository.")
                        .foregroundStyle(.tertiary)
                        .font(.caption)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List {
                    ForEach(appState.repos) { repo in
                        RepoSettingsRow(repo: repo)
                    }
                }
            }
        }
        .padding()
    }
}

struct RepoSettingsRow: View {
    let repo: Repo
    @Environment(AppState.self) var appState
    @State private var editingName: String = ""
    @State private var isEditing: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if isEditing {
                    TextField("Display Name", text: $editingName, onCommit: {
                        commitRename()
                    })
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)

                    Button("Save") {
                        commitRename()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Cancel") {
                        isEditing = false
                    }
                    .controlSize(.small)
                } else {
                    Text(repo.displayName)
                        .font(.headline)

                    Button {
                        editingName = repo.displayName
                        isEditing = true
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button(role: .destructive) {
                    Task {
                        await appState.removeRepo(repoID: repo.id)
                    }
                } label: {
                    Text("Remove")
                }
                .controlSize(.small)
            }

            HStack(spacing: 12) {
                Label(repo.defaultBranch, systemImage: "arrow.triangle.branch")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(repo.path)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Picker("Model profile override", selection: profileOverrideBinding) {
                Text("Inherit global default").tag(UUID?.none)
                ForEach(appState.modelProfiles, id: \.profile.id) { entry in
                    Text(profileLabel(entry: entry)).tag(UUID?.some(entry.profile.id))
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .font(.caption)

            if let caption = profileOverrideCaption {
                Text(caption)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var profileOverrideBinding: Binding<UUID?> {
        Binding(
            get: { repo.profileOverrideID },
            set: { newValue in
                Task {
                    await appState.setRepoProfileOverride(repoID: repo.id, profileID: newValue)
                }
            }
        )
    }

    private func profileLabel(entry: ModelProfileWithUsage) -> String {
        if let detail = entry.profile.detailCaption {
            return "\(entry.profile.name) — \(detail)"
        }
        return entry.profile.name
    }

    private var profileOverrideCaption: String? {
        if let overrideID = repo.profileOverrideID {
            let name = appState.modelProfiles.first(where: { $0.profile.id == overrideID })?.profile.name ?? "Unknown profile"
            return "Overriding with: \(name)"
        }
        if let defaultID = appState.defaultProfileID,
           let name = appState.modelProfiles.first(where: { $0.profile.id == defaultID })?.profile.name {
            return "Inheriting: \(name)"
        }
        return "Inheriting: Default (claude keychain login)"
    }

    private func commitRename() {
        let newName = editingName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else {
            isEditing = false
            return
        }
        isEditing = false
        // Update display name locally (daemon rename is for worktrees, not repos)
        // For repos we update the local model; the daemon doesn't store display name overrides
        if let idx = appState.repos.firstIndex(where: { $0.id == repo.id }) {
            appState.repos[idx].displayName = newName
        }
    }
}
