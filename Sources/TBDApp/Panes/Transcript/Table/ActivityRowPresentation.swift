import AppKit
import Foundation
import TBDShared

/// A styled run of text composing part of an activity row's one-line title.
/// Mirrors the per-`Text` styling the SwiftUI activity cards apply inside
/// `ActivityRowChrome` (primary/secondary/tertiary foreground, monospace runs,
/// `·` separators) so the native cell reproduces them exactly. (#129)
struct ActivityRowSegment: Equatable {
    enum Style: Equatable {
        /// `.foregroundStyle(.primary)`, subheadline — the leading "Read"/"Skill" token.
        case primary
        /// `.foregroundStyle(.secondary)`, subheadline — the default chrome style.
        case secondary
        /// `.foregroundStyle(.tertiary)`, caption2 — trailing detail (line ranges, "in path").
        case tertiary
        /// `.font(.system(.callout, design: .monospaced))`, secondary — Grep/Glob pattern.
        case monospace
    }

    let text: String
    let style: Style
}

/// A small capsule badge ("all", "failed", "error", "hook", …) attached to a
/// row title. Neutral capsules reuse the SwiftUI cards' `quaternaryLabelColor`
/// 0.5 fill; error capsules use red 0.2 fill + red text. (#129)
///
/// The quiet-tool-rows style draws the same badges as plain text with no
/// capsule (`neutralText`, `errorText`). They stay badges rather than joining
/// the title's runs because the title truncates and a badge does not, so a
/// long Bash description can never push its "failed" off the row.
struct ActivityRowBadge: Equatable {
    enum Kind: Equatable {
        /// Neutral capsule: quaternaryLabelColor 0.5 background, secondary text.
        case neutral
        /// Error capsule: red 0.2 background, red text.
        case error
        /// Neutral detail as tertiary caption2 text, no capsule (quiet style).
        case neutralText
        /// Failure as system-red subheadline text, no capsule (quiet style).
        case errorText
    }

    let text: String
    let kind: Kind

    /// This badge as the quiet style draws it: a capsule becomes text of the
    /// same tone, and a text badge stays as it is.
    var asText: ActivityRowBadge {
        switch kind {
        case .neutral: return ActivityRowBadge(text: text, kind: .neutralText)
        case .error: return ActivityRowBadge(text: text, kind: .errorText)
        case .neutralText, .errorText: return self
        }
    }
}

/// A flattened, AppKit-renderable description of a non-bubble activity row
/// (tool call header, system reminder, skill body, subagent summary). Computed
/// once by `ActivityRowFormatter` from a `TranscriptRenderNode` and consumed by
/// `ActivityRowCellView`, replacing the per-row SwiftUI hosting cost with a
/// single native cell behind the table-transcript gate. (#129)
struct ActivityRowPresentation: Equatable {
    /// Visual variant: the standard rounded "chrome" header, the plain
    /// indented subagent-summary line (no background, no timestamp, no
    /// hover/scope, not clickable — matches `SubagentSummaryRow`), or the
    /// quiet-tool-rows line.
    enum RowStyle: Equatable {
        case chrome
        case plainSummary
        /// The quiet-tool-rows look
        /// (`docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.4): a chrome
        /// row's content with no box at rest (a hover fill still marks the
        /// click target), 2 pt vertical insets instead of 4, no timestamp, and
        /// badges drawn as text. Clickable and hover-scoped like `chrome`.
        case quiet
    }

    /// Leading SF Symbol, or nil for a row that renders no icon at all. Nil
    /// collapses the icon column entirely so the title sits at the row's leading
    /// inset — it does NOT leave an empty gutter.
    let iconSystemName: String?
    /// Ordered runs composing the one-line title.
    let titleSegments: [ActivityRowSegment]
    let timestamp: Date?
    let isError: Bool
    let badges: [ActivityRowBadge]
    /// `openTranscriptOverlay(id)` target — most kinds.
    let openTargetID: String?
    /// Title truncation: `.byTruncatingMiddle` for Read (file path),
    /// `.byTruncatingHead` for injected file paths (keep the whole filename),
    /// else tail.
    let titleTruncation: NSLineBreakMode
    /// `NSView.toolTip` for the title field — set only where the visible title
    /// hides something (a middle-truncated path). Nil elsewhere: a tooltip that
    /// merely repeats a fully-visible short title is noise.
    let titleTooltip: String?
    let style: RowStyle
    /// Optional trailing disclosure accessory. Ordinary activity rows keep the
    /// hover-only scope glyph; group summaries show a persistent chevron.
    let accessorySystemName: String?
    let accessoryAlwaysVisible: Bool
    /// The accessory sits right after the title's words (and any badges)
    /// rather than at the row's trailing edge: the quiet group title's
    /// disclosure chevron, as Claude Desktop draws it.
    let accessoryInline: Bool
    /// The row sits under an open activity group's title and is indented so
    /// its icon lines up past the start of that title. Quiet style only.
    let indented: Bool
    let accessibilityLabel: String?

