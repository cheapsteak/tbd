import AppKit
import SwiftUI
import TBDShared

struct StatusBarView: View {
    @Environment(AppState.self) var appState

    /// Path + repo of the resolved single-selected worktree. Taking a
    /// `LocalWorktree?` is what makes "nil when it has no path yet" true —
    /// the wrapper refuses an empty path, so no hand-written guard is needed.
    /// The caller resolves the selection once per body evaluation and passes
    /// it in, so this never re-runs `findWorktree`.
    private static func selectedWorktreeInfo(_ worktree: LocalWorktree?) -> (path: String, repoID: UUID?)? {
        guard let worktree else { return nil }
        return (worktree.path, worktree.repoID)
    }

    /// The bottom-left cluster: where the selected worktree lives on disk and
    /// which branch it is on. `displayPath` is tilde-abbreviated for display
    /// only — `path` is the full value that lands on the pasteboard.
    struct LocationLabel: Equatable {
        let path: String
        let displayPath: String
        /// nil when the worktree has no branch (scratch spaces).
        let branch: String?
    }

    /// Pure helper so tests can exercise the formatting without a view.
    /// `home` is injected for the same reason.
    static func locationLabel(
        _ worktree: LocalWorktree?,
        home: String = NSHomeDirectory()
    ) -> LocationLabel? {
        guard let worktree else { return nil }
        let branch = worktree.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocationLabel(
            path: worktree.path,
            displayPath: abbreviateWithTilde(worktree.path, home: home),
            branch: branch.isEmpty ? nil : branch
        )
    }

    /// The bottom-left cluster for a remote row: its `meta.location` and live
    /// `meta.branch`, each nil when the key is absent or unparseable so it
    /// hides only its own element. `location` is the verbatim value — shown
    /// and copied as-is, never tilde-abbreviated, since the remote home is
    /// unknown.
    ///
    /// `nonisolated` for the same reason as `PRChip` below — `StatusBarView`'s
    /// `View` conformance infers whole-type `@MainActor` isolation onto a
    /// nested value type, and a main-actor `init` reached from a nonisolated
    /// context traps at runtime rather than failing to compile.
    nonisolated struct RemoteStatusLabel: Equatable {
        let location: String?
        let branch: String?
    }

    /// What the bar renders for the single selected worktree. A local row
    /// (including a landed lane, which is local with an origin) keeps the
    /// ordinary `LocalWorktree` rendering; a remote row carries only what the
    /// bar shows for it plus the id its PR chips are read by.
    nonisolated enum StatusBarSelection: Equatable {
        case local(LocalWorktree)
        case remote(worktreeID: UUID, label: RemoteStatusLabel)

        var worktreeID: UUID {
            switch self {
            case .local(let worktree): return worktree.worktree.id
            case .remote(let id, _): return id
            }
        }
    }

    /// The remote row's label, read from the mirror entry for its own
    /// `(provider, sessionID)` — gone or not, so a stale mirror shows the
    /// last-known values. The location slot only ever holds a location: with
    /// no matching session, or no usable key, it is empty, and the provider
    /// name and session id are never substituted.
    nonisolated static func remoteStatusLabel(
        provider: String,
        sessionID: String,
        sessions: [RemoteSessionInfo]
    ) -> RemoteStatusLabel {
        let meta = sessions.first { $0.provider == provider && $0.payload.id == sessionID }?.payload.meta
        return RemoteStatusLabel(
            location: RemoteSessionPayload.metaLocation(meta)?.value,
            branch: RemoteSessionPayload.metaLiveBranch(meta)
        )
    }

    /// nil when nothing is selected, or for a local row with no directory yet
    /// (the `.creating` placeholder), exactly as `LocalWorktree.init` rules.
    nonisolated static func statusBarSelection(
        _ worktree: Worktree?,
        sessions: [RemoteSessionInfo]
    ) -> StatusBarSelection? {
        guard let worktree else { return nil }
        switch worktree.location {
        case .local:
            return LocalWorktree(worktree).map { StatusBarSelection.local($0) }
        case .remote(let provider, let sessionID):
            return .remote(
                worktreeID: worktree.id,
                label: remoteStatusLabel(provider: provider, sessionID: sessionID, sessions: sessions)
            )
        }
    }

