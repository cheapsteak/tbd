import Foundation
import Testing
@testable import TBDApp
import TestSupport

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

    @Test("a log path whose file does not exist leaves both streams on the null device")
    func aMissingLogFileKeepsTheNullDevices() {
        let process = ProcessDaemonLaunchRunner.makeDirectProcess(
            daemonPath: "/opt/acme/tbdd", fallbackReason: nil,
            logPath: "/tmp/acme-absent-\(UUID().uuidString)/tbdd.log", environment: Self.stale)
        #expect((process.standardOutput as? FileHandle) === FileHandle.nullDevice)
        #expect((process.standardError as? FileHandle) === FileHandle.nullDevice)
    }

    @Test("a log path whose file exists takes both streams, through one handle")
    func anExistingLogFileTakesBothStreams() throws {
        let root = fencedScratchRoot(prefix: "tbdlg")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let logPath = root + "/tbdd.log"
        #expect(FileManager.default.createFile(atPath: logPath, contents: nil))

        let process = ProcessDaemonLaunchRunner.makeDirectProcess(
            daemonPath: "/opt/acme/tbdd", fallbackReason: nil, logPath: logPath, environment: Self.stale)
        let output = try #require(process.standardOutput as? FileHandle)
        #expect(output !== FileHandle.nullDevice)
        #expect((process.standardError as? FileHandle) === output)
        // The handle is the log file: what goes through it lands there.
        try output.write(contentsOf: Data("acme\n".utf8))
        #expect(try String(contentsOfFile: logPath, encoding: .utf8) == "acme\n")
    }
}
