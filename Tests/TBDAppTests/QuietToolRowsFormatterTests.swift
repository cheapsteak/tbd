import AppKit
import Testing
import TBDShared
@testable import TBDApp

/// Tier 1. What the "Quieter tool rows" setting changes in each native row's
/// presentation (`ActivityRowFormatter.presentation(for:quiet:)`,
/// `docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.2–§4.5): the quiet
/// row style with no timestamp, Bash and Agent rows without their tool name,
/// failures and neutral details as text instead of capsules, no kind badge on
/// an injected row that names its source, the group title's inline chevron and
/// "· 1 failed", and the indent of a group member. Each test checks the
/// default branch beside it, which must stay exactly as it is without the
/// setting.
@MainActor
@Suite("Quiet tool rows: row presentation")
struct QuietToolRowsFormatterTests {
    private static let stamp = Date(timeIntervalSince1970: 1_000)

    private func titleText(_ p: ActivityRowPresentation) -> String {
        p.titleSegments.map(\.text).joined(separator: " ")
    }

    // MARK: Bash and Agent

    @Test("a quiet Bash row shows its description alone, a failure as red text, and no time")
    func quietBash() throws {
        let node = TranscriptRenderNode.makeToolCall(
            id: "b1", name: "Bash",
            inputJSON: #"{"command":"exit 1","description":"Run the build"}"#,
            result: ToolResult(text: "boom", truncatedTo: nil, isError: true),
            timestamp: Self.stamp)

        let quiet = try #require(ActivityRowFormatter.presentation(for: node, quiet: true))
        #expect(quiet.style == .quiet)
        #expect(quiet.iconSystemName == "terminal")
        #expect(quiet.titleSegments == [ActivityRowSegment(text: "Run the build", style: .secondary)])
        #expect(quiet.accessibilityLabel == "Bash Run the build")
        #expect(quiet.timestamp == nil)
        #expect(quiet.badges == [ActivityRowBadge(text: "failed", kind: .errorText)])
        #expect(quiet.isError)
        #expect(!quiet.indented)
        #expect(quiet.openTargetID == "b1")

        let plain = try #require(ActivityRowFormatter.presentation(for: node, quiet: false))
        #expect(plain.style == .chrome)
        #expect(plain.titleSegments.map(\.text) == ["Bash", "Run the build"])
        #expect(plain.accessibilityLabel == nil)
        #expect(plain.timestamp == Self.stamp)
        #expect(plain.badges == [ActivityRowBadge(text: "failed", kind: .error)])
        #expect(plain == ActivityRowFormatter.presentation(for: node))
    }

    @Test("a quiet Agent row shows its description alone")
    func quietAgent() throws {
        let node = TranscriptRenderNode.makeToolCall(
            id: "t1", name: "Task",
            inputJSON: #"{"description":"Investigate","subagent_type":"Explore"}"#,
            result: ToolResult(text: "no", truncatedTo: nil, isError: true))

        let quiet = try #require(ActivityRowFormatter.presentation(for: node, quiet: true))
        #expect(quiet.iconSystemName == "sparkles")
        #expect(quiet.titleSegments == [ActivityRowSegment(text: "Investigate", style: .secondary)])
        #expect(quiet.accessibilityLabel == "Agent Investigate")
        #expect(quiet.badges == [ActivityRowBadge(text: "error", kind: .errorText)])

        let plain = try #require(ActivityRowFormatter.presentation(for: node, quiet: false))
        #expect(plain.titleSegments.map(\.text) == ["Agent", "Investigate"])
        #expect(plain.badges == [ActivityRowBadge(text: "error", kind: .error)])
    }