    init(
        iconSystemName: String?,
        titleSegments: [ActivityRowSegment],
        timestamp: Date?,
        isError: Bool,
        badges: [ActivityRowBadge],
        openTargetID: String?,
        titleTruncation: NSLineBreakMode = .byTruncatingTail,
        titleTooltip: String? = nil,
        style: RowStyle = .chrome,
        accessorySystemName: String? = nil,
        accessoryAlwaysVisible: Bool = false,
        accessoryInline: Bool = false,
        indented: Bool = false,
        accessibilityLabel: String? = nil
    ) {
        self.iconSystemName = iconSystemName
        self.titleSegments = titleSegments
        self.timestamp = timestamp
        self.isError = isError
        self.badges = badges
        self.openTargetID = openTargetID
        self.titleTruncation = titleTruncation
        self.titleTooltip = titleTooltip
        self.style = style
        self.accessorySystemName = accessorySystemName
        self.accessoryAlwaysVisible = accessoryAlwaysVisible
        self.accessoryInline = accessoryInline
        self.indented = indented
        self.accessibilityLabel = accessibilityLabel
    }

    /// This row in the quiet-tool-rows style: the same icon, title, targets
    /// and accessibility label, drawn with `RowStyle.quiet`, no timestamp
    /// (the detail overlay a click opens still shows it), and every badge as
    /// text. `indented` marks a row under an open group's title. A plain
    /// summary keeps its own style.
    func quieted(indented: Bool) -> ActivityRowPresentation {
        guard style == .chrome else { return self }
        return ActivityRowPresentation(
            iconSystemName: iconSystemName,
            titleSegments: titleSegments,
            timestamp: nil,
            isError: isError,
            badges: badges.map(\.asText),
            openTargetID: openTargetID,
            titleTruncation: titleTruncation,
            titleTooltip: titleTooltip,
            style: .quiet,
            accessorySystemName: accessorySystemName,
            accessoryAlwaysVisible: accessoryAlwaysVisible,
            accessoryInline: accessoryInline,
            indented: indented,
            accessibilityLabel: accessibilityLabel
        )
    }
}

/// Pure formatter mapping a `TranscriptRenderNode` to its native-cell
/// presentation. Ports each SwiftUI card's header (icon + summary string + badge
/// logic + open target) EXACTLY. Returns `nil` for kinds that stay
/// SwiftUI-hosted: `.chatBubble` (already native via `TranscriptBubbleCellView`)
/// and `.toolCall` named `AskUserQuestion` (a full multi-bubble card). (#129)
enum ActivityRowFormatter {
    private static let decoder = JSONDecoder()

    /// `quiet` is the app's quiet-tool-rows setting
    /// (`docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.4). On, every
    /// chrome row comes out in `RowStyle.quiet` with no timestamp and its
    /// badges as text (`ActivityRowPresentation.quieted(indented:)`), indented
    /// when the node is a group member; a Bash or Agent row drops its tool
    /// name, which the icon already gives; an injected row with a source drops
    /// its kind badge; and a group title puts its failure count after the
    /// phrase with the chevron inline. Off, the presentation is exactly the
    /// one without the setting.
    @MainActor
    static func presentation(for node: TranscriptRenderNode, quiet: Bool = false) -> ActivityRowPresentation? {
        // A row with an answerable (or noted read-only) prompt behind it is a
        // hosted prompt card, not a one-line activity row.
        if node.pendingPrompt?.rendersAsPromptCard == true { return nil }
        let presentation: ActivityRowPresentation?
        switch node.kind {
        case .chatBubble:
            return nil
        case let .systemReminder(id, kind, text, ts, source, truncatedTo):
            presentation = systemReminder(id: id, kind: kind, text: text, timestamp: ts,
                                          source: source, truncatedTo: truncatedTo, quiet: quiet)
        case let .skillBody(id, text, ts):
            presentation = skillBody(id: id, text: text, timestamp: ts)
        case let .toolCall(id, name, inputJSON, inputTruncatedTo, result, ts):
            presentation = toolCall(
                id: id, name: name, inputJSON: inputJSON,
                inputTruncatedTo: inputTruncatedTo, result: result, timestamp: ts, quiet: quiet)
        case let .activityGroupSummary(summary):
            presentation = activityGroup(summary, quiet: quiet)
        case let .subagentSummary(_, count, agentType):
            presentation = subagentSummary(count: count, agentType: agentType)
        case let .thinking(_, text):
            presentation = thinking(text: text, isProvisional: node.isProvisional)
        }
        guard quiet else { return presentation }
        return presentation?.quieted(indented: node.isGroupMember)
    }

