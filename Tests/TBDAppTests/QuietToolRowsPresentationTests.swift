import Foundation
import Testing
import TBDShared
@testable import TBDApp

/// Tier 1. What the "Quieter tool rows" setting changes in the projection
/// (`TranscriptPresentation.build(quietToolRows:)`): a group title that counts
/// tool calls only, a failed step that leaves its group closed, and the
/// group-member mark on rows shown under an open group
/// (`docs/specs/2026-12-10-quiet-tool-rows-design.md` §4.2, §4.3, §4.6). Every
/// test checks both branches, and the off branch against the projection's
/// existing output.
@Suite("Quiet tool rows: projection")
struct QuietToolRowsPresentationTests {
    // MARK: Group title

    @Test("a quiet title leaves out injected text while the group holds a tool call")
    func quietPhraseCountsToolCallsOnly() {
        let items: [TranscriptItem] = [
            succeededTool("b1", "Bash", #"{"command":"make"}"#),
            .systemReminder(id: "h1", kind: .hookOutput, text: "hook fired", timestamp: nil,
                            source: "PreToolUse:Bash"),
            .systemReminder(id: "k1", kind: .skillBody,
                            text: "Base directory for this skill: /x/.claude/skills/my-skill\nbody",
                            timestamp: nil)
        ]

        #expect(summary(items, quiet: true)?.activityPhrase == "Ran 1 command")
        #expect(summary(items, quiet: false)?.activityPhrase
            == "Included 1 context injection, loaded 1 skill, ran 1 shell command")
    }

    @Test("a group of injected text alone keeps its phrase in both styles", arguments: [true, false])
    func injectedOnlyGroupKeepsItsPhrase(quiet: Bool) {
        let items: [TranscriptItem] = [
            .systemReminder(id: "h1", kind: .hookOutput, text: "one", timestamp: nil),
            .systemReminder(id: "h2", kind: .hookOutput, text: "two", timestamp: nil),
            .systemReminder(id: "h3", kind: .nestedMemory, text: "three", timestamp: nil,
                            source: ".github/CLAUDE.md")
        ]

        #expect(summary(items, quiet: quiet)?.activityPhrase == "Included 3 context injections")
    }