    /// Tilde-abbreviates `path` against `home`, matching only whole path
    /// components so a sibling directory like `/Users/meadow` under a home of
    /// `/Users/me` is left alone.
    static func abbreviateWithTilde(_ path: String, home: String) -> String {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !home.isEmpty else { return path }
        if path == home { return "~" }
        guard path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// Resolved once per process: the absolute path of the worktree that built
    /// this running TBDApp. Primary source is a sidecar file written into the
    /// bundle by `scripts/restart.sh`; falls back to parsing the exec path for
    /// the legacy in-place `.build/debug/TBD.app` launch shape.
    private static let sourceWorktreePath: String? = resolveSourceWorktreePath(
        bundleURL: Bundle.main.bundleURL,
        executablePath: Bundle.main.executablePath
    )

    /// Pure helper extracted so tests can exercise it without a real bundle.
    /// Tries the sidecar file first, then the exec-path heuristic.
    /// Delegates to SourceWorktreePathResolver for the actual resolution logic.
    static func resolveSourceWorktreePath(
        bundleURL: URL,
        executablePath: String?,
        sidecarReader: (URL) -> String? = { try? String(contentsOf: $0, encoding: .utf8) }
    ) -> String? {
        SourceWorktreePathResolver.resolve(
            bundleURL: bundleURL,
            executablePath: executablePath,
            sidecarReader: sidecarReader
        )
    }

    /// One status-bar PR chip: a status dot plus `#N` that opens that PR.
    /// A plain value so the row can be asserted without a view — `state` is
    /// what the dot's color is derived from, and `id` is the binding's own id
    /// so a chip keeps its identity across status refreshes.
    ///
    /// `nonisolated` throughout — `StatusBarView`'s `View` conformance infers
    /// whole-type `@MainActor` isolation onto even a nested value type, and a
    /// main-actor `init` called from a nonisolated `map` closure traps at
    /// runtime rather than failing to compile.
    nonisolated struct PRChip: Identifiable, Equatable {
        let id: UUID
        /// Which worktree this chip is bound to — what the untrack gesture
        /// detaches it from. Carried on the chip rather than threaded through
        /// the view so the whole gesture can be reasoned about as a value.
        let worktreeID: UUID
        /// The PR number, kept alongside the rendered `label` because opening
        /// the PR names its tab `PR #N` and must not have to re-parse "#412".
        let number: Int
        let label: String
        /// Which forge this binding lives on, read once from the binding's own
        /// URL at build time. Carried on the chip rather than recomposed in the
        /// view because the binding — the only thing that knows the URL — does
        /// not reach the view, and every sentence the chip renders about the
        /// request has to speak that forge's vocabulary.
        let forge: Forge
        /// The binding named in its own forge's vocabulary (`PR #412` /
        /// `MR !412`), for the tooltip.
        var refLabel: String { forge.refLabel(number: number) }
        /// The PR's own URL, both the open target and how the detach names the
        /// PR to the daemon — a synthetic chip has no row to name by id.
        let url: URL?
        let state: PRMergeableState?
        /// 1-indexed merge-queue position, or nil when the PR is not queued —
        /// the fact `PRStatusPresentation.make(for:)` short-circuits to the bus
        /// glyph on. Carried because the chip cannot derive it from `state`: a
        /// queued PR reports UNKNOWN, which maps to the ordinary olive pending
        /// dot, so the dot alone does not merely under-describe the PR, it
        /// actively misdescribes it as still waiting on its author.
        let mergeQueuePosition: Int?
        /// The status's own words for that state, when it has any — the same
        /// `reason ?? state.displayReason` the overflow menu starts from. Carried rather than re-derived because it is
        /// half the input to `PRStatusPresentation.stateDescription`, which is
        /// where the shared sentence is actually composed: a chip that recovered
        /// these words some other way could hand that one function a different
        /// reason than the menu row beside it hands it.
        let reason: String?
        /// The one sentence every chip surface uses to describe this PR's
        /// state, composed by `PRStatusPresentation.stateDescription` — the
        /// same function behind the sidebar row's tooltip and the dropdown menu
        /// rows, so no two surfaces can word one observation differently.
        /// See it for why a queue clause supersedes a `.pending` reason and
        /// joins every other one.
        ///
        /// nil only when nothing has been observed. `state` and `reason` both
        /// come from `binding.status`, so they are absent together — and a chip
        /// with no status carries no `mergeQueuePosition` either, so nothing is
        /// left unsaid by returning nil on that branch. The surfaces say
        /// `PRStatusPresentation.unobservedDescription` in its place.
        ///
        /// It keeps the default interpunct even on the path that ends up spoken
        /// (`openLabel`, which is this chip's `.help` AND its
        /// `.accessibilityLabel`), where the sidebar row splits into two
        /// joinings. The difference is that the sidebar's spoken label is a
        /// comma-joined list this sentence is spliced INTO, so an interpunct
        /// inside it collides with the commas around it; the chip's label is
        /// `"Open PR #412 — <sentence>"`, already punctuated with an em-dash
        /// and carrying no list. One string per chip is also what lets the
        /// headline, the tooltip and the label be the same words by
        /// construction — a spoken variant would be a second stored field and a
        /// second thing to keep in step.
        var stateDescription: String? {
            guard let state, let reason else { return nil }
            return PRStatusPresentation.stateDescription(
                state: state, reason: reason, mergeQueuePosition: mergeQueuePosition)
        }
        /// The PR's title, or nil when it was never observed (a chip lifted
        /// from a cached `Worktree.prStatus` has none). The hover overlay then
        /// leads with the reference and state rather than a placeholder.
        let title: String?
        /// When `state` was read. nil = no time on record, which the overlay
        /// says out loud rather than passing the cached state off as current.
        let observedAt: Date?
        /// The worktree's last poll attempt, carried whole rather than as a
        /// rendered clause so the overlay composes its warning through the same
        /// `PRFreshness` the sidebar uses. A chip that omitted it
        /// would render the more confident of two readings of one fact.
        let observation: PRObservation?
    }

    /// How many chips the bar shows before the rest collapse into `+N`. When
    /// two or more PRs are finished and fold into the done chip, the limit
    /// counts open PRs only (`PRBindingPresentation.statusBarGroups`).
    ///
    /// Seven is a judgement about how many numbers are worth scanning at a
    /// glance; past that the dropdown is the better surface. It is not a width
    /// calculation — nothing here consults the available width, and the
    /// overflow count is a pure function of the bindings and their states.
    ///
    /// It buys no width safety either, and the `layoutPriority(-1)` it carries
    /// does not provide any: the path/branch cluster beside it is at the same
    /// priority, so the two are peers in one bucket and share the deficit
    /// rather than one yielding to the other. A narrow window therefore
    /// squeezes both, truncating chip labels and path segments alike rather
    /// than folding chips into the overflow menu — and seven chips reach that
    /// point at a wider window than four did. Width-aware collapsing would be
    /// the real answer and is deliberately not built here.
    nonisolated static let prChipLimit = 7

    /// Whether the bar carries the selected worktree's first-message entry.
    ///
    /// Failures only. A `.pending` message is the pane banner's to announce —
    /// it sits right above the terminal the operator is watching and says the
    /// reassuring thing — and this bar is for the case where TBD can see that
    /// nothing will ever receive the text. The two conditions are complements
    /// of one enum, so they cannot both be on, and neither is a guess: the app
    /// says "cannot be delivered" only where it can name why.
    ///
    /// The status bar is the right home for that because it is *scoped to the
    /// selection* and has room for words. The first cut put a glyph on every
    /// sidebar row: always visible, unlabelled, and lighting up for messages
    /// that were merely waiting. Alarming and unreadable at once.
    static func showsParkedPromptEntry(_ readback: ParkedPromptReadback?) -> Bool {
        readback?.phase.undeliverableReason != nil
    }

    /// The chip row for `bindings`, how many did not fit, the bindings the `+N`
    /// menu lists, and the finished bindings folded into the done chip. Pure:
    /// delegates the cap, the done-chip split and the bind-order guarantee to
    /// `PRBindingPresentation.statusBarGroups` so the status bar cannot
    /// disagree with its own menus about which PRs are shown or in what order.
    ///
    /// When two or more PRs are finished, the cap and the overflow count cover
    /// the open PRs only; otherwise they cover every binding and `done` is
    /// empty.
    ///
    /// `observation` is the worktree's last poll attempt, carried so the
    /// overlay can say when that attempt did not resolve — the same clause the
    /// sidebar appends. Without it a chip would render the more
    /// confident of two readings of one fact.
    nonisolated static func prChips(
        _ bindings: [PRBinding],
        limit: Int = prChipLimit,
        observation: PRObservation? = nil
    ) -> (chips: [PRChip], overflow: Int, overflowMenu: [PRBinding], done: [PRBinding]) {
        let selected = PRBindingPresentation.statusBarGroups(bindings, limit: limit)
        let chips = selected.chips.map { binding in
            PRChip(
                id: binding.id,
                worktreeID: binding.worktreeID,
                number: binding.number,
                label: "#\(binding.number)",
                forge: Forge.forURL(binding.url),
                url: URL(string: binding.url),
                state: binding.status?.state,
                mergeQueuePosition: binding.status?.mergeQueuePosition,
                reason: binding.status.map { $0.reason ?? $0.state.displayReason },
                title: binding.title,
                observedAt: binding.status?.observedAt,
                observation: observation
            )
        }
        return (chips, selected.overflow, selected.overflowMenu, selected.done)
    }

    /// How many finished PRs the done chip's card lists before summarising the
    /// rest as "and N more". The card is read-only and cannot scroll, so it is
    /// capped to stay a glance; the chip's click menu lists every one.
    nonisolated static let doneCardRowLimit = 10

    /// How many characters of a finished PR's title a done-card row shows
    /// before an ellipsis — about three wrapped lines at the card's width, so
    /// ten long titles cannot grow the card past the window it explains.
    nonisolated static let doneCardLeadLimit = 120

    /// What the `✓ N PRs done` chip's hover overlay says: the count as its title
    /// (`5 merged or closed pull requests`), then one row per finished PR in
    /// bind order — the PR's title as the value (`PRBindingPresentation.doneLead`:
    /// the title, else the head branch) and beneath it the PR's
    /// `PRBindingPresentation.doneReference` (`PR #930 · Merged`, `MR !931 ·
    /// Closed` on GitLab), the same words the chip's menu rows end with. A PR
    /// with neither title nor branch shows the reference as its value and no
    /// caption, rather than the reference twice. A title longer than
    /// `doneCardLeadLimit` is cut short with an ellipsis.
    ///
    /// Past `doneCardRowLimit` the remainder collapses into a muted final row,
    /// `and N more`.
    ///
    /// Pure, so the whole overlay can be asserted without a panel.
    nonisolated static func doneChipHoverCard(_ bindings: [PRBinding]) -> HoverCardModel {
        var model = HoverCardModel()
        model.textSize = .compact
        model.title = PRBindingPresentation.doneChipCardTitle(count: bindings.count)
        model.rows = bindings.prefix(doneCardRowLimit).map { binding in
            let reference = PRBindingPresentation.doneReference(binding)
            guard let lead = PRBindingPresentation.doneLead(binding) else {
                return HoverCardRow(value: reference)
            }
            return HoverCardRow(
                value: PRBindingPresentation.clipped(lead, to: doneCardLeadLimit),
                caption: reference)
        }
        let hidden = bindings.count - doneCardRowLimit
        if hidden > 0 {
            model.rows.append(HoverCardRow(value: "and \(hidden) more", valueStyle: .mutedItalic))
        }
        return model
    }

    /// What a chip's hover overlay says: the PR's title as the card's title,
    /// the reference and state beneath it (`PR#945 · Merged`), and — only when
    /// it matters — a warning about the age of that reading.
    ///
    /// A chip with no title has nothing to lead with, so its title line is the
    /// reference and state together (`PR#945 (Merged)`) and no second line
    /// repeats them. See `chipHeadline` and `chipReference`.
    ///
    /// The age is not decoration, but neither is it news on every hover. A
    /// fresh reading says nothing about its age; a stale, never-observed or
    /// unconfirmed one says so in the caution tint — see
    /// `chipFreshnessWarning`. The wording comes from `PRFreshness`, shared
    /// with the sidebar, so the two cannot describe one observation
    /// differently.
    ///
    /// The card says nothing about what a click does. The chip's two targets
    /// show that themselves — the number opens the PR, and the xmark takes on
    /// a button's emphasis while the pointer is on it and carries its own
    /// accessibility label (`iconSlotLabel`) — so a sentence naming the
    /// gesture would only restate them.
    ///
    /// Pure, so the whole overlay can be asserted without a panel.
    nonisolated static func chipHoverCard(_ chip: PRChip, now: Date = Date()) -> HoverCardModel {
        var model = HoverCardModel()
        model.textSize = .compact
        model.title = chipHeadline(chip)
        // The reference line only exists under a real title: an untitled chip's
        // headline already IS the reference, and repeating it would be noise.
        if chipTitle(chip) != nil {
            model.titleCaption = chipReference(chip)
        }
        if let warning = chipFreshnessWarning(chip, now: now) {
            model.rows = [HoverCardRow(value: warning, tint: .caution)]
        }
        return model
    }

    /// The overlay's title line: the PR's own title when it has one, otherwise
    /// `PR#412 (Checks failing)`, or `MR#412 (…)` under a chip bound to a merge
    /// request.
    ///
    /// The title leads because it is the one fact the chip itself cannot show —
    /// the number and the state's color are already on the bar under the
    /// pointer. Without a title the card falls back to naming the request and
    /// its state in one line, so it never opens on an empty slot.
    ///
    /// A synthetic chip has no title, and a never-polled binding has no state:
    /// the first degrades by omission, and the second reads
    /// `PR#412 (Status not known yet)`. An empty `()` may appear for neither.
    nonisolated static func chipHeadline(_ chip: PRChip) -> String {
        if let title = chipTitle(chip) { return title }
        let reference = "\(chip.forge.refNoun)\(chip.label)"
        guard let state = chipState(chip) else { return reference }
        return "\(reference) (\(state))"
    }

    /// The line under a titled chip's headline: `PR#412 · Checks failing`, or
    /// `PR#412 · Status not known yet` when no state has been observed — never
    /// a dangling separator.
    ///
    /// The noun is the chip's own `forge.refNoun`, and `refNoun` rather than
    /// `refLabel` because it is glued to the number the chip is *already
    /// drawing*: the chip renders the bare `#412` on both forges, so a line
    /// built from `refLabel` would answer `MR !412` over a chip reading `#412`.
    /// The state is deliberately not tinted with the PR palette — the dot the
    /// pointer is on already carries that color, and this card colors words
    /// only for a caution the reader must not miss.
    nonisolated static func chipReference(_ chip: PRChip) -> String {
        let reference = "\(chip.forge.refNoun)\(chip.label)"
        guard let state = chipState(chip) else { return reference }
        return "\(reference) · \(state)"
    }

    /// The chip's title with surrounding whitespace removed, or nil when it is
    /// absent or blank.
    private nonisolated static func chipTitle(_ chip: PRChip) -> String? {
        guard let title = chip.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }

    /// The status's own words when it has any, composed by the very function
    /// the overflow menu composes its rows with —
    /// including the queue clause a queued PR leads with. See
    /// `PRStatusPresentation.stateDescription`. A chip whose status has never
    /// been read says that instead.
    private nonisolated static func chipState(_ chip: PRChip) -> String? {
        guard chip.state != nil else { return PRStatusPresentation.unobservedDescription }
        guard let state = chip.stateDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
              !state.isEmpty else { return nil }
        return state
    }

    /// How old a chip's reading may be before its overlay says so.
    ///
    /// `PRStatus` is a display-tier cache, and was measured reading "Ready to
    /// merge" for pull requests merged days earlier, so a reading past this age
    /// must not be rendered without its age. It IS the boundary of
    /// `PRFreshness.checkedLabel`'s "checked just now" bucket
    /// (`PRFreshness.justNowWindow`): the card stays quiet exactly while that
    /// label would have said "just now", and the first age it does show is the
    /// first one the label stops calling "just now".
    nonisolated static let chipStaleAfter: TimeInterval = PRFreshness.justNowWindow

    /// The caution under a chip's overlay, or nil when the reading is fresh and
    /// the last attempt to reconfirm it did not fail.
    ///
    /// Shown when the reading is older than `chipStaleAfter`, carries no time,
    /// or the worktree's last poll came back undetermined. In every one of
    /// those cases it is the full `PRFreshness.clauses` sentence — age first,
    /// then the undetermined clause — so the caveat always carries the age it
    /// qualifies and reads exactly as the sidebar words it.
    ///
    /// A chip with no state has no reading to qualify, and the line above
    /// already says its status is not known, so an age here would claim a check
    /// that never happened. It shows the undetermined clause alone, if any.
    nonisolated static func chipFreshnessWarning(_ chip: PRChip, now: Date) -> String? {
        guard chip.state != nil else { return PRFreshness.undeterminedClause(chip.observation) }
        let isStale = chip.observedAt.map { now.timeIntervalSince($0) >= Self.chipStaleAfter } ?? true
        let isUnresolved = PRFreshness.undeterminedClause(chip.observation) != nil
        guard isStale || isUnresolved else { return nil }
        return PRFreshness.clauses(
            observedAt: chip.observedAt, observation: chip.observation, now: now
        ).joined(separator: " · ")
    }

    /// Tooltip and accessibility label for a chip's untrack target — the xmark
    /// the status dot becomes on hover. It names the worktree scope explicitly
    /// because the gesture removes an association, not the pull request.
    nonisolated static func untrackLabel(_ chip: PRChip) -> String {
        "Stop tracking \(chip.refLabel) in this worktree"
    }

    /// Tooltip and accessibility hint for the chip's own click target, e.g.
    /// `Open PR #412 — Checks failing`.
    ///
    /// Reads the same `stateDescription` the hover overlay does. Deriving it
    /// from `state` here instead would put the generic label in the tooltip and
    /// in VoiceOver while the card beside them showed the status's own words —
    /// and, for a queued PR, would announce the pending wording the bus glyph
    /// under the pointer flatly contradicts.
    nonisolated static func openLabel(_ chip: PRChip) -> String {
        "Open \(chip.refLabel) — \(chip.stateDescription ?? PRStatusPresentation.unobservedDescription)"
    }

    /// What the leading icon slot's tooltip says, and therefore what clicking it
    /// does — the two are one function of `isHovering` on purpose.
    ///
    /// The slot draws a status dot at rest and an xmark while hovered, and
    /// `onHover` is not guaranteed to have arrived: chips are inserted and
    /// reflowed under a stationary cursor whenever the selection changes or a
    /// poll adds one. Deriving the meaning from the same flag as the glyph is
    /// what stops a click on a drawn dot from untracking a PR the user meant to
    /// open.
    nonisolated static func iconSlotLabel(_ chip: PRChip, isHovering: Bool) -> String {
        isHovering ? untrackLabel(chip) : openLabel(chip)
    }

    /// The side of one chip's leading icon slot — the square its resting glyph
    /// and the untrack xmark share.
    ///
    /// Sized for the LARGER of the two glyphs, with both centred in it, so the
    /// chip is exactly as wide hovered as at rest. A slot that grew on hover
    /// would shove every chip to its right and slide the xmark out from under
    /// the cursor that summoned it.
    ///
    /// A queued chip draws the bus rather than a 6pt dot, which needs the same
    /// `PRStatusPresentation.busSide` the sidebar row gives it, so the side
    /// depends on WHICH CHIP THIS IS — never on hover state. That is the whole
    /// invariant: two chips in the same bar may differ in width, but neither
    /// changes width under the pointer, so hovering still cannot shove a
    /// neighbour or slide the xmark away. It is a `static func` here rather
    /// than a computed property inside `PRChipView` so that invariant is
    /// assertable at all — a `private var` on a `View` is reachable from no
    /// test, which is how the rule the whole hover geometry rests on went
    /// unpinned.
    nonisolated static func iconSlotSide(for chip: PRChip) -> CGFloat {
        chip.mergeQueuePosition == nil ? 9 : PRStatusPresentation.busSide
    }

    /// How a chip's resting status dot is drawn: filled in its state's colour,
    /// or a hollow ring while no status has been read. The ring keeps "not known
    /// yet" from looking like a draft, whose filled dot is the same grey.
    nonisolated enum ChipDot: Equatable {
        case filled(PRMergeableState)
        case hollow
    }

    nonisolated static func chipDot(for chip: PRChip) -> ChipDot {
        chip.state.map(ChipDot.filled) ?? .hollow
    }

    /// What the bar says when the selected worktree is armed to archive itself
    /// on merge. A plain value so the wording can be asserted without a view.
    ///
    /// `nonisolated` for the same reason as `PRChip` above — `StatusBarView`'s
    /// `View` conformance infers whole-type `@MainActor` isolation onto a
    /// nested value type, and a main-actor `init` reached from a nonisolated
    /// context traps at runtime rather than failing to compile.
    nonisolated struct AutoArchiveChip: Equatable {
        let label: String
        let tooltip: String
        let accessibilityLabel: String
    }

    /// nil when nothing is armed: the resting state gets no chip, because a
    /// chip on every worktree would say nothing and cost the bar its width.
    ///
    /// `blocked` deliberately changes the tooltip and not the label. The arming
    /// is a property of the worktree, and it survives a blocked merge, so the
    /// label keeps stating what the worktree is armed to do and the tooltip
    /// carries the qualification.
    ///
    /// The qualification says the archive is **skipped**, not paused, because
    /// nothing re-attempts it when the children go away.
    /// `AutoArchiveOnMergeCoordinator` bails on `hasActiveChildren`, and the
    /// `AllResolvedMergeTrigger` that drives the fan-out reaching it is
    /// edge-triggered on all-bindings-resolved going false→true — so a
    /// skipped archive runs only
    /// on a fresh edge (a `tbd pr detach`/`attach`, or the trigger's
    /// deliberately unpersisted memory being lost across a daemon restart).
    /// A tooltip promising "paused" would have the operator wait for something
    /// that never arrives.
    nonisolated static func autoArchiveChip(
        armed: Bool,
        blocked: Bool,
        displayName: String
    ) -> AutoArchiveChip? {
        guard armed else { return nil }
        return AutoArchiveChip(
            label: "Archive on merge",
            tooltip: blocked
                ? "Auto-archive is armed, but archiving is skipped while child worktrees exist. Click to cancel."
                : "This worktree archives itself when its PR merges. Click to cancel.",
            accessibilityLabel: "Archive on merge armed for \(displayName)"
        )
    }

    /// This app's own build identity, resolved once from the sidecar the
    /// bundle assembly copies into `Contents/`, beside `SourceWorktreePath.txt`.
    ///
    /// Bundle-first, then the sibling of the executable, then the HEAD of the
    /// worktree the executable sits inside — the same order every TBD binary
    /// uses, and the reason the app can say which commit it is even though it
    /// runs from `/Applications`.
    static let buildIdentity: BuildIdentity? = BuildIdentityLoader.load(
        executablePath: Bundle.main.executablePath,
        bundleContentsPath: Bundle.main.bundleURL
            .appendingPathComponent("Contents").path,
        gitHead: BuildIdentityLoader.systemGitHead)

    private var footerLabel: (text: String, tooltip: String?) {
        let version = UpdateNotice.appVersionLabel(Self.buildIdentity)
        guard let sourcePath = Self.sourceWorktreePath,
              let worktree = appState.worktrees.values.flatMap({ $0 }).first(where: { $0.localPath == sourcePath }) else {
            return (version, nil)
        }
        return (worktree.displayName, version)
    }

    var body: some View {
        // Resolve the single-selected worktree ONCE per body evaluation —
        // selectedWorktreeInfo (the editor button) uses it, instead of
        // re-running findWorktree per render.
        let row = appState.selectedWorktreeIDs.count == 1
            ? appState.selectedWorktreeIDs.first.flatMap { appState.findWorktree(id: $0) }
            : nil
        let selection = Self.statusBarSelection(row, sessions: appState.remoteSessions)
        // The local-only elements — path cluster, parked prompt, auto-archive
        // chip, editor button — all read this, which is nil for a remote row.
        let selected: LocalWorktree? = {
            if case .local(let worktree)? = selection { return worktree }
            return nil
        }()
        let selectedInfo = Self.selectedWorktreeInfo(selected)
        HStack {
            if let location = Self.locationLabel(selected) {
                HStack(spacing: 8) {
                    CopyableStatusText(
                        text: location.displayPath,
                        copyValue: location.path,
                        truncation: .head,
                        tooltip: "Click to copy \(location.path)",
                        confirmation: "Copied path"
                    )
                    if let branch = location.branch {
                        // The branch glyph doubles as the separator from the
                        // path, so no interpunct is needed between them.
                        BranchStatusText(branch: branch)
                    }
                }
                // Yields to the version/display-name label on the right, which
                // is short and must never truncate.
                .layoutPriority(-1)
            }
            // A remote row's cluster: its verbatim `meta.location` and live
            // `meta.branch`, each hidden alone when missing or unparseable.
            // The slot never falls back to the provider or session id.
            if case .remote(_, let label)? = selection,
               label.location != nil || label.branch != nil {
                HStack(spacing: 8) {
                    if let location = label.location {
                        // Middle truncation keeps both the host and the leaf
                        // directory visible in a narrow window.
                        CopyableStatusText(
                            text: location,
                            copyValue: location,
                            truncation: .middle,
                            tooltip: "Click to copy \(location)",
                            confirmation: "Copied location"
                        )
                    }
                    if let branch = label.branch {
                        BranchStatusText(branch: branch)
                    }
                }
                .layoutPriority(-1)
            }
            // Failures only; a message merely waiting is the pane banner's.
            // `selected` is nil for a remote worktree, which has no local pane
            // to have parked a prompt against in the first place.
            if let selected,
               Self.showsParkedPromptEntry(
                   appState.parkedPrompt(for: selected.worktree)) {
                ParkedPromptStatusItem(worktree: selected.worktree)
            }
            // Chips render for a SINGLE selection only — `selection` is nil
            // for a multi-selection, matching the location cluster. Remote
            // rows get chips too.
            if let selection {
                // Same accessor as the sidebar indicator — bindings when there
                // are any, else the legacy single status lifted into one
                // synthetic binding — so the two surfaces cannot show
                // different PRs for one worktree.
                let bindings = appState.effectivePRBindings(worktreeID: selection.worktreeID)
                if !bindings.isEmpty {
                    PRChipCluster(bindings: bindings,
                                  observation: appState.prObservations[selection.worktreeID])
                        // Same reason as the path cluster: yield width to the
                        // version/display-name label rather than squeezing it.
                        .layoutPriority(-1)
                }
            }
            // Arming promises a worktree that disappears when its PR merges.
            // The bar is the surface that is always on screen and already
            // scoped to the selection, so this is where that promise gets said
            // out loud, with its own way out.
            //
            // Local worktrees only: a remote row gets location, branch and PR
            // chips in this bar, but no auto-archive chip, parked-prompt item
            // or editor button. The daemon does auto-archive remote lanes, so a
            // remote worktree's arming is stated nowhere in the window.
            if let selected,
               let chip = Self.autoArchiveChip(
                   armed: appState.effectiveAutoArchive(for: selected.worktree),
                   blocked: !appState.children(of: selected.id).isEmpty,
                   displayName: selected.displayName) {
                AutoArchiveChipView(worktreeID: selected.id, chip: chip)
            }
            Spacer()
            // The right-hand group opens with the Servers chip. It reads the
            // dev-server lists itself, so their changes re-evaluate the chip
            // alone.
            ServersStatusChip(worktreeID: ServersMenu.selectedWorktreeID(in: appState))
            // Shown only while a paired phone is connected; it reads the
            // phone status itself, like the Servers chip reads its lists.
            PhoneStatusChip()
            if let info = selectedInfo {
                OpenInEditorButton(path: info.path, repoID: info.repoID)
            }
            let footer = footerLabel
            if let tooltip = footer.tooltip {
                Text(footer.text)
                    .foregroundStyle(.secondary)
                    .help(tooltip)
            } else {
                Text(footer.text)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal)
        // One height whatever is selected; the content is centred in it.
        .frame(height: WindowBottomBarMetrics.height)
        .background(.bar)
    }
}

/// The status bar's shared hover affordance: a pointing-hand cursor pushed on
/// enter and popped on exit.
///
/// The `onDisappear` arm is the load-bearing half. Selecting a different
/// worktree tears these labels down while the pointer is still over them, and
/// an `NSCursor.push()` with no matching `pop()` leaves the pointing hand stuck
/// for the whole application — there is no later event that would balance it.
/// Every hoverable status-bar label must use this modifier rather than wiring
/// `onHover` by hand, so the two halves can never drift apart. Internal, not
/// private, so labels in their own files (`ServersStatusChip`) use it too.
struct StatusBarHoverAffordance: ViewModifier {
    @Binding var isHovering: Bool

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                guard hovering != isHovering else { return }
                isHovering = hovering
                if hovering {
                    NSCursor.pointingHand.push()
                } else {
                    NSCursor.pop()
                }
            }
            .onDisappear {
                if isHovering {
                    isHovering = false
                    NSCursor.pop()
                }
            }
    }
}