    /// The leading word of these rows says what happened, so quiet keeps their
    /// title exactly; only the style, the time and the capsules change.
    @Test("rows whose leading word says what happened keep their title")
    func otherToolsKeepTheirLeadingWord() throws {
        let nodes = [
            TranscriptRenderNode.makeToolCall(
                id: "r1", name: "Read", inputJSON: #"{"file_path":"/x/A.swift"}"#, timestamp: Self.stamp),
            TranscriptRenderNode.makeToolCall(
                id: "e1", name: "Edit",
                inputJSON: #"{"file_path":"/x/A.swift","old_string":"a","new_string":"b"}"#),
            TranscriptRenderNode.makeToolCall(
                id: "w1", name: "Write", inputJSON: #"{"file_path":"/x/B.swift","content":"x"}"#),
            TranscriptRenderNode.makeToolCall(id: "g1", name: "Grep", inputJSON: #"{"pattern":"TODO"}"#),
            TranscriptRenderNode.makeToolCall(id: "g2", name: "Glob", inputJSON: #"{"pattern":"*.swift"}"#),
            TranscriptRenderNode.makeToolCall(
                id: "f1", name: "WebFetch", inputJSON: #"{"url":"https://example.com/a"}"#),
            TranscriptRenderNode.makeToolCall(id: "s1", name: "WebSearch", inputJSON: #"{"query":"swift"}"#),
            TranscriptRenderNode.makeToolCall(id: "m1", name: "mcp__foo__bar", inputJSON: "{}")
        ]
        for node in nodes {
            let quiet = try #require(ActivityRowFormatter.presentation(for: node, quiet: true))
            let plain = try #require(ActivityRowFormatter.presentation(for: node, quiet: false))
            #expect(quiet.titleSegments == plain.titleSegments, "\(node.id)")
            #expect(quiet.iconSystemName == plain.iconSystemName, "\(node.id)")
            #expect(quiet.style == .quiet, "\(node.id)")
            #expect(plain.style == .chrome, "\(node.id)")
            #expect(quiet.timestamp == nil, "\(node.id)")
        }
        let read = try #require(ActivityRowFormatter.presentation(for: nodes[0], quiet: true))
        #expect(titleText(read).hasPrefix("Read"))
        let plainRead = try #require(ActivityRowFormatter.presentation(for: nodes[0], quiet: false))
        #expect(plainRead.timestamp == Self.stamp)
    }

    @Test("neutral and error capsules become tertiary and red text")
    func capsulesBecomeText() throws {
        let all = TranscriptRenderNode.makeToolCall(
            id: "e1", name: "MultiEdit",
            inputJSON: #"{"file_path":"/a.swift","edits":[{"old_string":"a","new_string":"b","replace_all":true}]}"#)
        let quietAll = try #require(ActivityRowFormatter.presentation(for: all, quiet: true))
        #expect(quietAll.badges.contains(ActivityRowBadge(text: "all", kind: .neutralText)))
        #expect(!quietAll.badges.contains { $0.kind == .neutral || $0.kind == .error })
        let plainAll = try #require(ActivityRowFormatter.presentation(for: all, quiet: false))
        #expect(plainAll.badges.contains(ActivityRowBadge(text: "all", kind: .neutral)))

        let failed = TranscriptRenderNode.makeToolCall(
            id: "e2", name: "Edit",
            inputJSON: #"{"file_path":"/a.swift","old_string":"a","new_string":"b"}"#,
            result: ToolResult(text: "no match", truncatedTo: nil, isError: true))
        let quietFailed = try #require(ActivityRowFormatter.presentation(for: failed, quiet: true))
        #expect(quietFailed.badges.contains(ActivityRowBadge(text: "error", kind: .errorText)))
        let plainFailed = try #require(ActivityRowFormatter.presentation(for: failed, quiet: false))
        #expect(plainFailed.badges.contains(ActivityRowBadge(text: "error", kind: .error)))
    }

    // MARK: Injected rows

    @Test("a quiet injected row that names its source drops the kind badge")
    func quietHookDropsKindBadge() throws {
        let node = TranscriptRenderNode.makeSystemReminder(
            id: "h1", kind: .hookOutput, text: String(repeating: "x", count: 131),
            source: "PreToolUse:Bash")

        let quiet = try #require(ActivityRowFormatter.presentation(for: node, quiet: true))
        #expect(quiet.badges.isEmpty)
        #expect(titleText(quiet) == "PreToolUse:Bash · 131 chars")
        #expect(quiet.iconSystemName == "info.circle")
        #expect(quiet.style == .quiet)

        let plain = try #require(ActivityRowFormatter.presentation(for: node, quiet: false))
        #expect(plain.badges == [ActivityRowBadge(text: "hook", kind: .neutral)])
        #expect(titleText(plain) == "PreToolUse:Bash · 131 chars")
    }

    @Test("a quiet injected row with no source keeps its kind, as text")
    func quietSourcelessReminderKeepsKind() throws {
        let node = TranscriptRenderNode.makeSystemReminder(id: "s1", kind: .hookOutput, text: "hook fired")

        let quiet = try #require(ActivityRowFormatter.presentation(for: node, quiet: true))
        #expect(quiet.titleSegments.isEmpty)
        #expect(quiet.badges == [ActivityRowBadge(text: "hook", kind: .neutralText)])

        let plain = try #require(ActivityRowFormatter.presentation(for: node, quiet: false))
        #expect(plain.badges == [ActivityRowBadge(text: "hook", kind: .neutral)])
    }

    // MARK: Group title

    @Test("a quiet failed group ends its title with '· 1 failed' and draws the chevron inline")
    func quietGroupTitle() throws {
        let quiet = try #require(ActivityRowFormatter.presentation(
            for: Self.groupNode(errorCount: 1, quiet: true), quiet: true))
        #expect(quiet.style == .quiet)
        #expect(quiet.iconSystemName == nil)
        #expect(quiet.titleSegments == [ActivityRowSegment(text: "Read 1 file, ran 2 commands", style: .secondary)])
        #expect(quiet.badges == [ActivityRowBadge(text: "· 1 failed", kind: .errorText)])
        #expect(quiet.accessoryInline)
        #expect(quiet.accessorySystemName == "chevron.right")
        #expect(quiet.accessibilityLabel == "Expand Read 1 file, ran 2 commands, 1 failed")
        #expect(quiet.isError)

        let plain = try #require(ActivityRowFormatter.presentation(
            for: Self.groupNode(errorCount: 1, quiet: false), quiet: false))
        #expect(plain.style == .chrome)
        #expect(plain.titleSegments == [ActivityRowSegment(text: "Read 1 file, ran 2 shell commands", style: .secondary)])
        #expect(plain.badges == [ActivityRowBadge(text: "1 failed", kind: .error)])
        #expect(!plain.accessoryInline)
        #expect(plain.accessibilityLabel == "Expand Read 1 file, ran 2 shell commands, 1 failed")
    }

    @Test("a quiet group's other states: a question in red text, success with no badge")
    func quietGroupOtherStates() throws {
        let asking = try #require(ActivityRowFormatter.presentation(
            for: Self.groupNode(requiresResponse: true, isExpanded: true, quiet: true), quiet: true))
        #expect(asking.badges == [ActivityRowBadge(text: "· needs response", kind: .errorText)])
        #expect(asking.accessorySystemName == "chevron.down")
        #expect(asking.accessoryInline)

        let succeeded = try #require(ActivityRowFormatter.presentation(
            for: Self.groupNode(quiet: true), quiet: true))
        #expect(succeeded.badges.isEmpty)
        #expect(succeeded.accessoryInline)
        #expect(!succeeded.isError)
    }

