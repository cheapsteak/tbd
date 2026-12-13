import Foundation
import Testing
@testable import TBDApp

@Suite("Daemon launch process")
struct DaemonLaunchProcessTests {
    @Test("sets no QoS clamp, so sessions inherit default scheduling")
    func noQualityOfServiceClamp() {
        let process = DaemonClient.makeDaemonProcess(executablePath: "/opt/acme/tbdd")
        #expect(process.qualityOfService == .default)
    }

    @Test("targets the given executable with output sent to the null device")
    func executableAndOutput() {
        let process = DaemonClient.makeDaemonProcess(executablePath: "/opt/acme/tbdd")
        #expect(process.executableURL == URL(fileURLWithPath: "/opt/acme/tbdd"))
        #expect((process.standardOutput as? FileHandle) === FileHandle.nullDevice)
        #expect((process.standardError as? FileHandle) === FileHandle.nullDevice)
    }

    /// What a daemon launched by an earlier launch passes on: the labels of
    /// its own launch, which must not describe this one.
    private static let stale = [
        "PATH": "/usr/bin",
        "TBD_LAUNCH_MODE": "helper",
        "TBD_HELPER_VERSION": "1",
        "TBD_LAUNCH_FALLBACK_REASON": "old",
    ]

    @Test("a plain direct launch drops the launch labels it inherited")
    func aPlainLaunchDropsInheritedLabels() {
        let process = ProcessDaemonLaunchRunner.makeDirectProcess(
            daemonPath: "/opt/acme/tbdd", fallbackReason: nil, environment: Self.stale)
        #expect(process.environment == ["PATH": "/usr/bin"])
    }

    @Test("a fallback launch carries its own reason and no inherited label")
    func aFallbackCarriesOnlyItsOwnReason() {
        let process = ProcessDaemonLaunchRunner.makeDirectProcess(
            daemonPath: "/opt/acme/tbdd", fallbackReason: "x", environment: Self.stale)
        #expect(process.environment == ["PATH": "/usr/bin", "TBD_LAUNCH_FALLBACK_REASON": "x"])
    }

    @Test("the direct launch is still makeDaemonProcess: the given executable, null-device output, no QoS clamp")
    func theDirectProcessKeepsTheNullDevices() {
        let process = ProcessDaemonLaunchRunner.makeDirectProcess(
            daemonPath: "/opt/acme/tbdd", fallbackReason: "x", environment: Self.stale)
        #expect(process.executableURL == URL(fileURLWithPath: "/opt/acme/tbdd"))
        #expect((process.standardOutput as? FileHandle) === FileHandle.nullDevice)
        #expect((process.standardError as? FileHandle) === FileHandle.nullDevice)
        #expect(process.qualityOfService == .default)
    }
}
