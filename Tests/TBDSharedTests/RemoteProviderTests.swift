import Testing
import Foundation
@testable import TBDShared

@Suite("RemoteProvider contract types")
struct RemoteProviderTests {
    @Test func sessionPayloadDecodesSnakeCaseAndTolerantEnums() throws {
        let json = """
        {"id": "fix-ci", "title": "fix CI", "created_at": "2026-07-24T18:02:11Z",
         "state": "running", "agent_state": "waiting_input",
         "agent_state_reason": "permission_prompt", "agent_state_at": "2026-07-24T18:40:00Z",
         "meta": {"repo": "acme/api"}, "some_future_field": 42}
        """.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.id == "fix-ci")
        #expect(s.state == .running)
        #expect(s.agentState == .waitingInput)
        #expect(s.agentStateReason == "permission_prompt")
        #expect(s.meta?["repo"] == "acme/api")
    }

    @Test func unknownEnumValuesDecodeAsUnknown() throws {
        let json = #"{"id": "x", "state": "hibernating", "agent_state": "pondering"}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.state == .unknown)
        #expect(s.agentState == .unknown)
    }

    @Test func missingAgentStateDecodesAsUnknown() throws {
        let json = #"{"id": "x", "state": "running"}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.agentState == .unknown)
    }

    // MARK: - RemoteSessionPayload — archived field (nil vs. false vs. true)
    //
    // The filing-sync authority rule (docs/specs/2026-08-16-remote-lane-archive-design.md
    // §"Whose report counts") depends on distinguishing an absent `archived`
    // (no claim made) from an explicit `false` (a claim). These tests would
    // pass on a collapsed `archived: Bool = false` EXCEPT for
    // `archivedFieldRoundTripsAllThreeStatesDistinctly`, which fails outright
    // if `archived` is not `Bool?` — that is the one load-bearing case.

    @Test func archivedAbsentDecodesAsNilAndIsArchivedReadsFalse() throws {
        let json = #"{"id": "x", "state": "running"}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.archived == nil)
        #expect(s.isArchived == false)
    }

    @Test func archivedExplicitFalseDecodesAsSomeFalse() throws {
        let json = #"{"id": "x", "state": "running", "archived": false}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.archived == .some(false))
        #expect(s.isArchived == false)
    }

    @Test func archivedTrueDecodesAsSomeTrue() throws {
        let json = #"{"id": "x", "state": "running", "archived": true}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.archived == .some(true))
        #expect(s.isArchived == true)
    }

    /// The load-bearing case: if `archived` were collapsed to a non-optional
    /// `Bool` defaulting to `false`, the absent and explicit-`false` states
    /// would decode and re-encode identically and this test would fail to
    /// distinguish them on round-trip.
    @Test func archivedFieldRoundTripsAllThreeStatesDistinctly() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let absent = RemoteSessionPayload(id: "x", state: .running)
        let explicitFalse = RemoteSessionPayload(id: "x", state: .running, archived: false)
        let explicitTrue = RemoteSessionPayload(id: "x", state: .running, archived: true)

        let decodedAbsent = try decoder.decode(RemoteSessionPayload.self, from: try encoder.encode(absent))
        let decodedFalse = try decoder.decode(RemoteSessionPayload.self, from: try encoder.encode(explicitFalse))
        let decodedTrue = try decoder.decode(RemoteSessionPayload.self, from: try encoder.encode(explicitTrue))

        #expect(decodedAbsent.archived == nil)
        #expect(decodedFalse.archived == .some(false))
        #expect(decodedTrue.archived == .some(true))
        // All three must be pairwise distinguishable — a collapsed `Bool`
        // would make the first two equal.
        #expect(decodedAbsent.archived != decodedFalse.archived)
        #expect(decodedFalse.archived != decodedTrue.archived)

        #expect(decodedAbsent.isArchived == false)
        #expect(decodedFalse.isArchived == false)
        #expect(decodedTrue.isArchived == true)
    }

    /// A realistic payload fixture that predates the `archived` field (same
    /// shape as `sessionPayloadDecodesSnakeCaseAndTolerantEnums` above) must
    /// still decode — the field is additive.
    @Test func realisticFixtureWithoutArchivedStillDecodes() throws {
        let json = """
        {"id": "fix-ci", "title": "fix CI", "created_at": "2026-07-24T18:02:11Z",
         "state": "running", "agent_state": "waiting_input",
         "agent_state_reason": "permission_prompt", "agent_state_at": "2026-07-24T18:40:00Z",
         "meta": {"repo": "acme/api"}}
        """.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.id == "fix-ci")
        #expect(s.archived == nil)
        #expect(s.isArchived == false)
    }

    // MARK: - `meta` degrades instead of failing (tier 1)

    /// A provider that puts a nested object under a `meta` key violates the
    /// contract's flat string-to-string map — but `meta` is untrusted input, so
    /// the offending key is dropped and every other key survives, including the
    /// identity keys adoption reads.
    @Test func aNestedObjectMetaValueIsDroppedAndTheRestOfTheMapSurvives() throws {
        let parentID = UUID().uuidString
        let json = """
        {"id": "s-1", "state": "running",
         "meta": {"repo": "acme/api", "branch": "fix-ci",
                  "tbd_parent_worktree_id": "\(parentID)",
                  "delivery": {"status": "failed", "error": "not verified"},
                  "tags": ["a", "b"],
                  "nothing": null}}
        """.data(using: .utf8)!

        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)

        #expect(s.meta?["repo"] == "acme/api")
        #expect(s.meta?["branch"] == "fix-ci")
        #expect(s.meta?["tbd_parent_worktree_id"] == parentID)
        #expect(s.meta?["delivery"] == nil)
        #expect(s.meta?["tags"] == nil)
        #expect(s.meta?["nothing"] == nil)
    }

    /// `meta` is a display map, so an unambiguously displayable scalar is kept
    /// in its literal form rather than thrown away.
    @Test func scalarMetaValuesCoerceToTheirLiteralString() throws {
        let json = """
        {"id": "s-1", "state": "running",
         "meta": {"attached": true, "detached": false, "turns": 42, "cost": 1.5}}
        """.data(using: .utf8)!

        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)

        #expect(s.meta?["attached"] == "true")
        #expect(s.meta?["detached"] == "false")
        #expect(s.meta?["turns"] == "42")
        #expect(s.meta?["cost"] == "1.5")
    }

    /// `meta` itself not being an object costs the map, never the session.
    @Test func aMetaThatIsNotAnObjectDegradesToNoMeta() throws {
        let json = #"{"id": "s-1", "state": "running", "meta": "not-a-map"}"#.data(using: .utf8)!
        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)
        #expect(s.id == "s-1")
        #expect(s.meta == nil)
    }

    // MARK: - Every optional field degrades, and only `id` is fatal (tier 1)

    /// The motivating field failure for all of this was a provider using the
    /// wrong JSON type, and `meta` was never the only place it could happen. A
    /// wrong-typed optional reads as absent — the same value a provider that
    /// omitted it would have produced — so the session survives with one fact
    /// missing instead of vanishing from the inventory and, two polls later,
    /// being tombstoned as `gone` while it is alive and healthy.
    @Test func aWrongTypedOptionalFieldCostsItsOwnFieldNotTheSession() throws {
        let json = """
        {"id": "s-1", "title": {"text": "fix CI"}, "created_at": 1700000000,
         "state": 7, "exit_code": "not-a-number", "agent_state": ["working"],
         "agent_state_reason": 3, "agent_state_at": false, "archived": "yes",
         "meta": {"repo": "acme/api"}}
        """.data(using: .utf8)!

        let s = try JSONDecoder().decode(RemoteSessionPayload.self, from: json)

        #expect(s.id == "s-1")
        #expect(s.title == nil)
        #expect(s.createdAt == nil)
        #expect(s.state == .unknown)
        #expect(s.exitCode == nil)
        #expect(s.agentState == .unknown)
        #expect(s.agentStateReason == nil)
        #expect(s.agentStateAt == nil)
        // A wrong-typed `archived` costs its own field too: absent means the
        // provider made no filing claim, which is what a caller that cannot
        // read one must assume.
        #expect(s.archived == nil)
        // The rest of the object is untouched by one field's failure.
        #expect(s.meta?["repo"] == "acme/api")
    }

    /// `id` is the exception, and the only one: without it the session has no
    /// identity, so there is nothing to mirror, adopt, or attach to.
    @Test func aSessionWithNoUsableIDIsStillSkipped() throws {
        let json = """
        {"sessions": [
          {"id": "good-1", "state": "running"},
          {"state": "running"},
          {"id": 7, "state": "running"},
          {"id": "good-2", "state": "exited", "exit_code": 0}]}
        """.data(using: .utf8)!

        let envelope = try JSONDecoder().decode(RemoteSessionListEnvelope.self, from: json)

        #expect(envelope.sessions.map(\.id) == ["good-1", "good-2"])
    }

    /// An element that is not an object at all cannot be a session, and costs
    /// only itself — the array-level leniency this pairs with.
    @Test func oneUndecodableElementDoesNotLoseTheOthers() throws {
        let json = """
        {"sessions": [
          {"id": "good-1", "state": "running"},
          42,
          {"id": "good-2", "state": "exited", "exit_code": 0}]}
        """.data(using: .utf8)!

        let envelope = try JSONDecoder().decode(RemoteSessionListEnvelope.self, from: json)

        #expect(envelope.sessions.map(\.id) == ["good-1", "good-2"])
    }

    /// The whole point of extending the leniency past `meta`: a session with a
    /// wrong-typed field stays IN the inventory, so the mirror never starts
    /// counting it absent and never marks a live session `gone`.
    @Test func aWrongTypedFieldNoLongerCostsASessionItsPlaceInTheInventory() throws {
        let json = """
        {"sessions": [
          {"id": "good-1", "state": "running"},
          {"id": "typo", "state": "running", "exit_code": "not-a-number"}]}
        """.data(using: .utf8)!

        let envelope = try JSONDecoder().decode(RemoteSessionListEnvelope.self, from: json)

        #expect(envelope.sessions.map(\.id) == ["good-1", "typo"])
        #expect(envelope.sessions.last?.state == .running)
        #expect(envelope.sessions.last?.exitCode == nil)
    }

    @Test func staleProjectionDemotesActiveStateWithoutMutatingTheSnapshot() {
        let original = RemoteSessionPayload(
            id: "x", title: "worker", state: .running,
            agentState: .working, agentStateReason: "tool")
        let projected = original.projectedForStaleSnapshot()

        #expect(projected.state == .unknown)
        #expect(projected.agentState == .unknown)
        #expect(projected.agentStateReason == nil)
        #expect(original.state == .running)
        #expect(original.agentState == .working)
    }

    @Test func staleProjectionPreservesAConfirmedExit() {
        let exited = RemoteSessionPayload(
            id: "x", state: .exited, exitCode: 0, agentState: .exited)
        #expect(exited.projectedForStaleSnapshot() == exited)
    }

    /// Filing and liveness are separate axes (docs/specs/2026-08-16-remote-lane-archive-design.md,
    /// "The filing decision travels back"). This projection demotes only the
    /// liveness axis — an archived-but-not-exited session must still read as
    /// archived after projection, even though its state and agent state are
    /// demoted to `.unknown`. Asserting both halves in one test means it
    /// cannot pass by the projection simply doing nothing.
    @Test func staleProjectionPreservesArchivedWhileDemotingLiveness() {
        let original = RemoteSessionPayload(
            id: "x", title: "worker", state: .running,
            agentState: .working, agentStateReason: "tool", archived: true)
        let projected = original.projectedForStaleSnapshot()

        #expect(projected.archived == .some(true))
        #expect(projected.isArchived == true)
        #expect(projected.state == .unknown)
        #expect(projected.agentState == .unknown)
    }

    @Test func providerStatusWithoutNewTimestampStillDecodes() throws {
        let json = #"{"config":{"name":"acme","exec":"/x"},"health":"ok"}"#.data(using: .utf8)!
        let status = try JSONDecoder().decode(RemoteProviderStatus.self, from: json)
        #expect(status.lastSuccessfulSnapshotAt == nil)
        #expect(status.hasStaleSnapshot == false)
    }

    @Test func describeDecodesCreateParams() throws {
        let json = """
        {"contract_versions": [1], "name": "example", "provider_version": "0.1.0",
         "capabilities": ["log", "attach"],
         "create_params": [
           {"name": "repo", "type": "string", "label": "Repository", "required": true},
           {"name": "size", "type": "enum", "label": "Size", "values": ["small","large"], "default": "small"}]}
        """.data(using: .utf8)!
        let d = try JSONDecoder().decode(ProviderDescribe.self, from: json)
        #expect(d.contractVersions == [1])
        #expect(d.capabilities.contains("log"))
        #expect(d.createParams[0].required == true)
        #expect(d.createParams[1].values == ["small", "large"])
        #expect(d.createParams[1].defaultValue == "small")
    }

    @Test func errorEnvelopeDecodes() throws {
        let json = """
        {"error": {"code": "auth_expired", "message": "token expired", "retryable": false,
                   "remediation": {"label": "Run login", "command": "aws sso login --profile acme"}}}
        """.data(using: .utf8)!
        let e = try JSONDecoder().decode(ProviderErrorEnvelope.self, from: json)
        #expect(e.error.code == "auth_expired")
        #expect(e.error.remediation?.command == "aws sso login --profile acme")
    }

    @Test func registryLoadsAndValidates() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-provider-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-providers.json")
        try #"[{"name": "example", "exec": "/usr/local/bin/example", "args": ["provider"]}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        let configs = try RemoteProviderRegistry.load(from: file)
        #expect(configs.count == 1)
        #expect(configs[0].name == "example")
        // Missing file → empty list, not an error.
        #expect(try RemoteProviderRegistry.load(from: dir.appendingPathComponent("nope.json")).isEmpty)
        // Duplicate names → throws.
        try #"[{"name": "a", "exec": "/x"}, {"name": "a", "exec": "/y"}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try RemoteProviderRegistry.load(from: file) }
    }

    @Test func registryRejectsEmptyExec() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-provider-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-providers.json")
        try #"[{"name": "example", "exec": ""}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: RemoteProviderRegistry.RegistryError.invalidEntry("example")) {
            try RemoteProviderRegistry.load(from: file)
        }
    }

    @Test func registryRejectsEmptyName() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-provider-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-providers.json")
        try #"[{"name": "", "exec": "/usr/local/bin/example"}]"#
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: RemoteProviderRegistry.RegistryError.invalidEntry("")) {
            try RemoteProviderRegistry.load(from: file)
        }
    }

    @Test func registryRejectsNonArrayJSON() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-provider-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("agent-providers.json")
        try #"{"name": "x"}"#
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: (any Error).self) { try RemoteProviderRegistry.load(from: file) }
    }

    @Test func agentProvidersPathHonorsTBDHome() {
        let path = TBDConstants.agentProvidersPath(environment: ["TBD_HOME": "/tmp/tbd-test-home"])
        #expect(path == "/tmp/tbd-test-home/agent-providers.json")
    }

    // MARK: - RemoteSessionInfo — id derivation + resolvedRepoID wire defaults

    @Test func sessionInfoIDMatchesDeterministicDerivation() {
        let info = RemoteSessionInfo(
            provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .running),
            gone: false, dismissed: false, lastSeen: Date())
        #expect(info.id == RemoteSessionIdentity.uuid(provider: "acme", sessionID: "s1"))
    }

    /// A payload from an OLDER daemon that never sent `id`/`resolvedRepoID`
    /// on the wire must still decode: `id` is recomputed (never trusted off
    /// the wire regardless), and `resolvedRepoID` defaults to nil.
    @Test func sessionInfoDecodesWhenIDAndResolvedRepoIDAreAbsent() throws {
        let json = """
        {"provider": "acme", "payload": {"id": "s1", "state": "running"},
         "gone": false, "dismissed": false, "lastSeen": \(Date().timeIntervalSinceReferenceDate)}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let info = try decoder.decode(RemoteSessionInfo.self, from: json)
        #expect(info.id == RemoteSessionIdentity.uuid(provider: "acme", sessionID: "s1"))
        #expect(info.resolvedRepoID == nil)
    }

    /// A mismatched `id` on the wire (e.g. a future/foreign producer) must
    /// be ignored — the type always recomputes rather than trusting it, so
    /// Swift-side correctness never depends on the wire's `id` field.
    @Test func sessionInfoIgnoresAWireIDThatDisagreesWithDerivation() throws {
        let bogus = UUID().uuidString
        let json = """
        {"id": "\(bogus)", "provider": "acme", "payload": {"id": "s1", "state": "running"},
         "gone": false, "dismissed": false, "lastSeen": \(Date().timeIntervalSinceReferenceDate)}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let info = try decoder.decode(RemoteSessionInfo.self, from: json)
        #expect(info.id.uuidString != bogus)
        #expect(info.id == RemoteSessionIdentity.uuid(provider: "acme", sessionID: "s1"))
    }

    @Test func sessionInfoRoundTripsResolvedRepoID() throws {
        let repoID = UUID()
        let info = RemoteSessionInfo(
            provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .running),
            gone: false, dismissed: false, lastSeen: Date(), resolvedRepoID: repoID)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(RemoteSessionInfo.self, from: try encoder.encode(info))
        #expect(decoded.resolvedRepoID == repoID)
    }

    // MARK: - RemoteSessionInfo — pinnedAt wire defaults

    /// A payload from a daemon predating the dock pin must decode with the
    /// session simply unpinned, not fail.
    @Test func sessionInfoDecodesWhenPinnedAtIsAbsent() throws {
        let json = """
        {"provider": "acme", "payload": {"id": "s1", "state": "running"},
         "gone": false, "dismissed": false, "lastSeen": \(Date().timeIntervalSinceReferenceDate)}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let info = try decoder.decode(RemoteSessionInfo.self, from: json)
        #expect(info.pinnedAt == nil)
    }

    @Test func sessionInfoRoundTripsPinnedAt() throws {
        let pinnedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let info = RemoteSessionInfo(
            provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .running),
            gone: false, dismissed: false, lastSeen: Date(), pinnedAt: pinnedAt)
        let decoded = try JSONDecoder().decode(
            RemoteSessionInfo.self, from: try JSONEncoder().encode(info))
        #expect(decoded.pinnedAt == pinnedAt)
    }

    // MARK: - RemoteSessionInfo — exitedAt wire defaults

    /// A payload from a daemon predating `exitedAt` must decode with the field
    /// nil, not fail.
    @Test func sessionInfoDecodesWhenExitedAtIsAbsent() throws {
        let json = """
        {"provider": "acme", "payload": {"id": "s1", "state": "exited"},
         "gone": false, "dismissed": false, "lastSeen": \(Date().timeIntervalSinceReferenceDate)}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        let info = try decoder.decode(RemoteSessionInfo.self, from: json)
        #expect(info.exitedAt == nil)
    }

    @Test func sessionInfoRoundTripsExitedAt() throws {
        let exitedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let info = RemoteSessionInfo(
            provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .exited),
            gone: false, dismissed: false, lastSeen: Date(), exitedAt: exitedAt)
        let decoded = try JSONDecoder().decode(
            RemoteSessionInfo.self, from: try JSONEncoder().encode(info))
        #expect(decoded.exitedAt == exitedAt)
    }

    // MARK: - RemoteProviderStatus — freshnessUnreadable wire defaults

    /// A status payload from a daemon predating the field must decode as
    /// "readable", not fail. `RemoteProviderStatus` hand-writes `init(from:)`
    /// precisely because Swift's synthesized one ignores property defaults.
    @Test func providerStatusDecodesWhenFreshnessUnreadableIsAbsent() throws {
        let json = """
        {"config": {"name": "acme", "exec": "/x"}, "health": "stale",
         "errorMessage": "inventory unavailable"}
        """.data(using: .utf8)!
        let status = try JSONDecoder().decode(RemoteProviderStatus.self, from: json)
        #expect(status.freshnessUnreadable == false)
        // No snapshot on file and not unreadable — nothing cached to
        // misrepresent, so this must not gate.
        #expect(status.hasStaleSnapshot == false)
    }

    @Test func providerStatusRoundTripsFreshnessUnreadable() throws {
        let status = RemoteProviderStatus(
            config: RemoteProviderConfig(name: "acme", exec: "/x"), describe: nil,
            health: .stale, errorMessage: nil, remediationLabel: nil, remediationCommand: nil,
            lastSuccessfulSnapshotAt: nil, freshnessUnreadable: true)
        let decoded = try JSONDecoder().decode(
            RemoteProviderStatus.self, from: try JSONEncoder().encode(status))
        #expect(decoded.freshnessUnreadable)
        // An unreadable freshness row gates even with no timestamp on file.
        #expect(decoded.hasStaleSnapshot)
    }

    /// The gate is about cached rows being misrepresented, so a HEALTHY
    /// provider never gates regardless of how the freshness row read.
    @Test func providerStatusHealthyNeverCountsAsStaleSnapshot() throws {
        #expect(
            RemoteProviderStatus.isStaleSnapshot(
                health: .ok, lastSuccessfulSnapshotAt: Date(), freshnessUnreadable: true) == false)
    }

    @Test func setPinParamsRoundTrip() throws {
        let params = RemoteSetPinParams(provider: "acme", sessionID: "s1", pinned: true)
        let decoded = try JSONDecoder().decode(
            RemoteSetPinParams.self, from: try JSONEncoder().encode(params))
        #expect(decoded.provider == "acme")
        #expect(decoded.sessionID == "s1")
        #expect(decoded.pinned)
    }

    // MARK: - `remote.create`'s TBD-local parent

    /// The nested `+` sends the worktree the lane should hang under. It is not
    /// a provider parameter — it never enters `paramsJSON` — so it survives as
    /// its own field or not at all.
    @Test func createParamsRoundTripTheParentWorktreeID() throws {
        let parent = UUID()
        let params = RemoteCreateParams(
            provider: "acme", paramsJSON: #"{"repo":"acme/api"}"#, parentWorktreeID: parent)
        let decoded = try JSONDecoder().decode(
            RemoteCreateParams.self, from: try JSONEncoder().encode(params))
        #expect(decoded.provider == "acme")
        #expect(decoded.paramsJSON == #"{"repo":"acme/api"}"#)
        #expect(decoded.parentWorktreeID == parent)
    }

    /// A top-level create omits it, and so does every set of params an older
    /// app encoded — neither may fail to decode.
    @Test func createParamsDecodeWhenTheParentWorktreeIDIsAbsent() throws {
        let json = #"{"provider": "acme", "paramsJSON": "{}"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(RemoteCreateParams.self, from: json)
        #expect(decoded.provider == "acme")
        #expect(decoded.parentWorktreeID == nil)
    }

    /// The default keeps every existing call site — the repo header's create,
    /// the Remote section's — meaning "top level" without saying so.
    @Test func createParamsDefaultToNoParent() {
        #expect(RemoteCreateParams(provider: "acme", paramsJSON: "{}").parentWorktreeID == nil)
    }
}