    /// Whether `presentation(for:)` gives `node` a presentation, and so
    /// whether `ActivityRowCellView` draws it, read without decoding anything.
    /// The rows it is false for — chat bubbles and hosted cards — keep their
    /// height under either row style.
    static func drawsActivityRow(_ node: TranscriptRenderNode) -> Bool {
        if node.pendingPrompt?.rendersAsPromptCard == true { return false }
        switch node.kind {
        case .chatBubble:
            return false
        case .toolCall(_, let name, _, _, _, _):
            return name != "AskUserQuestion"
        case .systemReminder, .skillBody, .activityGroupSummary, .subagentSummary, .thinking:
            return true
        }
    }

    /// A streamed thinking summary (mirrors `ThinkingRow`): the brain glyph,
    /// "Thinking", then the summary, which the row truncates to its one line.
    /// No overlay target: the row is provisional and leaves once the JSONL
    /// confirms it, so nothing may hold its id open.
    private static func thinking(text: String, isProvisional: Bool) -> ActivityRowPresentation {
        let summary = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return ActivityRowPresentation(
            iconSystemName: "brain",
            titleSegments: [
                ActivityRowSegment(text: "Thinking", style: .primary),
                ActivityRowSegment(text: summary, style: .tertiary),
            ],
            timestamp: nil,
            isError: false,
            badges: isProvisional ? [ActivityRowBadge(text: "streaming", kind: .neutral)] : [],
            openTargetID: nil,
            accessibilityLabel: "Thinking: \(summary)"
        )
    }

    private static func activityGroup(_ summary: ActivityGroupSummary, quiet: Bool) -> ActivityRowPresentation {
        // The whole title is one sentence built by `ActivityGroupSummary`, so
        // this renderer and `ActivityGroupSummaryRow` cannot phrase it
        // differently. One `.secondary` run: the summary is chrome describing
        // work that already happened, so it recedes from the assistant prose it
        // sits between rather than competing with it. `.secondary` (subheadline
        // + `secondaryLabelColor`) is the right weight — `.tertiary` would also
        // drop to caption2, shrinking the row's only text below a glanceable
        // size and drifting from `ActivityGroupSummaryRow`'s subheadline.
        let segments = [ActivityRowSegment(text: summary.activityPhrase, style: .secondary)]
        // Attention badges only. Successful groups say nothing (a "complete"
        // capsule was redundant chrome) and running groups say it in the title's
        // tense — "Running 2 shell commands…" — so no "active" capsule either.
        //
        // The quiet style ends the title with the count in red text, "· 1
        // failed", and draws the chevron right after it (`accessoryInline`),
        // as Claude Desktop draws its gray tool line.
        var badges: [ActivityRowBadge] = []
        if let status = summary.statusLabel {
            let text = summary.requiresResponse ? "needs response" : status.lowercased()
            badges.append(ActivityRowBadge(text: quiet ? "· \(text)" : text, kind: .error))
        }
        return ActivityRowPresentation(
            // No icon: the group summary already announces itself with the
            // persistent disclosure chevron, and a second glyph on the same row
            // was redundant chrome. The title takes the row's leading inset.
            iconSystemName: nil,
            titleSegments: segments,
            timestamp: nil,
            isError: summary.errorCount > 0 || summary.requiresResponse,
            badges: badges,
            openTargetID: summary.id,
            accessorySystemName: summary.isExpanded ? "chevron.down" : "chevron.right",
            accessoryAlwaysVisible: true,
            accessoryInline: quiet,
            accessibilityLabel: "\(summary.isExpanded ? "Collapse" : "Expand") "
                + summary.activityPhrase
                + (summary.statusLabel.map { ", \($0)" } ?? "")
        )
    }

    // MARK: - Tool call dispatch (mirrors TranscriptRow.toolCard)