    // MARK: Indent and the rows quiet leaves alone

    @Test("only a marked row is indented, and only under the quiet style")
    func memberIndent() throws {
        let row = TranscriptRenderNode.makeToolCall(
            id: "r1", name: "Read", inputJSON: #"{"file_path":"/x/A.swift"}"#)
        let member = row.markedAsGroupMember()

        let quietMember = try #require(ActivityRowFormatter.presentation(for: member, quiet: true))
        #expect(quietMember.indented)
        let quietLone = try #require(ActivityRowFormatter.presentation(for: row, quiet: true))
        #expect(!quietLone.indented)
        #expect(quietLone.style == .quiet)

        let plainMember = try #require(ActivityRowFormatter.presentation(for: member, quiet: false))
        #expect(!plainMember.indented)
        #expect(plainMember.style == .chrome)
    }

    @Test("every chrome row goes quiet, and the plain summary keeps its own style")
    func everyChromeRowGoesQuiet() throws {
        for node in Self.chromeKindNodes {
            let quiet = try #require(ActivityRowFormatter.presentation(for: node, quiet: true))
            let plain = try #require(ActivityRowFormatter.presentation(for: node, quiet: false))
            #expect(plain.style == .chrome, "\(node.id)")
            #expect(quiet.style == .quiet, "\(node.id)")
            #expect(quiet.timestamp == nil, "\(node.id)")
        }

        let summary = TranscriptRenderNode.makeSubagentSummary(id: "p1#subagent", count: 3, agentType: "Explore")
        let quietSummary = try #require(ActivityRowFormatter.presentation(for: summary, quiet: true))
        let plainSummary = try #require(ActivityRowFormatter.presentation(for: summary, quiet: false))
        #expect(quietSummary == plainSummary)
        #expect(quietSummary.style == .plainSummary)
    }

    @Test("the hosted rows stay hosted under either style", arguments: [true, false])
    func hostedRowsStayHosted(quiet: Bool) {
        let bubble = TranscriptRenderNode.makeAssistantText(id: "a1", text: "hello")
        let ask = TranscriptRenderNode.makeToolCall(
            id: "q1", name: "AskUserQuestion", inputJSON: #"{"questions":[]}"#)
        #expect(ActivityRowFormatter.presentation(for: bubble, quiet: quiet) == nil)
        #expect(ActivityRowFormatter.presentation(for: ask, quiet: quiet) == nil)
        #expect(!ActivityRowFormatter.drawsActivityRow(bubble))
        #expect(!ActivityRowFormatter.drawsActivityRow(ask))
    }

    @Test("drawsActivityRow agrees with the formatter for every activity kind")
    func drawsActivityRowAgrees() {
        let nodes = Self.chromeKindNodes + [
            TranscriptRenderNode.makeSubagentSummary(id: "p1#subagent", count: 3, agentType: nil),
            Self.groupNode(quiet: true)
        ]
        for node in nodes {
            let drawn = ActivityRowFormatter.presentation(for: node, quiet: true) != nil
            #expect(ActivityRowFormatter.drawsActivityRow(node) == drawn, "\(node.id)")
        }
    }

    // MARK: Fixtures

    /// One node of every kind the formatter draws as a chrome row without the
    /// setting.
    static var chromeKindNodes: [TranscriptRenderNode] {
        [
            TranscriptRenderNode.makeToolCall(
                id: "b1", name: "Bash", inputJSON: #"{"command":"make"}"#, timestamp: stamp),
            TranscriptRenderNode.makeToolCall(
                id: "r1", name: "Read", inputJSON: #"{"file_path":"/x/A.swift"}"#, timestamp: stamp),
            TranscriptRenderNode.makeSystemReminder(
                id: "h1", kind: .hookOutput, text: "fired", timestamp: stamp, source: "Stop"),
            TranscriptRenderNode.makeSystemReminder(
                id: "c1", kind: .compactSummary, text: "Earlier work, summarized.", timestamp: stamp),
            TranscriptRenderNode.makeSystemReminder(
                id: "n1", kind: .taskNotification,
                text: "<task-notification>\n<status>failed</status>\n</task-notification>"),
            TranscriptRenderNode.makeSkillBody(
                id: "k1", text: "Base directory for this skill: /x/.claude/skills/my-skill\nbody",
                timestamp: stamp),
            TranscriptRenderNode(
                id: "stream:th", kind: .thinking(id: "stream:th", text: "Weighing it"),
                badgeUsage: nil, isProvisional: true),
            groupNode(errorCount: 1, quiet: false)
        ]
    }

    private static func groupNode(
        errorCount: Int = 0,
        requiresResponse: Bool = false,
        isExpanded: Bool = false,
        quiet: Bool
    ) -> TranscriptRenderNode {
        let summary = ActivityGroupSummary(
            id: "g1#activity-group",
            itemCount: 3,
            bucketCounts: [.read: 1, .bash: 2],
            errorCount: errorCount,
            requiresResponse: requiresResponse,
            isExpanded: isExpanded,
            quiet: quiet
        )
        return TranscriptRenderNode(id: summary.id, kind: .activityGroupSummary(summary), badgeUsage: nil)
    }
}