/// The optional `transcript` hint on a Session object
/// (`docs/remote-provider-contract.md` § Transcript hint): decoded when well
/// formed, read as absent otherwise, and never allowed to cost the session.
@Suite("RemoteSessionPayload transcript hint")
struct RemoteSessionPayloadTranscriptHintTests {

    @Test func aHintDecodes() throws {
        let json = #"{"id":"s","state":"running","transcript":{"id":"conv-1","size":1048576}}"#
        let p = try JSONDecoder().decode(RemoteSessionPayload.self, from: Data(json.utf8))
        #expect(p.transcript == RemoteTranscriptHint(id: "conv-1", size: 1_048_576))
    }

    @Test func anAbsentHintIsNil() throws {
        let json = #"{"id":"s","state":"running"}"#
        let p = try JSONDecoder().decode(RemoteSessionPayload.self, from: Data(json.utf8))
        #expect(p.id == "s")
        #expect(p.transcript == nil)
    }

    @Test(arguments: [
        #""transcript":"conv-1""#, #""transcript":{"id":"conv-1"}"#,
        #""transcript":{"size":3}"#, #""transcript":{"id":7,"size":3}"#,
    ])
    func aMalformedHintReadsAsAbsentAndKeepsTheSession(_ field: String) throws {
        let json = #"{"id":"s","state":"running",\#(field)}"#
        let p = try JSONDecoder().decode(RemoteSessionPayload.self, from: Data(json.utf8))
        #expect(p.id == "s")
        #expect(p.state == .running)
        #expect(p.transcript == nil)
    }

