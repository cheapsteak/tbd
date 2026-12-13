import Foundation
import Testing
@testable import TBDCLI
@testable import TBDShared

/// `tbd doctor sessions` reports facts: how the daemon was launched, whether
/// each live session's holder is protected (a TBD Server `--serve` and no GUI
/// app in its coalition), and what this shell can reach. These tests pin the
/// pure report and `diagnose` against a fake probe; nothing here reads the
/// process table, the network or the user's folders.
@Suite("doctor sessions")
struct DoctorSessionsTests {
    // MARK: - exposure

    @Test func aHolderWithServeAndNoAppIsProtected() {
        let holder = placement(coalition: 900, company: CoalitionCompany(hasServe: true, apps: []))
        #expect(SessionsDiagnosisReport.exposure(of: holder) == .protected)
    }

    @Test func aHolderUnderAPreviousServeIsProtected() async throws {
        // After a handover the daemon runs under a new --serve in coalition 800,
        // while this holder stays under the previous --serve in coalition 700.
        let terminal = makeTerminal(holderPID: getpid())
        let probes = FakeSessionsProbes()
        probes.coalitions = [4100: 800, getpid(): 700]
        probes.members = [800: [serveMember], 700: [serveMember]]
        let diagnosis = await DoctorSessions.diagnose(
            status: status(), daemonPID: 4100, terminals: [terminal], probes: probes)
        let holder = try #require(diagnosis.holders.first)
        #expect(diagnosis.daemon?.coalition == 800)
        #expect(holder.holder.coalition == 700)
        let exposure = SessionsDiagnosisReport.exposure(of: holder)
        #expect(exposure == .protected)
    }

    @Test func aHolderBesideAnAppIsExposed() {
        let beside = placement(coalition: 900, company: CoalitionCompany(hasServe: true, apps: ["iTerm"]))
        #expect(SessionsDiagnosisReport.exposure(of: beside) == .exposed("shares a coalition with iTerm"))

        let besideTwo = placement(coalition: 900, company: CoalitionCompany(hasServe: false, apps: ["iTerm", "TBD"]))
        #expect(SessionsDiagnosisReport.exposure(of: besideTwo) == .exposed("shares a coalition with iTerm, TBD"))
    }

    @Test func aHolderWithNoServeIsExposed() {
        let holder = placement(coalition: 900, company: CoalitionCompany(hasServe: false, apps: []))
        #expect(SessionsDiagnosisReport.exposure(of: holder) == .exposed("no TBD Server in its coalition"))
    }

    @Test func anUnreadableHolderIsUnknown() {
        let noCoalition = placement(coalition: nil, company: CoalitionCompany(hasServe: true, apps: []))
        #expect(SessionsDiagnosisReport.exposure(of: noCoalition) == .unknown("its coalition could not be read"))

        let noCompany = placement(coalition: 900, company: nil)
        #expect(SessionsDiagnosisReport.exposure(of: noCompany) == .unknown("its coalition could not be read"))
    }

    /// Without LaunchServices' list no app can be ruled out, so a `--serve`
    /// alone does not make a holder protected; a missing `--serve` still
    /// exposes it.
    @Test func anUnlistedCoalitionIsUnknownUnlessItLacksAServe() {
        let withServe = placement(coalition: 900, company: CoalitionCompany(hasServe: true, apps: nil))
        #expect(SessionsDiagnosisReport.exposure(of: withServe)
            == .unknown("the running applications could not be listed"))

        let withoutServe = placement(coalition: 900, company: CoalitionCompany(hasServe: false, apps: nil))
        #expect(SessionsDiagnosisReport.exposure(of: withoutServe) == .exposed("no TBD Server in its coalition"))

