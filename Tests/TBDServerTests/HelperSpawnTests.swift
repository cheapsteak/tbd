import Foundation
import Testing
@testable import TBDServer

/// `HelperSpawn.spawn`'s failure reason. The only test in this target that
/// calls `posix_spawn`, against a path that does not exist, so it spawns
/// nothing.
@Suite("Helper spawn")
struct HelperSpawnTests {
    @Test func aMissingExecutableIsAReason() throws {
        // The options `--job` uses, so the session flag and the disclaim call
        // are set up for real before `posix_spawn` refuses the path.
        let result = HelperSpawn.spawn(path: "/nonexistent/acme", arguments: ["--serve"], environment: [:],
                                       outputFD: nil,
                                       options: HelperSpawn.Options(newSession: true, disclaimResponsibility: true))

        guard case .failure(let failure) = result else {
            Issue.record("spawning /nonexistent/acme succeeded: \(result)")
            return
        }
        #expect(failure.reason.hasPrefix("posix_spawn /nonexistent/acme failed:"))
        #expect(failure.errorDescription == failure.reason)
    }
}