    @Test func withoutTranscriptHintDropsOnlyTheHint() {
        let p = RemoteSessionPayload(id: "s", title: "t", state: .running, agentState: .working,
                                     meta: ["repo": "acme"], archived: false,
                                     transcript: RemoteTranscriptHint(id: "c", size: 1))
        let stripped = p.withoutTranscriptHint
        #expect(stripped.transcript == nil)
        #expect(stripped == RemoteSessionPayload(id: "s", title: "t", state: .running, agentState: .working,
                                                 meta: ["repo": "acme"], archived: false))
    }

    /// A stripped payload encodes with no `transcript` key at all, which is
    /// what keeps a mirrored row's payload string stable as the hint moves.
    @Test func aStrippedPayloadEncodesNoTranscriptKey() throws {
        let p = RemoteSessionPayload(id: "s", state: .running,
                                     transcript: RemoteTranscriptHint(id: "c", size: 1))
        let full = try #require(String(bytes: try JSONEncoder().encode(p), encoding: .utf8))
        let stripped = try #require(
            String(bytes: try JSONEncoder().encode(p.withoutTranscriptHint), encoding: .utf8))
        #expect(full.contains("\"transcript\""))
        #expect(!stripped.contains("\"transcript\""))
    }

    @Test func cursorExpiredCodeMatchesTheContract() {
        #expect(ProviderErrorObject.cursorExpiredCode == "cursor_expired")
    }
}
