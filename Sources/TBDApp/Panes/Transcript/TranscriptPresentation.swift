import Foundation
import TBDShared

/// One vocabulary entry in a collapsed group's activity phrase. Each bucket
/// with a nonzero count contributes exactly one clause, and `allCases`
/// declaration order IS the clause order — fixed by this list, never
/// chronological.
///
/// The first eight mirror Claude Code's own renderer verbatim (including
/// `bash` genuinely coming last). The remaining four exist because TBD groups
/// rows Claude Code's summary never sees — web tools, `AskUserQuestion`,
/// injected context and skill bodies all reach a group here, and folding them
/// into `other` would report an injected CLAUDE.md as "called 1 tool".
enum ActivityBucket: String, CaseIterable, Hashable {
    case edit
    case search
    case read
    case list
    case web
    case mcp
    case agent
    case question
    case context
    case skill
    case other
    case bash

    /// Present participle while the group is still running, simple past once
    /// every item has landed.
    var verbs: (running: String, done: String) {
        switch self {
        case .edit: return ("editing", "edited")
        case .search: return ("searching for", "searched for")
        case .read: return ("reading", "read")
        case .list: return ("listing", "listed")
        case .web: return ("fetching", "fetched")
        case .mcp: return ("calling", "called")
        case .agent: return ("running", "ran")
        case .question: return ("asking", "asked")
        case .context: return ("including", "included")
        case .skill: return ("loading", "loaded")
        case .other: return ("calling", "called")
        case .bash: return ("running", "ran")
        }
    }

    /// Per-clause singular/plural pair. `mcp` names servers instead of a noun,
    /// so it never consults this.
    ///
    /// `quiet` is the quiet-tool-rows vocabulary, which says "command" where
    /// the default says "shell command", as Claude Desktop does ("Ran 3
    /// commands"); every other noun is the same in both.
    func noun(count: Int, quiet: Bool = false) -> String {
        switch self {
        case .edit, .read: return count == 1 ? "file" : "files"
        case .search: return count == 1 ? "pattern" : "patterns"
        case .list: return count == 1 ? "directory" : "directories"
        case .web: return count == 1 ? "URL" : "URLs"
        case .agent: return count == 1 ? "agent" : "agents"
        case .question: return count == 1 ? "question" : "questions"
        case .context: return count == 1 ? "context injection" : "context injections"
        case .skill: return count == 1 ? "skill" : "skills"
        case .bash where quiet: return count == 1 ? "command" : "commands"
        case .bash: return count == 1 ? "shell command" : "shell commands"
        case .mcp, .other: return count == 1 ? "tool" : "tools"
        }
    }

    /// `<verb> <count> <noun>`, always lowercase — the caller capitalizes only
    /// the first clause of the joined phrase. Counts stay numerals.
    ///
    /// `mcp` is the one irregular form: it names the servers rather than
    /// counting tools ("called github", "called github, sentry 3 times"),
    /// falling back to the regular shape if no server name could be read.
    func clause(count: Int, running: Bool, mcpServers: [String] = [], quiet: Bool = false) -> String {
        let verb = running ? verbs.running : verbs.done
        if self == .mcp, !mcpServers.isEmpty {
            let names = mcpServers.joined(separator: ", ")
            return count > 1 ? "\(verb) \(names) \(count) times" : "\(verb) \(names)"
        }
        return "\(verb) \(count) \(noun(count: count, quiet: quiet))"
    }

    /// Buckets of text injected into the conversation rather than work Claude
    /// did: hook output, injected files, reminders, background-task
    /// notifications, and skill bodies. The quiet-tool-rows title leaves them
    /// out of its phrase while a group holds any tool call.
    var isInjectedText: Bool {
        self == .context || self == .skill
    }
}