    /// `quiet` reaches only the two kinds whose leading word Claude did not
    /// write: Bash and Agent drop their tool name under the quiet setting.
    /// Every other kind keeps its leading word, which says what happened.
    private static func toolCall(
        id: String, name: String, inputJSON: String,
        inputTruncatedTo: Int?, result: ToolResult?, timestamp: Date?, quiet: Bool
    ) -> ActivityRowPresentation? {
        switch name {
        case "Read":
            return readTool(id: id, inputJSON: inputJSON, timestamp: timestamp)
        case "Edit", "MultiEdit":
            return editTool(id: id, name: name, inputJSON: inputJSON, result: result, timestamp: timestamp)
        case "Write":
            return writeTool(id: id, inputJSON: inputJSON, inputTruncatedTo: inputTruncatedTo, timestamp: timestamp)
        case "Bash":
            return bashTool(id: id, inputJSON: inputJSON, result: result, timestamp: timestamp, quiet: quiet)
        case "Grep":
            return patternTool(id: id, label: "Grep", icon: "magnifyingglass", inputJSON: inputJSON, timestamp: timestamp)
        case "Glob":
            return patternTool(id: id, label: "Glob", icon: "folder", inputJSON: inputJSON, timestamp: timestamp)
        case "Task", "Agent":
            return agentTool(id: id, inputJSON: inputJSON, result: result, timestamp: timestamp, quiet: quiet)
        case "WebFetch":
            return webTool(id: id, label: "WebFetch", icon: "globe",
                           inputJSON: inputJSON, result: result, timestamp: timestamp)
        case "WebSearch":
            return webTool(id: id, label: "WebSearch", icon: "magnifyingglass",
                           inputJSON: inputJSON, result: result, timestamp: timestamp)
        case "AskUserQuestion":
            return nil
        default:
            return genericTool(id: id, name: name, result: result, timestamp: timestamp)
        }
    }

    // MARK: Read (ReadCard)

    private struct ReadInput: Decodable {
        let file_path: String
        let offset: Int?
        let limit: Int?
    }

    private static func readTool(id: String, inputJSON: String, timestamp: Date?) -> ActivityRowPresentation {
        let parsed = decode(ReadInput.self, inputJSON)
        var segments: [ActivityRowSegment] = [
            ActivityRowSegment(text: "Read", style: .primary),
            ActivityRowSegment(text: parsed?.file_path ?? "…", style: .secondary)
        ]
        if let off = parsed?.offset {
            if let lim = parsed?.limit {
                segments.append(ActivityRowSegment(text: "lines \(off)–\(off + lim - 1)", style: .tertiary))
            } else {
                segments.append(ActivityRowSegment(text: "from line \(off)", style: .tertiary))
            }
        }
        return ActivityRowPresentation(
            iconSystemName: "doc.text",
            titleSegments: segments,
            timestamp: timestamp,
            isError: false,
            badges: [],
            openTargetID: id,
            titleTruncation: .byTruncatingMiddle
        )
    }

    // MARK: Edit / MultiEdit (EditCard)

    private struct EditHunk: Decodable {
        let old_string: String
        let new_string: String
        let replace_all: Bool?
    }

    private struct EditInput: Decodable {
        let file_path: String
        let old_string: String?
        let new_string: String?
        let replace_all: Bool?
        let edits: [EditHunk]?
    }

    private static func editTool(
        id: String, name: String, inputJSON: String, result: ToolResult?, timestamp: Date?
    ) -> ActivityRowPresentation {
        let parsed = decode(EditInput.self, inputJSON)
        let hunks: [EditHunk] = {
            if let multi = parsed?.edits, !multi.isEmpty { return multi }
            if let i = parsed, let oldS = i.old_string, let newS = i.new_string {
                return [EditHunk(old_string: oldS, new_string: newS, replace_all: i.replace_all)]
            }
            return []
        }()

        let segments: [ActivityRowSegment] = [
            ActivityRowSegment(text: name == "MultiEdit" ? "Edit ×\(hunks.count)" : "Edit", style: .secondary),
            ActivityRowSegment(text: parsed?.file_path ?? "…", style: .secondary)
        ]

        var badges: [ActivityRowBadge] = []
        if !hunks.isEmpty && hunks.allSatisfy({ $0.replace_all == true }) {
            badges.append(ActivityRowBadge(text: "all", kind: .neutral))
        }
        if result?.isError == true {
            badges.append(ActivityRowBadge(text: "error", kind: .error))
        }

        return ActivityRowPresentation(
            iconSystemName: "pencil",
            titleSegments: segments,
            timestamp: timestamp,
            isError: result?.isError == true,
            badges: badges,
            openTargetID: id
        )
    }

    // MARK: Write (WriteCard)

    private struct WriteInput: Decodable {
        let file_path: String
        let content: String
    }

    private static func writeTool(
        id: String, inputJSON: String, inputTruncatedTo: Int?, timestamp: Date?
    ) -> ActivityRowPresentation {
        let parsed = decode(WriteInput.self, inputJSON)
        let count: Int = {
            guard let content = parsed?.content, !content.isEmpty else { return 0 }
            return content.split(separator: "\n", omittingEmptySubsequences: false).count
        }()
        let prefix = (inputTruncatedTo != nil) ? "≥" : ""
        let segments: [ActivityRowSegment] = [
            ActivityRowSegment(text: "Write", style: .secondary),
            ActivityRowSegment(text: parsed?.file_path ?? "…", style: .secondary),
            ActivityRowSegment(text: "\(prefix)\(count) lines", style: .tertiary)
        ]
        return ActivityRowPresentation(
            iconSystemName: "square.and.pencil",
            titleSegments: segments,
            timestamp: timestamp,
            isError: false,
            badges: [],
            openTargetID: id
        )
    }

