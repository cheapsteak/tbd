import Foundation
import Testing
import ArgumentParser

@testable import TBDCLI

@Suite("DoctorCommand")
struct DoctorCommandTests {
    @Test func registeredAsSubcommand() {
        let names = TBDCommand.configuration.subcommands.map { String(describing: $0) }
        #expect(names.contains("DoctorCommand"))
    }

    @Test func parsesWithoutArgs() throws {
        let cmd = try DoctorCommand.parse([])
        #expect(cmd.dryRun == false)
    }

    @Test func parsesDryRunFlag() throws {
        let cmd = try DoctorCommand.parse(["--dry-run"])
        #expect(cmd.dryRun == true)
    }

    /// `tbd doctor sessions` is a subcommand, and adding it leaves `tbd doctor`
    /// and its `--dry-run` parsing to the CLI-install check as before.
    @Test func sessionsIsASubcommand() throws {
        let sessions = try TBDCommand.parseAsRoot(["doctor", "sessions"])
        #expect(sessions is DoctorSessionsCommand)

        let doctor = try #require(try TBDCommand.parseAsRoot(["doctor", "--dry-run"]) as? DoctorCommand)
        #expect(doctor.dryRun == true)

        let bare = try TBDCommand.parseAsRoot(["doctor"])
        #expect(bare is DoctorCommand)
    }
}