/// A collapsed run of non-narrative transcript rows. Its identity is one member's
/// ID, chosen by `TranscriptPresentation.build` so that both an append-only poll
/// and a prepend of earlier history leave it unchanged, along with the user's
/// disclosure state that is keyed by it.
struct ActivityGroupSummary: Hashable {
    let id: String
    /// Total grouped rows. Drives the ≥2 unwrap rule and nothing user-visible —
    /// the row title reports per-bucket counts, not a raw action total.
    let itemCount: Int
    /// Per-bucket tallies behind `activityPhrase`. `read` counts DISTINCT file
    /// paths, so three reads of one file say "Read 1 file".
    let bucketCounts: [ActivityBucket: Int]
    /// Distinct MCP server names, in first-appearance order.
    let mcpServers: [String]
    let errorCount: Int
    let pendingCount: Int
    let requiresResponse: Bool
    let isExpanded: Bool
    /// Grouped rows that are tool calls: the work a collapsed group adds to
    /// its prompt rail turn (`PromptOutline.work(of:)`). `itemCount` cannot
    /// serve, since it also counts reminders and skill bodies.
    let toolCallCount: Int
    /// Whether the group was built under the quiet-tool-rows setting, which
    /// changes `activityPhrase` and how the native cell draws the title.
    /// Stored, so it is part of the summary's value and of its node's
    /// `contentVersion`: the same group under the other setting is a changed
    /// row.
    let quiet: Bool

    init(
        id: String,
        itemCount: Int,
        bucketCounts: [ActivityBucket: Int],
        mcpServers: [String] = [],
        errorCount: Int = 0,
        pendingCount: Int = 0,
        requiresResponse: Bool = false,
        isExpanded: Bool = false,
        toolCallCount: Int = 0,
        quiet: Bool = false
    ) {
        self.id = id
        self.itemCount = itemCount
        self.bucketCounts = bucketCounts
        self.mcpServers = mcpServers
        self.errorCount = errorCount
        self.pendingCount = pendingCount
        self.requiresResponse = requiresResponse
        self.isExpanded = isExpanded
        self.toolCallCount = toolCallCount
        self.quiet = quiet
    }

    /// The row's whole title, in Claude Code's phrasing: "Ran 2 shell
    /// commands", "Read 3 files", "Ran 2 shell commands, read 1 file".
    ///
    /// One clause per nonzero bucket, joined with ", " — a flat comma list with
    /// no "and", no "N more", no generic fallback. Only the FIRST clause is
    /// capitalized; later clauses stay lowercase. While anything in the group is
    /// still pending, every verb goes to its present participle and the phrase
    /// gains a trailing "…", which is why the row carries no separate "active"
    /// badge: the tense already says it.
    ///
    /// Both renderers read this one property. The previous per-renderer segment
    /// assembly is what let the native and SwiftUI rows drift apart.
    ///
    /// Under the quiet setting the phrase counts tool calls only: the injected
    /// buckets (`ActivityBucket.isInjectedText`) leave it whenever another
    /// bucket is nonzero, and stay when they are all the group holds, so a
    /// group of injected text alone still says what it is ("Included 3 context
    /// injections"). The `bash` clause says "command" instead of "shell
    /// command".
    var activityPhrase: String {
        let running = pendingCount > 0
        let nonzero = ActivityBucket.allCases.filter { (bucketCounts[$0] ?? 0) > 0 }
        let countsToolCalls = nonzero.contains { !$0.isInjectedText }
        let phrased = quiet && countsToolCalls ? nonzero.filter { !$0.isInjectedText } : nonzero
        let clauses = phrased.compactMap { bucket -> String? in
            guard let count = bucketCounts[bucket], count > 0 else { return nil }
            return bucket.clause(count: count, running: running, mcpServers: mcpServers, quiet: quiet)
        }
        // Unreachable: every render-node kind maps to a bucket, so a group with
        // items always has at least one clause. Total function, not a fallback
        // vocabulary — there is deliberately no generic "N actions" phrasing.
        guard let first = clauses.first else { return "" }
        let phrase = ([first.prefix(1).uppercased() + first.dropFirst()] + clauses.dropFirst())
            .joined(separator: ", ")
        return running ? phrase + "…" : phrase
    }

    /// Trailing status text, or nil when nothing in the group needs attention.
    /// A fully-successful group says nothing: the row's own content already
    /// reads as done, so a "complete" label was redundant chrome on the common
    /// case. Pending work says nothing either — `activityPhrase` already renders
    /// it as "Running 2 shell commands…". Non-nil exactly when
    /// `requiresResponse || errorCount > 0`.
    var statusLabel: String? {
        if requiresResponse { return "Needs response" }
        if errorCount == 1 { return "1 failed" }
        if errorCount > 1 { return "\(errorCount) failed" }
        return nil
    }
}

enum SessionIndexCategory: String, CaseIterable, Hashable {
    case changed
    case sources
    case web
    case delegates

