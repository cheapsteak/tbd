import Clocks
import DaemonTestSupport
import Foundation
import GRDB
import Testing
import os

import TestSupport

@testable import TBDDaemonLib
@testable import TBDShared
import TBDKernel

/// The local roster — the outbound half of remote peer messaging
/// (`docs/specs/2026-08-29-remote-peer-messaging-design.md` § "The local
/// roster").
///
/// **Nothing here goes near `~/.claude`.** Every `RosterWatcher` is constructed
/// with an explicit registry directory under `FileManager.temporaryDirectory`,
/// which is the only way to construct one: the type has no initializer that
/// resolves a path and no static helper that builds one out of `$HOME`, so a
/// test cannot reach the developer's real registry by forgetting to inject
/// something. Process liveness is injected too — no test signals, probes or
/// depends on a real pid.

// MARK: - Fixtures

/// The instant a live session in these tests started.
private let liveStartedAt = Date(timeIntervalSince1970: 1_788_041_277)

/// What a **record** claims for that instant: `ctime(3)`'s *layout* — with the
/// day of month space-padded to two columns — rendered in **UTC**, which is
/// what Claude Code writes.
private let recordedProcStart = "Sat Aug 29 22:07:57 2026"

/// What the **kernel lookup** answers for the same live pid, rendered by the
/// production formatter rather than typed out beside the literal above.
///
/// The two sides of the comparison are deliberately produced differently. Every
/// admission here turns on `record.procStart == procStartForPID(pid)`, and
/// feeding one literal into both sides makes that a comparison of a value with
/// itself: it agrees in every zone, on every machine, whatever the formatter
/// does. That is exactly why a real bug shipped green through this suite —
/// `ProcessStartTime.format` rendered `ctime_r`'s *local* time while Claude
/// Code writes UTC, so on a machine at `-0400` all 12 live records disagreed by
/// the offset and every live session was classified as a recycled-pid ghost.
/// With the lookup side coming from production code, a zone regression reddens
/// this suite instead of passing it.
private let liveProcStart = ProcessStartTime.format(liveStartedAt) ?? "unrenderable"

private let repoA = UUID()
private let repoB = UUID()

/// The terminal row the default fixture session runs in. Fixed rather than
/// random so an assertion can spell out the announced name, whose
/// discriminator is this id's first eight characters. A test that adds a
/// second session gives it a terminal of its own, as a real second session has.
private let fixtureTerminalID = UUID(uuidString: "5A1B2C3D-7E8F-4A0B-9C1D-2E3F4A5B6C7D")!

private func spawnedSession(
    repoID: UUID = repoA,
    displayName: String = "useful-swallow",
    claudeSessionID: String? = "4E12DD65-92B8-4D8E-9920-214C6553FC63",
    terminalID: UUID = fixtureTerminalID,
    permissionClass: ShadowPeerPermissionClass? = .bypass
) -> TBDSpawnedSession {
    TBDSpawnedSession(
        worktreeID: UUID(),
        repoID: repoID,
        terminalID: terminalID,
        displayName: displayName,
        claudeSessionID: claudeSessionID,
        permissionClass: permissionClass)
}

/// A handle registry that records the repository and permission class each
/// registration carried, so a test can see what the roster vouched for.
private actor ClassRecordingHandleRegistry: LocalPeerHandleRegistry {
    private(set) var classesBySocket: [String: ShadowPeerPermissionClass?] = [:]
    private(set) var reposBySocket: [String: UUID?] = [:]

    func handle(
        forLocalPeerAt socketPath: String, name: String, repoID: UUID?,
        permissionClass: ShadowPeerPermissionClass?
    ) async -> String {
        classesBySocket[socketPath] = permissionClass
        reposBySocket[socketPath] = repoID
        return "h-\(socketPath)"
    }

    func withdrawLocalPeer(at socketPath: String) async -> String? { nil }
}

/// One registry record, as a dictionary, so a test can leave a key out the way
/// a real registry does. The census in
/// `docs/research/2026-08-29-cross-machine-messaging/findings.md` found
/// `status` on 83 of 84 records, `version` on 83, `tmux` on 80 and `pidDomain`
/// on 63 — absence is ordinary here, not damage.
private func registryRecord(
    sessionID: String? = "4E12DD65-92B8-4D8E-9920-214C6553FC63",
    cwd: String? = "/tmp/tbd-roster-fixture/useful-swallow",
    socket: String? = "/tmp/cc-socks/4242.sock",
    peerProtocol: Int? = 1,
    status: String? = "busy",
    tmux: String? = "main:@3541.%3541",
    procStart: String? = recordedProcStart,
    version: String? = "2.1.251"
) -> [String: Any] {
    var fields: [String: Any] = [
        "startedAt": 1_788_041_297_648,
        "peerFeatures": ["notify_idle"],
        "kind": "interactive",
        "entrypoint": "cli",
        "name": "useful-swallow",
        "nameSince": 1_788_041_297_648,
    ]
    if let sessionID { fields["sessionId"] = sessionID }
    if let cwd { fields["cwd"] = cwd }
    if let socket { fields["messagingSocketPath"] = socket }
    if let peerProtocol { fields["peerProtocol"] = peerProtocol }
    if let status { fields["status"] = status }
    if let tmux { fields["tmux"] = tmux }
    if let procStart { fields["procStart"] = procStart }
    if let version { fields["version"] = version }
    return fields
}

private func write(_ fields: [String: Any], pid: pid_t, in directory: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    try data.write(to: directory.appendingPathComponent("\(pid).json"))
}

private func remove(pid: pid_t, in directory: URL) throws {
    try FileManager.default.removeItem(at: directory.appendingPathComponent("\(pid).json"))
}

