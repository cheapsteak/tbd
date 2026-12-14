import Foundation
import TBDKernel
import Testing
@testable import TBDServer

@Suite("Job plist")
struct JobPlistTests {
    static func make(
        id: UUID = UUID(),
        environment: [String: String] = ["PATH": "/usr/bin", "TBD_HANDOVER_FROM_PID": "77"],
        fileLimits: (soft: UInt64, hard: UInt64) = (soft: 256, hard: 10240)
    ) -> JobPlist {
        JobPlist.make(launchID: id, labelPrefix: HelperLaunchJob.daemonLabelPrefix, helperExecutable: "/h/TBDServer",
                      launchDirectory: "/d", daemonPath: "/acme/TBDDaemon", logPath: "/tmp/tbdd.log",
                      launcherEnvironment: environment, helperVersion: 1,
                      workingDirectory: "/w", umask: 0o022, fileLimits: fileLimits)
    }

    @Test func everyKeyTheSpecNames() {
        let id = UUID()
        let plist = JobPlist.make(launchID: id, labelPrefix: HelperLaunchJob.daemonLabelPrefix, helperExecutable: "/h/TBDServer",
            launchDirectory: "/d", daemonPath: "/acme/TBDDaemon", logPath: "/tmp/tbdd.log",
            launcherEnvironment: ["PATH": "/usr/bin", "TBD_HANDOVER_FROM_PID": "77"], helperVersion: 1,
            workingDirectory: "/w", umask: 0o022, fileLimits: (soft: 256, hard: 10240)).propertyList()
        #expect(plist["Label"] as? String == "com.github.cheapsteak.tbd.daemon.\(id.uuidString)")
        #expect(plist["ProgramArguments"] as? [String] == ["/h/TBDServer", "--job", "/d", "/acme/TBDDaemon", "/tmp/tbdd.log"])
        #expect(plist["RunAtLoad"] as? Bool == true); #expect(plist["KeepAlive"] as? Bool == false)
        #expect(plist["AbandonProcessGroup"] as? Bool == true); #expect(plist["ProcessType"] as? String == "Interactive")
        let env = plist["EnvironmentVariables"] as? [String: String]
        #expect(env?["TBD_LAUNCH_MODE"] == "helper"); #expect(env?["TBD_HELPER_VERSION"] == "1"); #expect(env?["TBD_HANDOVER_FROM_PID"] == "77")
        #expect(plist["WorkingDirectory"] as? String == "/w"); #expect(plist["Umask"] as? Int == 0o022)
        #expect((plist["SoftResourceLimits"] as? [String: Any])?["NumberOfFiles"] as? Int == 256)
        #expect((plist["HardResourceLimits"] as? [String: Any])?["NumberOfFiles"] as? Int == 10240)
    }

    @Test func twoLaunchesGetTwoLabels() {
        let first = Self.make()
        let second = Self.make()
        #expect(first.label != second.label)
        #expect(first.label.hasPrefix(HelperLaunchJob.daemonLabelPrefix))
        #expect(second.label.hasPrefix(HelperLaunchJob.daemonLabelPrefix))
    }

    @Test func anUnlimitedHardLimitIsOmitted() {
        let job = Self.make(fileLimits: (soft: 256, hard: JobPlist.unlimited))
        #expect(job.hardFileLimit == nil)
        #expect(job.softFileLimit == 256)
        let plist = job.propertyList()
        #expect(plist["HardResourceLimits"] == nil)
        #expect((plist["SoftResourceLimits"] as? [String: Any])?["NumberOfFiles"] as? Int == 256)
    }

    @Test func aLaunchDropsAnInheritedFallbackReason() {
        let job = Self.make(environment: ["TBD_LAUNCH_FALLBACK_REASON": "stale", "TBD_LAUNCH_MODE": "direct"])
        #expect(job.environment["TBD_LAUNCH_FALLBACK_REASON"] == nil)
        #expect(job.environment["TBD_LAUNCH_MODE"] == "helper")
        let env = job.propertyList()["EnvironmentVariables"] as? [String: String]
        #expect(env?.keys.contains("TBD_LAUNCH_FALLBACK_REASON") == false)
        #expect(env?["TBD_LAUNCH_MODE"] == "helper")
    }

    @Test func environmentValuesSurviveThePlist() throws {
        let values = ["NEWLINE": "a\nb", "EQUALS": "k=v=w", "QUOTE": "quote\"s", "UNICODE": "café ✓"]
        let data = try Self.make(environment: values).xmlData()
        let decoded = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        let env = try #require(decoded?["EnvironmentVariables"] as? [String: String])
        for (key, value) in values {
            // Byte comparison: String equality is canonical equivalence, which
            // would hide a normalization the round trip applied.
            #expect(env[key].map { Array($0.utf8) } == Array(value.utf8), "\(key)")
        }
    }
}
