import ArgumentParser
import Darwin
import Foundation
import TBDKernel
import TBDShared

/// `tbd doctor sessions`: how the daemon was launched, whether each live
/// session's holder is protected from a GUI app quitting, and what this shell
/// can reach under macOS privacy. It reports facts and sets no policy; see
/// docs/specs/2026-11-22-daemon-launch-helper-design.md, "Diagnostics".
struct DoctorSessionsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sessions",
        abstract: "Report how the daemon was launched and whether each session is protected",
        discussion: """
        Reports how the running daemon was launched (through TBD Server or
        directly), the resource coalition of the daemon and of every live
        session's holder, and whether each holder is protected: a TBD Server
        is in its coalition and no running application is. An exposed session
        ends when the app it shares a coalition with quits. When the daemon was
        launched through TBD Server, the report says how to move each exposed
        session under the current daemon, which depends on its tab; when it was
        launched directly, no session it starts is protected, and the report
        says how to turn protection on.

        It also reports this process's responsible process, whether ~/Documents,
        ~/Desktop and ~/Downloads can be listed, and whether a TCP connect to
        the default gateway is allowed. Those answers describe the context
        doctor runs in, so run it in a TBD tab to learn what your sessions can
        reach.
        """
    )

    mutating func run() async throws {
        let client = SocketClient()
        let status: DaemonStatusResult
        do {
            status = try client.call(
                method: RPCMethod.daemonStatus,
                resultType: DaemonStatusResult.self
            )
        } catch {
            print("error: cannot reach TBD daemon: \(error)")
            throw ExitCode(2)
        }

        let terminals: [Terminal]
        do {
            terminals = try client.call(
                method: RPCMethod.terminalList,
                params: TerminalListParams(),
                resultType: [Terminal].self
            )
        } catch {
            print("error: cannot list TBD sessions: \(error)")
            throw ExitCode(2)
        }

        let diagnosis = await DoctorSessions.diagnose(
            status: status,
            daemonPID: DoctorSessions.daemonPID(environment: ProcessInfo.processInfo.environment),
            terminals: terminals,
            probes: SystemSessionsProbes()
        )
        print(SessionsDiagnosisReport.render(diagnosis))
    }
}

// MARK: - Model

/// A process and the resource coalition it belongs to; nil when unreadable.
struct CoalitionMember: Equatable {
    let pid: Int32
    let coalition: UInt64?
}

/// Who else shares a coalition: whether any TBD Server `--serve` does, and the
/// GUI apps that do. `apps` is nil when LaunchServices' list of running
/// applications could not be read, so no member could be told apart.
/// `unidentified` is true when a live member's executable could not be read
/// and LaunchServices does not list it, so it may be a `--serve` that went
/// unrecognized. `unreconciled` is true when an application LaunchServices
/// lists runs in the coalition but was not among the members listed earlier:
/// it started, or the members changed, between the two reads, so the member
/// list says nothing sure about which apps are there.
struct CoalitionCompany: Equatable {
    let hasServe: Bool
    let apps: [String]?
    var unidentified = false
    var unreconciled = false
}

/// A member of a coalition: its pid and the path of its executable, nil when
/// the kernel would not give it for a process that is still running.
struct CoalitionProcess: Equatable {
    let pid: Int32
    let executablePath: String?
}

/// How an exposed session moves under the current daemon, by its tab. A wake
/// spawns a new holder under the current daemon, so every move that ends in a
/// wake works; a tab nothing can resume cannot move.
enum SessionMove: Equatable {
    /// A Claude tab a manual park accepts: park and wake it.
    case parkAndWake
    /// A Claude tab mid-turn or with a permission prompt up, which a park
    /// refuses until it is idle.
    case parkAndWakeWhenIdle
    /// A Codex tab with a session to resume. It has no manual park, but
    /// exiting Codex parks it, and a wake resumes it.
    case exitAndWake
    /// A shell, or an agent tab with no session to resume.
    case closeAndReopen

    /// The move a live session's tab allows, by the rules the park and the
    /// wake themselves follow (`Terminal.hasRecoverableAgentSession`,
    /// `Terminal.isManuallyHibernatable`). The wake's rule comes first: a
    /// park accepts a Claude tab whose session id is blank, and the wake then
    /// refuses it, so such a tab could park and never come back.
    static func of(_ terminal: Terminal) -> SessionMove {
        guard terminal.hasRecoverableAgentSession else { return .closeAndReopen }
        if terminal.isManuallyHibernatable() { return .parkAndWake }
        if terminal.isClaudeResumable { return .parkAndWakeWhenIdle }
        return .exitAndWake
    }
}

