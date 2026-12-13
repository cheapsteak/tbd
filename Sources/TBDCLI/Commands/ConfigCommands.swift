import ArgumentParser
import Foundation
import TBDShared

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Get or set global TBD settings",
        subcommands: [ConfigGet.self, ConfigSet.self]
    )
}

struct ConfigGet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Show global settings")

    @Flag(name: .long, help: "Output JSON")
    var json = false

    /// The text form, composed away from the RPC so every key's rendering is
    /// assertable against a `Config` value rather than a running daemon.
    static func render(_ config: Config) -> String {
        [
            "auto-archive-on-merge: \(config.autoArchiveOnMergeDefault ? "on" : "off")",
            "auto-hibernate-on-merge: \(config.autoHibernateOnMergeDefault ? "on" : "off")",
            "update-mode: \(config.updateMode.rawValue)",
            "pr-poll-schedule: \(config.prPollScheduleEnabled ? "on" : "off")",
            "transcript-prompt-answer: \(config.transcriptPromptAnswerEnabled ? "on" : "off")",
            "composer-draft: \(config.composerDraftEnabled ? "on" : "off")",
            "agent-background: \(config.agentBackgroundEnabled ? "on" : "off")",
            "start-admission: \(config.startAdmissionEnabled ? "on" : "off")",
            "holder-claim-reconcile: \(config.holderClaimReconcileEnabled ? "on" : "off")",
            "session-usage: \(config.sessionModUsageEnabled ? "on" : "off")",
            "clone-checkout: \(config.cloneCheckoutEnabled ? "on" : "off")",
            "daemon-launch-helper: \(config.daemonLaunchHelperEnabled ? "on" : "off")",
            "phone-control: \(config.phoneControlEnabled ? "on" : "off")",
            "phone-relay: \(config.phoneRelayURL ?? "not set")",
            // The loader in effect: the override, else this build's default.
            "phone-loader: \(config.resolvedPhoneLoaderURL)",
        ].joined(separator: "\n")
    }

    mutating func run() async throws {
        let client = SocketClient()
        let config = try client.call(method: RPCMethod.configGet, resultType: Config.self)
        if json {
            printJSON(config)
        } else {
            print(ConfigGet.render(config))
        }
    }
}

