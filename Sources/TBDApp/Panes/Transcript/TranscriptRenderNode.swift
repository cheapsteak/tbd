import Foundation
import TBDShared

/// Tool names whose activity is hidden from the timeline. Keep small;
/// these are tools whose existence in the transcript adds no signal
/// for the reader.
let hiddenToolNames: Set<String> = ["TodoWrite", "TaskUpdate", "TaskCreate", "Skill"]

/// True if this item is hidden from the timeline. Centralized so callers
/// like `transcriptRenderNodes(from:)` can compute accurate counts and
/// badge attribution without duplicating the rule.
func isHiddenInTranscript(_ item: TranscriptItem) -> Bool {
    switch item {
    case .thinking:
        return true
    case .toolCall(_, let name, _, _, _, _, _, _):
        return hiddenToolNames.contains(name)
    default:
        return false
    }
}

/// Pre-computed, denormalized render-list entries for the transcript pane.
/// Built once outside `body` from `[TranscriptItem]`; consumed by
/// `TableTranscriptView`, which hosts one `TranscriptRow` per node. Constant
/// view-shape per node — every node renders as a single `TranscriptRow` view —
/// which is what let the original `LazyVStack` renderer escape the
/// `_ViewList_Group.estimatedCount` recursion driving issue #129, and now keeps
/// each table cell's height a pure function of its node.
/// Hidden items are filtered upstream by `transcriptRenderNodes(from:)`,
/// `ContextUsageBadge` is inlined as a node field rather than a sibling
/// list entry, and subagent disclosure collapses into a single summary kind.
struct TranscriptRenderNode: Identifiable, Equatable {
    /// Stable across polls. Derived from the underlying `TranscriptItem.id`;
    /// the `subagentSummary` kind uses the parent toolCall's id with a
    /// `#subagent` suffix.
    let id: String

    /// The visible content classification.
    let kind: Kind

    /// Inlined `ContextUsageBadge`. When non-nil, the owning row renders the
    /// badge below its primary content. Inlined (not a sibling node) so that
    /// the `ForEach` body's per-element view count stays constant at 1.
    let badgeUsage: TokenUsage?

    /// Derived digest of `kind` + `badgeUsage`, computed once at construction.
    /// Folds the full payload into a single integer so `==` (called O(rows)
    /// times per view-graph pass during hover/reframe cascades — see issue
    /// #129) is an O(1) compare instead of a recursive walk over every
    /// associated value. Captures every payload mutation (e.g. a tool `result`
    /// going nil→populated under a stable id), so SwiftUI never skips a needed
    /// re-render. A 64-bit hash collision (≈2^-64) could theoretically
    /// coalesce two distinct payloads into one version and drop a single
    /// update; acceptable for UI diffing, and the next genuine change
    /// corrects it.
    let contentVersion: UInt64

    /// True for a row the session mod streamed and the transcript JSONL has
    /// not confirmed yet: a provisional assistant bubble (whose text carries
    /// the ▍ cursor while it streams, see `ProvisionalRowComposer`) or a
    /// provisional thinking summary.
    ///
    /// Derived from the item id's `stream:` prefix by
    /// `transcriptRenderNodes(from:)`, so no extra state has to be threaded
    /// through the projection, and defaulted so every other construction site
    /// — including the tests that build nodes by hand — is unchanged.
    let isProvisional: Bool

    /// The open (or just-answered) prompt this tool-call row renders as a card,
    /// set by `transcriptRenderNodes(from:pendingPrompts:)` from the view-time
    /// merge (`PendingPromptMerge`). Nil for every other row. Hashed into
    /// `contentVersion`, so a card opening, answering or retiring re-renders
    /// exactly its row, and `TranscriptPresentation` lifts a node carrying one
    /// out of its activity group.
    let pendingPrompt: PendingPromptPresentation?

    /// True for a row `TranscriptPresentation` shows under an open activity
    /// group's title while the quiet-tool-rows setting is on, so the native
    /// cell indents it past the start of that title. False everywhere else,
    /// including every row built with the setting off. Hashed into
    /// `contentVersion`, so a row that gains or loses the mark is a changed
    /// row and is drawn again.
    let isGroupMember: Bool