private func withRegistry(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("tbd-roster-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
}

/// TBD's own bookkeeping, injected. An actor because two tests change what TBD
/// knows between scans.
private actor FakeSessionDirectory: LocalSessionDirectory {
    private var sessions: [TBDSpawnedSession]

    init(_ sessions: [TBDSpawnedSession]) {
        self.sessions = sessions
    }

    func spawnedSessions() async -> [TBDSpawnedSession] { sessions }

    /// Replace what the directory reports, the way a wake rewrites a row's
    /// pane.
    func replace(_ sessions: [TBDSpawnedSession]) { self.sessions = sessions }
}

/// Everything one link was told, in order.
private actor FrameSink {
    private(set) var frames: [PeerBridgeFrame] = []

    func append(_ frame: PeerBridgeFrame) { frames.append(frame) }

    /// Drain, so a test can assert on "what the second scan sent" rather than
    /// on a growing transcript.
    func drain() -> [PeerBridgeFrame] {
        defer { frames = [] }
        return frames
    }
}

private func link(
    repoID: UUID = repoA,
    peerProtocol: Int = 1,
    handles: any LocalPeerHandleRegistry = MemoizingLocalPeerHandleRegistry(),
    sink: FrameSink
) -> RosterLinkRegistration {
    RosterLinkRegistration(
        id: UUID(), repoID: repoID, peerProtocol: peerProtocol, handles: handles
    ) { frame in
        await sink.append(frame)
    }
}

private func peers(_ frames: [PeerBridgeFrame]) -> [PeerBridgePeer] {
    frames.compactMap { frame -> PeerBridgePeer? in
        guard case .peer(let peer) = frame else { return nil }
        return peer
    }
}

private func goneHandles(_ frames: [PeerBridgeFrame]) -> [String] {
    frames.compactMap { frame -> String? in
        guard case .peerGone(let handle) = frame else { return nil }
        return handle
    }
}

/// A watcher wired for a test: an explicit directory, injected bookkeeping, and
/// a pid liveness function that answers for `livePIDs` and nothing else.
private func watcher(
    directory: URL,
    sessions: FakeSessionDirectory,
    origin: String = "laptop",
    livePIDs: [pid_t: String] = [4242: liveProcStart, 4343: liveProcStart],
    clock: any Clock<Duration> = ContinuousClock()
) -> RosterWatcher {
    RosterWatcher(
        sessionsDirectory: directory,
        sessions: sessions,
        origin: origin,
        interval: .seconds(2),
        procStartForPID: { livePIDs[$0] },
        clock: clock)
}

// MARK: - Appearing, changing, going

@Suite("Roster watcher — announcements")
struct RosterWatcherAnnouncementTests {
    /// The session's permission class and repository reach the handle
    /// registry — the table an inbound frame is stamped and scoped from — for
    /// a vouched session and an unvouched one alike. Neither goes on the
    /// `peer` line: it is pinned whole, so a field added to carry either would
    /// break the equality.
    @Test(arguments: [ShadowPeerPermissionClass?.some(.bypass), .some(.prompting), .none])
    func theSessionsPermissionClassReachesTheHandleRegistry(
        permissionClass: ShadowPeerPermissionClass?
    ) async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = ClassRecordingHandleRegistry()
            let subject = watcher(
                directory: directory,
                sessions: FakeSessionDirectory([
                    spawnedSession(permissionClass: permissionClass)
                ]))
            await subject.addLink(link(handles: handles, sink: sink))

            let recorded = await handles.classesBySocket
            #expect(recorded.count == 1)
            #expect(recorded.values.first == .some(permissionClass))
            #expect(await handles.reposBySocket.values.first == .some(repoA))

            let socket = try #require(recorded.keys.first)
            #expect(peers(await sink.drain()) == [PeerBridgePeer(
                handle: "h-\(socket)", name: "laptop:useful-swallow 5A1B2C3D",
                status: "busy", peerProtocol: 1)])
        }
    }

    /// A session appearing produces a `peer` line, complete rather than
    /// partial, named `<origin>:<display name> <terminal short id>` with the
    /// terminal discriminator always present.
    @Test func aSessionAppearingIsAnnouncedAsAPeer() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            let announced = peers(await sink.drain())
            #expect(announced.count == 1)
            let peer = try #require(announced.first)
            #expect(peer.name == "laptop:useful-swallow 5A1B2C3D")
            #expect(peer.status == "busy")
            #expect(peer.peerProtocol == 1)
        }
    }

    /// The handle is opaque, and the socket path stays in the registry that
    /// minted it — which in production is the same table that resolves an
    /// inbound frame, so this is the boundary rather than a lookup.
    @Test func theAnnouncedHandleIsNotASocketPath() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = MemoizingLocalPeerHandleRegistry()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(handles: handles, sink: sink))

            let peer = try #require(peers(await sink.drain()).first)
            #expect(!peer.handle.contains("/"))
            #expect(!peer.handle.contains(".sock"))
            #expect(await handles.socketPath(forHandle: peer.handle) == "/tmp/cc-socks/4242.sock")
            #expect(await handles.socketPath(forHandle: "handle-nobody-minted") == nil)
        }
    }

    /// A session exiting produces `peer-gone` for the handle it was announced
    /// under.
    @Test func aSessionExitingIsAnnouncedGone() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = MemoizingLocalPeerHandleRegistry()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(handles: handles, sink: sink))
            let handle = try #require(peers(await sink.drain()).first?.handle)

            try remove(pid: 4242, in: directory)
            await subject.refresh()

            #expect(goneHandles(await sink.drain()) == [handle])
            // The handle is withdrawn from the table too, so a frame still
            // addressed to it resolves to nothing rather than to a dead socket.
            #expect(await handles.socketPath(forHandle: handle) == nil)
            #expect(await subject.currentEntries().isEmpty)
        }
    }

    /// A status change produces an updated `peer` under the **same** handle —
    /// not a gone-then-new pair, which would republish the session under a new
    /// identity every time it went from idle to busy.
    @Test func aStatusChangeReannouncesTheSamePeer() async throws {
        try await withRegistry { directory in
            try write(registryRecord(status: "busy"), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))
            let first = try #require(peers(await sink.drain()).first)

            try write(registryRecord(status: "idle"), pid: 4242, in: directory)
            await subject.refresh()

            let frames = await sink.drain()
            #expect(goneHandles(frames).isEmpty)
            let second = try #require(peers(frames).first)
            #expect(second.handle == first.handle)
            #expect(second.status == "idle")
        }
    }

    /// A scan that changes nothing says nothing. `peer` is idempotent, so a
    /// watcher that re-announced every tick would be correct and useless.
    @Test func anUnchangedRosterIsNotReannounced() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))
            #expect(await sink.drain().count == 1)

            await subject.refresh()
            #expect(await sink.drain().isEmpty)
        }
    }

    /// A link registered after the roster already exists is told the whole
    /// roster, which is the design's resync rule: the far side unlinks every
    /// shadow when a stream ends, so a fresh `hello` re-announces from scratch.
    @Test func aLinkRegisteredLaterIsAnnouncedTheWholeRoster() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.refresh()

            let sink = FrameSink()
            await subject.addLink(link(sink: sink))
            #expect(peers(await sink.drain()).count == 1)
        }
    }
}

// MARK: - Scoping

@Suite("Roster watcher — scoping")
struct RosterWatcherScopingTests {
    /// Only TBD-spawned sessions are mirrored — never a plain-terminal
    /// `claude`, never another profile's. The record here is a perfectly valid
    /// live session that TBD's own bookkeeping does not know: no captured
    /// session id matches it.
    @Test func aSessionTBDDidNotSpawnIsNeverAnnounced() async throws {
        try await withRegistry { directory in
            try write(
                registryRecord(
                    sessionID: "AAAAAAAA-0000-0000-0000-000000000000",
                    cwd: "/Users/somebody/personal-project",
                    tmux: "main:@7.%7"),
                pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            #expect(await subject.lastScanReport().skippedNotTBDSpawned == 1)
            #expect(await subject.lastScanReport().admitted == 0)
        }
    }

    /// A session is announced only to a link whose remote session resolves to
    /// the same repository. Both scoping rules are enforced at the point of
    /// announcement, so this is the place to assert it.
    @Test func aSessionInAnotherRepoIsNotAnnouncedToThisLink() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            try write(
                registryRecord(
                    sessionID: "BBBBBBBB-0000-0000-0000-000000000000",
                    cwd: "/tmp/tbd-roster-fixture/other-repo-worktree",
                    socket: "/tmp/cc-socks/4343.sock",
                    tmux: "main:@99.%99"),
                pid: 4343, in: directory)

            let sessions = FakeSessionDirectory([
                spawnedSession(),
                spawnedSession(
                    repoID: repoB,
                    displayName: "other-repo-worktree",
                    claudeSessionID: "BBBBBBBB-0000-0000-0000-000000000000",
                    terminalID: UUID()),
            ])
            let sink = FrameSink()
            let subject = watcher(directory: directory, sessions: sessions)
            await subject.addLink(link(repoID: repoA, sink: sink))

            let announced = peers(await sink.drain())
            #expect(announced.map(\.name) == ["laptop:useful-swallow 5A1B2C3D"])
            // Both sessions are on the roster; only one is on this link.
            #expect(await subject.currentEntries().count == 2)
        }
    }

    /// A session speaking a protocol the link did not negotiate is not
    /// announced on it: the far side would publish a shadow it could not talk
    /// to.
    @Test func aSessionOnAnotherPeerProtocolIsNotAnnounced() async throws {
        try await withRegistry { directory in
            try write(registryRecord(peerProtocol: 2), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(peerProtocol: 1, sink: sink))

            #expect(await sink.drain().isEmpty)
        }
    }

    /// The session id is the only join. A session whose `SessionStart` hook
    /// never gave TBD a session id is not announced, even when the record's
    /// `cwd` is that terminal's worktree and its `tmux` names that terminal's
    /// pane: a directory holds TBD's sessions and the user's alike, and TBD no
    /// longer reads tmux coordinates.
    @Test func aSessionWithNoCapturedSessionIDIsNotAnnounced() async throws {
        try await withRegistry { directory in
            try write(registryRecord(tmux: "main:@3541.%3541"), pid: 4242, in: directory)
            let sessions = FakeSessionDirectory([spawnedSession(claudeSessionID: nil)])
            let sink = FrameSink()
            let subject = watcher(directory: directory, sessions: sessions)
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            #expect(await subject.lastScanReport().skippedNotTBDSpawned == 1)
            #expect(await subject.lastScanReport().admitted == 0)
        }
    }
}