    @Test("a quiet bash clause says command, not shell command")
    func quietBashNoun() {
        let two = [
            succeededTool("b1", "Bash", #"{"command":"swift build"}"#),
            succeededTool("b2", "Bash", #"{"command":"swift test"}"#)
        ]
        #expect(summary(two, quiet: true)?.activityPhrase == "Ran 2 commands")
        #expect(summary(two, quiet: false)?.activityPhrase == "Ran 2 shell commands")

        let mixed = [
            succeededTool("r1", "Read", #"{"file_path":"A.swift"}"#),
            tool("b1", "Bash", #"{"command":"swift test"}"#)
        ]
        #expect(summary(mixed, quiet: true)?.activityPhrase == "Reading 1 file, running 1 command…")
        #expect(summary(mixed, quiet: false)?.activityPhrase == "Reading 1 file, running 1 shell command…")
    }

    @Test("the summary records which style built it")
    func summaryCarriesTheStyle() {
        let items = [
            succeededTool("r1", "Read", #"{"file_path":"A.swift"}"#),
            succeededTool("b1", "Bash", #"{"command":"make"}"#)
        ]
        #expect(summary(items, quiet: true)?.quiet == true)
        #expect(summary(items, quiet: false)?.quiet == false)

        // The style is part of the summary's value, so the table sees the same
        // group under the other style as a changed row.
        let quietNode = build(items, quiet: true).nodes[0]
        let plainNode = build(items, quiet: false).nodes[0]
        #expect(quietNode.id == plainNode.id)
        #expect(quietNode != plainNode)
    }

    // MARK: Failures

    @Test("a failed step leaves its group closed only under the quiet style")
    func failureOpensTheGroupOnlyWhenNotQuiet() {
        let items = [failedBash("bad"), succeededTool("ok", "Read", #"{"file_path":"A.swift"}"#)]

        let quiet = build(items, quiet: true)
        #expect(quiet.nodes.map(\.id) == ["bad#activity-group"])
        let quietSummary = summary(of: quiet)
        #expect(quietSummary?.isExpanded == false)
        #expect(quietSummary?.statusLabel == "1 failed")

        let plain = build(items, quiet: false)
        #expect(plain.nodes.map(\.id) == ["bad#activity-group", "bad", "ok"])
        #expect(summary(of: plain)?.isExpanded == true)
    }

    @Test("a group that needs a response opens in both styles", arguments: [true, false])
    func needsResponseOpensInBothStyles(quiet: Bool) {
        let items = [
            tool("ask", "AskUserQuestion", #"{"questions":[]}"#),
            succeededTool("ok", "Read", #"{"file_path":"A.swift"}"#)
        ]
        let presentation = build(items, quiet: quiet)
        #expect(summary(of: presentation)?.isExpanded == true)
        #expect(summary(of: presentation)?.statusLabel == "Needs response")
        #expect(presentation.nodes.map(\.id) == ["ask#activity-group", "ask", "ok"])
    }

    @Test("the user's own open or close wins over the quiet defaults")
    func overridesWinUnderQuiet() {
        let failed = [failedBash("bad"), succeededTool("ok", "Read", #"{"file_path":"A.swift"}"#)]
        let opened = build(failed, quiet: true, overrides: ["bad#activity-group": true])
        #expect(summary(of: opened)?.isExpanded == true)
        #expect(opened.nodes.map(\.id) == ["bad#activity-group", "bad", "ok"])

        let asking = [
            tool("ask", "AskUserQuestion", #"{"questions":[]}"#),
            succeededTool("ok", "Read", #"{"file_path":"A.swift"}"#)
        ]
        let closed = build(asking, quiet: true, overrides: ["ask#activity-group": false])
        #expect(summary(of: closed)?.isExpanded == false)
        #expect(closed.nodes.map(\.id) == ["ask#activity-group"])
    }

    // MARK: Group-member mark

    @Test("rows under an open group carry the member mark only under the quiet style")
    func memberMarkOnlyWhenQuiet() {
        let items: [TranscriptItem] = [
            .assistantText(id: "a1", text: "Looking.", timestamp: nil),
            succeededTool("r1", "Read", #"{"file_path":"A.swift"}"#),
            succeededTool("b1", "Bash", #"{"command":"make"}"#),
            .assistantText(id: "a2", text: "Then one more.", timestamp: nil),
            succeededTool("lone", "Bash", #"{"command":"make test"}"#)
        ]
        let overrides = ["r1#activity-group": true]

        let quiet = build(items, quiet: true, overrides: overrides)
        #expect(quiet.nodes.map(\.id) == ["a1", "r1#activity-group", "r1", "b1", "a2", "lone"])
        let marked = quiet.nodes.filter(\.isGroupMember).map(\.id)
        #expect(marked == ["r1", "b1"])

        let plain = build(items, quiet: false, overrides: overrides)
        #expect(plain.nodes.map(\.id) == quiet.nodes.map(\.id))
        #expect(plain.nodes.allSatisfy { !$0.isGroupMember })

        // A lone row is the same node under either style: nothing marks it, so
        // only the table's re-measure on a change of setting restyles it.
        let quietLone = quiet.nodes.first { $0.id == "lone" }
        let plainLone = plain.nodes.first { $0.id == "lone" }
        #expect(quietLone?.contentVersion == plainLone?.contentVersion)
    }

    @Test("the mark changes a member's content version, so the table redraws it")
    func memberMarkChangesContentVersion() {
        let items = [
            succeededTool("r1", "Read", #"{"file_path":"A.swift"}"#),
            succeededTool("b1", "Bash", #"{"command":"make"}"#)
        ]
        let overrides = ["r1#activity-group": true]
        let quietMember = build(items, quiet: true, overrides: overrides).nodes[1]
        let plainMember = build(items, quiet: false, overrides: overrides).nodes[1]
        #expect(quietMember.id == "r1")
        #expect(plainMember.id == "r1")
        #expect(quietMember.contentVersion != plainMember.contentVersion)
        #expect(plainMember.markedAsGroupMember().contentVersion == quietMember.contentVersion)
    }

    @Test("a row lifted out of its group as a prompt card is not marked")
    func liftedCardIsNotMarked() {
        let items = [
            succeededTool("r1", "Read", #"{"file_path":"A.swift"}"#),
            succeededTool("r2", "Read", #"{"file_path":"B.swift"}"#),
            tool("r3", "Bash", #"{"command":"touch x"}"#)
        ]
        let presentation = TranscriptPresentation.build(
            items: items,
            expansionOverrides: ["r1#activity-group": true],
            pendingPrompts: card(on: "r3"),
            quietToolRows: true,
            memo: TranscriptPresentationMemo())

        #expect(presentation.nodes.map(\.id) == ["r1#activity-group", "r1", "r2", "r3"])
        let marked = presentation.nodes.filter(\.isGroupMember).map(\.id)
        #expect(marked == ["r1", "r2"])
    }

    // MARK: Memo

    @Test("the memo treats a change of style as a new input")
    func memoKeysOnTheStyle() {
        let memo = TranscriptPresentationMemo()
        let items = [
            succeededTool("b1", "Bash", #"{"command":"swift build"}"#),
            succeededTool("b2", "Bash", #"{"command":"swift test"}"#)
        ]
        let plain = TranscriptPresentation.build(items: items, quietToolRows: false, memo: memo)
        let quiet = TranscriptPresentation.build(items: items, quietToolRows: true, memo: memo)
        #expect(summary(of: plain)?.activityPhrase == "Ran 2 shell commands")
        #expect(summary(of: quiet)?.activityPhrase == "Ran 2 commands")
        #expect(memo.statistics.misses == 2)

        let again = TranscriptPresentation.build(items: items, quietToolRows: true, memo: memo)
        #expect(summary(of: again)?.activityPhrase == "Ran 2 commands")
        #expect(memo.statistics.misses == 2)
        #expect(memo.statistics.hits == 1)
    }

    // MARK: Helpers

    private func build(
        _ items: [TranscriptItem], quiet: Bool, overrides: [String: Bool] = [:]
    ) -> TranscriptPresentation {
        TranscriptPresentation.build(
            items: items, expansionOverrides: overrides, quietToolRows: quiet,
            memo: TranscriptPresentationMemo())
    }

    private func summary(_ items: [TranscriptItem], quiet: Bool) -> ActivityGroupSummary? {
        summary(of: build(items, quiet: quiet))
    }

    /// The first group summary in `presentation`, or nil (recorded) when it
    /// has none.
    private func summary(of presentation: TranscriptPresentation) -> ActivityGroupSummary? {
        for node in presentation.nodes {
            if case .activityGroupSummary(let summary) = node.kind { return summary }
        }
        Issue.record("expected an activity group summary in \(presentation.nodes.map(\.id))")
        return nil
    }

    /// A tool call with no result yet — counts as pending.
    private func tool(_ id: String, _ name: String, _ input: String) -> TranscriptItem {
        .toolCall(
            id: id, name: name, inputJSON: input, inputTruncatedTo: nil,
            result: nil, subagent: nil, timestamp: nil)
    }

    private func succeededTool(_ id: String, _ name: String, _ input: String) -> TranscriptItem {
        .toolCall(
            id: id, name: name, inputJSON: input, inputTruncatedTo: nil,
            result: ToolResult(text: "ok", truncatedTo: nil, isError: false),
            subagent: nil, timestamp: nil)
    }

    private func failedBash(_ id: String) -> TranscriptItem {
        .toolCall(
            id: id, name: "Bash", inputJSON: #"{"command":"exit 1"}"#, inputTruncatedTo: nil,
            result: ToolResult(text: "failed", truncatedTo: nil, isError: true),
            subagent: nil, timestamp: nil)
    }

    private func card(on toolUseID: String) -> [String: PendingPromptPresentation] {
        let payload = PendingPromptPayload(
            id: "p-\(toolUseID)", kind: .permission, toolUseID: toolUseID, toolName: "Bash",
            toolInputJSON: "{}", suggestionsJSON: nil, createdAt: Date(timeIntervalSince1970: 0))
        return [toolUseID: .local(payload, terminalID: UUID(), flagOn: true)]
    }
}
