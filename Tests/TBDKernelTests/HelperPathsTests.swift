import Foundation
import Testing
import TBDKernel

@Suite("Helper paths")
struct HelperPathsTests {
    @Test func pathsFollowTBDHomeWithASpace() {
        let env = ["TBD_HOME": "/tmp/acme home/tbd"]
        #expect(KernelPaths.helperExecutable(version: 7, environment: env).path
            == "/tmp/acme home/tbd/helper/7/TBD Server.app/Contents/MacOS/TBDServer")
        #expect(KernelPaths.helperLaunchesDir(environment: env).path.hasSuffix("/helper/launches"))
        #expect(KernelPaths.helperVersionsLock(environment: env).path == "/tmp/acme home/tbd/helper/versions.lock")
        #expect(KernelPaths.helperLastUsedStamp(version: 7, environment: env).path == "/tmp/acme home/tbd/helper/7/last-used")
    }

    @Test func labelPrefixesAreDistinct() {
        #expect(!HelperLaunchJob.daemonLabelPrefix.hasPrefix(HelperLaunchJob.testLabelPrefix))
        #expect(!HelperLaunchJob.testLabelPrefix.hasPrefix(HelperLaunchJob.daemonLabelPrefix))
        #expect(HelperLaunchJob.serviceTarget(label: "x", userID: 501) == "gui/501/x")
        #expect(HelperLaunchJob.domain(userID: 501) == "gui/501")
    }
}