// MARK: - A registry is somebody else's format

@Suite("Roster watcher — tolerating the registry")
struct RosterWatcherToleranceTests {
    /// A record missing the keys that are not universal — `status`, `version`,
    /// `tmux`, `pidDomain` — is handled, not dropped and not fatal. The session
    /// is announced, with a status word that is deliberately outside Claude
    /// Code's own vocabulary so it reads as "nobody said" rather than as a
    /// fact.
    @Test func aRecordMissingNonUniversalKeysIsStillAnnounced() async throws {
        try await withRegistry { directory in
            try write(
                registryRecord(status: nil, tmux: nil, version: nil), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            let peer = try #require(peers(await sink.drain()).first)
            #expect(peer.status == LocalPeerRegistryRecord.unknownStatus)
            #expect(peer.status != "idle")
            #expect(peer.name == "laptop:useful-swallow 5A1B2C3D")
        }
    }

    /// A malformed record is skipped, counted, and does not take the scan down
    /// with it: the good record beside it is announced in the same pass.
    @Test func aMalformedRecordIsSkippedWithoutKillingTheScan() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            try Data("{ this is not json".utf8)
                .write(to: directory.appendingPathComponent("4343.json"))

            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            #expect(peers(await sink.drain()).count == 1)
            let report = await subject.lastScanReport()
            #expect(report.skippedMalformed == 1)
            #expect(report.admitted == 1)
            #expect(report.recordsSeen == 2)
            #expect(report.isDegraded)
        }
    }

    /// A record with no socket path or no peer protocol cannot be announced —
    /// there is nothing to address it by and no protocol to claim for it — so
    /// it is counted as incomplete rather than guessed at.
    @Test func aRecordWithNoSocketOrProtocolIsCountedIncomplete() async throws {
        try await withRegistry { directory in
            try write(registryRecord(socket: nil), pid: 4242, in: directory)
            try write(
                registryRecord(sessionID: "CCCCCCCC-0000-0000-0000-000000000000",
                               socket: "/tmp/cc-socks/4343.sock",
                               peerProtocol: nil),
                pid: 4343, in: directory)

            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            #expect(await subject.lastScanReport().skippedIncomplete == 2)
        }
    }

    /// Files that are not records are not records: the per-peer token file
    /// (`<pid>.<sha256>.key`), a write-temp, and a name that does not
    /// round-trip as an integer are all invisible to the scan — which is
    /// Claude Code's own loader rule, not a list of things to exclude.
    @Test func nonRecordFilesAreNotCountedAsRecords() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            for name in ["4242.abc123.key", ".4242.json.tmp", "0042.json", "notes.json"] {
                try Data("{}".utf8).write(to: directory.appendingPathComponent(name))
            }

            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.refresh()

            let report = await subject.lastScanReport()
            #expect(report.recordsSeen == 1)
            #expect(report.skippedMalformed == 0)
        }
    }

    /// A registry directory that cannot be listed is a **partial roster**, not
    /// an error: the profile-unification TBD does is best-effort, and a machine
    /// where no session has ever run has no such directory at all. It is
    /// reported and the scan returns.
    @Test func anAbsentRegistryDirectoryIsReportedNotThrown() async throws {
        try await withRegistry { directory in
            let missing = directory.appendingPathComponent("never-created", isDirectory: true)
            let sink = FrameSink()
            let subject = watcher(
                directory: missing, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            let report = await subject.lastScanReport()
            #expect(report.directoryUnreadable)
            #expect(report.recordsSeen == 0)
            #expect(report.isDegraded)
        }
    }
}

// MARK: - Liveness

@Suite("Roster watcher — liveness")
struct RosterWatcherLivenessTests {
    /// A record under a dead pid is not announced. Claude Code's reaper deletes
    /// these, but only when something runs `ListAgents`, so the roster cannot
    /// treat "the file is there" as "the session is alive".
    @Test func aRecordUnderADeadPIDIsNotAnnounced() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory,
                sessions: FakeSessionDirectory([spawnedSession()]),
                livePIDs: [:])
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            #expect(await subject.lastScanReport().skippedNotLive == 1)
        }
    }

    /// The recycled-pid ghost: the pid is alive, but it is a different process
    /// than the one that wrote the record. Claude Code's reaper checks pid
    /// liveness and nothing else — measured — so this record can sit there
    /// forever, and announcing it would publish a shadow pointing at a stranger.
    @Test func aRecycledPIDGhostIsNotAnnounced() async throws {
        try await withRegistry { directory in
            try write(
                registryRecord(procStart: "Fri Aug 28 17:20:19 2026"), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            #expect(await subject.lastScanReport().skippedNotLive == 1)
        }
    }

    /// A record that claims no start time at all is not announced either, and
    /// is counted incomplete rather than admitted on pid liveness alone. The
    /// pid here is live, and the session joins TBD's bookkeeping — everything
    /// the pre-fix guard looked at says yes. What is missing is the only fact
    /// that could separate this record from the ghost above: with no claimed
    /// start time there is nothing to compare the kernel's answer against, so
    /// admitting it would announce a real socket path on the strength of a
    /// number the kernel reissues after every exit.
    @Test func aRecordWithNoClaimedStartTimeIsNotAnnounced() async throws {
        try await withRegistry { directory in
            try write(registryRecord(procStart: nil), pid: 4242, in: directory)
            let sink = FrameSink()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(sink: sink))

            #expect(await sink.drain().isEmpty)
            let report = await subject.lastScanReport()
            #expect(report.admitted == 0)
            #expect(report.skippedIncomplete == 1)
            #expect(report.skippedNotLive == 0)
        }
    }

    /// The fixture's own contract, and the one assertion this suite could not
    /// make while a single literal was fed to both sides of every comparison:
    /// what a **record** claims and what the **kernel lookup** answers agree
    /// because `ProcessStartTime.format` renders UTC — the zone Claude Code
    /// writes — and not because they were typed out as the same string.
    ///
    /// Every admission above rides on this. A formatter that went back to
    /// `ctime_r`'s local time reds this test by name, and the rest of the suite
    /// with it, instead of passing everywhere and failing only on machines
    /// whose `TZ` is not UTC.
    @Test func theTwoSidesOfTheLivenessComparisonAgreeBecauseTheFormatterIsUTC() {
        #expect(liveProcStart == recordedProcStart)
    }
}