    init(id: String, kind: Kind, badgeUsage: TokenUsage?, isProvisional: Bool = false,
         pendingPrompt: PendingPromptPresentation? = nil, isGroupMember: Bool = false) {
        self.id = id
        self.kind = kind
        self.badgeUsage = badgeUsage
        self.isProvisional = isProvisional
        self.pendingPrompt = pendingPrompt
        self.isGroupMember = isGroupMember
        var hasher = Hasher()
        hasher.combine(kind)
        hasher.combine(badgeUsage)
        hasher.combine(isProvisional)
        hasher.combine(pendingPrompt)
        let base = UInt64(bitPattern: Int64(hasher.finalize()))
        self.contentVersion = isGroupMember ? Self.version(base, markedAsGroupMember: true) : base
    }

    /// Builds the marked copy of an unmarked node from its already-computed
    /// `contentVersion`, so the mark costs one small hash instead of a second
    /// walk over `kind`'s tool input and result text.
    private init(markingUnmarked node: TranscriptRenderNode) {
        self.id = node.id
        self.kind = node.kind
        self.badgeUsage = node.badgeUsage
        self.isProvisional = node.isProvisional
        self.pendingPrompt = node.pendingPrompt
        self.isGroupMember = true
        self.contentVersion = Self.version(node.contentVersion, markedAsGroupMember: true)
    }