/// The status bar's PR cluster: one chip per bound PR up to
/// `StatusBarView.prChipLimit`, then a `+N` chip listing the rest. With two or
/// more merged or closed PRs, those fold into a leading `✓ N PRs done` chip and
/// the cap and `+N` cover the open PRs only.
private struct PRChipCluster: View {
    let bindings: [PRBinding]
    /// The worktree's last poll attempt, so a chip's overlay can say when that
    /// attempt did not resolve — the clause the sidebar appends.
    let observation: PRObservation?

    var body: some View {
        let model = StatusBarView.prChips(bindings, observation: observation)
        HStack(spacing: 6) {
            // Leading, ahead of the open chips: bind order puts the oldest PRs
            // on the left and they usually finish first, so a PR folds into the
            // chip beside it and the row reads oldest to newest.
            if !model.done.isEmpty {
                let count = model.done.count
                // No tooltip: the hover card already leads with the count the
                // tooltip would say, and both would stack over the chip.
                PRChipMenu(
                    rows: PRBindingPresentation.doneMenuRows(model.done),
                    label: PRBindingPresentation.doneChipLabel(model.done),
                    tooltip: nil,
                    spokenLabel: PRBindingPresentation.doneChipAccessibilityLabel(count: count),
                    hoverCard: StatusBarView.doneChipHoverCard(model.done))
            }
            ForEach(model.chips) { chip in
                PRChipView(chip: chip)
            }
            if model.overflow > 0 {
                // The label counts what didn't fit; the menu lists everything
                // it covers — the open PRs only while the done chip holds the
                // rest. The wording says so — see
                // `PRBindingPresentation.overflowChipTooltip`.
                let total = model.overflowMenu.count
                let openOnly = !model.done.isEmpty
                PRChipMenu(
                    rows: PRBindingPresentation.menuRows(model.overflowMenu),
                    label: "+\(model.overflow)",
                    tooltip: PRBindingPresentation.overflowChipTooltip(
                        total: total, overflow: model.overflow, openOnly: openOnly),
                    spokenLabel: PRBindingPresentation.overflowChipAccessibilityLabel(
                        total: total, overflow: model.overflow, openOnly: openOnly))
            }
        }
    }
}