    // MARK: Bash (BashCard)

    private struct BashInput: Decodable {
        let command: String
        let description: String?
    }

    private static func bashTool(
        id: String, inputJSON: String, result: ToolResult?, timestamp: Date?, quiet: Bool
    ) -> ActivityRowPresentation {
        let parsed = decode(BashInput.self, inputJSON)
        let summary: String = {
            if let desc = parsed?.description, !desc.isEmpty { return desc }
            if let cmd = parsed?.command {
                let trimmed = cmd.replacingOccurrences(of: "\n", with: " ")
                if trimmed.count > 60 { return "$(\(String(trimmed.prefix(60)))…)" }
                return "$(\(trimmed))"
            }
            return "…"
        }()
        // Quiet: the description alone, as Claude wrote it; the terminal icon
        // names the tool, and VoiceOver still hears it.
        let segments: [ActivityRowSegment] = quiet
            ? [ActivityRowSegment(text: summary, style: .secondary)]
            : [
                ActivityRowSegment(text: "Bash", style: .secondary),
                ActivityRowSegment(text: summary, style: .secondary)
            ]
        var badges: [ActivityRowBadge] = []
        if result?.isError == true {
            badges.append(ActivityRowBadge(text: "failed", kind: .error))
        }
        return ActivityRowPresentation(
            iconSystemName: "terminal",
            titleSegments: segments,
            timestamp: timestamp,
            isError: result?.isError == true,
            badges: badges,
            openTargetID: id,
            accessibilityLabel: quiet ? "Bash \(summary)" : nil
        )
    }

    // MARK: Grep / Glob (GrepCard / GlobCard)

    private struct PatternInput: Decodable {
        let pattern: String
        let path: String?
    }

    /// `WebFetch` carries `url`, `WebSearch` carries `query`. Both optional so a
    /// malformed or unexpected payload degrades to the bare label rather than
    /// dropping the row.
    private struct WebInput: Decodable {
        let url: String?
        let query: String?
    }