/// One live session's holder and its coalition's company; `company` is nil
/// when the coalition, or the process listing, could not be read. `move` says
/// how the session can move under the current daemon if it is exposed.
struct HolderPlacement: Equatable {
    let terminalID: UUID
    let label: String?
    let holder: CoalitionMember
    let company: CoalitionCompany?
    var move: SessionMove = .parkAndWake
}

enum FolderAccess: Equatable {
    case listed
    case denied
    case failed(String)
}

struct FolderReach: Equatable {
    let name: String
    let access: FolderAccess
}

/// The answer to a TCP connect to the default gateway. `allowed`, `denied`
/// and `unknown` carry the gateway's address. `noGateway` means no default
/// route, or one that names no gateway; `lookupFailed` means the routing
/// table could not be asked, and carries why. `notLocal` is a default route through a VPN interface,
/// which Local Network privacy does not cover, so no connect is tried; its
/// gateway is nil when the route names none, as a full-tunnel `utun` can.
enum LocalNetworkAccess: Equatable {
    case allowed(String)
    case denied(String)
    case unknown(String)
    case noGateway
    case lookupFailed(String)
    case notLocal(gateway: String?, interface: String)
}

/// What `route -n get default` answered: its output, no default route, or
/// no answer at all.
enum RouteLookup: Equatable {
    case output(String)
    case noDefaultRoute
    case failed(String)
}

enum ConnectOutcome: Equatable {
    case connected
    case refused
    case timedOut
    case failed(Int32)
}

enum HolderExposure: Equatable {
    case protected
    case exposed(String)
    case unknown(String)
}

struct SessionsDiagnosis: Equatable {
    var launchMode: String?
    var fallbackReason: String?
    var helperVersion: String?
    var daemon: CoalitionMember?
    /// Who shares the daemon's coalition, where a wake starts every new
    /// holder; nil when it could not be read.
    var daemonCompany: CoalitionCompany?
    var holders: [HolderPlacement]
    /// "TBD Server (pid 4242)"; nil renders "unknown".
    var responsibleProcess: String?
    /// "~/Documents", "~/Desktop", then "~/Downloads".
    var folders: [FolderReach]
    var localNetwork: LocalNetworkAccess
    /// A `--serve` shares doctor's own coalition, so its privacy answers are
    /// the sessions' own.
    var insideTBDSession: Bool
}

// MARK: - Report

enum SessionsDiagnosisReport {
    /// A holder is protected when a `--serve` of any helper version shares its
    /// coalition and no GUI app, a process LaunchServices lists as a running
    /// application, does. The daemon's own coalition does not enter into it:
    /// after a handover a holder stays under the previous `--serve`, and it is
    /// protected there. Without LaunchServices' list a holder beside a
    /// `--serve` is unknown, since no app can be ruled out.
    static func exposure(of holder: HolderPlacement) -> HolderExposure {
        guard holder.holder.coalition != nil, let company = holder.company else {
            return .unknown("its coalition could not be read")
        }
        if let apps = company.apps, !apps.isEmpty {
            return .exposed("shares a coalition with \(apps.joined(separator: ", "))")
        }
        if company.unreconciled {
            return .unknown("an application started in its coalition while it was being read")
        }
        if !company.hasServe {
            // A member whose executable could not be read may be the --serve.
            guard !company.unidentified else { return .unknown("a process in its coalition could not be identified") }
            return .exposed("no TBD Server in its coalition")
        }
        guard company.apps != nil else { return .unknown("the running applications could not be listed") }
        return .protected
    }

    private static let serveExecutableSuffix =
        "/\(KernelPaths.helperBundleName)/Contents/MacOS/\(KernelPaths.helperExecutableName)"

    /// TBD Server's executable, in any version directory. `--job` exits at once
    /// and `--launch` lives in its launcher's coalition for milliseconds, so the
    /// only TBD Server process that shares a holder's coalition is a `--serve`.
    static func isServeExecutable(_ path: String) -> Bool {
        path.hasSuffix(serveExecutableSuffix)
    }