    var title: String {
        switch self {
        case .changed: return "Changed"
        case .sources: return "Sources"
        case .web: return "Web"
        case .delegates: return "Delegates"
        }
    }

    var iconSystemName: String {
        switch self {
        case .changed: return "square.and.pencil"
        case .sources: return "doc.text.magnifyingglass"
        case .web: return "globe"
        case .delegates: return "person.2"
        }
    }
}

struct SessionIndexEntry: Identifiable, Equatable {
    let category: SessionIndexCategory
    let target: String
    var transcriptItemID: String
    var count: Int

    var id: String { "\(category.rawValue):\(target)" }

    var title: String {
        switch category {
        case .changed, .sources:
            let name = URL(fileURLWithPath: target).lastPathComponent
            return name.isEmpty ? target : name
        case .web, .delegates:
            return target
        }
    }

    var detail: String? {
        guard title != target else { return nil }
        return target
    }
}

struct SessionIndexSection: Identifiable, Equatable {
    let category: SessionIndexCategory
    let entries: [SessionIndexEntry]
    var id: SessionIndexCategory { category }
}

enum SessionIndexDisplayMode: Equatable {
    case inlineRail
    case inspector

    static let inlineThreshold: CGFloat = 980

    static func resolve(width: CGFloat) -> Self {
        width >= inlineThreshold ? .inlineRail : .inspector
    }
}

/// Pure session-local projection for the transcript workbench. It never changes
/// transcript data: grouping only controls which existing rows appear beside a
/// summary, and index extraction only reads structured tool input JSON.
struct TranscriptPresentation {
    let nodes: [TranscriptRenderNode]
    let indexSections: [SessionIndexSection]

    var indexEntryCount: Int {
        indexSections.reduce(0) { $0 + $1.entries.count }
    }

    /// Memoized entry point. `build` is called from inside two SwiftUI view
    /// bodies (`TableTranscriptPaneView.tableTranscript` and `HistoryPaneView`),
    /// each holding the result in a plain `let`, and both views observe
    /// `AppState` — so an unrelated publish re-ran the whole projection,
    /// including one `JSONSerialization` parse per tool call. Measured at
    /// 2.4 ms / 200 items, 11.3 ms / 800, 70.8 ms / 3000, on the main thread.
    ///
    /// The memo is keyed on FULL value equality of both inputs, never a cheap
    /// proxy: a tool call gets its result filled in later without the array
    /// count or the last item's ID changing, so a count-or-last-ID key would
    /// serve a stale transcript. Equality is cheap in the common case because
    /// the same underlying array storage is re-read from
    /// `appState.sessionTranscripts[sid]`, and `Array.==` short-circuits on
    /// identical buffers.
    ///
    /// `pendingPrompts` is the item-id → card map from `PendingPromptMerge`,
    /// whose merged list is what `items` must be. It joins the memo key.
    ///
    /// `windowStartIDs` matters only to a pane that prepends earlier history
    /// (the remote transcript); every other caller passes nothing. See
    /// `groupKeyID(of:windowStartIDs:)` for what it changes.
    ///
    /// `quietToolRows` is the app's "Quieter tool rows" setting
    /// (`AppState.quietToolRowsKey`). On, a group's title counts tool calls
    /// only (`ActivityGroupSummary.activityPhrase`), a failed step no longer
    /// opens its group by default, and every row shown under an open group
    /// carries `TranscriptRenderNode.isGroupMember`. Off, the projection is
    /// exactly the one the pane draws without the setting. It joins the memo
    /// key. Defaulted off for the tests that build without it; the panes pass
    /// the setting.
    nonisolated static func build(
        items: [TranscriptItem],
        expansionOverrides: [String: Bool] = [:],
        pendingPrompts: [String: PendingPromptPresentation] = [:],
        windowStartIDs: Set<String> = [],
        quietToolRows: Bool = false,
        memo: TranscriptPresentationMemo = .shared
    ) -> TranscriptPresentation {
        memo.presentation(
            items: items,
            expansionOverrides: expansionOverrides,
            pendingPrompts: pendingPrompts,
            windowStartIDs: windowStartIDs,
            quietToolRows: quietToolRows,
            compute: compute)
    }