// MARK: - The tick

@Suite("Roster watcher — the tick", .clockDriven)
struct RosterWatcherTickTests {
    /// The poll interval is the injected clock's, and a session that appears
    /// between ticks is announced on the next one.
    ///
    /// The registry is written **after** the loop has armed its first sleep, so
    /// the opening scan provably cannot be what announced it.
    ///
    /// **On `EventDrivenTestClock`, because the loop is a scan-then-re-arm.**
    /// `run()` refreshes and then sleeps, so every arming is the far side of a
    /// completed scan — which is exactly what makes the ladder below readable:
    /// the arming this test waits for before writing proves the opening scan
    /// ran, and the arming it waits for after advancing proves the tick did.
    /// On `TestClock` those two facts can only be observed by polling
    /// `checkSuspension()`, whose `megaYield` is 20 serially-awaited
    /// background-QoS tasks — under the saturated fast pass that probe floods
    /// the cooperative pool with exactly the low-priority work the roster task
    /// needs a turn from, and starves the thing it is waiting for. The
    /// signature is "observed 1 clock advance" against a 45 s budget.
    @Test func theTickRescansOnTheInjectedInterval() async throws {
        try await withRegistry { directory in
            let clock = EventDrivenTestClock()
            let sink = FrameSink()
            let subject = watcher(
                directory: directory,
                sessions: FakeSessionDirectory([spawnedSession()]),
                clock: clock)
            await subject.addLink(link(sink: sink))

            let task = Task { await subject.run() }
            defer { task.cancel() }

            // The opening scan runs against an empty registry and arms the
            // interval. Waiting for that arm before writing the record is what
            // makes the tick load-bearing: the session cannot have been picked
            // up by the opening scan.
            try await clock.requireSleeperArmed()
            #expect(await sink.frames.isEmpty)

            try write(registryRecord(), pid: 4242, in: directory)
            try await clock.requireAdvanceWhenArmed(by: .seconds(2))
            // The re-arm is the proof the scan finished: this clock's `advance`
            // does no yielding, so it promises only that the sleeper's
            // continuation was resumed.
            try await clock.requireSleeperArmed()

            #expect(peers(await sink.frames).map(\.name) == ["laptop:useful-swallow 5A1B2C3D"])
        }
    }
}

// MARK: - Reconnects, scope changes, and one pass at a time

/// A hook a test arms and the roster trips exactly once, from inside a
/// suspension the roster genuinely has.
///
/// An actor is re-entrant at every `await`, so "another call landed in the
/// middle of this pass" is a real interleaving rather than an exotic one. This
/// is how a test occupies one of those windows deterministically instead of
/// racing two tasks and hoping the machine schedules them the awkward way.
private actor OneShotHook {
    private var action: (@Sendable () async -> Void)?

    func arm(_ action: @escaping @Sendable () async -> Void) { self.action = action }

    /// Runs the armed action, at most once. Unarmed, it does nothing — so the
    /// same hook can sit on a path a test walks several times and fire only on
    /// the pass it is about.
    func fire() async {
        guard let action else { return }
        self.action = nil
        await action()
    }
}

/// A handle registry whose table can be emptied underneath the roster, which is
/// what `ShadowPeerManager` does to its own on `linkStateChanged(to: .down)`.
///
/// Handles are minted as `h1`, `h2`, … rather than as UUIDs so an assertion can
/// say *which* mint it is looking at, and `mints` makes "the roster minted a
/// third handle for a session that never changed" — the churn — directly
/// observable.
///
/// `onMint` fires inside a *fresh* mint, after the entry is recorded — the
/// state the production registry is in at exactly that suspension, and the
/// window in which a link can be retired out from under the pass minting for
/// it.
private actor ResettableHandleRegistry: LocalPeerHandleRegistry {
    private var handlesBySocket: [String: String] = [:]
    private var socketsByHandle: [String: String] = [:]
    private(set) var mints = 0
    private let onMint: OneShotHook?

    init(onMint: OneShotHook? = nil) {
        self.onMint = onMint
    }

    func handle(
        forLocalPeerAt socketPath: String, name: String, repoID: UUID?,
        permissionClass: ShadowPeerPermissionClass?
    ) async -> String {
        if let existing = handlesBySocket[socketPath] { return existing }
        mints += 1
        let handle = "h\(mints)"
        handlesBySocket[socketPath] = handle
        socketsByHandle[handle] = socketPath
        await onMint?.fire()
        return handle
    }

    func withdrawLocalPeer(at socketPath: String) async -> String? {
        guard let handle = handlesBySocket.removeValue(forKey: socketPath) else { return nil }
        socketsByHandle[handle] = nil
        return handle
    }

    /// Both halves of the table go, exactly as they do on a link-down: a handle
    /// names one session for the life of one connection.
    func forgetEverything() {
        handlesBySocket.removeAll()
        socketsByHandle.removeAll()
    }

    func socketPath(forHandle handle: String) -> String? { socketsByHandle[handle] }

    /// Every socket still bound. The leak these tests pin is an entry nothing
    /// will ever withdraw, so the assertion has to be about the whole table
    /// rather than about one handle a test happened to predict.
    func boundSocketPaths() -> Set<String> { Set(handlesBySocket.keys) }
}

/// TBD's bookkeeping, instrumented to notice two roster passes overlapping.
///
/// `spawnedSessions()` is the roster's first suspension point, so a second pass
/// entering while a first is parked here is exactly the re-entrancy an actor
/// permits. The yields are what give it every opportunity to.
private actor OverlappingSessionDirectory: LocalSessionDirectory {
    private let sessions: [TBDSpawnedSession]
    private var inFlight = 0
    private(set) var maxOverlap = 0
    private(set) var reads = 0

    init(_ sessions: [TBDSpawnedSession]) {
        self.sessions = sessions
    }

    func spawnedSessions() async -> [TBDSpawnedSession] {
        reads += 1
        inFlight += 1
        maxOverlap = max(maxOverlap, inFlight)
        for _ in 0..<8 { await Task.yield() }
        inFlight -= 1
        return sessions
    }
}