    /// Who shares a coalition, from its members. A TBD Server executable is a
    /// `--serve`. Any other member is a GUI app only when LaunchServices lists
    /// it as a running application: that is the process loginwindow polices,
    /// whose quit or force-quit can take the whole coalition with it. An
    /// executable that merely sits in an `.app` bundle, such as a framework's
    /// `Python.app` run as a command, never checked in and does not count.
    ///
    /// With no list (`runningApplications` nil), `apps` is nil: a `--serve`
    /// can still be seen, but no app can be ruled out. A member with no
    /// executable path is an app, named by its pid, when the list has it, and
    /// otherwise makes the company `unidentified`.
    static func company(members: [CoalitionProcess], runningApplications: Set<Int32>?) -> CoalitionCompany {
        var hasServe = false
        var unidentified = false
        var apps: [String] = []
        for member in members {
            if let path = member.executablePath, isServeExecutable(path) {
                hasServe = true
            } else if let runningApplications, runningApplications.contains(member.pid) {
                let name = member.executablePath.map(processName(ofExecutable:)) ?? "pid \(member.pid)"
                if !apps.contains(name) { apps.append(name) }
            } else if member.executablePath == nil {
                unidentified = true
            }
        }
        return CoalitionCompany(
            hasServe: hasServe, apps: runningApplications == nil ? nil : apps.sorted(), unidentified: unidentified)
    }

    /// The name of the innermost `.app` bundle whose `Contents/MacOS` holds
    /// `path`, without the extension; nil when no bundle does.
    static func appName(ofExecutable path: String) -> String? {
        let components = (path as NSString).pathComponents
        guard components.count >= 4 else { return nil }
        for index in stride(from: components.count - 4, through: 0, by: -1) {
            let bundle = components[index]
            if bundle.hasSuffix(".app"), bundle.count > ".app".count,
               components[index + 1] == "Contents", components[index + 2] == "MacOS" {
                return String(bundle.dropLast(".app".count))
            }
        }
        return nil
    }

    /// How a process is named in the report: its app's name when it runs from
    /// an `.app` bundle, its executable's file name otherwise.
    static func processName(ofExecutable path: String) -> String {
        appName(ofExecutable: path) ?? (path as NSString).lastPathComponent
    }

    /// Refused or connected means the connect was allowed; `EHOSTUNREACH` is
    /// what macOS returns when Local Network access is denied; a timeout or any
    /// other error says nothing either way.
    static func localNetwork(_ outcome: ConnectOutcome, gateway: String) -> LocalNetworkAccess {
        switch outcome {
        case .connected, .refused:
            return .allowed(gateway)
        case .failed(let code) where code == EHOSTUNREACH:
            return .denied(gateway)
        case .timedOut, .failed:
            return .unknown(gateway)
        }
    }

