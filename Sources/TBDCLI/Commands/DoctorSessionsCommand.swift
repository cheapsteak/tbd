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
        is in its coalition and no GUI app is. An exposed session ends when the
        app it shares a coalition with quits. When the daemon was launched
        through TBD Server, park and wake an exposed session to move it under
        the current daemon; when it was launched directly, no session it starts
        is protected, and the report says how to turn protection on.

        It also reports this process's responsible process, whether ~/Documents
        and ~/Desktop can be listed, and whether a TCP connect to the default
        gateway is allowed. Those answers describe the context doctor runs in,
        so run it in a TBD tab to learn what your sessions can reach.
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

        let diagnosis = DoctorSessions.diagnose(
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

/// Who else shares a coalition: whether any TBD Server `--serve` does, and the GUI apps that do.
struct CoalitionCompany: Equatable {
    let hasServe: Bool
    let apps: [String]
}

/// One live session's holder and its coalition's company; `company` is nil
/// when the coalition, or the process listing, could not be read.
struct HolderPlacement: Equatable {
    let terminalID: UUID
    let label: String?
    let holder: CoalitionMember
    let company: CoalitionCompany?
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

/// The answer to a TCP connect to the default gateway. Each case but
/// `noGateway` carries the gateway's address.
enum LocalNetworkAccess: Equatable {
    case allowed(String)
    case denied(String)
    case unknown(String)
    case noGateway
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
    case unknown
}

struct SessionsDiagnosis: Equatable {
    var launchMode: String?
    var fallbackReason: String?
    var helperVersion: String?
    var daemon: CoalitionMember?
    var holders: [HolderPlacement]
    /// "TBD Server (pid 4242)"; nil renders "unknown".
    var responsibleProcess: String?
    /// "~/Documents", then "~/Desktop".
    var folders: [FolderReach]
    var localNetwork: LocalNetworkAccess
    /// A `--serve` shares doctor's own coalition, so its privacy answers are
    /// the sessions' own.
    var insideTBDSession: Bool
}

// MARK: - Report

enum SessionsDiagnosisReport {
    /// A holder is protected when a `--serve` of any helper version shares its
    /// coalition and no GUI app does. The daemon's own coalition does not
    /// enter into it: after a handover a holder stays under the previous
    /// `--serve`, and it is protected there.
    static func exposure(of holder: HolderPlacement) -> HolderExposure {
        guard holder.holder.coalition != nil, let company = holder.company else { return .unknown }
        if !company.apps.isEmpty {
            return .exposed("shares a coalition with \(company.apps.joined(separator: ", "))")
        }
        if !company.hasServe {
            return .exposed("no TBD Server in its coalition")
        }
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

    /// A GUI app: an executable inside some `<name>.app/Contents/MacOS/`, other
    /// than TBD Server.
    static func isAppExecutable(_ path: String) -> Bool {
        appName(ofExecutable: path) != nil && !isServeExecutable(path)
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
                lines.append("    " + holderLine(holder, daemon: diagnosis.daemon, helperLaunch: helperLaunch))
            }
            if !helperLaunch {
                lines.append(directLaunchRemedy(fallbackReason: diagnosis.fallbackReason))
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
    /// The fallback's reason is already on the `Daemon launch:` line.
    private static func directLaunchRemedy(fallbackReason: String?) -> String {
        if fallbackReason != nil {
            return "TBD Server could not launch the daemon, so no session it starts is protected. "
                + "Once that is fixed, run scripts/restart.sh or tbd update, then park and wake each exposed session."
        }
        return "No session the daemon starts is protected while it runs outside TBD Server. "
            + "To turn protection on, run tbd config set daemon-launch-helper on, "
            + "then scripts/restart.sh or tbd update, then park and wake each exposed session."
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
        _ holder: HolderPlacement, daemon: CoalitionMember?, helperLaunch: Bool
    ) -> String {
        var placement = "holder pid \(holder.holder.pid), coalition \(coalitionText(holder.holder.coalition))"
        let inDaemonsCoalition = holder.holder.coalition != nil && holder.holder.coalition == daemon?.coalition
        if inDaemonsCoalition {
            placement += " (the daemon's)"
        }
        switch exposure(of: holder) {
        case .protected:
            return "\(placement): protected"
        case .unknown:
            return "\(placement): unknown (its coalition could not be read)"
        case .exposed(let reason):
            // A direct launch's remedy is the one line after the holder list.
            guard helperLaunch else { return "\(placement): exposed (\(reason))" }
            // An app an agent started inside the current daemon's own
            // coalition: a wake lands the new holder beside it again.
            if inDaemonsCoalition, let apps = holder.company?.apps, !apps.isEmpty {
                let subject = apps.count == 1 ? "that app runs" : "those apps run"
                return "\(placement): exposed (\(reason)); \(subject) in the current daemon's own coalition, "
                    + "so parking and waking does not move the session away from it"
            }
            return "\(placement): exposed (\(reason)); park and wake it to move it under the current daemon"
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
        }
    }
}

// MARK: - Probes

/// Everything `diagnose` reads from the system, so tests run it against a fake.
protocol SessionsProbing {
    var ownPID: Int32 { get }
    func coalition(of pid: Int32) -> UInt64?
    /// nil: the listing failed.
    func company(ofCoalition id: UInt64, excluding pid: Int32) -> CoalitionCompany?
    func responsibleProcess() -> String?
    func listFolder(_ path: String) -> FolderAccess
    func localNetwork() -> LocalNetworkAccess
}

struct SystemSessionsProbes: SessionsProbing {
    static let gatewayPort: UInt16 = 80
    static let connectTimeoutMilliseconds: Int32 = 2000

    var ownPID: Int32 { getpid() }

    func coalition(of pid: Int32) -> UInt64? {
        ProcessCoalition.resourceCoalitionID(of: pid)
    }

    func company(ofCoalition id: UInt64, excluding pid: Int32) -> CoalitionCompany? {
        guard let all = ProcessCoalition.allProcessIDs() else { return nil }
        var hasServe = false
        var apps: [String] = []
        for member in all where member != pid && ProcessCoalition.resourceCoalitionID(of: member) == id {
            // A member that exited, or whose path the kernel will not give, is
            // neither a --serve nor an app we can name.
            guard let path = ProcessLiveness.executablePath(pid: member) else { continue }
            if SessionsDiagnosisReport.isServeExecutable(path) {
                hasServe = true
            } else if let name = SessionsDiagnosisReport.appName(ofExecutable: path), !apps.contains(name) {
                apps.append(name)
            }
        }
        return CoalitionCompany(hasServe: hasServe, apps: apps.sorted())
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

    func localNetwork() -> LocalNetworkAccess {
        guard let output = Self.routeOutput(), let gateway = Self.gateway(fromRouteOutput: output) else {
            return .noGateway
        }
        return SessionsDiagnosisReport.localNetwork(Self.connect(to: gateway), gateway: gateway)
    }

    /// The `gateway:` value of `route -n get default`'s output.
    static func gateway(fromRouteOutput output: String) -> String? {
        for line in output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("gateway:") else { continue }
            let value = trimmed.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    private static func routeOutput() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/route")
        process.arguments = ["-n", "get", "default"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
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
    static func diagnose(
        status: DaemonStatusResult, daemonPID: Int32?, terminals: [Terminal],
        probes: any SessionsProbing
    ) -> SessionsDiagnosis {
        let daemon = daemonPID.map { CoalitionMember(pid: $0, coalition: probes.coalition(of: $0)) }

        // The terminals TBD has a row for whose holder is alive. A parked row
        // has no holder pid.
        let holders: [HolderPlacement] = terminals.compactMap { terminal in
            guard let pid = terminal.holderPID, pid > 0, kill(pid, 0) == 0 else { return nil }
            let coalition = probes.coalition(of: pid)
            return HolderPlacement(
                terminalID: terminal.id, label: terminal.label,
                holder: CoalitionMember(pid: pid, coalition: coalition),
                company: coalition.flatMap { probes.company(ofCoalition: $0, excluding: pid) })
        }

        let ownPID = probes.ownPID
        let insideTBDSession = probes.coalition(of: ownPID)
            .flatMap { probes.company(ofCoalition: $0, excluding: ownPID) }?.hasServe ?? false

        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = ["Documents", "Desktop"].map { name in
            FolderReach(name: "~/\(name)", access: probes.listFolder(home.appendingPathComponent(name).path))
        }

        return SessionsDiagnosis(
            launchMode: status.launchMode,
            fallbackReason: status.launchFallbackReason,
            helperVersion: status.helperVersion,
            daemon: daemon,
            holders: holders,
            responsibleProcess: probes.responsibleProcess(),
            folders: folders,
            localNetwork: probes.localNetwork(),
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