/// One `● #412` chip. Chrome-less like `CopyableStatusText` — the hover
/// underline plus pointing-hand cursor are the whole affordance.
///
/// Two click targets, deliberately laid out as **siblings** rather than as a
/// control nested inside a tappable row: the leading icon slot untracks the PR
/// while the chip is hovered, and everything else opens it. An `.onTapGesture`
/// on a common ancestor is exactly the shape that swallows a child's gesture in
/// this codebase, so there is no ancestor gesture to swallow anything — each
/// target owns its own tap, its own tooltip and its own accessibility element.
///
/// The slot's *action* is gated on the same `isHovering` that chooses its
/// *glyph*, so a click always does what the slot is drawing: an xmark untracks,
/// a status dot opens the PR exactly as it did before this control existed.
private struct PRChipView: View {
    @Environment(AppState.self) var appState
    let chip: StatusBarView.PRChip

    @State private var isHovering = false
    /// The pointer is over the icon slot specifically, rather than anywhere on
    /// the chip. Read ONLY for emphasis — never for the glyph, which stays on
    /// `isHovering` so travelling from the number onto the slot cannot flicker
    /// the xmark back to a dot.
    @State private var isSlotHovered = false

    /// The fixed square this chip's resting glyph and the untrack xmark share.
    /// Decided by `StatusBarView.iconSlotSide(for:)` rather than here — the
    /// rule it encodes (width depends on which chip, never on hover state) is
    /// the one this whole control rests on, and a `private var` on a `View`
    /// cannot be asserted by a test.
    private var iconSlotSide: CGFloat { StatusBarView.iconSlotSide(for: chip) }
    /// The drawn xmark's point size — under `iconSlotSide` in both axes.
    private static let xmarkPointSize: CGFloat = 8
    /// The untrack click region, contributed as a transparent **overlay** on
    /// the slot rather than as padding: an overlay is proposed its parent's
    /// size but may choose its own and never pushes a sibling, so a hit area
    /// wider than the glyph costs no layout width. 12pt centred on the 6pt dot
    /// reaches 3pt past the dot on each side, well inside the 6pt gap
    /// `PRChipCluster` puts between chips, so no chip can take a neighbour's
    /// click. On a queued chip the slot is already 12, so the region covers the
    /// bus exactly and overhangs nothing — the property that matters is that it
    /// is never SMALLER than the glyph it arms, which holds in both cases.
    private static let untrackHitSide: CGFloat = 12
    /// Gap between the icon slot and the number. Applied as leading padding on
    /// the text rather than as `HStack` spacing so the gap belongs to the
    /// open-the-PR target instead of being dead space.
    private static let iconTextGap: CGFloat = 3