    /// The remedy follows the launch. Under a helper launch a wake spawns the
    /// new holder under the current `--serve`, so parking and waking protects a
    /// holder left outside it. Under a direct launch it cannot: the daemon
    /// itself is still in its launcher's coalition, so one line after the
    /// holder list says how to turn protection on instead, and the privacy
    /// context lines, which describe a `--serve`'s identity, are left out.
    static func render(_ diagnosis: SessionsDiagnosis) -> String {
        let helperLaunch = diagnosis.launchMode == HelperLaunchEnvironment.helperModeValue
        var lines: [String] = []
        lines.append("Daemon launch:  \(launchLine(diagnosis))")
        lines.append("Daemon:         \(daemonLine(diagnosis.daemon))")

        if diagnosis.holders.isEmpty {
            lines.append("Sessions:       none live")
        } else {
            lines.append("Sessions:       \(diagnosis.holders.count) live")
            for holder in diagnosis.holders {
                let id = holder.terminalID.uuidString
                lines.append("  " + (holder.label.map { "\($0) (\(id))" } ?? id))
                lines.append("    " + holderLine(
                    holder, daemon: diagnosis.daemon, daemonCompany: diagnosis.daemonCompany,
                    helperLaunch: helperLaunch))
            }
            if !helperLaunch {
                let exposedMoves = diagnosis.holders.compactMap { holder -> SessionMove? in
                    if case .exposed = exposure(of: holder) { return holder.move }
                    return nil
                }
                lines.append(directLaunchRemedy(fallbackReason: diagnosis.fallbackReason, exposedMoves: exposedMoves))
            }
        }

        lines.append("")
        lines.append("Responsible process: \(diagnosis.responsibleProcess ?? "unknown")")
        for folder in diagnosis.folders {
            lines.append("\(folder.name): \(folderLine(folder.access))")
        }
        lines.append("Local network: \(networkLine(diagnosis.localNetwork))")

        if helperLaunch {
            lines.append("")
            if diagnosis.insideTBDSession {
                lines.append(
                    "The first run in a TBD tab may raise macOS prompts naming TBD Server; allowing them grants your sessions access.")
            } else {
                lines.append(
                    "These privacy answers describe this shell's context, not the sessions'. Run tbd doctor sessions in a TBD tab for theirs.")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The one line a direct or fallback launch prints after its holder list.
    /// The fallback's reason is already on the `Daemon launch:` line. A
    /// `tbd update` that finds nothing newer installs nothing and launches no
    /// daemon, so the line names only the update that installs a build.
    private static func directLaunchRemedy(fallbackReason: String?, exposedMoves: [SessionMove]) -> String {
        let relaunch = "scripts/restart.sh, or a tbd update that installs a build"
        let move = movesSentence(exposedMoves)
        if fallbackReason != nil {
            return "TBD Server could not launch the daemon, so no session it starts is protected. "
                + "Once that is fixed, run \(relaunch). Then \(move)."
        }
        return "No session the daemon starts is protected while it runs outside TBD Server. "
            + "To turn protection on, run tbd config set daemon-launch-helper on, then \(relaunch). "
            + "Then \(move)."
    }

    /// How to move the exposed sessions once a helper launch has run: the
    /// plain "park and wake" when every one allows it, otherwise one clause for
    /// each kind of tab among them.
    static func movesSentence(_ moves: [SessionMove]) -> String {
        let kinds = Set(moves)
        if kinds.isSubset(of: [.parkAndWake]) { return "park and wake each exposed session" }
        if kinds == [.closeAndReopen] { return "close each exposed session's tab and open a new one" }
        var clauses: [String] = []
        if kinds.contains(.parkAndWakeWhenIdle) {
            clauses.append("park and wake a Claude tab once it is idle")
        } else if kinds.contains(.parkAndWake) {
            clauses.append("park and wake a Claude tab")
        }
        if kinds.contains(.exitAndWake) {
            clauses.append("exit Codex in a Codex tab, then wake it")
        }
        if kinds.contains(.closeAndReopen) {
            clauses.append("close any other tab and open a new one")
        }
        return "move each exposed session: " + clauses.joined(separator: "; ")
    }

    private static func launchLine(_ diagnosis: SessionsDiagnosis) -> String {
        if diagnosis.launchMode == HelperLaunchEnvironment.helperModeValue {
            return diagnosis.helperVersion.map { "helper (TBD Server \($0))" } ?? "helper (TBD Server)"
        }
        if let reason = diagnosis.fallbackReason {
            return "direct, after a failed helper launch: \(reason)"
        }
        return "direct"
    }

    private static func daemonLine(_ daemon: CoalitionMember?) -> String {
        guard let daemon else { return "unknown (the pid file names no live daemon)" }
        return "pid \(daemon.pid), coalition \(coalitionText(daemon.coalition))"
    }

    private static func holderLine(
        _ holder: HolderPlacement, daemon: CoalitionMember?, daemonCompany: CoalitionCompany?, helperLaunch: Bool
    ) -> String {
        var placement = "holder pid \(holder.holder.pid), coalition \(coalitionText(holder.holder.coalition))"
        let inDaemonsCoalition = holder.holder.coalition != nil && holder.holder.coalition == daemon?.coalition
        if inDaemonsCoalition {
            placement += " (the daemon's)"
        }
        switch exposure(of: holder) {
        case .protected:
            return "\(placement): protected"
        case .unknown(let reason):
            return "\(placement): unknown (\(reason))"
        case .exposed(let reason):
            // A direct launch's remedy is the one line after the holder list.
            guard helperLaunch else { return "\(placement): exposed (\(reason))" }
            // An app an agent started inside the current daemon's own
            // coalition: a new holder lands beside it again.
            if inDaemonsCoalition, let apps = holder.company?.apps, !apps.isEmpty {
                let subject = apps.count == 1 ? "that app runs" : "those apps run"
                return "\(placement): exposed (\(reason)); \(subject) in the current daemon's own coalition, "
                    + "so \(staysBeside(holder.move))"
            }
            // Any move ends in the current daemon's coalition, so an app there
            // leaves the moved session exposed again.
            if let apps = daemonCompany?.apps, !apps.isEmpty {
                let verb = apps.count == 1 ? "runs" : "run"
                return "\(placement): exposed (\(reason)); moving it under the current daemon would not protect it: "
                    + "\(apps.joined(separator: ", ")) \(verb) in that daemon's own coalition"
            }
            // An app started there between the two reads: the empty list says
            // nothing sure, so no move is advised.
            if daemonCompany?.unreconciled == true {
                return "\(placement): exposed (\(reason)); moving it under the current daemon may not protect it: "
                    + "an application started in that daemon's own coalition while it was being read"
            }
            return "\(placement): exposed (\(reason)); \(advice(holder.move))"
        }
    }

    /// How one exposed session moves under the current daemon.
    static func advice(_ move: SessionMove) -> String {
        switch move {
        case .parkAndWake:
            return "park and wake it to move it under the current daemon"
        case .parkAndWakeWhenIdle:
            return "once it is idle, park and wake it to move it under the current daemon"
        case .exitAndWake:
            return "exit Codex in it, then wake it to move it under the current daemon"
        case .closeAndReopen:
            return "it cannot move: close it and open a new tab, which starts under the current daemon"
        }
    }

    /// Why moving a session does not take it away from an app in the current
    /// daemon's own coalition.
    private static func staysBeside(_ move: SessionMove) -> String {
        switch move {
        case .parkAndWake, .parkAndWakeWhenIdle:
            return "parking and waking does not move the session away from it"
        case .exitAndWake:
            return "exiting and waking does not move the session away from it"
        case .closeAndReopen:
            return "a new tab in its place starts beside it too"
        }
    }

    private static func coalitionText(_ coalition: UInt64?) -> String {
        coalition.map(String.init) ?? "unreadable"
    }

    private static func folderLine(_ access: FolderAccess) -> String {
        switch access {
        case .listed: return "listed"
        case .denied: return "denied"
        case .failed(let reason): return "could not list (\(reason))"
        }
    }

    private static func networkLine(_ access: LocalNetworkAccess) -> String {
        switch access {
        case .allowed(let gateway): return "allowed (gateway \(gateway))"
        case .denied(let gateway): return "denied (gateway \(gateway))"
        case .unknown(let gateway): return "unknown (gateway \(gateway))"
        case .noGateway: return "no default gateway"
        case .lookupFailed(let reason): return "unknown (the default route could not be read: \(reason))"
        case .notLocal(let gateway, let interface):
            let subject = gateway.map { "gateway \($0)" } ?? "the default route"
            return "unknown (\(subject) is on \(interface), a VPN interface, which Local Network access does not cover)"
        }
    }
}

// MARK: - Probes

/// Everything `diagnose` reads from the system, so tests run it against a fake.
protocol SessionsProbing {
    var ownPID: Int32 { get }
    func coalition(of pid: Int32) -> UInt64?
    /// The members of coalition `id` other than `pid`; nil: the listing failed.
    func members(ofCoalition id: UInt64, excluding pid: Int32) -> [CoalitionProcess]?
    /// The pids LaunchServices lists as running applications; nil when the
    /// list could not be read.
    func runningApplications() async -> Set<Int32>?
    func responsibleProcess() -> String?
    func listFolder(_ path: String) -> FolderAccess
    func localNetwork() async -> LocalNetworkAccess
}

struct SystemSessionsProbes: SessionsProbing {
    static let gatewayPort: UInt16 = 80
    static let connectTimeoutMilliseconds: Int32 = 2000

    var ownPID: Int32 { getpid() }

    func coalition(of pid: Int32) -> UInt64? {
        ProcessCoalition.resourceCoalitionID(of: pid)
    }

    func runningApplications() async -> Set<Int32>? {
        await RunningApplications.read()
    }

    func members(ofCoalition id: UInt64, excluding pid: Int32) -> [CoalitionProcess]? {
        guard let all = ProcessCoalition.allProcessIDs() else { return nil }
        var members: [CoalitionProcess] = []
        for member in all where member != pid && ProcessCoalition.resourceCoalitionID(of: member) == id {
            let path = ProcessLiveness.executablePath(pid: member)
            // A member that exited since the listing is no company. One the
            // kernel will not give a path for, as for another user's process,
            // is still there, and may be an app or a --serve.
            if path == nil, Self.hasExited(member) { continue }
            members.append(CoalitionProcess(pid: member, executablePath: path))
        }
        return members
    }

    /// Whether no process runs as `pid`: `kill(pid, 0)` fails with `ESRCH`.
    /// `EPERM`, another user's process, is a process.
    static func hasExited(_ pid: Int32) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }

    func responsibleProcess() -> String? {
        guard let pid = ResponsibleProcess.pid(responsibleFor: ownPID) else { return nil }
        guard let path = ProcessLiveness.executablePath(pid: pid) else { return "pid \(pid)" }
        return "\(SessionsDiagnosisReport.processName(ofExecutable: path)) (pid \(pid))"
    }

    func listFolder(_ path: String) -> FolderAccess {
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: path)
            return .listed
        } catch {
            return Self.folderAccess(of: error)
        }
    }

