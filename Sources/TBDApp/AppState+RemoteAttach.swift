import Foundation
import os
import TBDShared

private let remoteAttachLogger = Logger(subsystem: "com.tbd.app", category: "remoteAttach")

/// Wiring between `RemoteAttachLifecycle`'s pure decision and live
/// `AppState` state — see that type's doc comment for the policy itself.
/// The direct mutators (`touchAttachedRemoteSession`,
/// `markRemoteSessionDetached`, `reattachRemoteSession`,
/// `clearRemoteSessionDetachedFlag`, `pruneRemoteAttachState`) live in
/// `AppState.swift` itself, next to the `private(set)` stored properties
/// they mutate (Swift's `private` access control is file-scoped, not
/// type-scoped) — this file only computes read-only inputs/outputs.
extension AppState {
    /// Sessions eligible for a requested attachment: present in the daemon's
    /// mirror, not `gone`, not exited, not `dismissed`, whose provider
    /// declares the `attach` capability, and whose provider is not
    /// `.needsAuth`. A session that exits while attached leaves this set, so
    /// the pager tears its child down (exit callback suppressed) and no
    /// reconnect path re-attaches it.
    ///
    /// The health check covers `.needsAuth` and NOTHING else, and the
    /// asymmetry is deliberate:
    ///
    /// - `.needsAuth` means the provider itself cannot authenticate, so a
    ///   fresh `attach` dies on connect — the contract's auth-needed section
    ///   says a caller SHOULD NOT spawn new `attach` processes in that state.
    ///   `pendingReconnectBlockedSelections` can't cover this on its own
    ///   because it only ever inspects selections that ALREADY have a
    ///   pending entry, i.e. ones that have already burned a doomed attach;
    ///   a never-attached session under an already-unhealthy provider would
    ///   sail straight past it.
    /// - `.stale` and `.error` deliberately do NOT block. Both describe a
    ///   failing `list` — an unreachable or misbehaving CONTROL path — which
    ///   says nothing about whether `attach` can connect, and `.stale` in
    ///   particular is ordinary transport flake. Blocking on them would turn
    ///   one bad poll into "you can't open your sessions".
    ///
    /// Reuses `RemoteSessionDetailGates.canAttach` — the
    /// exact same gate that decides whether the detail pane shows the attach
    /// terminal at all — so a provider without the capability, or a gone or
    /// exited session, can never end up attach-eligible here while simultaneously
    /// having no attach pane to show it in (the two must never disagree). The `dismissed` exclusion is
    /// separate: it mirrors `usableEntryIndex`'s navigation-staleness
    /// predicate (`AppState+Navigation.swift`), which excludes `dismissed`
    /// but keeps `gone`. Currently unreachable in practice — Dismiss is only
    /// offered on `gone` rows, and `gone` alone already blocks eligibility
    /// above — but kept explicit so the two predicates can't silently drift
    /// if Dismiss is ever offered on a live row.
    var attachEligibleRemoteSelections: Set<RemoteSessionSelection> {
        Set(remoteSessions.compactMap { session -> RemoteSessionSelection? in
            guard !session.dismissed else { return nil }
            let provider = remoteProviders.first { $0.config.name == session.provider }
            guard provider?.health != .needsAuth else { return nil }
            let capabilities = provider?.describe?.capabilities ?? []
            guard RemoteSessionDetailGates.canAttach(
                capabilities: capabilities, gone: session.gone, exited: session.payload.state == .exited)
            else {
                return nil
            }
            return RemoteSessionSelection(provider: session.provider, sessionID: session.payload.id)
        })
    }

    /// Whether selecting `selection` would show a live attached terminal in
    /// its pane: the same predicate `attachedRemoteSelections` applies to the
    /// selected session (attachment already requested, eligible, not
    /// explicitly detached, not blocked on reconnect backoff). A plain
    /// selection only browses, so a session with no attachment request
    /// never attaches merely by being selected. The sidebar context menu
    /// uses it to offer Send Text… exactly where the pane will carry a send
    /// footer.
    func remoteSessionAttachesWhenSelected(_ selection: RemoteSessionSelection, now: Date = Date()) -> Bool {
        guard recentlyAttachedRemoteSessions.contains(selection) else { return false }
        return RemoteAttachLifecycle.attachedSelections(
            selected: selection,
            recentlyViewed: [],
            eligible: attachEligibleRemoteSelections,
            explicitlyDetached: Set(explicitlyDetachedRemoteSessions.keys),
            pendingReconnect: pendingReconnectBlockedSelections(now: now),
            cap: 0
        ).contains(selection)
    }