struct ConfigSet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set", abstract: "Set a global setting")

    /// Every key this command accepts, in the order `--help` lists them.
    ///
    /// Not every key takes the same values — `update-mode` is a three-way
    /// choice, the merge defaults are on/off — so the KEY decides what the
    /// value argument is allowed to be. The value therefore arrives as a raw
    /// string and is parsed per key, rather than as a type that could only ever
    /// express one key's vocabulary.
    static let onOffKeys = [
        "auto-archive-on-merge", "auto-hibernate-on-merge", "pr-poll-schedule",
        "transcript-prompt-answer", "composer-draft", "session-usage",
        "clone-checkout", "start-admission", "agent-background", "holder-claim-reconcile",
        "daemon-launch-helper",
    ]
    static let modeKeys = ["update-mode"]
    /// Phone control settings that only the TBD app may change, so no other
    /// process can turn on a remote-control channel.
    static let appOnlyKeys = ["phone-control", "phone-relay", "phone-loader"]
    static var allKeys: [String] { onOffKeys + modeKeys }

    @Argument(help: """
        Setting key (auto-archive-on-merge, auto-hibernate-on-merge, pr-poll-schedule, \
        transcript-prompt-answer, composer-draft, session-usage, clone-checkout, \
        start-admission, agent-background, holder-claim-reconcile, daemon-launch-helper, \
        update-mode)
        """)
    var key: String

    @Argument(help: "on|off for the merge defaults, pr-poll-schedule, transcript-prompt-answer, composer-draft, session-usage, clone-checkout, start-admission, agent-background, holder-claim-reconcile, and daemon-launch-helper; off|check|auto for update-mode")
    var value: String

    /// What the command says it did.
    ///
    /// Pure, and separated from the call so it can be read — and tested —
    /// against the branch actually taken. A key that explains what it changed
    /// owes two sentences, one per state: a single sentence describing both is
    /// false in one of them, and the user who just turned something off is the
    /// one least able to catch it. Keys that only name the value they were
    /// given fall through to the generic form, which satisfies that rule by
    /// construction.
    static func confirmation(key: String, value: OnOffArgument) -> String {
        switch (key, value) {
        case ("pr-poll-schedule", .on):
            return "Set pr-poll-schedule to on. TBD checks each pull request as often as its "
                + "status needs, within a GitHub API budget. Takes effect now."
        case ("pr-poll-schedule", .off):
            return "Set pr-poll-schedule to off. TBD checks every worktree's pull request "
                + "every 30 seconds while the app is in front, and every 5 minutes otherwise. "
                + "Takes effect now."
        case ("transcript-prompt-answer", .on):
            return "Set transcript-prompt-answer to on. New sessions can have their question and "
                + "permission prompts answered from the transcript."
        case ("transcript-prompt-answer", .off):
            return "Set transcript-prompt-answer to off. Prompts can no longer be answered from "
                + "the transcript, in any session; answer them in the terminal. Takes effect now."
        case ("composer-draft", .on):
            return "Set composer-draft to on. Claude sessions started from now on save unsent "
                + "drafts, and hibernation keeps them."
        case ("composer-draft", .off):
            return "Set composer-draft to off. Sessions started while it was on can't confirm a "
                + "saved draft until they restart, so automatic hibernation skips them."
        case ("session-usage", .on):
            return "Set session-usage to on. Claude sessions started from now on save their "
                + "context window, rate limits and cost to their session folder."
        case ("session-usage", .off):
            return "Set session-usage to off. Claude sessions started from now on record no "
                + "usage. Sessions already running keep what they started with until they "
                + "restart."
        case ("start-admission", .on):
            return "Set start-admission to on. Agent starts and wakes that a program asks for run "
                + "~/tbd/hooks/start-admission first, and a nonzero exit holds the start. Starts you "
                + "make in the app are never held. Takes effect now."
        case ("start-admission", .off):
            return "Set start-admission to off. Agent starts and wakes proceed without running "
                + "the start-admission command. Takes effect now."
        case ("agent-background", .on):
            return "Set agent-background to on. tbd agents background on can lower agent "
                + "process priority for a lease."
        case ("agent-background", .off):
            return "Set agent-background to off. tbd agents background on is refused; off and "
                + "status still work."
        case ("holder-claim-reconcile", .on):
            return "Set holder-claim-reconcile to on. On each app poll, the daemon takes back "
                + "the pty of any session the app reports it no longer holds, so a lost handback "
                + "no longer leaves the session unread. Takes effect at the next poll."
        case ("holder-claim-reconcile", .off):
            return "Set holder-claim-reconcile to off. The daemon only logs the sessions it "
                + "would take back from the app, and changes nothing. Takes effect at the next poll."
        case ("clone-checkout", .on):
            return "Set clone-checkout to on. New worktrees are cloned from a per-repo template "
                + "checkout where the volume supports it, so unchanged files share disk blocks. "
                + "Takes effect at the next worktree."
        case ("clone-checkout", .off):
            return "Set clone-checkout to off. New worktrees write every tracked file with "
                + "git worktree add. Takes effect at the next worktree."
        case ("daemon-launch-helper", .on):
            return "Set daemon-launch-helper to on. The next daemon launch tries TBD Server, outside "
                + "any app's coalition, and starts the daemon directly if TBD Server cannot launch it; "
                + "restart the daemon (scripts/restart.sh in a checkout, or a tbd update that installs "
                + "a build) to launch one now. A running daemon and its sessions keep the launch they had."
        case ("daemon-launch-helper", .off):
            return "Set daemon-launch-helper to off. The next daemon launch starts the daemon "
                + "directly, in the coalition of whatever starts it. A running daemon and its "
                + "sessions keep the launch they had."
        default:
            return "Set \(key) default to \(value.rawValue)."
        }
    }

    /// The update mode's confirmation. Three states, and each one changes what
    /// the daemon will do on its own, so each says what that is rather than
    /// only naming the value.
    static func confirmation(mode: UpdateMode) -> String {
        switch mode {
        case .off:
            return "Set update-mode to off. The daemon will not check for updates or install them."
        case .check:
            return "Set update-mode to check. The daemon will notice a newer main and say so; it will not install anything. Takes effect at the next check."
        case .auto:
            return "Set update-mode to auto. The daemon will build and install a newer main on its own, restarting the daemon and app. Takes effect at the next check."
        }
    }

    /// Parse an on/off value, naming the key in the rejection so a user who
    /// passed `auto` to a two-state key learns which key was wrong.
    static func parseOnOff(_ raw: String, key: String) throws -> OnOffArgument {
        guard let parsed = OnOffArgument(rawValue: raw) else {
            throw CLIError.invalidArgument(
                "'\(raw)' is not a value for \(key). Expected: on, off")
        }
        return parsed
    }

    /// Parse an update mode. Its rejection lists all three values, because the
    /// likeliest mistake here is reaching for `on`.
    static func parseUpdateMode(_ raw: String) throws -> UpdateMode {
        guard let parsed = UpdateMode(rawValue: raw) else {
            throw CLIError.invalidArgument(
                "'\(raw)' is not a value for update-mode. Expected: off, check, auto")
        }
        return parsed
    }

    static func unknownKeyMessage(_ key: String) -> String {
        "Unknown config key '\(key)'. Known keys: \(allKeys.joined(separator: ", "))"
    }

    static func appOnlyKeyMessage(_ key: String) -> String {
        "'\(key)' is set only from the TBD app (Settings → Phone). Phone control settings are app-only, so no other process can change them."
    }

    mutating func run() async throws {
        guard !Self.appOnlyKeys.contains(key) else {
            throw CLIError.invalidArgument(Self.appOnlyKeyMessage(key))
        }
        let client = SocketClient()
        switch key {
        case "auto-archive-on-merge":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetAutoArchiveOnMergeDefault,
                params: ConfigSetAutoArchiveDefaultParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "auto-hibernate-on-merge":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetAutoHibernateOnMergeDefault,
                params: ConfigSetAutoHibernateDefaultParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "pr-poll-schedule":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetPRPollScheduleEnabled,
                params: ConfigSetPRPollScheduleEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "transcript-prompt-answer":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetTranscriptPromptAnswerEnabled,
                params: ConfigSetPromptAnswerParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "composer-draft":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetComposerDraftEnabled,
                params: ConfigSetComposerDraftEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "session-usage":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetSessionModUsageEnabled,
                params: ConfigSetSessionModUsageEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "start-admission":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetStartAdmissionEnabled,
                params: ConfigSetStartAdmissionEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "agent-background":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetAgentBackgroundEnabled,
                params: ConfigSetAgentBackgroundEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "holder-claim-reconcile":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetHolderClaimReconcileEnabled,
                params: ConfigSetHolderClaimReconcileParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "clone-checkout":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetCloneCheckoutEnabled,
                params: ConfigSetCloneCheckoutEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "daemon-launch-helper":
            let parsed = try Self.parseOnOff(value, key: key)
            try client.callVoid(
                method: RPCMethod.configSetDaemonLaunchHelperEnabled,
                params: ConfigSetDaemonLaunchHelperEnabledParams(enabled: parsed.boolValue))
            print(Self.confirmation(key: key, value: parsed))
        case "update-mode":
            let mode = try Self.parseUpdateMode(value)
            try client.callVoid(
                method: RPCMethod.configSetUpdateMode,
                params: ConfigSetUpdateModeParams(mode: mode))
            print(Self.confirmation(mode: mode))
        default:
            throw CLIError.invalidArgument(Self.unknownKeyMessage(key))
        }
    }
}