@Suite("Roster watcher — reconnects and scope changes")
struct RosterWatcherReconnectTests {
    /// **The regression that made messaging fail in both directions after any
    /// reconnect.**
    ///
    /// A link-down empties the handle registry. The next scan mints a fresh
    /// handle for the same live session and announces it — and the stale handle
    /// beside it, having no line this pass, is announced gone and its socket
    /// queued for withdrawal. That socket is the one just re-bound, so the
    /// withdrawal deleted a binding minted seconds earlier in the same pass:
    /// the far side held a handle the registry could not resolve (every inbound
    /// frame dropped as an unknown handle, every reply unable to name its
    /// sender) and the next tick did it all again, forever, on a link reporting
    /// `up`.
    @Test func aReMintedHandleIsNotTornOutByTheStaleHandleBesideIt() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = ResettableHandleRegistry()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(handles: handles, sink: sink))
            let first = try #require(peers(await sink.drain()).first?.handle)

            await handles.forgetEverything()
            await subject.refresh()

            let frames = await sink.drain()
            let second = try #require(peers(frames).first?.handle)
            #expect(second != first)
            #expect(goneHandles(frames) == [first])
            // The binding minted in this very pass survives the withdraw loop.
            #expect(await handles.socketPath(forHandle: second) == "/tmp/cc-socks/4242.sock")

            // And the churn stops: a scan that changes nothing says nothing,
            // and mints nothing.
            await subject.refresh()
            #expect(await sink.drain().isEmpty)
            #expect(await handles.socketPath(forHandle: second) == "/tmp/cc-socks/4242.sock")
            #expect(await handles.mints == 2)
        }
    }

    /// The other half of the same fix: after a link transition, what the roster
    /// remembers telling a link is void, so the next scan announces the whole
    /// roster on it again. The far side unlinked every shadow when the stream
    /// ended, so a roster that stayed quiet because "nothing changed" would
    /// leave it with nothing.
    @Test func resettingALinkReAnnouncesTheWholeRosterOnIt() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let registration = link(sink: sink)
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(registration)
            let first = try #require(peers(await sink.drain()).first?.handle)

            // Without the reset, this scan finds nothing changed and says
            // nothing — which is what left a reconnected link empty.
            await subject.resetAnnouncements(linkID: registration.id)
            await subject.refresh()

            let frames = await sink.drain()
            #expect(peers(frames).map(\.handle) == [first])
            #expect(goneHandles(frames).isEmpty)
        }
    }

    /// Retiring a repository's registration **while the stream stays open**
    /// withdraws every session it announced and tells the far side they are
    /// gone. Silence there would leave that host holding shadows whose handles
    /// still resolve — a remote lane in one project able to reach local
    /// sessions in another, which the design's Trust section forbids.
    @Test func droppingALinkWhoseStreamIsStillOpenWithdrawsAndAnnouncesGone() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = MemoizingLocalPeerHandleRegistry()
            let registration = link(handles: handles, sink: sink)
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(registration)
            let handle = try #require(peers(await sink.drain()).first?.handle)

            await subject.removeLink(id: registration.id, because: .stillOpen)

            #expect(goneHandles(await sink.drain()) == [handle])
            #expect(await handles.socketPath(forHandle: handle) == nil)
        }
    }

    /// The other branch: a link whose **stream is over** is dropped in silence.
    /// Nothing can be delivered into a closed stream, and the far side unlinks
    /// every shadow it published for it.
    @Test func droppingALinkWhoseStreamEndedSaysNothing() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = MemoizingLocalPeerHandleRegistry()
            let registration = link(handles: handles, sink: sink)
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(registration)
            let handle = try #require(peers(await sink.drain()).first?.handle)

            await subject.removeLink(id: registration.id)

            #expect(await sink.drain().isEmpty)
            // The handle table is not touched from here either. In production
            // the registry behind it is `ShadowPeerManager`, which empties both
            // halves of its own table on the `.down` that ended the stream.
            #expect(await handles.socketPath(forHandle: handle) != nil)
        }
    }

    /// **A withdrawal goes on the wire before the announcement it makes room
    /// for, never after it.**
    ///
    /// A re-mint produces both lines in one pass for one session, and both
    /// carry the same composed name. Announcing first asks the far side to hold
    /// two peers under that one name until the `peer-gone` arrives, and
    /// `docs/remote-provider-contract.md` forbids it to do that — "never
    /// publish two peers under one name", a collision there being a
    /// misdelivery rather than a display glitch. The overlap was brief and
    /// harmless in the case that produces re-mints today (a reconnect, where
    /// the far side has already unlinked everything), which is exactly why the
    /// ordering needs pinning rather than leaving to the next reader.
    @Test func aReMintWithdrawsTheOldHandleBeforeAnnouncingTheNewOne() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let handles = ResettableHandleRegistry()
            let subject = watcher(
                directory: directory, sessions: FakeSessionDirectory([spawnedSession()]))
            await subject.addLink(link(handles: handles, sink: sink))
            let first = try #require(peers(await sink.drain()).first?.handle)

            // The handle table was emptied under the roster — what
            // `ShadowPeerManager` does on every link-down — so the same live
            // session is minted a second handle.
            await handles.forgetEverything()
            await subject.refresh()

            let frames = await sink.drain()
            #expect(frames.map(\.kind) == [.peerGone, .peer])
            #expect(goneHandles(frames) == [first])
            let second = try #require(peers(frames).first)
            #expect(second.handle != first)
            // Both lines really are about one session, which is what makes the
            // order matter rather than being a cosmetic preference.
            #expect(second.name == "laptop:useful-swallow 5A1B2C3D")
        }
    }

    /// **A link retired while a pass is minting for it leaves nothing in the
    /// handle table.**
    ///
    /// `removeLink(because: .stillOpen)` withdraws the sockets the link's
    /// previous state remembered. A session admitted for the first time in the
    /// pass that is running is in neither set — the link was never told about
    /// it, and the pass has just minted a handle for it — so the entry used to
    /// stay in the manager's table with nothing left to withdraw it, once per
    /// retirement, for the life of the daemon.
    ///
    /// Not a trust hole: a handle is random rather than derived from its
    /// socket, so one that reached no wire is one the far side cannot address.
    /// A leak all the same.
    @Test func aLinkRetiredMidMintLeavesNoHandleBehindInTheTable() async throws {
        try await withRegistry { directory in
            // Named so it sorts *after* the session already announced: the
            // mint loop walks names in order, so the established session is
            // memoized before the newcomer is minted, and the retirement lands
            // in the newcomer's mint — the window where the pass holds a
            // binding the link's own state has never heard of.
            let second = spawnedSession(
                displayName: "zesty-otter",
                claudeSessionID: "BBBBBBBB-0000-0000-0000-000000000000",
                terminalID: UUID())
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let mintHook = OneShotHook()
            let handles = ResettableHandleRegistry(onMint: mintHook)
            let registration = link(handles: handles, sink: sink)
            let subject = watcher(
                directory: directory,
                sessions: FakeSessionDirectory([spawnedSession(), second]))
            await subject.addLink(registration)
            #expect(peers(await sink.drain()).count == 1)

            // A second session appears, so the next pass mints for it — the
            // first session's handle is memoized and mints nothing.
            try write(
                registryRecord(
                    sessionID: second.claudeSessionID,
                    cwd: "/tmp/tbd-roster-fixture/zesty-otter",
                    socket: "/tmp/cc-socks/4343.sock",
                    tmux: "main:@3542.%3542"),
                pid: 4343, in: directory)
            await mintHook.arm {
                await subject.removeLink(id: registration.id, because: .stillOpen)
            }

            await subject.refresh()

            #expect(await handles.mints == 2, "the pass must really have minted for the newcomer")
            #expect(
                await handles.boundSocketPaths().isEmpty,
                "a retired link leaves nothing bound — including what the pass it interrupted minted")
            let frames = await sink.drain()
            #expect(goneHandles(frames) == ["h1"], "the retirement withdraws what the link was told")
            #expect(peers(frames).isEmpty, "and the interrupted pass announces nothing after it")
        }
    }

    /// **A link retired mid-send is written into no further.**
    ///
    /// The mirror of the case above, on the other side of the pass:
    /// `removeLink` announces gone everything the pass has just recorded as
    /// announced, and a `peer` line written afterwards would leave the far
    /// side holding a handle already withdrawn from the table that resolves
    /// it — a ghost that lasts until the stream ends.
    @Test func aLinkRetiredMidSendIsWrittenIntoNoFurther() async throws {
        try await withRegistry { directory in
            let brisk = spawnedSession(
                displayName: "brisk-otter",
                claudeSessionID: "BBBBBBBB-0000-0000-0000-000000000000",
                terminalID: UUID())
            let cheerful = spawnedSession(
                displayName: "cheerful-moth",
                claudeSessionID: "CCCCCCCC-0000-0000-0000-000000000000",
                terminalID: UUID())
            try write(registryRecord(), pid: 4242, in: directory)

            let sink = FrameSink()
            let sendHook = OneShotHook()
            let handles = ResettableHandleRegistry()
            let linkID = UUID()
            let registration = RosterLinkRegistration(
                id: linkID, repoID: repoA, peerProtocol: 1, handles: handles
            ) { frame in
                await sink.append(frame)
                await sendHook.fire()
            }
            let subject = watcher(
                directory: directory,
                sessions: FakeSessionDirectory([spawnedSession(), brisk, cheerful]),
                livePIDs: [4242: liveProcStart, 4343: liveProcStart, 4444: liveProcStart])
            await subject.addLink(registration)
            #expect(peers(await sink.drain()).map(\.handle) == ["h1"])

            // Two newcomers, so the pass writes two `peer` lines and the
            // retirement can land between them. They are minted in name order,
            // so `brisk-otter` is h2 and `cheerful-moth` is h3.
            try write(
                registryRecord(
                    sessionID: brisk.claudeSessionID, cwd: "/tmp/tbd-roster-fixture/brisk-otter",
                    socket: "/tmp/cc-socks/4343.sock", tmux: "main:@3542.%3542"),
                pid: 4343, in: directory)
            try write(
                registryRecord(
                    sessionID: cheerful.claudeSessionID, cwd: "/tmp/tbd-roster-fixture/cheerful-moth",
                    socket: "/tmp/cc-socks/4444.sock", tmux: "main:@3543.%3543"),
                pid: 4444, in: directory)
            await sendHook.arm {
                await subject.removeLink(id: linkID, because: .stillOpen)
            }

            await subject.refresh()

            let frames = await sink.drain()
            #expect(
                peers(frames).map(\.handle) == ["h2"],
                "the line already in flight lands; nothing is written after the retirement")
            #expect(
                goneHandles(frames) == ["h1", "h2", "h3"],
                "and the retirement withdraws every handle the pass had recorded")
            #expect(await handles.boundSocketPaths().isEmpty)
        }
    }

    /// `refresh()` is public, is called from the tick *and* from `addLink`, and
    /// suspends twice over state it then overwrites. Two passes must not
    /// interleave: the older one resumes holding a snapshot taken before the
    /// newer one ran, overwrites the roster with it, and re-announces sessions
    /// the newer pass had just withdrawn — a flap on the wire and in `tbd peer
    /// list` that self-corrects on the next tick and so is never quite visible.
    @Test func twoRefreshesDoNotInterleave() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sessions = OverlappingSessionDirectory([spawnedSession()])
            let livePIDs: [pid_t: String] = [4242: liveProcStart]
            let subject = RosterWatcher(
                sessionsDirectory: directory,
                sessions: sessions,
                origin: "laptop",
                procStartForPID: { livePIDs[$0] })

            async let first = subject.refresh()
            async let second = subject.refresh()
            _ = await (first, second)

            #expect(await sessions.reads == 2, "both passes must run — neither is coalesced away")
            #expect(await sessions.maxOverlap == 1, "a pass must not begin inside another")
        }
    }
}