    /// `EPERM` or `EACCES`, on the error itself or the POSIX error under it, is
    /// a denial; anything else is a failure carrying its reason.
    static func folderAccess(of error: Error) -> FolderAccess {
        let nsError = error as NSError
        let posix: NSError? = nsError.domain == NSPOSIXErrorDomain
            ? nsError
            : (nsError.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0 : nil }
        guard let posix else { return .failed(nsError.localizedDescription) }
        let code = Int32(posix.code)
        if code == EPERM || code == EACCES { return .denied }
        return .failed(String(cString: strerror(code)))
    }

    func localNetwork() async -> LocalNetworkAccess {
        Self.localNetwork(route: await Self.routeLookup(), connect: Self.connect(to:))
    }

    /// The answer for a route lookup, connecting to its gateway with
    /// `connect` when it names one on a local interface. A lookup that failed
    /// is not an absent route, so it says so rather than "no default gateway".
    /// A connect through a VPN interface would only show that TCP reached the
    /// VPN, so none is tried.
    static func localNetwork(route: RouteLookup, connect: (String) -> ConnectOutcome) -> LocalNetworkAccess {
        switch route {
        case .failed(let reason):
            return .lookupFailed(reason)
        case .noDefaultRoute:
            return .noGateway
        case .output(let output):
            let gateway = routeField("gateway", in: output)
            if let interface = routeField("interface", in: output), isVPNInterface(interface) {
                return .notLocal(gateway: gateway, interface: interface)
            }
            guard let gateway else { return .noGateway }
            return SessionsDiagnosisReport.localNetwork(connect(gateway), gateway: gateway)
        }
    }