    /// Whether the app's OWN bookkeeping already says `selection`'s last
    /// attach ended because the provider couldn't authenticate — the local
    /// half of the auth CTA's gate (`RemoteProviderAuthPresentation.make`'s
    /// `localAuthExit`), independent of the daemon round trip that publishes
    /// provider health.
    ///
    /// Reads the pending-reconnect entry rather than
    /// `explicitlyDetachedRemoteSessions`: `markRemoteSessionDetached` routes
    /// every non-clean class to the former, and the latter holds only clean
    /// exits, which are never auth by construction.
    func remoteSessionHasLocalAuthExit(_ selection: RemoteSessionSelection) -> Bool {
        RemoteAttachExitClass.classify(
            exitCode: pendingReconnectRemoteSessions[selection]?.exitCode) == .authNeeded
    }

    /// Tells the daemon the exit code of an `attach` process the APP spawned,
    /// so an auth-class exit can move provider health without waiting for the
    /// next 60s `list` poll to independently rediscover it. Fire-and-forget:
    /// the daemon's own poll remains the authoritative path, so a failed
    /// report costs freshness, never correctness — it's logged, never
    /// surfaced.
    ///
    /// `nil` exit codes are never reported: there is nothing to classify.
    func reportRemoteAttachExit(_ selection: RemoteSessionSelection, exitCode: Int32?) {
        guard let exitCode else { return }
        let report = remoteAttachExitReporter
        Task {
            do {
                try await report(selection.provider, selection.sessionID, exitCode)
            } catch {
                remoteAttachLogger.debug(
                    """
                    reportRemoteAttachExit failed for \(selection.provider, privacy: .public)/\
                    \(selection.sessionID, privacy: .public): \(error, privacy: .public)
                    """)
            }
        }
    }

    /// Pending-reconnect selections that are STILL blocked as of `now` —
    /// `RemoteReconnectPolicy.isBlocked` evaluated against each entry's
    /// provider's CURRENT health. A selection falls out of this set — and
    /// thus becomes attachable again — once its provider's health
    /// republishes as `.ok` at or after this entry's backoff window. In
    /// production this is always driven by the app's existing provider
    /// poll/publish cycle (`refreshRemote()`, ~60s or push `events`), never
    /// a dedicated timer: every time `remoteProviders` republishes, SwiftUI
    /// re-evaluates whatever reads `attachedRemoteSelections`, which
    /// recomputes this set against the current wall clock. A selection
    /// whose provider is no longer in `remoteProviders` at all is treated as
    /// unhealthy (`.error`) rather than silently un-blocking — an
    /// unregistered/vanished provider is never a "recovered" one.
    ///
    /// Takes `now` explicitly (rather than reading `Date()` internally) so
    /// tests can assert the exact instant backoff elapses without a real
    /// wall-clock sleep — see `attachedRemoteSelections(now:)`.
    func pendingReconnectBlockedSelections(now: Date) -> Set<RemoteSessionSelection> {
        Set(pendingReconnectRemoteSessions.compactMap { selection, pending -> RemoteSessionSelection? in
            let health = remoteProviders.first { $0.config.name == selection.provider }?.health ?? .error
            return RemoteReconnectPolicy.isBlocked(pending, providerHealth: health, now: now) ? selection : nil
        })
    }

    /// `pendingReconnectBlockedSelections(now:)` evaluated at the current
    /// wall clock — what production code (`attachedRemoteSelections`) uses.
    var pendingReconnectBlockedSelections: Set<RemoteSessionSelection> {
        pendingReconnectBlockedSelections(now: Date())
    }

