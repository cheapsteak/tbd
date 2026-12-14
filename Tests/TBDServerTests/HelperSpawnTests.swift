import Foundation
import Testing
@testable import TBDServer

/// `HelperSpawn.spawn`'s failure reason, and the C vectors it hands
/// `posix_spawn`. The only test in this target that calls `posix_spawn` does
/// so against a path that does not exist, so it spawns nothing.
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

    @Test func aVectorHoldsEveryStringThenNil() throws {
        let vector = try #require(HelperSpawn.cStringVector(["/acme/TBDDaemon", "--serve", ""]))
        defer { for entry in vector { free(entry) } }

        #expect(vector.count == 4)
        #expect(vector.last == .some(nil))
        let strings = vector.dropLast().map { $0.map { String(cString: $0) } }
        #expect(strings == ["/acme/TBDDaemon", "--serve", ""])
    }

    /// A copy that fails leaves no vector at all, never one cut short at the
    /// failed entry, and every copy made before it is released.
    @Test func aFailedCopyIsNoVector() {
        var made: [UnsafeMutablePointer<CChar>] = []
        var released: [UnsafeMutablePointer<CChar>] = []

        let vector = HelperSpawn.cStringVector(
            ["HOME=/acme", "TBD_HOME=/acme/tbd", "PATH=/usr/bin", "TERM=xterm-256color"],
            duplicate: { string in
                guard !string.hasPrefix("PATH=") else { return nil }
                let copy = strdup(string)
                if let copy { made.append(copy) }
                return copy
            },
            release: { copy in
                released.append(copy)
                free(copy)
            })

        #expect(vector == nil)
        #expect(made.count == 2)
        #expect(released == made)
    }
}