    /// Web tools used to fall through to `genericTool`, which never receives
    /// `inputJSON` — so the row rendered as a bare "WebFetch" with no indication
    /// of what was fetched, even though the session index reads the target from
    /// this same payload. Surfacing it here keeps the transcript and the index
    /// telling the same story.
    private static func webTool(
        id: String, label: String, icon: String, inputJSON: String,
        result: ToolResult?, timestamp: Date?
    ) -> ActivityRowPresentation {
        let parsed = decode(WebInput.self, inputJSON)
        let target = parsed?.url ?? parsed?.query
        var segments: [ActivityRowSegment] = [
            ActivityRowSegment(text: label, style: .primary)
        ]
        if let target, !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            segments.append(ActivityRowSegment(text: target, style: .secondary))
        }
        var badges: [ActivityRowBadge] = []
        if result?.isError == true {
            badges.append(ActivityRowBadge(text: "error", kind: .error))
        }
        return ActivityRowPresentation(
            iconSystemName: icon,
            titleSegments: segments,
            timestamp: timestamp,
            isError: result?.isError == true,
            badges: badges,
            openTargetID: id,
            titleTruncation: .byTruncatingMiddle,
            titleTooltip: target
        )
    }

    private static func patternTool(
        id: String, label: String, icon: String, inputJSON: String, timestamp: Date?
    ) -> ActivityRowPresentation {
        let parsed = decode(PatternInput.self, inputJSON)
        var segments: [ActivityRowSegment] = [
            ActivityRowSegment(text: label, style: .secondary),
            ActivityRowSegment(text: parsed?.pattern ?? "…", style: .monospace)
        ]
        if let path = parsed?.path {
            segments.append(ActivityRowSegment(text: "in \(path)", style: .tertiary))
        }
        return ActivityRowPresentation(
            iconSystemName: icon,
            titleSegments: segments,
            timestamp: timestamp,
            isError: false,
            badges: [],
            openTargetID: id
        )
    }

    // MARK: Task / Agent (AgentCard)

    private struct AgentInput: Decodable {
        let description: String?
        let prompt: String?
        let subagent_type: String?
    }

    private static func agentTool(
        id: String, inputJSON: String, result: ToolResult?, timestamp: Date?, quiet: Bool
    ) -> ActivityRowPresentation {
        let parsed = decode(AgentInput.self, inputJSON)
        let summary: String = {
            if let desc = parsed?.description, !desc.isEmpty { return desc }
            return "(no description)"
        }()
        // Quiet: the description alone, as Claude wrote it; the sparkles icon
        // names the tool, and VoiceOver still hears it.
        let segments: [ActivityRowSegment] = quiet
            ? [ActivityRowSegment(text: summary, style: .secondary)]
            : [
                ActivityRowSegment(text: "Agent", style: .secondary),
                ActivityRowSegment(text: summary, style: .secondary)
            ]
        var badges: [ActivityRowBadge] = []
        if result?.isError == true {
            badges.append(ActivityRowBadge(text: "error", kind: .error))
        }
        return ActivityRowPresentation(
            iconSystemName: "sparkles",
            titleSegments: segments,
            timestamp: timestamp,
            isError: result?.isError == true,
            badges: badges,
            openTargetID: id,
            accessibilityLabel: quiet ? "Agent \(summary)" : nil
        )
    }

    // MARK: Generic (GenericToolCard)

    private static func genericTool(
        id: String, name: String, result: ToolResult?, timestamp: Date?
    ) -> ActivityRowPresentation {
        let displayName: String = {
            if name.hasPrefix("mcp__") {
                return name.replacingOccurrences(of: "mcp__", with: "mcp · ")
                    .replacingOccurrences(of: "__", with: " · ")
            }
            return name
        }()
        var badges: [ActivityRowBadge] = []
        if result?.isError == true {
            badges.append(ActivityRowBadge(text: "error", kind: .error))
        }
        return ActivityRowPresentation(
            iconSystemName: "wrench.and.screwdriver",
            titleSegments: [ActivityRowSegment(text: displayName, style: .secondary)],
            timestamp: timestamp,
            isError: result?.isError == true,
            badges: badges,
            openTargetID: id
        )
    }

    // MARK: System reminder (SystemReminderRow)

    /// `quiet` drops the kind badge from a row that names its source: the
    /// source and size say which injection it is, and the info icon marks it
    /// as injected text. A row with no source keeps the kind, its only text.
    private static func systemReminder(
        id: String, kind: SystemKind, text: String, timestamp: Date?,
        source: String?, truncatedTo: Int?, quiet: Bool
    ) -> ActivityRowPresentation {
        // Background-task notifications read as one gray sentence instead of a
        // labelled reminder — see `taskNotification` below.
        if kind == .taskNotification {
            return taskNotification(id: id, text: text, timestamp: timestamp)
        }
        // A compaction marker reads as a statement of what happened, not as a
        // labelled reminder — see `compactSummary` below.
        if kind == .compactSummary {
            return compactSummary(id: id, text: text, timestamp: timestamp)
        }

        let label: String = {
            switch kind {
            case .toolReminder: return "system-reminder"
            case .hookOutput: return "hook"
            case .environmentDetails: return "env"
            case .slashEnvelope: return "command"
            case .skillBody: return "skill"
            case .taskNotification: return "background"
            // Covers both an injected CLAUDE.md and an @-mentioned file body;
            // the source segment below carries the path that tells them apart.
            case .nestedMemory: return "file"
            case .compactSummary: return "compact"
            case .other: return "info"
            }
        }()

        // Injected-context rows (hooks, CLAUDE.md) are otherwise near-identical
        // re-injections of the same rule: the source name disambiguates them
        // and the size is the whole point — one 15-line Read can pull 88 KB.
        var segments: [ActivityRowSegment] = []
        if let source, !source.isEmpty {
            segments = [
                ActivityRowSegment(text: source, style: .secondary),
                ActivityRowSegment(text: "·", style: .tertiary),
                ActivityRowSegment(text: injectedSize(text: text, truncatedTo: truncatedTo), style: .tertiary)
            ]
        }
        let dropsKindBadge = quiet && !segments.isEmpty

        return ActivityRowPresentation(
            iconSystemName: "info.circle",
            titleSegments: segments,
            timestamp: timestamp,
            isError: false,
            badges: dropsKindBadge ? [] : [ActivityRowBadge(text: label, kind: .neutral)],
            openTargetID: id,
            // Path sources head-truncate: the whole filename must survive, and
            // middle truncation kept a short tail that cut into it
            // (`/private/tmp/claude-5…pr-body.md` for `iam-pr-body.md`).
            // Non-path sources keep middle truncation — head-truncating
            // `PostToolUse:Read` would eat the informative front.
            titleTruncation: (kind == .nestedMemory) ? .byTruncatingHead : .byTruncatingMiddle,
            // Truncated paths need hovering to reveal the whole thing. Hook
            // names are short and fully visible — no tooltip for those.
            titleTooltip: (kind == .nestedMemory) ? source.flatMap { $0.isEmpty ? nil : $0 } : nil
        )
    }

    /// Human-readable size of an injected-context payload. `truncatedTo` holds
    /// the ORIGINAL length when `text` was capped, so it wins when present.
    ///
    /// Both numbers are `String.count` — grapheme clusters, not bytes — so the
    /// unit is spelled "chars". Feeding them to `ByteCountFormatter` understated
    /// smart-quote / box-drawing / emoji-heavy CLAUDE.md bodies by up to 4x,
    /// which defeats the badge's whole purpose.
    static func injectedSize(text: String, truncatedTo: Int?) -> String {
        let count = truncatedTo ?? text.count
        if count < 1000 {
            return "\(count) chars"
        }
        // Cascade smallest → largest, picking the first unit whose ROUNDED
        // mantissa stays under 1000 — checking the raw count against a fixed
        // threshold (the old `count >= 1_000_000` shape) lets values like
        // 999_950 round up to "1000.0K" instead of bumping to "1.0M".
        let units: [(divisor: Double, suffix: String)] = [
            (1_000, "K"), (1_000_000, "M"), (1_000_000_000, "G"),
        ]
        for (index, unit) in units.enumerated() {
            let mantissa = (Double(count) / unit.divisor * 10).rounded() / 10
            if mantissa < 1000 || index == units.count - 1 {
                return String(format: "%.1f\(unit.suffix) chars", mantissa)
            }
        }
        return "\(count) chars" // unreachable: loop always returns on its last iteration
    }

    // MARK: Compact summary (a compacted conversation)

    /// Leading glyph for a compaction marker, shared by this cell,
    /// `SystemReminderRow` and the overlay's title bar so the three agree.
    static let compactSummaryIcon = "arrow.down.right.and.arrow.up.left"

    /// The compaction marker's title, shared with `SystemReminderRow`.
    static let compactSummaryTitle = "Conversation compacted"

    /// One line marking where Claude Code compacted the conversation: the
    /// compress glyph, "Conversation compacted", and the size of the summary it
    /// wrote in place of the earlier turns. The summary itself opens in the
    /// overlay on click. No badge: the title already says what the row is.
    private static func compactSummary(
        id: String, text: String, timestamp: Date?
    ) -> ActivityRowPresentation {
        let size = injectedSize(text: text, truncatedTo: nil)
        return ActivityRowPresentation(
            iconSystemName: compactSummaryIcon,
            titleSegments: [
                ActivityRowSegment(text: compactSummaryTitle, style: .primary),
                ActivityRowSegment(text: "·", style: .tertiary),
                ActivityRowSegment(text: size, style: .tertiary),
            ],
            timestamp: timestamp,
            isError: false,
            badges: [],
            openTargetID: id,
            titleTruncation: .byTruncatingTail,
            accessibilityLabel: "\(compactSummaryTitle), summary of \(size)"
        )
    }

    // MARK: Task notification (background-task activity row)

    /// The single-sentence phrasing of a `<task-notification>` envelope, plus the
    /// one piece of status the sentence cannot be trusted to carry.
    struct TaskNotificationPhrasing: Equatable {
        /// One contiguous sentence, rendered as a single `.secondary` run.
        let phrase: String
        /// Non-nil ONLY when `<status>` reads as a failure — the sole surviving
        /// badge. Completed, running and stopped states say so in `phrase`.
        let failureStatus: String?
    }

    /// Builds the activity-row presentation for a background-task notification:
    /// one gray sentence, no icon, no timestamp, and a badge only when the task
    /// failed. The full original text remains available via click-to-open.
    private static func taskNotification(
        id: String, text: String, timestamp: Date?
    ) -> ActivityRowPresentation {
        let phrasing = taskNotificationPhrasing(text)
        let badges = phrasing.failureStatus.map {
            [ActivityRowBadge(text: $0, kind: .error)]
        } ?? []
        return ActivityRowPresentation(
            // No icon, no timestamp, one `.secondary` run — the treatment the
            // activity-group summary already got. The envelope's own wording
            // ("… finished", "… was stopped by user", "… completed (exit code
            // 0)") IS the status report, so a clock glyph, a "completed" capsule
            // and a date stamp were three restatements of a row nobody acts on.
            iconSystemName: nil,
            titleSegments: [ActivityRowSegment(text: phrasing.phrase, style: .secondary)],
            timestamp: nil,
            isError: phrasing.failureStatus != nil,
            badges: badges,
            openTargetID: id,
            titleTruncation: .byTruncatingTail,
            // The timestamp left the visible row but not the record: VoiceOver
            // still hears when the notification landed (bubble-header precedent).
            accessibilityLabel: taskNotificationAccessibilityLabel(
                text: text, timestamp: timestamp)
        )
    }

    /// Phrases a `<task-notification>` envelope as one sentence, shared by the
    /// native cell and `SystemReminderRow` so the two renderers cannot drift.
    ///
    /// Each `<summary>` already arrives as a self-describing sentence —
    /// `Background command "…" completed (exit code 0)`, `Monitor "…" stream
    /// ended`, `Stop hook …`, `Dynamic workflow "…" …`, `No completion record was
    /// found for background agent …`. Only the agent shape opens with a bare
    /// `Agent "…"`, so only that one absorbs the "Background" lead-in this row
    /// used to wear as a separate bold token; prefixing the rest would stutter
    /// ("Background Background command …"). Not every notification is an agent,
    /// so nothing here may say "agent" unconditionally.
    static func taskNotificationPhrasing(_ text: String) -> TaskNotificationPhrasing {
        let summary = extractTagBody(in: text, tag: "summary") ?? ""
        let status = extractTagBody(in: text, tag: "status") ?? ""
        let agentPrefix = "Agent "

        let phrase: String
        if summary.isEmpty {
            // Status-only envelope — how a still-running task reports itself.
            // Present participle plus "…", the activity-group summary's idiom
            // for work still in flight.
            if status.isEmpty {
                phrase = "Background task"
            } else if status.caseInsensitiveCompare("running") == .orderedSame {
                phrase = "Background task running…"
            } else {
                phrase = "Background task \(status)"
            }
        } else if summary.hasPrefix(agentPrefix) {
            phrase = "Background agent " + summary.dropFirst(agentPrefix.count)
        } else {
            phrase = summary
        }

        let lower = status.lowercased()
        let isFailure = lower.contains("fail") || lower.contains("error")
        return TaskNotificationPhrasing(
            phrase: phrase,
            // A failure keeps its badge because the sentence is not guaranteed to
            // name it: `<summary>` wording varies by task kind, and a long
            // failure reason truncates. Completed/stopped/running badges are
            // gone — those the sentence does carry.
            failureStatus: isFailure ? status : nil
        )
    }

    /// VoiceOver text for a background-task row: the sentence, the failure status
    /// if any, and the timestamp the visible row no longer prints.
    static func taskNotificationAccessibilityLabel(text: String, timestamp: Date?) -> String {
        let phrasing = taskNotificationPhrasing(text)
        return phrasing.phrase
            + (phrasing.failureStatus.map { ", \($0)" } ?? "")
            + (timestamp.map { ", \($0.absoluteShort)" } ?? "")
    }

    /// Returns the trimmed substring between `<tag>` and `</tag>`, or nil.
    private static func extractTagBody(in text: String, tag: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard
            let openRange = text.range(of: open),
            let closeRange = text.range(of: close, range: openRange.upperBound..<text.endIndex)
        else { return nil }
        return text[openRange.upperBound..<closeRange.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Skill body (SkillBodyRow)

    private static func skillBody(id: String, text: String, timestamp: Date?) -> ActivityRowPresentation {
        let name: String = {
            let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let prefix = "Base directory for this skill:"
            guard firstLine.hasPrefix(prefix) else { return "skill" }
            let path = firstLine.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            let lastComponent = (path as NSString).lastPathComponent
            return lastComponent.isEmpty ? "skill" : lastComponent
        }()
        let segments: [ActivityRowSegment] = [
            ActivityRowSegment(text: "Skill", style: .primary),
            ActivityRowSegment(text: "·", style: .tertiary),
            ActivityRowSegment(text: name, style: .secondary)
        ]
        return ActivityRowPresentation(
            iconSystemName: "sparkles",
            titleSegments: segments,
            timestamp: timestamp,
            isError: false,
            badges: [],
            openTargetID: id
        )
    }

    // MARK: Subagent summary (SubagentSummaryRow) — plain, indented, no chrome

    private static func subagentSummary(count: Int, agentType: String?) -> ActivityRowPresentation {
        let plural = count == 1 ? "activity" : "activities"
        let text: String = {
            if let agentType {
                return "\(count) subagent \(plural) · \(agentType)"
            }
            return "\(count) subagent \(plural)"
        }()
        return ActivityRowPresentation(
            iconSystemName: "person.2",
            titleSegments: [ActivityRowSegment(text: text, style: .tertiary)],
            timestamp: nil,
            isError: false,
            badges: [],
            openTargetID: nil,
            style: .plainSummary
        )
    }

    // MARK: Decode helper

    private static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? decoder.decode(type, from: data)
    }
}