    /// The interface name prefixes of macOS's VPN tunnels: `utun` (IKEv2,
    /// WireGuard and Network Extension VPNs), `ipsec` and `ppp` (L2TP, PPTP).
    static let vpnInterfacePrefixes = ["utun", "ipsec", "ppp"]

    static func isVPNInterface(_ name: String) -> Bool {
        vpnInterfacePrefixes.contains { name.hasPrefix($0) }
    }

    /// The `gateway:` value of `route -n get default`'s output.
    static func gateway(fromRouteOutput output: String) -> String? {
        routeField("gateway", in: output)
    }

    /// The value of the `<name>:` line of `route -n get default`'s output.
    static func routeField(_ name: String, in output: String) -> String? {
        let prefix = name + ":"
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }
            let value = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    static let routeExecutable = "/sbin/route"

    /// How long `route` has to finish. It answers in milliseconds, but it
    /// waits on the routing socket for a reply to its own request, and one
    /// that never comes would otherwise hold doctor, and every line it has
    /// already gathered, for good.
    static let routeLimit: Duration = .seconds(5)

    /// `route -n get default`, run through `BoundedRun`, which drains both
    /// streams while it runs and kills it at `limit`. A run cut off at the
    /// limit is no answer, and says so like any other failed lookup.
    /// `BoundedRun` also cuts off a run whose caller is cancelled, which
    /// doctor never does, and the reason states the limit in whole seconds,
    /// which `routeLimit` is.
    static func routeLookup(
        executable: String = routeExecutable, limit: Duration = routeLimit,
        clock: any Clock<Duration> = ContinuousClock()
    ) async -> RouteLookup {
        switch await BoundedRun.run(
            executable: executable, arguments: ["-n", "get", "default"], limit: limit, clock: clock) {
        case .spawnFailed(let reason):
            return .failed("/sbin/route could not run: \(reason)")
        case .cutOff:
            return .failed("/sbin/route did not finish within \(limit.components.seconds) seconds")
        case .exited(let status, let output, let errorOutput):
            return routeLookup(output: output, errorOutput: errorOutput, status: status)
        }
    }

    /// What `route get` writes to stderr, and all it writes, when the routing
    /// table holds no route to the destination: the routing socket answers
    /// `ESRCH`, which route.c's `route_strerror` renders as "not in table".
    static let notInTable = "route: writing to routing socket: not in table"