        let text = SessionsDiagnosisReport.render(SessionsDiagnosis(
            launchMode: "helper", fallbackReason: nil, helperVersion: "1", daemon: nil, holders: [withServe],
            responsibleProcess: nil, folders: [], localNetwork: .noGateway, insideTBDSession: true))
        #expect(text.contains(": unknown (the running applications could not be listed)"))
    }

    // MARK: - executables

    @Test func aServeExecutableIsRecognizedInAnyVersionDirectory() {
        for version in ["1", "7"] {
            let path = "/Users/acme/tbd/helper/\(version)/TBD Server.app/Contents/MacOS/TBDServer"
            #expect(SessionsDiagnosisReport.isServeExecutable(path))
            // A --serve is never counted as an app, even were it listed.
            let company = SessionsDiagnosisReport.company(
                members: [CoalitionProcess(pid: 70, executablePath: path)], runningApplications: [70])
            #expect(company == CoalitionCompany(hasServe: true, apps: []))
        }
    }

    /// An executable inside an `.app` bundle that LaunchServices does not list,
    /// such as a framework's `Python.app` run as a command, does not expose
    /// the holder; one it lists as a running application does.
    @Test func aBundleExecutableCountsOnlyWhenItIsARunningApplication() {
        let python = CoalitionProcess(
            pid: 50, executablePath: "/opt/acme/Frameworks/Python.framework/Versions/3.13/Resources/Python.app/Contents/MacOS/Python")
        let iTerm = CoalitionProcess(pid: 60, executablePath: "/Applications/iTerm.app/Contents/MacOS/iTerm2")

        let notRunning = SessionsDiagnosisReport.company(members: [python], runningApplications: [1, 60])
        #expect(notRunning == CoalitionCompany(hasServe: false, apps: []))
        #expect(SessionsDiagnosisReport.exposure(of: placement(coalition: 900, company: CoalitionCompany(
            hasServe: true, apps: notRunning.apps))) == .protected)

        let running = SessionsDiagnosisReport.company(members: [python, iTerm], runningApplications: [1, 60])
        #expect(running == CoalitionCompany(hasServe: false, apps: ["iTerm"]))
        #expect(SessionsDiagnosisReport.exposure(of: placement(coalition: 900, company: CoalitionCompany(
            hasServe: true, apps: running.apps))) == .exposed("shares a coalition with iTerm"))
    }

    @Test func aRunningApplicationOutsideABundleIsNamedByItsFile() {
        let agent = CoalitionProcess(pid: 80, executablePath: "/usr/libexec/acme-agent")
        let company = SessionsDiagnosisReport.company(members: [agent], runningApplications: [80])
        #expect(company == CoalitionCompany(hasServe: false, apps: ["acme-agent"]))
    }

    @Test func withoutTheListAServeIsStillSeen() {
        let serve = CoalitionProcess(
            pid: 70, executablePath: "/Users/acme/tbd/helper/1/TBD Server.app/Contents/MacOS/TBDServer")
        let iTerm = CoalitionProcess(pid: 60, executablePath: "/Applications/iTerm.app/Contents/MacOS/iTerm2")
        let company = SessionsDiagnosisReport.company(members: [serve, iTerm], runningApplications: nil)
        #expect(company == CoalitionCompany(hasServe: true, apps: nil))
    }

    /// A live member the kernel gives no path for, such as another user's
    /// process, still counts: an app by LaunchServices' list, named by its
    /// pid, and otherwise a process that may be the `--serve`.
    @Test func aMemberWithNoPathIsStillCompany() {
        let serve = CoalitionProcess(
            pid: 70, executablePath: "/Users/acme/tbd/helper/1/TBD Server.app/Contents/MacOS/TBDServer")
        let hidden = CoalitionProcess(pid: 61, executablePath: nil)

        let listed = SessionsDiagnosisReport.company(members: [serve, hidden], runningApplications: [61])
        #expect(listed == CoalitionCompany(hasServe: true, apps: ["pid 61"]))
        #expect(SessionsDiagnosisReport.exposure(of: placement(coalition: 900, company: listed))
            == .exposed("shares a coalition with pid 61"))

        // Beside a --serve, an unlisted member is no app, and the holder is
        // protected.
        let besideServe = SessionsDiagnosisReport.company(members: [serve, hidden], runningApplications: [1])
        #expect(besideServe == CoalitionCompany(hasServe: true, apps: [], unidentified: true))
        #expect(SessionsDiagnosisReport.exposure(of: placement(coalition: 900, company: besideServe)) == .protected)

        // With no --serve seen, it may be the --serve itself.
        let alone = SessionsDiagnosisReport.company(members: [hidden], runningApplications: [1])
        #expect(alone == CoalitionCompany(hasServe: false, apps: [], unidentified: true))
        #expect(SessionsDiagnosisReport.exposure(of: placement(coalition: 900, company: alone))
            == .unknown("a process in its coalition could not be identified"))
    }

    /// Only a pid no process runs as has exited; another user's process, which
    /// `kill(pid, 0)` refuses with `EPERM`, has not.
    @Test func onlyAMissingProcessHasExited() {
        #expect(!SystemSessionsProbes.hasExited(getpid()))
        // launchd, which runs as root.
        #expect(!SystemSessionsProbes.hasExited(1))
        // Above PID_MAX, so no process can have it.
        #expect(SystemSessionsProbes.hasExited(Int32.max))
    }

    @Test func aPlainExecutableIsNeither() {
        let path = "/usr/bin/zsh"
        #expect(!SessionsDiagnosisReport.isServeExecutable(path))
        #expect(SessionsDiagnosisReport.appName(ofExecutable: path) == nil)
        #expect(SessionsDiagnosisReport.appName(ofExecutable: "/Applications/iTerm.app/Contents/MacOS/iTerm2") == "iTerm")
    }

    // MARK: - running applications

    @Test func runningApplicationPidsAreReadFromLsappinfoList() {
        let output = """
         1) "loginwindow" ASN:0x0-0x1001:
            bundleID="com.apple.loginwindow"
            executable path="/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
            pid = 620 token=[sess=100014 pid=620 uid:0,0,4294967295] type="UIElement" flavor=3
            coalition: 382  { 620 991 }
         2) "iTerm2" ASN:0x0-0x2002:
            pid = 4310 token=[sess=100014 pid=4310] type="Foreground"
        """
        #expect(RunningApplications.pids(fromList: output) == [620, 4310])
        #expect(RunningApplications.pids(fromList: "").isEmpty)
        #expect(RunningApplications.pids(fromList: "    pid = abc\n").isEmpty)
    }

    // MARK: - moves

    @Test func theMoveFollowsTheTab() {
        func move(kind: TerminalKind?, session: String?, activity: TerminalActivityState = .idle) -> SessionMove {
            SessionMove.of(Terminal(
                worktreeID: UUID(), tmuxWindowID: "", tmuxPaneID: "", claudeSessionID: session, kind: kind,
                activityState: activity, transport: .holder, holderPID: getpid()))
        }
        #expect(move(kind: .claude, session: "acme-session") == .parkAndWake)
        #expect(move(kind: .claude, session: "acme-session", activity: .unknown) == .parkAndWake)
        #expect(move(kind: .claude, session: "acme-session", activity: .working) == .parkAndWakeWhenIdle)
        #expect(move(kind: .claude, session: "acme-session", activity: .waitingForUser) == .parkAndWakeWhenIdle)
        #expect(move(kind: .codex, session: "acme-thread") == .exitAndWake)
        #expect(move(kind: .codex, session: nil) == .closeAndReopen)
        #expect(move(kind: .claude, session: nil) == .closeAndReopen)
        // A session id on a shell tab is not one anything may resume there.
        #expect(move(kind: .shell, session: "acme-session") == .closeAndReopen)
        // A blank id parks, but no wake resumes it, idle or mid-turn.
        #expect(move(kind: .claude, session: "  ") == .closeAndReopen)
        #expect(move(kind: .claude, session: "\n", activity: .working) == .closeAndReopen)
        #expect(move(kind: .codex, session: " ") == .closeAndReopen)
    }

    @Test func eachMoveHasItsAdvice() {
        #expect(SessionsDiagnosisReport.advice(.parkAndWake) == parkAndWake)
        #expect(SessionsDiagnosisReport.advice(.parkAndWakeWhenIdle)
            == "once it is idle, park and wake it to move it under the current daemon")
        #expect(SessionsDiagnosisReport.advice(.exitAndWake)
            == "exit Codex in it, then wake it to move it under the current daemon")
        #expect(SessionsDiagnosisReport.advice(.closeAndReopen)
            == "it cannot move: close it and open a new tab, which starts under the current daemon")
    }

    @Test func theRemedyNamesTheMovesOfTheExposedTabs() {
        #expect(SessionsDiagnosisReport.movesSentence([]) == "park and wake each exposed session")
        #expect(SessionsDiagnosisReport.movesSentence([.parkAndWake, .parkAndWake])
            == "park and wake each exposed session")
        #expect(SessionsDiagnosisReport.movesSentence([.closeAndReopen])
            == "close each exposed session's tab and open a new one")
        #expect(SessionsDiagnosisReport.movesSentence([.parkAndWake, .parkAndWakeWhenIdle])
            == "move each exposed session: park and wake a Claude tab once it is idle")
        #expect(SessionsDiagnosisReport.movesSentence([.closeAndReopen, .exitAndWake, .parkAndWake])
            == "move each exposed session: park and wake a Claude tab; exit Codex in a Codex tab, then wake it; "
            + "close any other tab and open a new one")
    }

    // MARK: - local network

    @Test func everyConnectOutcomeMapsToALocalNetworkAnswer() {
        let gateway = "192.168.1.1"
        #expect(SessionsDiagnosisReport.localNetwork(.connected, gateway: gateway) == .allowed(gateway))
        #expect(SessionsDiagnosisReport.localNetwork(.refused, gateway: gateway) == .allowed(gateway))
        #expect(SessionsDiagnosisReport.localNetwork(.failed(EHOSTUNREACH), gateway: gateway) == .denied(gateway))
        #expect(SessionsDiagnosisReport.localNetwork(.timedOut, gateway: gateway) == .unknown(gateway))
        #expect(SessionsDiagnosisReport.localNetwork(.failed(ENETUNREACH), gateway: gateway) == .unknown(gateway))
    }

    /// A route lookup that could not run, or printed nothing readable, is no
    /// answer, never a missing gateway; a lookup that found no default route
    /// is the missing gateway.
    @Test func aFailedRouteLookupIsNotAMissingGateway() {
        let unreachable: (String) -> ConnectOutcome = { _ in .failed(EHOSTUNREACH) }
        #expect(SystemSessionsProbes.localNetwork(route: .failed("acme"), connect: unreachable)
            == .lookupFailed("acme"))
        #expect(SystemSessionsProbes.localNetwork(route: .noDefaultRoute, connect: unreachable) == .noGateway)
        #expect(SystemSessionsProbes.localNetwork(route: .output("   route to: default\n"), connect: unreachable)
            == .noGateway)
        #expect(SystemSessionsProbes.localNetwork(route: .output("    gateway: 192.168.1.1\n"), connect: unreachable)
            == .denied("192.168.1.1"))

        #expect(SystemSessionsProbes.routeLookup(output: Data([0xFF, 0xFE]), errorOutput: Data(), status: 0, killed: false)
            == .failed("/sbin/route printed output that is not UTF-8"))
        #expect(SystemSessionsProbes.routeLookup(output: Data(), errorOutput: Data(), status: 9, killed: true)
            == .failed("/sbin/route was killed by signal 9"))
        #expect(SystemSessionsProbes.routeLookup(
            output: Data("gateway: 10.0.0.1\n".utf8), errorOutput: Data(), status: 0, killed: false)
            == .output("gateway: 10.0.0.1\n"))

        let text = SessionsDiagnosisReport.render(SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil, daemon: nil, holders: [],
            responsibleProcess: nil, folders: [], localNetwork: .lookupFailed("acme"), insideTBDSession: false))
        #expect(text.contains("Local network: unknown (the default route could not be read: acme)"))
    }

    /// Apple's `route get` exits 0 whether or not it finds a route. Only its
    /// "not in table" outcome, nothing on stdout and that one line on stderr,
    /// is a missing default route. A routing socket that cannot be opened,
    /// any other non-zero exit, and any other stderr text are failures that
    /// carry their reason.
    @Test func onlyRoutesNotInTableOutcomeIsAMissingDefaultRoute() {
        func lookup(stderr: String, stdout: String = "", status: Int32 = 0) -> RouteLookup {
            SystemSessionsProbes.routeLookup(
                output: Data(stdout.utf8), errorOutput: Data(stderr.utf8), status: status, killed: false)
        }
        func render(_ access: LocalNetworkAccess) -> String {
            SessionsDiagnosisReport.render(SessionsDiagnosis(
                launchMode: nil, fallbackReason: nil, helperVersion: nil, daemon: nil, holders: [],
                responsibleProcess: nil, folders: [], localNetwork: access, insideTBDSession: false))
        }
        let unreachable: (String) -> ConnectOutcome = { _ in .failed(EHOSTUNREACH) }

        let notInTable = lookup(stderr: "route: writing to routing socket: not in table\n")
        #expect(notInTable == .noDefaultRoute)
        let missing = SystemSessionsProbes.localNetwork(route: notInTable, connect: unreachable)
        #expect(missing == .noGateway)
        #expect(render(missing).contains("Local network: no default gateway"))

        let socketFailure = lookup(stderr: "route: socket: Operation not permitted\n", status: 71)
        #expect(socketFailure == .failed("/sbin/route exited 71: route: socket: Operation not permitted"))
        let unread = SystemSessionsProbes.localNetwork(route: socketFailure, connect: unreachable)
        #expect(unread == .lookupFailed("/sbin/route exited 71: route: socket: Operation not permitted"))
        #expect(render(unread).contains(
            "Local network: unknown (the default route could not be read: /sbin/route exited 71: "
                + "route: socket: Operation not permitted)"))

        // A non-zero exit is never an answer, whatever it printed.
        #expect(lookup(stderr: "route: writing to routing socket: not in table\n", status: 1)
            == .failed("/sbin/route exited 1: route: writing to routing socket: not in table"))
        #expect(lookup(stderr: "", status: 1) == .failed("/sbin/route exited 1 with no message"))
        // Nor is an exit 0 that printed no route beside any other message, or none.
        #expect(lookup(stderr: "route: writing to routing socket: routing table overflow\n")
            == .failed("/sbin/route reported: route: writing to routing socket: routing table overflow"))
        #expect(lookup(stderr: "") == .failed("/sbin/route printed nothing"))
        // Nor output beside a message: `route` prints `route to:` before it
        // reports an error in the kernel's reply.
        #expect(lookup(stderr: "route: message indicates error 3: No such process\n", stdout: "   route to: default\n")
            == .failed("/sbin/route reported: route: message indicates error 3: No such process"))
    }

    @Test func routesStderrBecomesOneBoundedLine() {
        #expect(SystemSessionsProbes.routeMessage(Data(" route: a \n\n route: b \n".utf8)) == "route: a; route: b")
        #expect(SystemSessionsProbes.routeMessage(Data(" \n".utf8)) == nil)
        let long = String(repeating: "x", count: 500)
        #expect(SystemSessionsProbes.routeMessage(Data(long.utf8))
            == String(repeating: "x", count: SystemSessionsProbes.routeMessageLimit) + "…")
    }

    /// A default route through a VPN interface cannot test Local Network
    /// access: a connect would only reach the VPN. None is tried, and the
    /// answer is unknown. A local interface is connected through as before.
    @Test func aDefaultRouteThroughAVPNIsNotTested() {
        func route(_ interface: String) -> RouteLookup {
            .output("    gateway: 10.8.0.1\n  interface: \(interface)\n")
        }
        var connects: [String] = []
        let refused: (String) -> ConnectOutcome = { gateway in
            connects.append(gateway)
            return .refused
        }
        for vpn in ["utun3", "ipsec0", "ppp0"] {
            #expect(SystemSessionsProbes.localNetwork(route: route(vpn), connect: refused)
                == .notLocal(gateway: "10.8.0.1", interface: vpn))
        }
        #expect(connects.isEmpty)
        #expect(SystemSessionsProbes.localNetwork(route: route("en0"), connect: refused) == .allowed("10.8.0.1"))
        #expect(connects == ["10.8.0.1"])

        let text = SessionsDiagnosisReport.render(SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil, daemon: nil, holders: [],
            responsibleProcess: nil, folders: [], localNetwork: .notLocal(gateway: "10.8.0.1", interface: "utun3"),
            insideTBDSession: false))
        #expect(text.contains("Local network: unknown (gateway 10.8.0.1 is on utun3, a VPN interface, "
            + "which Local Network access does not cover)"))
    }

    /// A full-tunnel VPN default route can name only its interface. It is
    /// still a VPN route, so it is unknown, not "no default gateway".
    @Test func aVPNDefaultRouteWithoutAGatewayIsStillAVPNRoute() {
        let unreachable: (String) -> ConnectOutcome = { _ in .failed(EHOSTUNREACH) }
        let output = "   route to: default\n destination: default\n  interface: utun4\n      flags: <UP,DONE>\n"
        #expect(SystemSessionsProbes.localNetwork(route: .output(output), connect: unreachable)
            == .notLocal(gateway: nil, interface: "utun4"))
        #expect(SystemSessionsProbes.localNetwork(route: .output("  interface: en0\n"), connect: unreachable)
            == .noGateway)

        let text = SessionsDiagnosisReport.render(SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil, daemon: nil, holders: [],
            responsibleProcess: nil, folders: [], localNetwork: .notLocal(gateway: nil, interface: "utun4"),
            insideTBDSession: false))
        #expect(text.contains("Local network: unknown (the default route is on utun4, a VPN interface, "
            + "which Local Network access does not cover)"))
    }

    @Test func theGatewayIsReadFromRouteOutput() {
        let output = """
           route to: default
        destination: default
               mask: default
            gateway: 192.168.1.1
          interface: en0
        """
        #expect(SystemSessionsProbes.gateway(fromRouteOutput: output) == "192.168.1.1")
        #expect(SystemSessionsProbes.gateway(fromRouteOutput: "route: writing to routing socket: not in table") == nil)
    }

    // MARK: - folders

    @Test func aPermissionErrorIsDenied() {
        let cocoaEPERM = NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])
        #expect(SystemSessionsProbes.folderAccess(of: cocoaEPERM) == .denied)

        let posixEACCES = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        #expect(SystemSessionsProbes.folderAccess(of: posixEACCES) == .denied)

        let missing = NSError(
            domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))])
        #expect(SystemSessionsProbes.folderAccess(of: missing) == .failed(String(cString: strerror(ENOENT))))
    }

    // MARK: - diagnose

    @Test func insideASessionWhenAServeSharesDoctorsCoalition() async {
        let probes = FakeSessionsProbes()
        probes.coalitions = [probes.ownPID: 900]
        probes.members = [900: [serveMember]]
        let diagnosis = await DoctorSessions.diagnose(status: status(), daemonPID: nil, terminals: [], probes: probes)
        #expect(diagnosis.insideTBDSession)
    }

    @Test func outsideASessionOtherwise() async {
        let noServe = FakeSessionsProbes()
        noServe.coalitions = [noServe.ownPID: 900]
        noServe.members = [900: [iTermMember]]
        #expect(await !DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [], probes: noServe).insideTBDSession)

        let noCompany = FakeSessionsProbes()
        noCompany.coalitions = [noCompany.ownPID: 900]
        #expect(await !DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [], probes: noCompany).insideTBDSession)

        let noCoalition = FakeSessionsProbes()
        #expect(await !DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [], probes: noCoalition).insideTBDSession)
    }

    /// LaunchServices' list is read after every coalition has been listed, so
    /// an app that checks in while the listings run is in it, and the holder
    /// beside that app is exposed, not protected.
    @Test func theApplicationListIsReadAfterTheCoalitions() async throws {
        let terminal = makeTerminal(holderPID: getpid())
        let chromium = CoalitionProcess(pid: 61, executablePath: "/Applications/Chromium.app/Contents/MacOS/Chromium")
        let probes = FakeSessionsProbes()
        probes.coalitions = [getpid(): 900]
        probes.members = [900: [serveMember, chromium]]
        probes.applications = [1]
        probes.checkingInDuringListing = [61]
        let diagnosis = await DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [terminal], probes: probes)
        let holder = try #require(diagnosis.holders.first)
        #expect(holder.company == CoalitionCompany(hasServe: true, apps: ["Chromium"]))
        #expect(SessionsDiagnosisReport.exposure(of: holder) == .exposed("shares a coalition with Chromium"))
    }

    /// The member listing and LaunchServices' list are two reads. App A is a
    /// member when the coalition is listed; B then starts in the coalition and
    /// A exits before the list is read. The two share no pid, yet the
    /// coalition holds an app, so the verdict is unknown, never protected.
    @Test func anAppThatStartedBetweenTheTwoReadsIsNotReportedAsProtected() async throws {
        let terminal = makeTerminal(holderPID: getpid())
        let appA = CoalitionProcess(pid: 61, executablePath: "/Applications/Alpha.app/Contents/MacOS/Alpha")
        let probes = FakeSessionsProbes()
        probes.coalitions = [getpid(): 900, 62: 900, 1: 1]
        probes.members = [900: [serveMember, appA]]
        probes.applications = [1, 62]
        let diagnosis = await DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [terminal], probes: probes)
        let holder = try #require(diagnosis.holders.first)
        #expect(holder.company?.unreconciled == true)
        #expect(SessionsDiagnosisReport.exposure(of: holder)
            == .unknown("an application started in its coalition while it was being read"))
    }

    /// A stable coalition holding a `--serve` and processes that are not
    /// applications stays protected, whatever applications run elsewhere.
    @Test func aStableCoalitionWithoutApplicationsStaysProtected() async throws {
        let terminal = makeTerminal(holderPID: getpid())
        let tool = CoalitionProcess(pid: 70, executablePath: "/usr/bin/acme-tool")
        let probes = FakeSessionsProbes()
        probes.coalitions = [getpid(): 900, 70: 900, 1: 1, 62: 2]
        probes.members = [900: [serveMember, tool]]
        probes.applications = [1, 62]
        let diagnosis = await DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [terminal], probes: probes)
        let holder = try #require(diagnosis.holders.first)
        #expect(holder.company?.unreconciled == false)
        #expect(SessionsDiagnosisReport.exposure(of: holder) == .protected)
    }

    /// The daemon's coalition is listed before LaunchServices' list is read,
    /// like a holder's. An app that started there between the two reads
    /// leaves its empty app list saying nothing sure, so an exposed holder
    /// outside it is told a move may not protect it, and no move is advised.
    @Test func anAppThatStartedInTheDaemonsCoalitionBetweenTheReadsWithholdsTheMove() async throws {
        let terminal = makeTerminal(holderPID: getpid(), label: "acme-old")
        let probes = FakeSessionsProbes()
        // The holder alone in 700; the daemon in 900 beside its --serve; app
        // 62 in 900 by the time the list is read.
        probes.coalitions = [getpid(): 700, 4100: 900, 62: 900, 1: 1]
        probes.members = [700: [], 900: [serveMember]]
        probes.applications = [1, 62]
        let diagnosis = await DoctorSessions.diagnose(
            status: status(launchMode: "helper", helperVersion: "1"), daemonPID: 4100,
            terminals: [terminal], probes: probes)
        #expect(diagnosis.daemonCompany == CoalitionCompany(hasServe: true, apps: [], unreconciled: true))
        #expect(probes.excludedPIDs.isEmpty)

        let lines = SessionsDiagnosisReport.render(diagnosis).components(separatedBy: "\n")
        #expect(lines.contains("    holder pid \(getpid()), coalition 700: exposed (no TBD Server in its coalition); "
            + "moving it under the current daemon may not protect it: "
            + "an application started in that daemon's own coalition while it was being read"))
        #expect(!lines.joined().contains(SessionsDiagnosisReport.advice(.closeAndReopen)))
    }

    @Test func onlyLiveHoldersWithRowsAreReported() async {
        let live = makeTerminal(holderPID: getpid(), label: "acme-build")
        let parked = makeTerminal(holderPID: nil)
        // Above PID_MAX, so no process can have it.
        let gone = makeTerminal(holderPID: Int32.max)
        let probes = FakeSessionsProbes()
        probes.coalitions = [getpid(): 900]
        probes.members = [900: [serveMember]]
        let diagnosis = await DoctorSessions.diagnose(
            status: status(), daemonPID: nil, terminals: [live, parked, gone], probes: probes)
        // A tab with no session to resume.
        #expect(diagnosis.holders == [HolderPlacement(
            terminalID: live.id, label: "acme-build",
            holder: CoalitionMember(pid: getpid(), coalition: 900),
            company: CoalitionCompany(hasServe: true, apps: []), move: .closeAndReopen)])
        #expect(probes.excludedPIDs.isEmpty)
    }

    @Test func diagnoseCarriesTheStatusAndTheProbes() async {
        let probes = FakeSessionsProbes()
        probes.coalitions = [4100: 800]
        probes.members = [800: [serveMember, iTermMember]]
        probes.responsible = "TBD Server (pid 4242)"
        probes.folders = ["Desktop": .denied]
        probes.network = .denied("10.0.0.1")
        let diagnosis = await DoctorSessions.diagnose(
            status: status(launchMode: "helper", helperVersion: "1"), daemonPID: 4100, terminals: [], probes: probes)
        #expect(diagnosis.launchMode == "helper")
        #expect(diagnosis.fallbackReason == nil)
        #expect(diagnosis.helperVersion == "1")
        #expect(diagnosis.daemon == CoalitionMember(pid: 4100, coalition: 800))
        #expect(diagnosis.daemonCompany == CoalitionCompany(hasServe: true, apps: ["iTerm"]))
        #expect(diagnosis.responsibleProcess == "TBD Server (pid 4242)")
        #expect(diagnosis.folders == [
            FolderReach(name: "~/Documents", access: .listed),
            FolderReach(name: "~/Desktop", access: .denied),
            FolderReach(name: "~/Downloads", access: .listed),
        ])
        #expect(diagnosis.localNetwork == .denied("10.0.0.1"))
    }

    // MARK: - render

    @Test func rendersAHelperLaunchOutsideASession() {
        let protectedID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let exposedID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let diagnosis = SessionsDiagnosis(
            launchMode: "helper", fallbackReason: nil, helperVersion: "1",
            daemon: CoalitionMember(pid: 4100, coalition: 900),
            holders: [
                HolderPlacement(
                    terminalID: protectedID, label: "acme-build",
                    holder: CoalitionMember(pid: 4200, coalition: 900),
                    company: CoalitionCompany(hasServe: true, apps: [])),
                HolderPlacement(
                    terminalID: exposedID, label: nil,
                    holder: CoalitionMember(pid: 4300, coalition: 700),
                    company: CoalitionCompany(hasServe: false, apps: ["iTerm"])),
            ],
            responsibleProcess: "iTerm2 (pid 300)",
            folders: [
                FolderReach(name: "~/Documents", access: .listed),
                FolderReach(name: "~/Desktop", access: .denied),
            ],
            localNetwork: .allowed("192.168.1.1"),
            insideTBDSession: false)
        let text = SessionsDiagnosisReport.render(diagnosis)

        #expect(text.contains("Daemon launch:  helper (TBD Server 1)"))
        #expect(text.contains(": protected"))
        #expect(text.contains(
            "exposed (shares a coalition with iTerm); park and wake it to move it under the current daemon"))
        #expect(text.contains("Responsible process: iTerm2 (pid 300)"))
        #expect(text.contains("~/Documents: listed"))
        #expect(text.contains("~/Desktop: denied"))
        #expect(text.contains("Local network: allowed (gateway 192.168.1.1)"))
        #expect(text.contains(
            "These privacy answers describe this shell's context, not the sessions'. Run tbd doctor sessions in a TBD tab for theirs."))
        #expect(!text.contains("The first run in a TBD tab"))

        #expect(text == """
        Daemon launch:  helper (TBD Server 1)
        Daemon:         pid 4100, coalition 900
        Sessions:       2 live
          acme-build (00000000-0000-0000-0000-000000000001)
            holder pid 4200, coalition 900 (the daemon's): protected
          00000000-0000-0000-0000-000000000002
            holder pid 4300, coalition 700: exposed (shares a coalition with iTerm); park and wake it to move it under the current daemon

        Responsible process: iTerm2 (pid 300)
        ~/Documents: listed
        ~/Desktop: denied
        Local network: allowed (gateway 192.168.1.1)

        These privacy answers describe this shell's context, not the sessions'. Run tbd doctor sessions in a TBD tab for theirs.
        """)
    }

    /// Under a helper launch an app an agent started can run in the current
    /// daemon's own coalition; a wake lands the new holder beside it again, so
    /// the report does not advise one.
    @Test func rendersAnAppInTheDaemonsOwnCoalition() {
        let appID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let diagnosis = SessionsDiagnosis(
            launchMode: "helper", fallbackReason: nil, helperVersion: "1",
            daemon: CoalitionMember(pid: 4100, coalition: 900),
            holders: [
                HolderPlacement(
                    terminalID: appID, label: "acme-browser",
                    holder: CoalitionMember(pid: 4200, coalition: 900),
                    company: CoalitionCompany(hasServe: true, apps: ["Chromium"])),
                // In the daemon's coalition but missing its --serve, which a
                // helper launch should never produce: rule 1's advice stands.
                HolderPlacement(
                    terminalID: UUID(), label: "acme-odd",
                    holder: CoalitionMember(pid: 4300, coalition: 900),
                    company: CoalitionCompany(hasServe: false, apps: [])),
            ],
            responsibleProcess: "TBD Server (pid 4242)",
            folders: [FolderReach(name: "~/Documents", access: .listed)],
            localNetwork: .allowed("192.168.1.1"),
            insideTBDSession: true)
        let text = SessionsDiagnosisReport.render(diagnosis)
        let lines = text.components(separatedBy: "\n")

        let appLine = "    holder pid 4200, coalition 900 (the daemon's): exposed (shares a coalition with Chromium); "
            + "that app runs in the current daemon's own coalition, so parking and waking does not move the session away from it"
        #expect(lines.contains(appLine))
        #expect(lines.contains(
            "    holder pid 4300, coalition 900 (the daemon's): exposed (no TBD Server in its coalition); \(parkAndWake)"))
        #expect(text.components(separatedBy: parkAndWake).count == 2, "park and wake appears once, for the odd holder only")
        #expect(!text.contains(enableRemedy))
        #expect(text.contains(firstRunLine))
        #expect(!text.contains(shellContextLine))
    }

    /// A holder outside the daemon's coalition still lands in it when it
    /// moves, so an app there means no move protects it; with no app there,
    /// the move's advice stands.
    @Test func rendersAnAppInTheDaemonsCoalitionForAHolderOutsideIt() {
        func diagnosis(daemonApps: [String]?) -> SessionsDiagnosis {
            SessionsDiagnosis(
                launchMode: "helper", fallbackReason: nil, helperVersion: "1",
                daemon: CoalitionMember(pid: 4100, coalition: 900),
                daemonCompany: daemonApps.map { CoalitionCompany(hasServe: true, apps: $0) },
                holders: [HolderPlacement(
                    terminalID: UUID(), label: "acme-old", holder: CoalitionMember(pid: 4200, coalition: 700),
                    company: CoalitionCompany(hasServe: false, apps: []), move: .parkAndWake)],
                responsibleProcess: nil, folders: [], localNetwork: .noGateway, insideTBDSession: true)
        }
        let noServe = "    holder pid 4200, coalition 700: exposed (no TBD Server in its coalition); "

        let beside = SessionsDiagnosisReport.render(diagnosis(daemonApps: ["Chromium", "Preview"]))
            .components(separatedBy: "\n")
        #expect(beside.contains(noServe + "moving it under the current daemon would not protect it: "
            + "Chromium, Preview run in that daemon's own coalition"))
        #expect(!beside.joined().contains(parkAndWake))

        for daemonApps in [[], nil] as [[String]?] {
            let lines = SessionsDiagnosisReport.render(diagnosis(daemonApps: daemonApps)).components(separatedBy: "\n")
            #expect(lines.contains(noServe + parkAndWake), "daemon apps \(String(describing: daemonApps))")
        }
    }

    /// When an app started in the daemon's coalition while it was read, the
    /// apps the listing did find are still named; with none found, the line
    /// says a move may not protect the holder and advises none.
    @Test func rendersADaemonCoalitionAnAppStartedInWhileItWasRead() {
        func lines(daemonApps: [String]) -> [String] {
            SessionsDiagnosisReport.render(SessionsDiagnosis(
                launchMode: "helper", fallbackReason: nil, helperVersion: "1",
                daemon: CoalitionMember(pid: 4100, coalition: 900),
                daemonCompany: CoalitionCompany(hasServe: true, apps: daemonApps, unreconciled: true),
                holders: [HolderPlacement(
                    terminalID: UUID(), label: "acme-old", holder: CoalitionMember(pid: 4200, coalition: 700),
                    company: CoalitionCompany(hasServe: false, apps: []), move: .parkAndWake)],
                responsibleProcess: nil, folders: [], localNetwork: .noGateway, insideTBDSession: true)
            ).components(separatedBy: "\n")
        }
        let noServe = "    holder pid 4200, coalition 700: exposed (no TBD Server in its coalition); "

        let unsure = lines(daemonApps: [])
        #expect(unsure.contains(noServe + "moving it under the current daemon may not protect it: "
            + "an application started in that daemon's own coalition while it was being read"))
        #expect(!unsure.joined().contains(parkAndWake))

        #expect(lines(daemonApps: ["Chromium"]).contains(noServe
            + "moving it under the current daemon would not protect it: Chromium runs in that daemon's own coalition"))
    }

    /// After a helper launch each exposed holder's line says how its tab
    /// moves; an app in the daemon's own coalition says a new tab starts
    /// beside it.
    @Test func rendersAMoveForEachKindOfTab() {
        func exposed(_ pid: Int32, _ move: SessionMove, coalition: UInt64 = 700, apps: [String] = []) -> HolderPlacement {
            HolderPlacement(
                terminalID: UUID(), label: "acme-\(pid)", holder: CoalitionMember(pid: pid, coalition: coalition),
                company: CoalitionCompany(hasServe: false, apps: apps), move: move)
        }
        let diagnosis = SessionsDiagnosis(
            launchMode: "helper", fallbackReason: nil, helperVersion: "1",
            daemon: CoalitionMember(pid: 4100, coalition: 900),
            holders: [
                exposed(4201, .parkAndWake), exposed(4202, .parkAndWakeWhenIdle),
                exposed(4203, .exitAndWake), exposed(4204, .closeAndReopen),
                exposed(4205, .closeAndReopen, coalition: 900, apps: ["Chromium"]),
            ],
            responsibleProcess: nil, folders: [], localNetwork: .noGateway, insideTBDSession: true)
        let lines = SessionsDiagnosisReport.render(diagnosis).components(separatedBy: "\n")
        let noServe = "exposed (no TBD Server in its coalition); "
        #expect(lines.contains("    holder pid 4201, coalition 700: \(noServe)\(parkAndWake)"))
        #expect(lines.contains("    holder pid 4202, coalition 700: \(noServe)"
            + "once it is idle, park and wake it to move it under the current daemon"))
        #expect(lines.contains("    holder pid 4203, coalition 700: \(noServe)"
            + "exit Codex in it, then wake it to move it under the current daemon"))
        #expect(lines.contains("    holder pid 4204, coalition 700: \(noServe)"
            + "it cannot move: close it and open a new tab, which starts under the current daemon"))
        #expect(lines.contains("    holder pid 4205, coalition 900 (the daemon's): exposed (shares a coalition with Chromium); "
            + "that app runs in the current daemon's own coalition, so a new tab in its place starts beside it too"))
    }

    /// A direct launch's remedy names only the moves of exposed tabs: a
    /// protected holder under an earlier `--serve` adds none.
    @Test func rendersADirectLaunchWhoseTabsCannotPark() {
        let diagnosis = SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil,
            daemon: CoalitionMember(pid: 4100, coalition: 500),
            holders: [
                HolderPlacement(
                    terminalID: UUID(), label: "acme-shell", holder: CoalitionMember(pid: 4200, coalition: 500),
                    company: CoalitionCompany(hasServe: false, apps: ["iTerm"]), move: .closeAndReopen),
                HolderPlacement(
                    terminalID: UUID(), label: "acme-codex", holder: CoalitionMember(pid: 4300, coalition: 500),
                    company: CoalitionCompany(hasServe: false, apps: ["iTerm"]), move: .exitAndWake),
                HolderPlacement(
                    terminalID: UUID(), label: "acme-old", holder: CoalitionMember(pid: 4400, coalition: 700),
                    company: CoalitionCompany(hasServe: true, apps: []), move: .parkAndWakeWhenIdle),
            ],
            responsibleProcess: nil, folders: [], localNetwork: .noGateway, insideTBDSession: false)
        let text = SessionsDiagnosisReport.render(diagnosis)
        #expect(text.contains("No session the daemon starts is protected while it runs outside TBD Server. "
            + "To turn protection on, run tbd config set daemon-launch-helper on, "
            + "then scripts/restart.sh, or a tbd update that installs a build. "
            + "Then move each exposed session: exit Codex in a Codex tab, then wake it; "
            + "close any other tab and open a new one."))
        #expect(!text.contains("park and wake"))
    }

    /// A direct launch: a wake spawns the new holder under the same direct
    /// daemon, so no holder gets park-and-wake advice, one line says how to
    /// turn protection on, and neither privacy context line prints.
    @Test func rendersADirectLaunchWithAnExposedHolder() {
        let diagnosis = SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil,
            daemon: CoalitionMember(pid: 4100, coalition: 500),
            holders: [HolderPlacement(
                terminalID: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!, label: "acme-build",
                holder: CoalitionMember(pid: 4200, coalition: 500),
                company: CoalitionCompany(hasServe: false, apps: ["iTerm"]))],
            responsibleProcess: "iTerm2 (pid 300)",
            folders: [
                FolderReach(name: "~/Documents", access: .listed),
                FolderReach(name: "~/Desktop", access: .listed),
            ],
            localNetwork: .allowed("192.168.1.1"),
            insideTBDSession: false)
        let text = SessionsDiagnosisReport.render(diagnosis)

        #expect(!text.contains("park and wake it"))
        #expect(text.contains(enableRemedy))
        #expect(!text.contains(shellContextLine))
        #expect(!text.contains(firstRunLine))

        #expect(text == """
        Daemon launch:  direct
        Daemon:         pid 4100, coalition 500
        Sessions:       1 live
          acme-build (00000000-0000-0000-0000-000000000004)
            holder pid 4200, coalition 500 (the daemon's): exposed (shares a coalition with iTerm)
        \(enableRemedy)

        Responsible process: iTerm2 (pid 300)
        ~/Documents: listed
        ~/Desktop: listed
        Local network: allowed (gateway 192.168.1.1)
        """)
    }

    @Test func rendersAFallbackLaunch() {
        let diagnosis = SessionsDiagnosis(
            launchMode: nil, fallbackReason: "TBD Server is not installed", helperVersion: nil,
            daemon: CoalitionMember(pid: 4100, coalition: nil),
            holders: [
                HolderPlacement(
                    terminalID: UUID(), label: "acme-shell",
                    holder: CoalitionMember(pid: 4200, coalition: nil), company: nil),
                HolderPlacement(
                    terminalID: UUID(), label: "acme-build",
                    holder: CoalitionMember(pid: 4300, coalition: 500),
                    company: CoalitionCompany(hasServe: false, apps: [])),
            ],
            responsibleProcess: "TBD Server (pid 4242)",
            folders: [
                FolderReach(name: "~/Documents", access: .listed),
                FolderReach(name: "~/Desktop", access: .failed("No such file or directory")),
            ],
            localNetwork: .denied("10.0.0.1"),
            insideTBDSession: true)
        let text = SessionsDiagnosisReport.render(diagnosis)

        #expect(text.contains("Daemon launch:  direct, after a failed helper launch: TBD Server is not installed"))
        #expect(text.contains("Daemon:         pid 4100, coalition unreadable"))
        #expect(text.contains("unknown (its coalition could not be read)"))
        #expect(text.contains("holder pid 4300, coalition 500: exposed (no TBD Server in its coalition)\n"))
        #expect(!text.contains("park and wake it"))
        #expect(text.contains(fallbackRemedy))
        #expect(!text.contains(enableRemedy))
        #expect(text.contains("Responsible process: TBD Server (pid 4242)"))
        #expect(text.contains("~/Desktop: could not list (No such file or directory)"))
        #expect(text.contains("Local network: denied (gateway 10.0.0.1)"))
        #expect(!text.contains(firstRunLine))
        #expect(!text.contains(shellContextLine))
    }

    @Test func aDirectLaunchWithNoHoldersHasNoRemedyLine() {
        for fallbackReason in [nil, "TBD Server is not installed"] {
            let diagnosis = SessionsDiagnosis(
                launchMode: nil, fallbackReason: fallbackReason, helperVersion: nil,
                daemon: CoalitionMember(pid: 4100, coalition: 500), holders: [], responsibleProcess: nil,
                folders: [], localNetwork: .noGateway, insideTBDSession: false)
            let text = SessionsDiagnosisReport.render(diagnosis)
            #expect(text.contains("Sessions:       none live"))
            #expect(!text.contains(enableRemedy))
            #expect(!text.contains(fallbackRemedy))
            #expect(!text.contains(shellContextLine))
        }
    }

    @Test func rendersAnUnknownResponsibleProcess() {
        let diagnosis = SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil,
            daemon: nil, holders: [], responsibleProcess: nil,
            folders: [
                FolderReach(name: "~/Documents", access: .listed),
                FolderReach(name: "~/Desktop", access: .listed),
            ],
            localNetwork: .noGateway,
            insideTBDSession: false)
        let text = SessionsDiagnosisReport.render(diagnosis)

        #expect(text.contains("Daemon launch:  direct\n"))
        #expect(text.contains("Sessions:       none live"))
        #expect(text.contains("Responsible process: unknown"))
        #expect(text.contains("Local network: no default gateway"))
    }

    @Test func rendersAnUnknownLocalNetworkAnswer() {
        let diagnosis = SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil,
            daemon: nil, holders: [], responsibleProcess: nil, folders: [],
            localNetwork: .unknown("192.168.1.1"), insideTBDSession: false)
        #expect(SessionsDiagnosisReport.render(diagnosis).contains("Local network: unknown (gateway 192.168.1.1)"))
    }
}

// MARK: - Fixtures

private let parkAndWake = "park and wake it to move it under the current daemon"
private let enableRemedy = "No session the daemon starts is protected while it runs outside TBD Server. "
    + "To turn protection on, run tbd config set daemon-launch-helper on, "
    + "then scripts/restart.sh, or a tbd update that installs a build. Then park and wake each exposed session."
private let fallbackRemedy = "TBD Server could not launch the daemon, so no session it starts is protected. "
    + "Once that is fixed, run scripts/restart.sh, or a tbd update that installs a build. "
    + "Then park and wake each exposed session."
private let shellContextLine =
    "These privacy answers describe this shell's context, not the sessions'. Run tbd doctor sessions in a TBD tab for theirs."
private let firstRunLine =
    "The first run in a TBD tab may raise macOS prompts naming TBD Server; allowing them grants your sessions access."

private let serveMember = CoalitionProcess(
    pid: 70, executablePath: "/Users/acme/tbd/helper/1/TBD Server.app/Contents/MacOS/TBDServer")
private let iTermMember = CoalitionProcess(pid: 60, executablePath: "/Applications/iTerm.app/Contents/MacOS/iTerm2")

private func placement(coalition: UInt64?, company: CoalitionCompany?) -> HolderPlacement {
    HolderPlacement(
        terminalID: UUID(), label: "acme",
        holder: CoalitionMember(pid: 4200, coalition: coalition), company: company)
}

private func status(launchMode: String? = nil, fallbackReason: String? = nil, helperVersion: String? = nil)
    -> DaemonStatusResult {
    DaemonStatusResult(
        version: "0.0.0", uptime: 1, connectedClients: 0,
        launchMode: launchMode, launchFallbackReason: fallbackReason, helperVersion: helperVersion)
}

private func makeTerminal(holderPID: Int32?, label: String? = nil) -> Terminal {
    Terminal(
        worktreeID: UUID(), tmuxWindowID: "", tmuxPaneID: "", label: label,
        transport: .holder, holderPID: holderPID)
}

/// Answers from fixed tables. `excludedPIDs` records any `members` call whose
/// `excluding` pid is not one the test placed, which would mean `diagnose`
/// excluded the wrong process.
private final class FakeSessionsProbes: SessionsProbing {
    var ownPID: Int32 = 9000
    var coalitions: [Int32: UInt64] = [:]
    /// Each coalition's members; a coalition missing here fails its listing.
    var members: [UInt64: [CoalitionProcess]] = [:]
    /// The running applications' pids: launchd and iTerm (`iTermMember`).
    /// nil fails the read.
    var applications: Set<Int32>? = [1, 60]
    /// Pids that check in with LaunchServices while a coalition is listed.
    var checkingInDuringListing: Set<Int32> = []
    var responsible: String?
    /// Keyed by the folder's last path component; a missing key lists.
    var folders: [String: FolderAccess] = [:]
    var network: LocalNetworkAccess = .noGateway
    private(set) var excludedPIDs: [Int32] = []

    func coalition(of pid: Int32) -> UInt64? { coalitions[pid] }

    func members(ofCoalition id: UInt64, excluding pid: Int32) -> [CoalitionProcess]? {
        if coalitions[pid] != id { excludedPIDs.append(pid) }
        applications?.formUnion(checkingInDuringListing)
        return members[id]
    }

    func runningApplications() async -> Set<Int32>? { applications }

    func responsibleProcess() -> String? { responsible }

    func listFolder(_ path: String) -> FolderAccess {
        folders[(path as NSString).lastPathComponent] ?? .listed
    }

    func localNetwork() -> LocalNetworkAccess { network }
}