// MARK: - The real bookkeeping behind the roster

/// `DatabaseLocalSessionDirectory` — the production `LocalSessionDirectory`,
/// exercised against real `WorktreeStore` and `TerminalStore` rows rather than
/// through the fake the suites above inject.
///
/// This is half of the admission gate: everything it returns is a candidate
/// whose real unix socket path can be announced to a remote host. Its four
/// conditions — the terminal is a Claude terminal, the worktree is local, the
/// worktree is active or main, and the worktree belongs to a repository — are
/// each pinned by a test where a session fails **only** that condition and is
/// therefore the difference between the admitted set and the row set.
///
/// Every fixture goes through the stores' own creation paths against an
/// in-memory database, so a change to what a `create` writes reaches these
/// tests the way it reaches production.
@Suite("Roster watcher — TBD's own bookkeeping")
struct DatabaseLocalSessionDirectoryTests {
    private func makeDB() throws -> TBDDatabase { try TBDDatabase(inMemory: true) }

    private func directory(_ db: TBDDatabase) -> DatabaseLocalSessionDirectory {
        DatabaseLocalSessionDirectory(
            worktrees: db.worktrees, terminals: db.terminals, config: db.config)
    }

    private func makeRepo(_ db: TBDDatabase) async throws -> Repo {
        try await db.repos.create(
            path: "/tmp/tbd-roster-repo-\(UUID().uuidString)",
            displayName: "acme",
            defaultBranch: "main")
    }