    /// The longest stretch of `route`'s stderr a failure's reason carries.
    static let routeMessageLimit = 200

    /// How `route`'s run reads, from what `BoundedRun` hands back: its stdout
    /// as UTF-8, empty when it is not; its stderr; and its exit status, or 128
    /// plus the signal that ended it.
    ///
    /// Apple's `route get` exits 0 whether or not it finds a route, and says
    /// which only in what it prints. Nothing on stdout and exactly
    /// `notInTable` on stderr is no default route; stdout that is not UTF-8
    /// arrives empty and counts as nothing here, which is safe because
    /// route.c prints nothing to stdout before that error. Output with nothing
    /// on stderr is the route. Every other run is no answer, with its reason: a
    /// kill, which reads as a status above 128, where none of `route`'s own
    /// exits reaches; a non-zero exit, which comes from a failure before the
    /// lookup, such as `EX_OSERR` (71) when the routing socket cannot be
    /// opened; any other stderr; or nothing printed at all, output that is not
    /// UTF-8 included.
    static func routeLookup(output: String, errorOutput: String, status: Int32) -> RouteLookup {
        if status > 128 { return .failed("/sbin/route was killed by signal \(status - 128)") }
        let message = routeMessage(errorOutput)
        guard status == 0 else {
            return .failed("/sbin/route exited \(status)" + (message.map { ": \($0)" } ?? " with no message"))
        }
        let printedNothing = output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let message {
            if printedNothing && message == notInTable { return .noDefaultRoute }
            return .failed("/sbin/route reported: \(message)")
        }
        return printedNothing ? .failed("/sbin/route printed nothing") : .output(output)
    }

    /// `route`'s stderr as one line: its non-blank lines, trimmed and joined
    /// with "; ", cut to `routeMessageLimit` characters. nil when it wrote
    /// nothing but whitespace.
    static func routeMessage(_ errorOutput: String) -> String? {
        let lines = errorOutput.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let joined = lines.joined(separator: "; ")
        guard joined.count > routeMessageLimit else { return joined }
        return String(joined.prefix(routeMessageLimit)) + "…"
    }

    /// A non-blocking TCP connect to `host`:80, bounded by a `poll(2)` timeout.
    static func connect(to host: String) -> ConnectOutcome {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var resolved: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(gatewayPort), &hints, &resolved) == 0, let address = resolved else {
            return .failed(EINVAL)
        }
        defer { freeaddrinfo(address) }

        let fd = socket(address.pointee.ai_family, address.pointee.ai_socktype, address.pointee.ai_protocol)
        guard fd >= 0 else { return .failed(errno) }
        defer { close(fd) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return .failed(errno) }

        if Darwin.connect(fd, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0 {
            return .connected
        }
        let started = errno
        guard started == EINPROGRESS else { return outcome(errno: started) }

        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var ready: Int32
        repeat {
            ready = poll(&descriptor, 1, connectTimeoutMilliseconds)
        } while ready < 0 && errno == EINTR
        if ready == 0 { return .timedOut }
        if ready < 0 { return .failed(errno) }

        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else { return .failed(errno) }
        return socketError == 0 ? .connected : outcome(errno: socketError)
    }

    private static func outcome(errno code: Int32) -> ConnectOutcome {
        switch code {
        case ECONNREFUSED: return .refused
        case ETIMEDOUT: return .timedOut
        default: return .failed(code)
        }
    }
}

// MARK: - Diagnosis

enum DoctorSessions {
    /// A live holder, its coalition and that coalition's other members.
    private struct ListedHolder {
        let terminal: Terminal
        let holder: CoalitionMember
        let members: [CoalitionProcess]?
    }