    /// Mixes the group-member mark into a version computed without it.
    private static func version(_ base: UInt64, markedAsGroupMember marked: Bool) -> UInt64 {
        var hasher = Hasher()
        hasher.combine(base)
        hasher.combine(marked)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// This row, marked as shown under an open activity group's title. Its
    /// `contentVersion` differs from the unmarked row's and is derived from it,
    /// so equal rows marked alike have equal versions.
    nonisolated func markedAsGroupMember() -> TranscriptRenderNode {
        isGroupMember ? self : TranscriptRenderNode(markingUnmarked: self)
    }

    /// O(1) equality: compares identity then a precomputed content version.
    /// The synthesized `==` previously did a full recursive walk over all
    /// associated values (`__derived_struct_equals` / `__derived_enum_equals`
    /// in the issue #129 freeze at 163 nodes). This replaces that walk with
    /// two integer compares per node.
    static func == (lhs: TranscriptRenderNode, rhs: TranscriptRenderNode) -> Bool {
        let state = TranscriptSignposts.signposter.beginInterval("transcript.equatable")
        defer { TranscriptSignposts.signposter.endInterval("transcript.equatable", state) }
        return lhs.id == rhs.id && lhs.contentVersion == rhs.contentVersion
    }

    enum Kind: Hashable {
        case chatBubble(TranscriptItem)
        case systemReminder(id: String, kind: SystemKind, text: String, timestamp: Date?,
                            source: String? = nil, truncatedTo: Int? = nil)
        case skillBody(id: String, text: String, timestamp: Date?)
        case toolCall(id: String, name: String, inputJSON: String,
                      inputTruncatedTo: Int?, result: ToolResult?, timestamp: Date?)
        case activityGroupSummary(ActivityGroupSummary)
        case subagentSummary(parentItemID: String, count: Int, agentType: String?)
        /// A thinking summary the session mod streamed, shown until the JSONL
        /// confirms it. Settled thinking stays hidden; only a provisional
        /// `.thinking` item becomes this node.
        case thinking(id: String, text: String)

        /// Hand-written structural `==` replaces the compiler-synthesized
        /// `__derived_enum_equals` that appeared high in the issue #129 freeze.
        /// Semantics are identical to synthesis but explicit. This is NOT on
        /// the hot path — `TranscriptRenderNode.==` uses `contentVersion` and
        /// never calls `Kind.==` during SwiftUI diffing. It exists for
        /// completeness and test coverage.
        static func == (lhs: Kind, rhs: Kind) -> Bool {
            switch (lhs, rhs) {
            case (.chatBubble(let l), .chatBubble(let r)):
                return l == r
            case (.systemReminder(let li, let lk, let lt, let lts, let lsrc, let ltr),
                  .systemReminder(let ri, let rk, let rt, let rts, let rsrc, let rtr)):
                return li == ri && lk == rk && lt == rt && lts == rts && lsrc == rsrc && ltr == rtr
            case (.skillBody(let li, let lt, let lts),
                  .skillBody(let ri, let rt, let rts)):
                return li == ri && lt == rt && lts == rts
            case (.toolCall(let li, let ln, let lj, let liu, let lr, let lts),
                  .toolCall(let ri, let rn, let rj, let riu, let rr, let rts)):
                return li == ri && ln == rn && lj == rj && liu == riu && lr == rr && lts == rts
            case (.activityGroupSummary(let l), .activityGroupSummary(let r)):
                return l == r
            case (.subagentSummary(let lp, let lc, let la),
                  .subagentSummary(let rp, let rc, let ra)):
                return lp == rp && lc == rc && la == ra
            case (.thinking(let li, let lt), .thinking(let ri, let rt)):
                return li == ri && lt == rt
            default:
                return false
            }
        }
        // hash(into:) is synthesized by the compiler — a custom == does not
        // suppress hash synthesis, only == synthesis. Confirmed: build succeeds
        // with only the custom == present.
    }
}

/// Pure, deterministic, side-effect-free builder. Walks `items` once,
/// dropping hidden entries, attaching `badgeUsage` to the most-recent
/// visible usage-carrying item, and emitting a `subagentSummary` node
/// after any toolCall that has a non-empty subagent timeline. Safe to call
/// off the main actor.
///
/// `pendingPrompts` (item id → card, from `PendingPromptMerge`) marks the
/// tool-call rows that render as prompt cards. A carded row is never hidden:
/// a dialog waiting on the user must show even for a tool the timeline
/// normally omits.
nonisolated func transcriptRenderNodes(
    from items: [TranscriptItem],
    pendingPrompts: [String: PendingPromptPresentation] = [:]
) -> [TranscriptRenderNode] {
    // 1. Find the most-recent visible item carrying a TokenUsage, for badge
    //    attachment. Hidden items (`.thinking`, `.slashCommand`, hidden tool
    //    names) are excluded so the badge never floats below an EmptyView.
    let latestUsageItemID: String? = items.reversed().first {
        $0.usage != nil && !isHiddenInTranscript($0)
    }?.id

    // 2. Build nodes, skipping hidden items, inlining badge, emitting
    //    subagent summaries.
    var out: [TranscriptRenderNode] = []
    out.reserveCapacity(items.count)
    for item in items {
        // The `stream:` prefix is what marks a row provisional; see
        // `ProvisionalRowComposer.idPrefix`. A provisional thinking summary is
        // the one hidden kind that shows.
        let isProvisional = ProvisionalRowComposer.isProvisional(itemID: item.id)
        if isHiddenInTranscript(item), pendingPrompts[item.id] == nil, !isProvisional { continue }

        let badge: TokenUsage? = (item.id == latestUsageItemID) ? item.usage : nil

        switch item {
        case .userPrompt, .assistantText, .peerMessage:
            out.append(TranscriptRenderNode(
                id: item.id,
                kind: .chatBubble(item),
                badgeUsage: badge,
                isProvisional: isProvisional))

        case .systemReminder(let id, let kind, let text, let ts, let source, let truncatedTo):
            if kind == .skillBody {
                out.append(TranscriptRenderNode(
                    id: id,
                    kind: .skillBody(id: id, text: text, timestamp: ts),
                    badgeUsage: badge
                ))
            } else {
                out.append(TranscriptRenderNode(
                    id: id,
                    kind: .systemReminder(id: id, kind: kind, text: text, timestamp: ts,
                                          source: source, truncatedTo: truncatedTo),
                    badgeUsage: badge
                ))
            }

        case .toolCall(let id, let name, let inputJSON, let inputTruncatedTo, let result, _, let ts, _):
            // Task/Agent tool calls render as ordinary tool cards. The subagent
            // timeline is intentionally NOT surfaced in the transcript, so no
            // `.subagentSummary` node is emitted and the `subagent` payload is
            // ignored.
            out.append(TranscriptRenderNode(
                id: id,
                kind: .toolCall(id: id, name: name, inputJSON: inputJSON,
                                inputTruncatedTo: inputTruncatedTo, result: result, timestamp: ts),
                badgeUsage: badge,
                pendingPrompt: pendingPrompts[id]
            ))

        case .thinking(let id, let text, _) where isProvisional:
            out.append(TranscriptRenderNode(
                id: id,
                kind: .thinking(id: id, text: text),
                badgeUsage: nil,
                isProvisional: true))

        case .thinking, .slashCommand:
            // Settled .thinking is filtered earlier by isHiddenInTranscript;
            // .slashCommand reaches here (TranscriptParser folds it into
            // .userPrompt in practice, so this branch is effectively dead).
            // Both are dropped from the render list.
            continue
        }
    }
    return out
}