    /// A local, active, repo-owned worktree with one Claude terminal in it —
    /// the shape every exclusion test below deviates from in exactly one way.
    @discardableResult
    private func makeAdmissibleSession(
        _ db: TBDDatabase, repoID: UUID, name: String, pane: String,
        claudeSessionID: String? = nil
    ) async throws -> (worktree: Worktree, terminal: Terminal) {
        let worktree = try await db.worktrees.create(
            repoID: repoID, name: name, displayName: name, branch: "b-\(name)",
            path: "/tmp/tbd-roster-wt/\(name)-\(UUID().uuidString)", tmuxServer: "srv")
        let terminal = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "@1", tmuxPaneID: pane,
            claudeSessionID: claudeSessionID, kind: .claude)
        return (worktree, terminal)
    }

    /// All four conditions satisfied: the session is returned, and every field
    /// the roster joins or names on comes from the rows rather than from a
    /// default.
    @Test func aClaudeSessionInALocalActiveRepoWorktreeIsReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let made = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%3541",
            claudeSessionID: "4E12DD65-92B8-4D8E-9920-214C6553FC63")

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.count == 1)
        let session = try #require(sessions.first)
        #expect(session.worktreeID == made.worktree.id)
        #expect(session.repoID == repo.id)
        #expect(session.terminalID == made.terminal.id)
        #expect(session.displayName == "useful-swallow")
        #expect(session.claudeSessionID == "4E12DD65-92B8-4D8E-9920-214C6553FC63")
        // The skip-permissions setting is at its default (on), so every Claude
        // terminal TBD spawns is launched with `--dangerously-skip-permissions`
        // and the directory vouches `bypass`.
        #expect(session.permissionClass == .bypass)
    }

    /// The stamp follows the skip-permissions setting as it stands at each
    /// listing: `bypass` while it is on, `prompting` once it is off, and
    /// `bypass` again when it comes back on. No mode is recorded per session,
    /// so the same session restamps without being spawned again.
    @Test func thePermissionClassFollowsTheSkipPermissionsSetting() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let made = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        let subject = directory(db)

        try await db.config.setClaudeSkipPermissionsEnabled(true)
        let on = await subject.spawnedSessions()
        try await db.config.setClaudeSkipPermissionsEnabled(false)
        let off = await subject.spawnedSessions()
        try await db.config.setClaudeSkipPermissionsEnabled(true)
        let onAgain = await subject.spawnedSessions()

        #expect(on.map(\.terminalID) == [made.terminal.id])
        #expect(off.map(\.terminalID) == [made.terminal.id])
        #expect(try #require(on.first).permissionClass == .bypass)
        #expect(try #require(off.first).permissionClass == .prompting)
        #expect(try #require(onAgain.first).permissionClass == .bypass)
    }

    /// A setting nobody has chosen stamps the class the shipped default gives.
    @Test func anUnchosenSettingStampsTheDefaultsClass() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        try await makeAdmissibleSession(db, repoID: repo.id, name: "useful-swallow", pane: "%1")

        let sessions = await directory(db).spawnedSessions()

        let expected = ClaudeSpawnCommandBuilder.spawnedPermissionClass(
            skipPermissions: Config.claudeSkipPermissionsEnabledDefault)
        #expect(try #require(sessions.first).permissionClass == expected)
    }

    /// A config read that fails still lists the sessions, stamped `prompting`,
    /// the class for a receiver TBD cannot vouch for, rather than dropping
    /// them or stamping the shipped default's `bypass`. The setting is on
    /// before the read starts to fail, so a stamp that fell back to the stored
    /// choice or to the default would read `bypass`.
    @Test func aFailedConfigReadStampsPrompting() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let made = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        try await db.config.setClaudeSkipPermissionsEnabled(true)
        try await db.makeConfigUnreadable()

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.map(\.terminalID) == [made.terminal.id])
        #expect(try #require(sessions.first).permissionClass == .prompting)
    }

    /// A config that stays unreadable is logged once, not on every listing:
    /// two failed listings in a row log one failure, and both still stamp
    /// `prompting`. A listing whose read succeeds logs no failure.
    @Test func twoFailedListingsLogTheFailureOnce() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        try await makeAdmissibleSession(db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        let subject = directory(db)
        _ = await subject.spawnedSessions()
        let loggedWhileReadable = subject.permissionReadFailuresLogged
        try await db.makeConfigUnreadable()

        let first = await subject.spawnedSessions()
        let second = await subject.spawnedSessions()

        #expect(loggedWhileReadable == 0)
        #expect(try #require(first.first).permissionClass == .prompting)
        #expect(try #require(second.first).permissionClass == .prompting)
        #expect(subject.permissionReadFailuresLogged == 1)
    }

    /// A run of failed reads logs its first failure. The first success after
    /// it logs the recovery and ends the run, so the next failure starts a new
    /// run and logs again. A success with no failure before it logs nothing.
    @Test func aReadFailureRunLogsItsFirstFailureAndItsRecovery() {
        let run = DatabaseLocalSessionDirectory.ReadFailureRun()

        let steady = run.recordSuccess()
        let firstFailure = run.recordFailure()
        let secondFailure = run.recordFailure()
        let recovery = run.recordSuccess()
        let secondSuccess = run.recordSuccess()
        let nextRun = run.recordFailure()

        #expect(steady == false)
        #expect(firstFailure == true)
        #expect(secondFailure == false)
        #expect(recovery == true)
        #expect(secondSuccess == false)
        #expect(nextRun == true)
        #expect(run.runsLogged == 2)
    }

    /// A session whose hook never fired carries no Claude session id, and is
    /// still returned: the directory reports TBD's bookkeeping as it stands, and
    /// whether a record joins the row is the roster's decision, not this one's.
    @Test func aClaudeSessionWithNoCapturedSessionIDIsStillReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        try await makeAdmissibleSession(
            db, repoID: repo.id, name: "quiet-heron", pane: "%1", claudeSessionID: nil)

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.count == 1)
        #expect(sessions.first?.claudeSessionID == nil)
    }

    /// **Condition 1 — terminal kind.** A shell, a Codex terminal and a row
    /// written before `kind` existed sit in the same local, active, repo-owned
    /// worktree as an admissible Claude terminal. Only the Claude one comes
    /// back, so dropping the kind guard turns one session into four.
    @Test func onlyClaudeTerminalsAreReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let worktree = try await db.worktrees.create(
            repoID: repo.id, name: "useful-swallow", displayName: "useful-swallow",
            branch: "b", path: "/tmp/tbd-roster-wt/\(UUID().uuidString)", tmuxServer: "srv")
        let claude = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "@1", tmuxPaneID: "%1", kind: .claude)
        _ = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "@2", tmuxPaneID: "%2", kind: .shell)
        _ = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "@3", tmuxPaneID: "%3", kind: .codex)
        _ = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "@4", tmuxPaneID: "%4", kind: nil)

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.map(\.terminalID) == [claude.id])
    }

    /// **Condition 2 — locality.** A remote lane's Claude terminal is active,
    /// belongs to a repository, and differs from the admitted session only in
    /// `location`. It has no socket on this machine to announce, and nothing
    /// but this guard keeps it out.
    @Test func aClaudeSessionInARemoteWorktreeIsNotReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let local = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        let remote = try await db.worktrees.createRemote(
            repoID: repo.id, name: "cheerful-otter", displayName: "cheerful-otter",
            branch: "b2", provider: "agentbox", sessionID: "session-\(UUID().uuidString)")
        _ = try await db.terminals.create(
            worktreeID: remote.id, tmuxWindowID: "@2", tmuxPaneID: "%2", kind: .claude)

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.map(\.terminalID) == [local.terminal.id])
        #expect(!sessions.contains(where: { $0.worktreeID == remote.id }))
    }

    /// **Condition 3 — worktree status.** Archived and still-creating worktrees
    /// hold Claude terminals that are local and repo-owned; only the status
    /// column separates them from the admitted one, so removing the guard
    /// admits all three.
    @Test func aClaudeSessionInANonActiveWorktreeIsNotReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let active = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        let archived = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "cheerful-otter", pane: "%2")
        let creating = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "quiet-heron", pane: "%3")
        try await db.worktrees.updateStatus(id: archived.worktree.id, status: .archived)
        try await db.worktrees.updateStatus(id: creating.worktree.id, status: .creating)

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.map(\.terminalID) == [active.terminal.id])
    }

    /// The status guard drops archived rows, and the read must leave them out
    /// too: they are kept forever and this runs on every scan. The guard hides
    /// the difference from the returned sessions, so this records the SQL the
    /// listing sends for worktrees and runs it again to see which rows it reads.
    @Test func theListingReadsNoArchivedWorktreeRows() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let active = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        let archived = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "cheerful-otter", pane: "%2")
        try await db.worktrees.updateStatus(id: archived.worktree.id, status: .archived)
        let queries = OSAllocatedUnfairLock(initialState: [String]())
        try await db.writerForTests.write { database in
            database.trace(options: .statement) { event in
                guard case .statement(let statement) = event,
                      statement.sql.hasPrefix("SELECT"), statement.sql.contains("FROM \"worktree\"")
                else { return }
                let sql = statement.expandedSQL
                queries.withLock { $0.append(sql) }
            }
        }

        let sessions = await directory(db).spawnedSessions()

        try await db.writerForTests.write { $0.trace(options: []) }
        #expect(sessions.map(\.terminalID) == [active.terminal.id])
        let recorded = queries.withLock { $0 }
        #expect(recorded.count == 1)
        let query = try #require(recorded.first)
        let read = try await db.writerForTests.read { database in
            try Row.fetchAll(database, sql: query).map { $0["id"] as String }
        }
        #expect(read == [active.worktree.id.uuidString])
    }

    /// The other half of that guard: a repository's `main` worktree is not
    /// `.active` and is admitted anyway. A guard narrowed to `.active` alone
    /// would silently stop announcing every session in a main checkout.
    @Test func aClaudeSessionInTheMainWorktreeIsReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let main = try await db.worktrees.createMain(
            repoID: repo.id, name: "acme", branch: "main",
            path: "/tmp/tbd-roster-main-\(UUID().uuidString)", tmuxServer: "srv")
        let terminal = try await db.terminals.create(
            worktreeID: main.id, tmuxWindowID: "@1", tmuxPaneID: "%1", kind: .claude)

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.map(\.terminalID) == [terminal.id])
        #expect(sessions.first?.repoID == repo.id)
    }

    /// **Condition 4 — a repository to scope by.** A scratch worktree is local
    /// and active and its Claude terminal is a real TBD-spawned session; it
    /// has no `repoID`, so no link's repository can scope it and it is never
    /// announced. Removing the guard would have to invent a repository for it.
    @Test func aClaudeSessionInAScratchWorktreeIsNotReturned() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let owned = try await makeAdmissibleSession(
            db, repoID: repo.id, name: "useful-swallow", pane: "%1")
        let scratch = try await db.worktrees.createScratch(
            name: "scratch", displayName: "scratch",
            path: "/tmp/tbd-roster-scratch-\(UUID().uuidString)", tmuxServer: "srv")
        _ = try await db.terminals.create(
            worktreeID: scratch.id, tmuxWindowID: "@2", tmuxPaneID: "%2", kind: .claude)

        let sessions = await directory(db).spawnedSessions()

        #expect(sessions.map(\.terminalID) == [owned.terminal.id])
        #expect(!sessions.contains(where: { $0.worktreeID == scratch.id }))
    }
}