    /// The remote-session selections that should have a live attach
    /// terminal at `now` — the testable core of `attachedRemoteSelections`.
    /// Protects the current selection only if the user already requested an
    /// attachment. Browsing a new session must not add it to the mount set.
    /// Existing connection intent retains eligibility, detach and reconnect
    /// handling, including automatic recovery after a transport failure.
    func attachedRemoteSelections(now: Date) -> [RemoteSessionSelection] {
        let requestedSelection = selectedRemoteSession.flatMap { selection in
            recentlyAttachedRemoteSessions.contains(selection) ? selection : nil
        }
        return RemoteAttachLifecycle.attachedSelections(
            selected: requestedSelection,
            recentlyViewed: recentlyAttachedRemoteSessions,
            eligible: attachEligibleRemoteSelections,
            explicitlyDetached: Set(explicitlyDetachedRemoteSessions.keys),
            pendingReconnect: pendingReconnectBlockedSelections(now: now),
            cap: remoteAttachKeepAliveLimit
        )
    }

    /// The remote-session selections that should have a live attach
    /// terminal right now — what `RemoteAttachPager` mounts. Computed fresh
    /// on every read (like `keepAliveWorktreeIDs`), so it always reflects
    /// the current selection, mirror, detach-flag, and reconnect-backoff
    /// state without needing an explicit recompute call anywhere.
    var attachedRemoteSelections: [RemoteSessionSelection] {
        attachedRemoteSelections(now: Date())
    }

    /// Whether `selection` is attached: it is in `attachedRemoteSelections`,
    /// the set `RemoteAttachPager` mounts. This is the one meaning of
    /// "attached" for remote sessions — the toolbar's Reconnect button, the
    /// detail pane's attach slot and the transcript gates all read it. A
    /// session that exits, goes gone, is dismissed, or whose provider needs
    /// sign-in leaves eligibility and so stops being attached.
    func remoteSessionIsAttached(_ selection: RemoteSessionSelection) -> Bool {
        attachedRemoteSelections.contains(selection)
    }

    /// `attachedRemoteSelections` paired with each selection's restart
    /// generation — the identities `RemoteAttachPager` mounts its tab items
    /// under. A `reconnectRemoteSession` bump changes a selection's key, which
    /// is what makes the pager tear the old `attach` child down and spawn a
    /// fresh one.
    var attachedRemoteMountKeys: [RemoteAttachMountKey] {
        attachedRemoteSelections.map {
            RemoteAttachMountKey(selection: $0, generation: remoteAttachGeneration(for: $0))
        }
    }

    /// Which selection the persistently-mounted remote-session detail host
    /// (`DetailSectionHostPager`'s `.remote` tab, via `RemoteSessionHostSlot`)
    /// should currently render its chrome for: the active selection when
    /// one exists, otherwise the most-recent attachment request — so
    /// the host still has SOME concrete session to describe while the user
    /// is elsewhere (`RemoteSessionDetailView.selection` is non-optional,
    /// and the host stays mounted, just hidden, across that excursion
    /// specifically so `RemoteAttachPager`'s live connections survive it).
    /// `nil` when no remote session is selected and none has requested an
    /// attachment. Which stale session an invisible host's chrome technically
    /// describes never matters for correctness — visibility is separately
    /// gated on `selectedRemoteSession` itself, not this value.
    var remoteSessionHostSelection: RemoteSessionSelection? {
        selectedRemoteSession ?? recentlyAttachedRemoteSessions.first
    }

