import DaemonTestSupport
import Foundation
import Testing
import TestSupport
@testable import TBDDaemonLib
@testable import TBDShared

@Suite("daemon.status launch info")
struct DaemonStatusLaunchInfoTests {
    private func makeRouter() throws -> RPCRouter {
        let db = try TBDDatabase(inMemory: true)
        return RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(
                db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(),
            actuationLog: makeTestActuationLog()
        )
    }

    private func status(_ router: RPCRouter) async throws -> DaemonStatusResult {
        let response = await router.handle(RPCRequest(method: RPCMethod.daemonStatus))
        #expect(response.success)
        return try response.decodeResult(DaemonStatusResult.self)
    }

    @Test func statusCarriesTheLaunchFacts() async throws {
        let router = try makeRouter()
        router.launchInfo = DaemonLaunchInfo(environment: ["TBD_LAUNCH_MODE": "helper", "TBD_HELPER_VERSION": "1"])
        let result = try await status(router)
        #expect(result.launchMode == "helper")
        #expect(result.helperVersion == "1")
        #expect(result.launchFallbackReason == nil)
    }

    @Test func aDirectLaunchReportsNoMode() async throws {
        let info = DaemonLaunchInfo(environment: [:])
        #expect(info.launchMode == nil)
        #expect(info.launchFallbackReason == nil)
        #expect(info.helperVersion == nil)
        let empty = DaemonLaunchInfo(environment: ["TBD_LAUNCH_MODE": ""])
        #expect(empty.launchMode == nil)
    }

    @Test func anOldStatusDecodes() throws {
        let json = #"{"version":"1","uptime":2,"connectedClients":0}"#
        let decoded = try JSONDecoder().decode(DaemonStatusResult.self, from: Data(json.utf8))
        #expect(decoded.launchMode == nil)
        #expect(decoded.launchFallbackReason == nil)
        #expect(decoded.helperVersion == nil)
    }
}