    /// The dot color, taken from the shared PR palette so a chip cannot drift
    /// from the sidebar glyph for the same state. The
    /// synthetic `PRStatus` exists only to reach that palette, and passing no
    /// position is faithful rather than lossy: this is reached only on the
    /// non-queued branch, and `make(for:)` reads nothing but `state` once
    /// `mergeQueuePosition` is nil.
    private func dotColor(_ state: PRMergeableState) -> Color {
        PRStatusPresentation.make(for: PRStatus(number: 0, url: "", state: state))?.color ?? .secondary
    }

    /// The status dot, or the ring that stands in for it (`StatusBarView.ChipDot`).
    /// `strokeBorder` draws inside the shape, so both are 6pt across.
    @ViewBuilder private var statusDot: some View {
        switch StatusBarView.chipDot(for: chip) {
        case .filled(let state): Circle().fill(dotColor(state))
        case .hollow: Circle().strokeBorder(Color.secondary, lineWidth: 1)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            // Above the number in z-order, so the 1.5pt by which the untrack
            // region overhangs a dot-sized slot on the trailing side wins the
            // hit test against the text's own leading padding. Later `HStack`
            // children are otherwise drawn — and hit-tested — on top. A queued
            // chip has no overhang to defend, and is unharmed by the same rule.
            iconSlot.zIndex(1)
            Text(chip.label)
                .lineLimit(1)
                .underline(isHovering)
                .padding(.leading, Self.iconTextGap)
                // The gap beside the number is part of the open target.
                .contentShape(Rectangle())
                // No `.help` here, deliberately: the hover overlay already
                // names this PR and its state, and a tooltip would surface a
                // second, smaller box saying less on top of it. The icon slot
                // keeps its tooltip because the overlay says nothing about
                // what clicking the slot does.
                // Accessibility is unaffected — the hint below carries the same
                // sentence.
                // Opens the DEFAULT BROWSER, not an in-app tab, as the sidebar
                // row indicator does. Intentional — the status bar is an
                // at-a-glance strip, and a click there is a "take me to the
                // forge" gesture rather than a request to park a tab in the
                // worktree.
                .onTapGesture { open() }
                .accessibilityElement()
                // The binding named in its own forge's vocabulary. The chip
                // draws the bare number on both forges, so the announcement is
                // where a screen reader learns which forge it belongs to —
                // `PR #412` or `MR !412`, never a hardcoded noun. It agrees
                // with the hint below it, which composes the same `refLabel`.
                .accessibilityLabel(chip.refLabel)
                .accessibilityHint(StatusBarView.openLabel(chip))
                .accessibilityAddTraits(.isButton)
        }
        .foregroundStyle(.secondary)
        // Hover is read on the WHOLE chip, so travelling from the number onto
        // the xmark cannot flip the icon back under the cursor.
        .modifier(StatusBarHoverAffordance(isHovering: $isHovering))
        // Leaving the chip clears the slot too. `onHover(false)` normally does
        // it, but a chip torn down or reflowed under a stationary cursor need
        // not receive one, and a stranded `true` would emphasise the xmark of
        // the next chip to appear under the pointer.
        .onChange(of: isHovering) { _, hovering in
            if !hovering { isSlotHovered = false }
        }
        // Anchored to the whole chip, so the overlay survives the pointer
        // moving from the number onto the xmark.
        .hoverCard(StatusBarView.chipHoverCard(chip))
    }