    /// The ID a pane records as a window start: its first item that renders,
    /// skipping hidden ones (`thinking`), which never become a group member.
    nonisolated static func windowStartID(of items: [TranscriptItem]) -> String? {
        items.first { !isHiddenInTranscript($0) }?.id
    }

    /// The member whose ID names an activity group.
    ///
    /// By default it is the FIRST member: an append-only poll only ever adds
    /// members after it, so the live group keeps its identity — and with it
    /// the user's disclosure state and the table row — as tool calls stream in.
    ///
    /// A pane that loads earlier history adds rows BEFORE the first one, and a
    /// page ending in activity extends the group the window starts inside at
    /// its front, which would rename it on every prepend. No rule over one
    /// snapshot can be stable under both directions: a run growing at its back
    /// wants a key from its front, and a run growing at its front wants one from
    /// its back, and one run can do both. So that pane passes the IDs that have
    /// started its loaded window (`windowStartID(of:)`, recorded at each read),
    /// and a group holding one is keyed by the LAST such member. Each prepend
    /// records a start earlier in the transcript than the one before, so the
    /// last start in a group is the oldest observation: the same member before
    /// and after any number of prepends. Appends never add a start, so the key
    /// is unchanged by them too. A group holding no start is one a prepend
    /// cannot reach, and keeps first-member keying.
    private nonisolated static func groupKeyID(
        of members: [TranscriptRenderNode],
        windowStartIDs: Set<String>
    ) -> String? {
        guard !windowStartIDs.isEmpty,
              let start = members.last(where: { windowStartIDs.contains($0.id) }) else {
            return members.first?.id
        }
        return start.id
    }

    private nonisolated static func compute(
        items: [TranscriptItem],
        expansionOverrides: [String: Bool],
        pendingPrompts: [String: PendingPromptPresentation],
        windowStartIDs: Set<String>,
        quietToolRows: Bool
    ) -> TranscriptPresentation {
        let baseNodes = transcriptRenderNodes(from: items, pendingPrompts: pendingPrompts)
        var projected: [TranscriptRenderNode] = []
        projected.reserveCapacity(baseNodes.count)
        var pendingActivity: [TranscriptRenderNode] = []

        /// `liftedRequireResponse` is whether a row lifted out of this run as
        /// a card would have made the group require a response. It counts as
        /// if the row were still a member, so a group that expands for an
        /// `AskUserQuestion` stays expanded while that question shows as a
        /// card, and folds back without changing its disclosure.
        func emitGroup(_ members: [TranscriptRenderNode], groupID: String,
                       liftedRequireResponse: Bool = false) {
            guard let first = members.first else { return }
            // A run of exactly one activity is not worth wrapping: a "Read 1
            // file" summary repeats what the row underneath already says and
            // offers a disclosure control with nothing behind it. Emit the row
            // itself, as if it had never been grouped. Both renderers inherit
            // this — neither can see a one-item summary node. (Claude Code
            // collapses only runs of two or more for the same reason.)
            if members.count == 1 {
                projected.append(first)
                return
            }
            let requiresResponse = liftedRequireResponse || members.contains(where: isResponseRequired)
            let errorCount = members.reduce(into: 0) { total, node in
                if isError(node) { total += 1 }
            }
            let pendingCount = members.reduce(into: 0) { total, node in
                if isPending(node) { total += 1 }
            }
            // A question needs the user's answer, so its group opens. A failed
            // step needs nothing from them; under the quiet setting it leaves
            // the group closed and says so in red in the title instead. The
            // user's own open or close wins over either default.
            let defaultsExpanded = requiresResponse || (!quietToolRows && errorCount > 0)
            let isExpanded = expansionOverrides[groupID] ?? defaultsExpanded
            let tally = activityTally(of: members)
            let toolCallCount = members.reduce(into: 0) { total, node in
                if case .toolCall = node.kind { total += 1 }
            }
            let summary = ActivityGroupSummary(
                id: groupID,
                itemCount: members.count,
                bucketCounts: tally.counts,
                mcpServers: tally.mcpServers,
                errorCount: errorCount,
                pendingCount: pendingCount,
                requiresResponse: requiresResponse,
                isExpanded: isExpanded,
                toolCallCount: toolCallCount,
                quiet: quietToolRows
            )
            projected.append(TranscriptRenderNode(
                id: groupID,
                kind: .activityGroupSummary(summary),
                badgeUsage: nil
            ))
            guard isExpanded else { return }
            if quietToolRows {
                // The quiet cell indents a row that sits under an open
                // group's title; the mark is how it knows.
                projected.append(contentsOf: members.map { $0.markedAsGroupMember() })
            } else {
                projected.append(contentsOf: members)
            }
        }

        // A run of activity, flushed when a narrative bubble (or the end)
        // closes it.
        //
        // A row carrying a prompt card is LIFTED out: a card is always a
        // standalone row, emitted after whatever remains of its run. Only the
        // carded row moves — a second tool call beside it stays grouped. The
        // group id is still keyed on the WHOLE run's first member, lifted rows
        // included, so lifting never renames the group and the row folds back
        // into the same group, disclosure state intact, once its prompt
        // resolves. A pane that prepends earlier history keys it on the run's
        // last window start instead (`groupKeyID`), over the same whole run.
        func flushActivity() {
            guard let first = pendingActivity.first else { return }
            defer { pendingActivity.removeAll(keepingCapacity: true) }
            let keyID = groupKeyID(of: pendingActivity, windowStartIDs: windowStartIDs) ?? first.id
            let groupID = "\(keyID)#activity-group"
            guard pendingActivity.contains(where: { $0.pendingPrompt != nil }) else {
                emitGroup(pendingActivity, groupID: groupID)
                return
            }
            let lifted = pendingActivity.filter { $0.pendingPrompt != nil }
            emitGroup(pendingActivity.filter { $0.pendingPrompt == nil }, groupID: groupID,
                      liftedRequireResponse: lifted.contains(where: isResponseRequired))
            projected.append(contentsOf: lifted)
        }

        for node in baseNodes {
            switch node.kind {
            case .chatBubble, .thinking, .systemReminder(_, .compactSummary, _, _, _, _):
                // A provisional thinking summary stands alone like a bubble:
                // folded into a group it would be hidden while it streams. So
                // does a compaction marker: the row exists to show that the
                // conversation was compacted, and a collapsed group would hide
                // it as one more "context injection".
                flushActivity()
                projected.append(node)
            default:
                pendingActivity.append(node)
            }
        }
        flushActivity()

        return TranscriptPresentation(
            nodes: projected,
            indexSections: makeIndexSections(from: items)
        )
    }