    /// Every coalition is listed before LaunchServices' list of running
    /// applications is read, so the list is never older than a listing: an app
    /// that checks in while the listings run is in it, and a holder beside one
    /// is never called protected for want of it.
    static func diagnose(
        status: DaemonStatusResult, daemonPID: Int32?, terminals: [Terminal],
        probes: any SessionsProbing
    ) async -> SessionsDiagnosis {
        let daemon = daemonPID.map { CoalitionMember(pid: $0, coalition: probes.coalition(of: $0)) }

        // The terminals TBD has a row for whose holder is alive. A parked row
        // has no holder pid.
        let listed: [ListedHolder] = terminals.compactMap { terminal in
            guard let pid = terminal.holderPID, pid > 0, kill(pid, 0) == 0 else { return nil }
            let coalition = probes.coalition(of: pid)
            return ListedHolder(
                terminal: terminal, holder: CoalitionMember(pid: pid, coalition: coalition),
                members: coalition.flatMap { probes.members(ofCoalition: $0, excluding: pid) })
        }

        let daemonMembers = daemon.flatMap { daemon in
            daemon.coalition.flatMap { probes.members(ofCoalition: $0, excluding: daemon.pid) }
        }
        let ownPID = probes.ownPID
        let ownMembers = probes.coalition(of: ownPID).flatMap { probes.members(ofCoalition: $0, excluding: ownPID) }

        let applications = await probes.runningApplications()
        // Where each listed application runs now, read once after the list, to
        // reconcile it with the members read before it.
        let applicationCoalitions: [Int32: UInt64] = Dictionary(
            uniqueKeysWithValues: (applications ?? []).compactMap { pid in
                probes.coalition(of: pid).map { (pid, $0) }
            })
        func company(_ members: [CoalitionProcess]?, coalition: UInt64?, excluding: Int32) -> CoalitionCompany? {
            guard let members else { return nil }
            var company = SessionsDiagnosisReport.company(members: members, runningApplications: applications)
            if let coalition {
                let known = Set(members.map(\.pid)).union([excluding])
                company.unreconciled = applicationCoalitions.contains { $0.value == coalition && !known.contains($0.key) }
            }
            return company
        }
        let holders = listed.map { entry in
            HolderPlacement(
                terminalID: entry.terminal.id, label: entry.terminal.label, holder: entry.holder,
                company: company(entry.members, coalition: entry.holder.coalition, excluding: entry.holder.pid), move: SessionMove.of(entry.terminal))
        }
        let insideTBDSession = company(ownMembers, coalition: probes.coalition(of: ownPID), excluding: ownPID)?.hasServe ?? false

        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = ["Documents", "Desktop", "Downloads"].map { name in
            FolderReach(name: "~/\(name)", access: probes.listFolder(home.appendingPathComponent(name).path))
        }
        let responsibleProcess = probes.responsibleProcess()
        let localNetwork = await probes.localNetwork()

        return SessionsDiagnosis(
            launchMode: status.launchMode,
            fallbackReason: status.launchFallbackReason,
            helperVersion: status.helperVersion,
            daemon: daemon,
            daemonCompany: company(daemonMembers, coalition: daemon?.coalition, excluding: daemon?.pid ?? 0),
            holders: holders,
            responsibleProcess: responsibleProcess,
            folders: folders,
            localNetwork: localNetwork,
            insideTBDSession: insideTBDSession)
    }

    /// The daemon's pid from its pid file, when that pid is a live TBDDaemon.
    static func daemonPID(environment: [String: String]) -> Int32? {
        let path = TBDConstants.pidFilePath(environment: environment)
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ProcessLiveness.isLiveNamedProcess(pid: pid, name: ProcessLiveness.daemonExecutableName)
        else { return nil }
        return pid
    }
}

// MARK: - Running applications

/// The processes LaunchServices lists as running applications, read from
/// `lsappinfo list`: one `pid = <n>` line per application, background-only
/// ones included. `lsappinfo` rather than `NSRunningApplication`, which needs
/// AppKit, and every `tbd` command, hooks included, would load it.
enum RunningApplications {
    static let lsappinfo = "/usr/bin/lsappinfo"
    static let limit: Duration = .seconds(5)

    /// nil when `lsappinfo` fails, is killed at `limit`, or lists nothing: a
    /// GUI session always runs some application, loginwindow first, so an
    /// empty list says nothing about which processes are applications.
    static func read(clock: any Clock<Duration> = ContinuousClock()) async -> Set<Int32>? {
        guard case .exited(0, let output, _) = await BoundedRun.run(
            executable: lsappinfo, arguments: ["list"], limit: limit, clock: clock) else { return nil }
        let pids = pids(fromList: output)
        return pids.isEmpty ? nil : pids
    }

    /// Every pid on a line whose trimmed text begins `pid = `.
    static func pids(fromList output: String) -> Set<Int32> {
        var pids: Set<Int32> = []
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard trimmed.hasPrefix("pid = ") else { continue }
            let digits = trimmed.dropFirst("pid = ".count).prefix { $0.isNumber }
            if let pid = Int32(digits), pid > 0 { pids.insert(pid) }
        }
        return pids
    }
}