// MARK: - The announced name across transports

/// The name a local session is announced under names its **terminal row**, not
/// a transport coordinate.
///
/// A holder-backed terminal has no tmux pane — its row carries an empty
/// `tmuxPaneID` — so a pane discriminator would give every holder tab in a
/// worktree the same name (`… %`). Every fixture here goes through the
/// stores' creation paths and the production `DatabaseLocalSessionDirectory`,
/// so the terminal ids and the empty pane are the ones a real row carries.
@Suite("Roster watcher — the announced name")
struct RosterWatcherAnnouncedNameTests {
    private static let holderSessionID = "4E12DD65-92B8-4D8E-9920-214C6553FC63"
    private static let secondHolderSessionID = "9D2E3F40-5A6B-4C7D-8E9F-A0B1C2D3E4F5"
    private static let tmuxSessionID = "7C0FFEE0-1111-4222-8333-944455556666"

    /// One worktree with two holder-backed Claude terminals and one tmux-backed
    /// one, and a live registry record for each, joined on the captured
    /// session id. Returns the announced names keyed by terminal id.
    private func announceThreeTerminalsInOneWorktree(
        _ directory: URL
    ) async throws -> (holder: Terminal, tmux: Terminal, names: [String: String]) {
        let db = try TBDDatabase(inMemory: true)
        let repo = try await db.repos.create(
            path: "/tmp/tbd-roster-repo-\(UUID().uuidString)",
            displayName: "acme", defaultBranch: "main")
        let worktree = try await db.worktrees.create(
            repoID: repo.id, name: "useful-swallow", displayName: "useful-swallow",
            branch: "b", path: "/tmp/tbd-roster-wt/\(UUID().uuidString)", tmuxServer: "srv")
        let holder = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "", tmuxPaneID: "",
            claudeSessionID: Self.holderSessionID, kind: .claude, transport: .holder)
        _ = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "", tmuxPaneID: "",
            claudeSessionID: Self.secondHolderSessionID, kind: .claude, transport: .holder)
        let tmux = try await db.terminals.create(
            worktreeID: worktree.id, tmuxWindowID: "@3541", tmuxPaneID: "%3541",
            claudeSessionID: Self.tmuxSessionID, kind: .claude)

        // A holder session runs outside tmux, so its record carries no `tmux`.
        try write(
            registryRecord(
                sessionID: Self.holderSessionID, cwd: worktree.localPath,
                socket: "/tmp/cc-socks/4242.sock", tmux: nil),
            pid: 4242, in: directory)
        try write(
            registryRecord(
                sessionID: Self.secondHolderSessionID, cwd: worktree.localPath,
                socket: "/tmp/cc-socks/4444.sock", tmux: nil),
            pid: 4444, in: directory)
        try write(
            registryRecord(
                sessionID: Self.tmuxSessionID, cwd: worktree.localPath,
                socket: "/tmp/cc-socks/4343.sock"),
            pid: 4343, in: directory)

        let subject = RosterWatcher(
            sessionsDirectory: directory,
            sessions: DatabaseLocalSessionDirectory(
                worktrees: db.worktrees, terminals: db.terminals, config: db.config),
            origin: "laptop",
            interval: .seconds(2),
            procStartForPID: { [4242, 4343, 4444].contains($0) ? liveProcStart : nil },
            clock: ContinuousClock())
        let sink = FrameSink()
        await subject.addLink(link(repoID: repo.id, sink: sink))

        let entries = await subject.currentEntries()
        var names: [String: String] = [:]
        for entry in entries { names[entry.terminalID.uuidString] = entry.name }
        #expect(peers(await sink.drain()).count == 3)
        return (holder, tmux, names)
    }

    /// A holder row — empty pane — is announced under its terminal's short id,
    /// the prefix of what `tbd terminal list` prints for it, and never under a
    /// bare `%`.
    @Test func aHolderRowIsAnnouncedUnderItsTerminalShortID() async throws {
        try await withRegistry { directory in
            let made = try await announceThreeTerminalsInOneWorktree(directory)

            let name = try #require(made.names[made.holder.id.uuidString])
            let prefix = String(made.holder.id.uuidString.prefix(8))
            #expect(name == "laptop:useful-swallow \(prefix)")
            #expect(!name.contains("%"))
        }
    }

    /// A wake resumes a parked terminal as a new process, on a new socket. The
    /// roster withdraws the old handle and announces a new one — that is
    /// unavoidable — but the terminal row is the same, so the re-announced
    /// peer carries the name its peers already knew.
    @Test func aWokenTerminalComesBackUnderTheSameName() async throws {
        try await withRegistry { directory in
            try write(registryRecord(), pid: 4242, in: directory)
            let sink = FrameSink()
            let sessions = FakeSessionDirectory([spawnedSession()])
            let subject = watcher(directory: directory, sessions: sessions)
            await subject.addLink(link(sink: sink))
            let first = try #require(peers(await sink.drain()).first)
            #expect(first.name == "laptop:useful-swallow 5A1B2C3D")

            // Park then wake: the old process and its record are gone, and
            // the resumed one registers under a new pid and socket.
            try remove(pid: 4242, in: directory)
            await sessions.replace([spawnedSession()])
            try write(
                registryRecord(socket: "/tmp/cc-socks/4343.sock", tmux: nil),
                pid: 4343, in: directory)
            await subject.refresh()

            let frames = await sink.drain()
            #expect(goneHandles(frames) == [first.handle])
            let second = try #require(peers(frames).first)
            #expect(second.handle != first.handle)
            #expect(second.name == first.name)
        }
    }

    /// A tmux row carries the same kind of discriminator, not its pane, so a
    /// terminal keeps its name when a wake gives it a new pane.
    @Test func aTmuxRowIsAnnouncedUnderItsTerminalShortIDNotItsPane() async throws {
        try await withRegistry { directory in
            let made = try await announceThreeTerminalsInOneWorktree(directory)

            let name = try #require(made.names[made.tmux.id.uuidString])
            let prefix = String(made.tmux.id.uuidString.prefix(8))
            #expect(name == "laptop:useful-swallow \(prefix)")
            #expect(!name.contains("%3541"))
        }
    }

    /// Claude terminals in one worktree share a display name; the
    /// discriminator is what keeps their announced names apart — including two
    /// holder-backed ones, which have no pane between them to tell apart.
    @Test func terminalsInOneWorktreeAnnounceDistinctNames() async throws {
        try await withRegistry { directory in
            let made = try await announceThreeTerminalsInOneWorktree(directory)

            #expect(made.names.count == 3)
            #expect(Set(made.names.values).count == 3)
        }
    }
}