    private nonisolated static func isResponseRequired(_ node: TranscriptRenderNode) -> Bool {
        if case .toolCall(_, let name, _, _, _, _) = node.kind {
            return name == "AskUserQuestion"
        }
        return false
    }

    private nonisolated static func isError(_ node: TranscriptRenderNode) -> Bool {
        if case .toolCall(_, _, _, _, let result, _) = node.kind {
            return result?.isError == true
        }
        return false
    }

    private nonisolated static func isPending(_ node: TranscriptRenderNode) -> Bool {
        if case .toolCall(_, let name, _, _, let result, _) = node.kind {
            return name != "AskUserQuestion" && result == nil
        }
        return false
    }

    /// Tallies a group's rows into the buckets `activityPhrase` reads.
    ///
    /// Counts here are monotonic across polls by construction: a group's member
    /// list is append-only (a narrative bubble ends the run rather than
    /// reordering it) and each row's bucket is a pure function of its tool name,
    /// which never changes once written. So a streaming render can only ever see
    /// a count hold or rise — no separate high-water-mark state is needed, and
    /// `TranscriptPresentation.build` stays a pure function of its inputs.
    nonisolated static func activityTally(
        of nodes: [TranscriptRenderNode]
    ) -> (counts: [ActivityBucket: Int], mcpServers: [String]) {
        var counts: [ActivityBucket: Int] = [:]
        var mcpServers: [String] = []
        // Reads are counted by DISTINCT target, so re-reading one file three
        // times (a very common shape) says "Read 1 file" rather than "3 files".
        var readTargets: Set<String> = []

        for node in nodes {
            let bucket = activityBucket(for: node)
            switch bucket {
            case .read:
                // A read whose path could not be parsed falls back to its own
                // row identity, so it still counts once and never merges with
                // an unrelated read.
                let target = readFilePath(of: node) ?? node.id
                guard readTargets.insert(target).inserted else { continue }
            case .mcp:
                if case .toolCall(_, let name, _, _, _, _) = node.kind,
                   let server = mcpServerName(name),
                   !mcpServers.contains(server) {
                    mcpServers.append(server)
                }
            default:
                break
            }
            counts[bucket, default: 0] += 1
        }
        return (counts, mcpServers)
    }

