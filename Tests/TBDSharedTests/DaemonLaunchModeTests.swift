import Foundation
import Testing
@testable import TBDShared

@Suite("DaemonLaunchMode")
struct DaemonLaunchModeTests {
    @Test func aHelperPathWithSpacesRoundTrips() {
        let mode = DaemonLaunchMode.helper(
            executablePath: "/tmp/acme home/helper/1/TBD Server.app/Contents/MacOS/TBDServer")
        #expect(DaemonLaunchMode(outputLine: mode.outputLine + "\n") == mode)
    }

    @Test func directRoundTrips() {
        #expect(DaemonLaunchMode(outputLine: DaemonLaunchMode.direct.outputLine + "\n") == .direct)
    }

    @Test(arguments: ["", "banana", "helper ", "helper relative/path", "HELPER /x",
                      "helper /x\nlog line", "log line\nhelper /x"])
    func anythingElseReadsDirect(_ line: String) {
        #expect(DaemonLaunchMode(outputLine: line) == .direct)
    }

    @Test func aHomeWithASpaceParses() {
        let home = "/tmp/acme home/tbd"
        #expect(DaemonLaunchMode.parseProbeArguments(DaemonLaunchMode.probeArguments(home: home)) == home)
    }

    @Test(arguments: [[], ["--launch-mode"], ["--launch-mode", "--home"],
                      ["--launch-mode", "--home", ""], ["--launch-mode", "--home", "/a", "x"]] as [[String]])
    func otherArgumentsAreNoProbe(_ arguments: [String]) {
        #expect(DaemonLaunchMode.parseProbeArguments(arguments) == nil)
    }

    @Test func theProbeEnvironmentIsFenced() {
        let env = DaemonLaunchMode.fencedProbeEnvironment(
            base: ["PATH": "/usr/bin", "TBD_HOME": "/Users/acme/tbd",
                   "TBD_HANDOVER_FROM_PID": "77", "HOME": "/Users/acme",
                   "TBD_SOCKET_PATH": "/tmp/acme.sock", "TBD_MOD_SOCKET_PATH": "/tmp/acme-mod.sock"],
            fence: "/tmp/f")
        #expect(env == ["PATH": "/usr/bin", "TBD_HOME": "/tmp/f/tbd", "TBD_SOCKET_PATH": "/tmp/f/s",
                        "TBD_MOD_SOCKET_PATH": "/tmp/f/m", "HOME": "/tmp/f", "CFFIXED_USER_HOME": "/tmp/f"])
    }
}