    /// Re-attaches after a network path change or a wake from sleep — the
    /// events that most often kill a transport whose `attach` child never
    /// exits (#884). Design:
    /// `docs/specs/2026-09-21-remote-attach-network-recovery-design.md`.
    ///
    /// The bug this exists for is invisible by construction: the contract
    /// makes the child's exit the only viewer-side signal and forbids parsing
    /// its bytes, so a child still running on a dead socket looks exactly
    /// like an idle session, forever. Nothing here infers anything from
    /// output; it acts on the external event instead.
    ///
    /// Three effects, in order:
    ///
    /// 1. **Restart the children that predate the change.** Every attached
    ///    selection whose child has a recorded start time BEFORE `change.at`
    ///    gets a fresh generation, which the pager turns into a kill and
    ///    re-exec. A child with no recorded start has not spawned yet and
    ///    will spawn on the new path; a child started at or after `change.at`
    ///    is already on it. Both are skipped, so a burst costs no spawn it
    ///    does not need. The session survives a restart untouched — its state
    ///    lives on the provider, and `attach` is required to be targeted and
    ///    idempotent — so the whole cost of an unnecessary one falls on the
    ///    viewer, and it differs by whether the pane is on screen. A displayed
    ///    pane repaints and loses its local scrollback. A pane that is NOT
    ///    displayed — a warm background attach, or every remote pane while a
    ///    local worktree is showing — drops its connection now and reconnects
    ///    only when it is next shown: the replacement child spawns from
    ///    the terminal view's `onReady`, which fires from `layout()` the first
    ///    time the view has non-zero bounds, and an `NSTabViewController`
    ///    genuinely detaches an unselected tab's content view (`window ==
    ///    nil`) — both in `RemoteAttachPager`, between remote panes, and in
    ///    `DetailSectionHostPager`, across an excursion to a worktree. That is
    ///    the mechanism the automatic re-admission path already runs on: a
    ///    background selection readmitted when its backoff elapses also gets a
    ///    fresh tab item that waits for layout before it spawns anything. The
    ///    restart changes nothing about it. Each restart is a
    ///    plain `reconnectRemoteSession`; see
    ///    `restartRemoteAttachChildren(startedBefore:)` for why this automatic
    ///    path drops a live child's leftover pending entry exactly as the
    ///    manual Reconnect does, and why the recency order is restored after.
    /// 2. **Expire stale backoff.** Every pending-reconnect entry still
    ///    waiting whose failure PREDATES `change.at` has its deadline pulled
    ///    back to it: a network change is exactly what makes an earlier
    ///    transport failure stale, and a session that failed while the network
    ///    was down would otherwise sit out up to 300 seconds after it came
    ///    back. A failure that landed after the change keeps its cool-off —
    ///    it already met the new path. `attempts` and the provider-health gate
    ///    both survive untouched — see `expireRemoteReconnectBackoff(at:)`.
    /// 3. **Re-evaluate now, with no timer and no RPC.**
    ///    `attachedRemoteSelections` is computed on every read, so it re-runs
    ///    only when some property that computation reads notifies its
    ///    observers — and neither effect above is guaranteed to be one: a
    ///    change that restarts nothing and expires nothing writes nothing.
    ///    What guarantees the notification is the restore of
    ///    `recentlyAttachedRemoteSessions` at the end of
    ///    `restartRemoteAttachChildren(startedBefore:)`, which is
    ///    unconditional and fires even when the order it writes back is
    ///    identical — see the comment at that write for why it is neither
    ///    guarded by an equality check nor written as a whole-property
    ///    assignment. So `RemoteAttachPager` re-mounts on the next render
    ///    rather than on the next ~60 s provider republish.
    func handleNetworkChange(_ change: RemoteAttachNetworkChange) {
        let restarted = restartRemoteAttachChildren(startedBefore: change.at)
        let cleared = expireRemoteReconnectBackoff(at: change.at)

        let triggers = change.triggers.map(\.rawValue).joined(separator: "+")
        let previous = change.previous?.description ?? "none"
        let current = change.current?.description ?? "none"
        remoteAttachLogger.info(
            """
            network change (\(triggers, privacy: .public)): \(previous, privacy: .public) -> \
            \(current, privacy: .public); restarted \(restarted, privacy: .public) attach(es), \
            cleared backoff on \(cleared, privacy: .public)
            """)
    }
}

/// The identity of one mounted attach terminal in `RemoteAttachPager`: the
/// session plus the restart generation it was spawned under. Two keys for the
/// same selection but different generations are different terminals, so a
/// generation bump replaces the pane's `attach` child rather than reusing it.
struct RemoteAttachMountKey: Hashable {
    let selection: RemoteSessionSelection
    let generation: Int
}