    /// Total classification: every render-node kind lands in exactly one bucket,
    /// which is what makes `activityPhrase` non-empty for any real group.
    nonisolated static func activityBucket(for node: TranscriptRenderNode) -> ActivityBucket {
        switch node.kind {
        case .toolCall(_, let name, _, _, _, _):
            return activityBucket(forToolNamed: name)
        case .systemReminder:
            // Includes `.compactSummary` for totality, though a compaction
            // marker flushes the run and never reaches a group.
            return .context
        case .skillBody:
            return .skill
        case .chatBubble, .activityGroupSummary, .subagentSummary, .thinking:
            // Unreachable in a group: bubbles and provisional thinking flush
            // the run, and the other two are never produced by
            // `transcriptRenderNodes(from:)`.
            return .other
        }
    }

    nonisolated static func activityBucket(forToolNamed name: String) -> ActivityBucket {
        switch name {
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return .edit
        case "Grep", "Glob": return .search
        case "Read", "NotebookRead": return .read
        case "LS": return .list
        case "WebFetch", "WebSearch": return .web
        case "Task", "Agent": return .agent
        case "AskUserQuestion": return .question
        case "Bash": return .bash
        default:
            return name.hasPrefix("mcp__") ? .mcp : .other
        }
    }

    /// `mcp__github__list_prs` → `github`. Nil for anything that is not an MCP
    /// tool name or carries no server segment.
    nonisolated static func mcpServerName(_ toolName: String) -> String? {
        guard toolName.hasPrefix("mcp__") else { return nil }
        let server = toolName.dropFirst("mcp__".count)
            .components(separatedBy: "__")
            .first ?? ""
        return server.isEmpty ? nil : server
    }

    private nonisolated static func readFilePath(of node: TranscriptRenderNode) -> String? {
        guard case .toolCall(_, _, let inputJSON, _, _, _) = node.kind,
              let data = inputJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return stringValue("file_path", in: object)
            ?? stringValue("notebook_path", in: object)
    }

    private struct EntryKey: Hashable {
        let category: SessionIndexCategory
        let target: String
    }

    private nonisolated static func makeIndexSections(
        from items: [TranscriptItem]
    ) -> [SessionIndexSection] {
        var orderedKeys: [EntryKey] = []
        var entries: [EntryKey: SessionIndexEntry] = [:]

        for item in items {
            guard case .toolCall(let id, let name, let inputJSON, _, _, _, _, _) = item,
                  let candidate = indexCandidate(toolName: name, inputJSON: inputJSON) else {
                continue
            }
            let target = candidate.target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { continue }
            let key = EntryKey(category: candidate.category, target: target)
            if var existing = entries[key] {
                existing.count += 1
                existing.transcriptItemID = id
                entries[key] = existing
            } else {
                orderedKeys.append(key)
                entries[key] = SessionIndexEntry(
                    category: candidate.category,
                    target: target,
                    transcriptItemID: id,
                    count: 1
                )
            }
        }

        // One pass to bucket, then emit. The previous shape rescanned the whole
        // of `orderedKeys` once per category — O(categories × keys) — which on a
        // long session was a measurable share of a main-thread rebuild. Ordering
        // is unchanged and must stay so: sections come out in
        // `SessionIndexCategory.allCases` order, entries within a section in
        // first-seen `orderedKeys` order, and an empty category is omitted.
        var bucketed: [SessionIndexCategory: [SessionIndexEntry]] = [:]
        for key in orderedKeys {
            guard let entry = entries[key] else { continue }
            bucketed[key.category, default: []].append(entry)
        }

        return SessionIndexCategory.allCases.compactMap { category in
            guard let categoryEntries = bucketed[category], !categoryEntries.isEmpty else {
                return nil
            }
            return SessionIndexSection(category: category, entries: categoryEntries)
        }
    }