    /// The fixed-size leading slot: at rest the merge-queue bus for a queued PR
    /// and the status dot for every other, the untrack xmark while the chip is
    /// hovered. All centred in the same square.
    private var iconSlot: some View {
        ZStack {
            if isHovering {
                Image(systemName: "xmark")
                    .font(.system(size: Self.xmarkPointSize, weight: .bold))
                    // Full strength over a faint disc once the pointer is on
                    // the target itself, so the glyph about to be clicked reads
                    // as a button rather than as decoration beside the number.
                    .foregroundStyle(isSlotHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .background {
                        // Drawn at exactly `untrackHitSide`: the disc is the
                        // clickable region, so no pixel that looks like the
                        // button fails to act as one. A `background` with its
                        // own fixed frame is sized by itself and never proposed
                        // to the layout, so the chip's width is identical in
                        // all three states — at rest, chip-hovered, and here.
                        Circle()
                            .fill(Color.primary.opacity(isSlotHovered ? 0.11 : 0))
                            .frame(width: Self.untrackHitSide, height: Self.untrackHitSide)
                    }
            } else if let position = chip.mergeQueuePosition {
                // The same bus, with the same baked position badge, at the same
                // side as the sidebar row draws — one image, so the two
                // surfaces cannot describe one queued PR differently. Full
                // color and NOT tinted: `busImage` is non-template, so
                // `.renderingMode(.original)` is what keeps the chip's
                // `.foregroundStyle(.secondary)` off it.
                Image(nsImage: PRStatusPresentation.busImage(
                    position: position, side: PRStatusPresentation.busSide))
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
            } else {
                statusDot
                    .frame(width: 6, height: 6)
            }
        }
        .frame(width: iconSlotSide, height: iconSlotSide)
        .overlay {
            // Transparent, never smaller than the slot, and laid over it —
            // sized by this overlay and not by the layout, so it widens the hit
            // area (on a queued chip, merely matches it) without widening the
            // chip.
            Color.clear
                .frame(width: Self.untrackHitSide, height: Self.untrackHitSide)
                .contentShape(Rectangle())
                // Pointer behaviour follows the SAME `isHovering` that chooses
                // the glyph, so the click can never mean something other than
                // what the slot is drawing — see `iconSlotLabel`.
                .help(StatusBarView.iconSlotLabel(chip, isHovering: isHovering))
                // Drives the emphasis and nothing else: the glyph and the click
                // both stay on the whole-chip `isHovering`, so this can only
                // change how the xmark LOOKS, never what the slot does.
                .onHover { isSlotHovered = $0 }
                .onTapGesture {
                    if isHovering { detach() } else { open() }
                }
                // Accessibility never hovers, so `isHovering` is false for it
                // and the slot's default action is "open" — which is what the
                // label therefore says. Untracking is offered as a NAMED
                // action instead of the default: a named action cannot be
                // confused with the tap gesture's synthesized one, so the
                // element can never announce one thing and do the other, and a
                // destructive action is better reached deliberately than by
                // activating whatever has focus.
                .accessibilityElement()
                .accessibilityLabel(StatusBarView.iconSlotLabel(chip, isHovering: isHovering))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: Text(StatusBarView.untrackLabel(chip))) { detach() }
        }
    }