    private nonisolated static func indexCandidate(
        toolName: String,
        inputJSON: String
    ) -> (category: SessionIndexCategory, target: String)? {
        guard let data = inputJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        switch toolName {
        case "Write", "Edit", "MultiEdit":
            return stringValue("file_path", in: object).map { (.changed, $0) }
        case "Read":
            return stringValue("file_path", in: object).map { (.sources, $0) }
        case "Task", "Agent":
            return stringValue("description", in: object).map { (.delegates, $0) }
        case "WebFetch":
            return stringValue("url", in: object).map { (.web, $0) }
        case "WebSearch":
            return stringValue("query", in: object).map { (.web, $0) }
        default:
            guard isRecognizedMCPWebTool(toolName) else { return nil }
            if let url = stringValue("url", in: object) { return (.web, url) }
            return stringValue("query", in: object).map { (.web, $0) }
        }
    }

    private nonisolated static func stringValue(
        _ key: String,
        in object: [String: Any]
    ) -> String? {
        object[key] as? String
    }

    private nonisolated static func isRecognizedMCPWebTool(_ name: String) -> Bool {
        guard name.hasPrefix("mcp__"), let leaf = name.split(separator: "__").last else {
            return false
        }
        return [
            "browser_navigate", "browser_open", "browser_search", "web_fetch", "web_search"
        ].contains(String(leaf))
    }
}

/// Size-1 memo behind `TranscriptPresentation.build`.
///
/// Only the most recent `(items, expansionOverrides, pendingPrompts, windowStartIDs,
/// quietToolRows)` input is retained: the access pattern is a single view re-reading one session's
/// transcript many times in a row, so a deeper cache would buy nothing and pin
/// transcript arrays alive.
///
/// Both view call sites hold their OWN instance in `@State` rather than using
/// `.shared`, so the live pane and Session History cannot evict each other out
/// of a size-1 cache when both are mounted. `.shared` is the default only for
/// callers that pass no memo — chiefly tests.
///
/// `build` is `nonisolated static`, so the cache must be callable from any
/// isolation. A lock is used rather than a `@MainActor` holder because a
/// main-actor-isolated store would be unreachable from a `nonisolated`
/// function without either an `await` (which `build` cannot introduce — its
/// call sites are synchronous `let`s inside view bodies) or
/// `MainActor.assumeIsolated`, which would trap in the many off-main unit
/// tests that call `build` directly.
final class TranscriptPresentationMemo: @unchecked Sendable {
    static let shared = TranscriptPresentationMemo()

    private struct Entry {
        let items: [TranscriptItem]
        let expansionOverrides: [String: Bool]
        let pendingPrompts: [String: PendingPromptPresentation]
        let windowStartIDs: Set<String>
        let quietToolRows: Bool
        let presentation: TranscriptPresentation
    }

    private let lock = NSLock()
    private var entry: Entry?
    private var hitCount = 0
    private var missCount = 0

    func presentation(
        items: [TranscriptItem],
        expansionOverrides: [String: Bool],
        pendingPrompts: [String: PendingPromptPresentation] = [:],
        windowStartIDs: Set<String> = [],
        quietToolRows: Bool = false,
        compute: ([TranscriptItem], [String: Bool], [String: PendingPromptPresentation], Set<String>, Bool)
            -> TranscriptPresentation
    ) -> TranscriptPresentation {
        lock.lock()
        let cached = entry
        lock.unlock()

        // Full value equality on EVERY input. A tool call gains its result in
        // place, leaving `count` and the last item's ID untouched, so any
        // cheaper key would serve a stale transcript.
        if let cached,
           cached.items == items,
           cached.expansionOverrides == expansionOverrides,
           cached.pendingPrompts == pendingPrompts,
           cached.windowStartIDs == windowStartIDs,
           cached.quietToolRows == quietToolRows {
            lock.lock()
            hitCount += 1
            lock.unlock()
            return cached.presentation
        }

        // Computed outside the lock: two threads racing here recompute
        // independently and the loser's identical result is simply discarded,
        // which is cheaper than serializing a 70 ms projection.
        let fresh = compute(items, expansionOverrides, pendingPrompts, windowStartIDs, quietToolRows)

        lock.lock()
        entry = Entry(
            items: items,
            expansionOverrides: expansionOverrides,
            pendingPrompts: pendingPrompts,
            windowStartIDs: windowStartIDs,
            quietToolRows: quietToolRows,
            presentation: fresh)
        missCount += 1
        lock.unlock()
        return fresh
    }

    /// Hit/miss tallies, for tests. Read under the lock so a test never races
    /// the counters it is asserting on.
    var statistics: (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hitCount, missCount)
    }
}