    private func open() {
        guard let url = chip.url else { return }
        NSWorkspace.shared.open(url)
    }

    /// Untrack by url when the chip has one and by number when it does not — a
    /// legacy cached status can carry a url that will not parse, and the daemon
    /// resolves a bare number against the worktree's own repo. Silently
    /// declining there is the failure this control was added to remove.
    private func detach() {
        Task {
            await appState.detachPR(worktreeID: chip.worktreeID,
                                    url: chip.url?.absoluteString,
                                    number: chip.number)
        }
    }
}

/// A menu chip in the PR cluster: the `+N` overflow chip and the `✓ N PRs done`
/// chip. Clicking it drops down the rows its caller built, in bind order. The
/// `+N` chip's rows come from `PRBindingPresentation.menuRows`: without a done
/// group it lists every binding, and with one it lists the open bindings. The done chip's
/// rows come from `PRBindingPresentation.doneMenuRows`, which lead with each
/// PR's title. Neither chip offers an untrack action; that lives on the
/// individual chips.
///
/// The label is a plain-styled SwiftUI `Button` around a `Text`, and the menu
/// is an `NSMenu` popped up on click, rather than a SwiftUI `Menu`. A `Menu`
/// with `.menuStyle(.borderlessButton)` is backed on macOS by an AppKit pop-up
/// button that draws its label in the system control font and ignores the
/// environment font, so its label would draw a size larger than the `.caption`
/// text around it. A `Text` inherits the bar's font like every other entry.
///
/// Building the `NSMenu` at click time from the current `rows` also keeps the
/// rows current. These rows carry two fields that move on their own — the
/// queue position, which counts down on every merge ahead of the PR, and the
/// status `reason` — and a menu materialized once and reused would let a row
/// contradict the chip two pixels away. A menu built fresh on every click
/// cannot go stale, so no `.id` re-materialization key is needed.
///
/// The menu hangs just under the chip (`PRChipMenuAnchor`), the way a pull-down
/// hangs off its button. Popping it up posts `NSMenu.didBeginTracking`, which
/// `HoverCardController` observes to cancel a dwelling card and hide a shown
/// one, so the hover card cannot open over the menu.
///
/// The `+N` menu renders **no PR title**, and that is a decision rather than
/// an omission: the PRs it lists are open, their titles reach the chips through
/// the hover overlay, and one builder for those rows keeps a PR's wording the
/// same wherever a row names it. The done chip is the exception because its
/// PRs have no chips: there, the title is the one thing that says what each
/// finished PR was, so its rows lead with it and its hover card lists them.
private struct PRChipMenu: View {
    let rows: [MenuRow]
    let label: String
    /// nil when a hover card says what the tooltip would — two boxes over one
    /// chip, the larger one saying more.
    let tooltip: String?
    let spokenLabel: String
    var hoverCard: HoverCardModel?

    @State private var isHovering = false
    @State private var anchor = PRChipMenuAnchor.Box()

    var body: some View {
        Button(action: showMenu) {
            Text(label)
                .lineLimit(1)
                .underline(isHovering)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .background(PRChipMenuAnchor(box: anchor))
        .help(tooltip ?? "")
        .modifier(StatusBarHoverAffordance(isHovering: $isHovering))
        .hoverCard(hoverCard)
        .accessibilityLabel(spokenLabel)
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let target = PRChipMenuTarget()
        for row in rows {
            // The default browser, matching the chips beside it — see
            // `PRChipView`'s tap handler for why.
            let item = NSMenuItem(title: row.title,
                                  action: #selector(PRChipMenuTarget.openRow(_:)),
                                  keyEquivalent: "")
            item.target = target
            item.representedObject = row.url
            item.isEnabled = row.url != nil
            menu.addItem(item)
        }
        // `NSMenuItem.target` is weak: the menu owns the target for its lifetime.
        objc_setAssociatedObject(menu, "prChipMenuTarget", target, .OBJC_ASSOCIATION_RETAIN)

        if let view = anchor.view, view.window != nil {
            // Top-left of the menu at the chip's bottom-left corner.
            let underChip = NSPoint(x: view.bounds.minX,
                                    y: view.isFlipped ? view.bounds.maxY : view.bounds.minY)
            menu.popUp(positioning: nil, at: underChip, in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

/// Routes a `PRChipMenu` item's click from AppKit's target/action world to the
/// default browser. Each item carries its PR's url in `representedObject`.
@MainActor
private final class PRChipMenuTarget: NSObject {
    @objc func openRow(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }
}

/// A zero-content `NSView` laid behind a `PRChipMenu`'s label, sized to it, so
/// the chip's menu can be popped up in the chip's own coordinate space. The
/// view is handed out through a reference `Box` held in the chip's `@State`,
/// which a click reads without causing a SwiftUI update.
private struct PRChipMenuAnchor: NSViewRepresentable {
    final class Box {
        weak var view: NSView?
    }

    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        box.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        box.view = nsView
    }
}

/// The selected worktree's undeliverable first message, as a status-bar entry
/// that opens the composer.
///
/// Labelled, not a bare glyph: an icon cannot say why nothing will receive the
/// text, and the reason is the whole content of the notice. It uses
/// `StatusBarHoverAffordance` rather than wiring `onHover` by hand, so its
/// cursor push can never lose its matching pop.
private struct ParkedPromptStatusItem: View {
    @Environment(AppState.self) var appState
    let worktree: Worktree

    @State private var isHovering = false

    private var tooltip: String {
        "This worktree's first message cannot be delivered — nothing here will receive it. Click to read, copy or discard it."
    }

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 11, weight: .semibold))
            Text("First message undelivered")
                .lineLimit(1)
                .underline(isHovering)
        }
        .foregroundStyle(SuffixRowIndicator.attention.color)
        .contentShape(Rectangle())
        .help(tooltip)
        .modifier(StatusBarHoverAffordance(isHovering: $isHovering))
        .onTapGesture { appState.revealParkedPrompt(worktree) }
        .accessibilityElement()
        .accessibilityLabel("First message cannot be delivered for \(worktree.displayName)")
        .accessibilityHint(tooltip)
        .accessibilityAddTraits(.isButton)
    }
}

/// The armed auto-archive-on-merge chip.
///
/// The one loud thing in a bar of grey secondary text, and deliberately so: it
/// is the only always-visible statement that this worktree will archive itself,
/// and nobody should meet that outcome by surprise. The purple is taken from
/// the shared PR palette rather than written here, so the chip reads as the
/// state it is waiting for and cannot drift from the merged-PR glyph beside it
/// — the same reason `PRChipView.dotColor` reaches for that palette.
///
/// The whole capsule is the way out, so cancelling never requires hitting a
/// glyph-sized target. The leading icon carries that: `archivebox` at rest,
/// the app's symbol for archiving, swapping to an `xmark`
/// under the pointer to say what a click will do before it lands. The container
/// carries the accessibility element, so its default action performs the same
/// cancel for anyone activating the chip rather than clicking it.
///
/// ## Why this does not reuse `PRChipView`'s icon slot
///
/// `PRChipView` grew a hover-swapped icon slot in the same bar, and the two
/// share exactly one rule — a fixed square holding both glyphs, so a chip is
/// the same width hovered as at rest. Everything else that slot carries exists
/// to arbitrate between **two sibling click targets**: `untrackHitSide`'s
/// transparent overlay, the `zIndex(1)` that wins the hit test against the
/// number's leading padding, `iconTextGap` applied as padding so the gap
/// belongs to the open target, and `iconSlotLabel`, which derives the slot's
/// *action* from the same flag as its *glyph* so a drawn dot can never untrack.
///
/// This chip has one target and one action. The glyph announces the cancel; it
/// does not own it, so a stale `isHovering` can only draw the wrong symbol,
/// never perform the wrong gesture — the hazard that machinery is there to
/// close cannot arise here. Adopting it would add three constants and an
/// overlay that resolve an ambiguity this chip does not have.
private struct AutoArchiveChipView: View {
    @Environment(AppState.self) var appState
    let worktreeID: UUID
    let chip: StatusBarView.AutoArchiveChip

    @State private var isHovering = false

    /// The fixed square `archivebox` and `xmark` share, named to match
    /// `StatusBarView.iconSlotSide(for:)` because it holds the same invariant: sized for
    /// the larger of the two glyphs, both centred, so the capsule cannot change
    /// width when the pointer crosses it.
    ///
    /// 11, not the 9 `PRChipView` uses for a dot-bearing chip, and the
    /// difference is not drift. That slot is sized to a 6pt status dot (12 on
    /// the queued chips that draw a bus); this one holds SF Symbols, so it
    /// takes the size the bar's other symbol slot already uses — `CopyableStatusText`
    /// frames its leading `GitBranchIcon` at 11×11 to match the caption text
    /// this bar is set in. Following the neighbour that hosts the same kind of
    /// glyph is what keeps the bar even.
    private static let iconSlotSide: CGFloat = 11

    /// Writes an explicit `false` override even when the arming came from the
    /// global default: the only reading of the gesture that survives the next
    /// default change.
    private func cancel() {
        Task { await appState.setAutoArchive(worktreeID: worktreeID, enabled: false) }
    }

    /// The capsule fill, resolved through the shared PR palette so it tracks
    /// whatever `.merged` is tuned to. The synthetic `PRStatus` exists only to
    /// reach that palette — the same trick, and the same reason, as
    /// `PRChipView.dotColor`.
    private var mergePurple: Color {
        PRStatusPresentation.make(
            for: PRStatus(number: 0, url: "", state: .merged)
        )?.color ?? .purple
    }

    var body: some View {
        HStack(spacing: 4) {
            // `archivebox` and `xmark` are different widths, so a slot that
            // hugged the symbol would shove the label sideways every time the
            // pointer crossed the capsule — see `iconSlotSide`. `.small` keeps
            // the boxier `archivebox` inside the slot while both symbols still
            // read at this size. The swap is deliberately instant — the chip is
            // a cancel affordance, and the glyph has to answer "what does a
            // click do" the moment the pointer lands, not a beat later.
            Image(systemName: isHovering ? "xmark" : "archivebox")
                .imageScale(.small)
                .frame(width: Self.iconSlotSide, height: Self.iconSlotSide)
                .animation(nil, value: isHovering)
            // `lineLimit(1)` for the same reason the status items beside it
            // carry it — `CopyableStatusText`, `PRChipView`, the `+N` menu,
            // `ParkedPromptStatusItem`: the bar is one line tall, so a squeeze
            // has to truncate the label rather than wrap it and grow the bar.
            Text(chip.label)
                .lineLimit(1)
        }
        .font(.caption)
        .fontWeight(.semibold)
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(mergePurple, in: Capsule())
        // The capsule, padding included, is one click target — the icon is
        // where the cancel is *announced*, not the only place it can be aimed.
        .contentShape(Capsule())
        .help(chip.tooltip)
        .modifier(StatusBarHoverAffordance(isHovering: $isHovering))
        .onTapGesture(perform: cancel)
        .accessibilityElement()
        .accessibilityLabel(chip.accessibilityLabel)
        .accessibilityHint(chip.tooltip)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { cancel() }
    }
}

/// The branch control, shared by the local and remote clusters so a remote
/// lane's live branch renders exactly as a local row's branch does.
private struct BranchStatusText: View {
    let branch: String

    var body: some View {
        CopyableStatusText(
            icon: GitBranchIcon(),
            text: branch,
            copyValue: branch,
            truncation: .tail,
            tooltip: "Click to copy branch \(branch)",
            confirmation: "Copied branch"
        )
    }
}

/// A deliberately chrome-less status-bar label that copies `copyValue` on
/// click. It carries no button styling — the hover underline plus pointing-hand
/// cursor are the whole affordance, and the toast is what confirms the copy
/// landed (the label itself is too small to flash a "Copied" state legibly).
private struct CopyableStatusText: View {
    @Environment(AppState.self) var appState

    /// Optional leading glyph naming what the value is. Part of the same click
    /// target and hover affordance as the text.
    var icon: GitBranchIcon?
    let text: String
    let copyValue: String
    let truncation: Text.TruncationMode
    let tooltip: String
    let confirmation: String

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                // Sized to the caption text this bar is set in; the glyph's
                // own grid has generous padding, so it optically matches.
                icon.frame(width: 11, height: 11)
            }
            Text(text)
                .lineLimit(1)
                .truncationMode(truncation)
                .underline(isHovering)
        }
            .foregroundStyle(.secondary)
            // Makes the icon and the gap beside it part of the click target,
            // not just the glyphs.
            .contentShape(Rectangle())
            .help(tooltip)
            .modifier(StatusBarHoverAffordance(isHovering: $isHovering))
            .onTapGesture {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyValue, forType: .string)
                appState.showTransientToast(confirmation, style: .success)
            }
            .accessibilityElement()
            .accessibilityLabel(text)
            .accessibilityHint(tooltip)
            .accessibilityAddTraits(.isButton)
    }
}
