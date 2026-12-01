import AppKit
import Foundation
import os
import Testing
@testable import TBDApp
import TBDGhosttyCore
import TBDGhosttyTerminal
import TBDShared
import TestSupport

/// A program sees one terminal however it reaches TBD: libghostty answers the
/// identity queries with the frozen bytes in `TerminalDeviceIdentity` and the
/// OSC 7501 probe with TBD's reply, and the reports it hands over parsed come
/// out the other side as the daemon would have read the raw ones.
///
/// The engine-level checks build the engine through the factory and need a
/// Metal device for libghostty's view; without one they skip with that reason.
/// The checks below them drive a headless libghostty terminal, which needs no
/// Metal, so the parts of the identity that live in the adapter are covered on
/// every runner. Design: `docs/specs/2026-11-07-libghostty-terminal-engine-design.md`.
@MainActor
@Suite("Terminal engine identity", .fastPassBounded)
struct TerminalEngineIdentityTests {
    private static let da1 = "\u{1b}[c"
    private static let da2 = "\u{1b}[>c"
    private static let xtversion = "\u{1b}[>0q"
    private static let probe = "\u{1b}]7501;?\u{07}"
    private static var probeReply: [UInt8] { Array(ProgramStatusProtocol.probeReply.utf8) }
    /// What starts libghostty's own probe answer, which must never reach a pty.
    private static var libghosttyAnswerStart: [UInt8] { Array("\u{1b}]7501;?:".utf8) }

    // MARK: - The engine

    @Test("DA1, DA2 and XTVERSION get the frozen identity's bytes from the engine",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice))
    func theEngineAnswersDeviceAttributesWithTheFrozenBytes() async throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "EngineIdentity.DeviceAttributes")
        defer { fixture.tearDown() }
        await EngineTestSupport.settle()

        let queries: [(name: String, query: String, expected: [UInt8])] = [
            ("DA1", Self.da1, TerminalDeviceIdentity.da1Reply),
            ("DA2", Self.da2, TerminalDeviceIdentity.da2Reply),
            ("XTVERSION", Self.xtversion, TerminalDeviceIdentity.xtversionReply),
        ]
        for (name, query, expected) in queries {
            fixture.recorder.reset()
            fixture.feed(query)
            let answered = await EngineTestSupport.waitUntil(
                "the engine to answer \(name)", observed: { fixture.recorder.summary }
            ) {
                !fixture.recorder.sent.isEmpty
            }
            guard answered else { return }
            await EngineTestSupport.settle()
            #expect(fixture.recorder.sent == expected,
                    "\(name): the engine answered \(EngineTestSupport.describe(fixture.recorder.sent)), frozen \(EngineTestSupport.describe(expected))")
        }
    }

    /// DA1 follows the probe as Claude Code sends it, and is the barrier: once
    /// its reply is in, the probe has been decided.
    @Test("The OSC 7501 probe, then DA1, gets TBD's probe reply and then DA1's, with reporting on, and DA1's alone with it off",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice),
          arguments: [true, false])
    func theEngineAnswersTheProgramStatusProbe(reporting: Bool) async throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "EngineIdentity.Probe")
        defer { fixture.tearDown() }
        fixture.engine.setProgramStatusReporting(enabled: reporting)
        await EngineTestSupport.settle()
        fixture.recorder.reset()

        fixture.feed(Self.probe + Self.da1)
        let answered = await EngineTestSupport.waitUntil(
            "the engine to answer the DA1 behind the probe", observed: { fixture.recorder.summary }
        ) {
            Self.contains(TerminalDeviceIdentity.da1Reply, in: fixture.recorder.sent)
        }
        guard answered else { return }
        await EngineTestSupport.settle()

        let expected = (reporting ? Self.probeReply : []) + TerminalDeviceIdentity.da1Reply
        let actual = fixture.recorder.sent
        #expect(actual == expected,
                "reporting \(reporting): the engine sent \(EngineTestSupport.describe(actual)), expected \(EngineTestSupport.describe(expected))")
        #expect(!Self.contains(Self.libghosttyAnswerStart, in: actual),
                "libghostty's own probe answer reached send: \(EngineTestSupport.describe(actual))")
    }

    /// Two ways a probe reaches the engine that the test above does not make:
    /// after reporting was turned on and then off again, and split across two
    /// feeds where a pty read ended inside it.
    @Test("The probe gets the expected bytes after reporting goes on and off, and when a read splits it",
          .enabled(if: EngineTestSupport.canBuildGhostty, EngineTestSupport.noMetalDevice),
          arguments: ProbeDelivery.allCases)
    func theEngineAnswersAProbeAfterAGateChangeOrASplit(_ delivery: ProbeDelivery) async throws {
        let fixture = try EngineUnderTest(kind: .ghostty, label: "EngineIdentity.\(delivery.rawValue)")
        defer { fixture.tearDown() }
        for setting in delivery.reportingSettings {
            fixture.engine.setProgramStatusReporting(enabled: setting)
            await EngineTestSupport.settle()
        }
        fixture.recorder.reset()

        // Each part is parsed to the end, and its replies, if any, delivered,
        // before the next one arrives.
        for part in delivery.feeds {
            fixture.feed(part)
            await EngineTestSupport.settle()
        }
        let answered = await EngineTestSupport.waitUntil(
            "the engine to answer the DA1 behind the \(delivery.rawValue) probe",
            observed: { fixture.recorder.summary }
        ) {
            Self.contains(TerminalDeviceIdentity.da1Reply, in: fixture.recorder.sent)
        }
        guard answered else { return }
        await EngineTestSupport.settle()

        let reporting = delivery.reportingSettings.last ?? false
        let expected = (reporting ? Self.probeReply : []) + TerminalDeviceIdentity.da1Reply
        let actual = fixture.recorder.sent
        #expect(actual == expected,
                "\(delivery.rawValue): the engine sent \(EngineTestSupport.describe(actual)), expected \(EngineTestSupport.describe(expected))")
        #expect(!Self.contains(Self.libghosttyAnswerStart, in: actual),
                "libghostty's own probe answer reached send: \(EngineTestSupport.describe(actual))")
    }

    /// How the probe reaches the engine in the test above.
    enum ProbeDelivery: String, CaseIterable, Sendable {
        /// Whole, after reporting was turned on and then off.
        case reportingOnThenOff
        /// Split after `ESC ] 7501 ;`, with reporting on.
        case splitWithReportingOn
        /// Split after `ESC ] 7501 ;`, with reporting off.
        case splitWithReportingOff

        /// Each reporting setting in turn, the last one standing.
        var reportingSettings: [Bool] {
            switch self {
            case .reportingOnThenOff: return [true, false]
            case .splitWithReportingOn: return [true]
            case .splitWithReportingOff: return [false]
            }
        }

        /// The probe, then DA1, in the feeds that deliver them.
        var feeds: [String] {
            switch self {
            case .reportingOnThenOff: return ["\u{1b}]7501;?\u{07}\u{1b}[c"]
            case .splitWithReportingOn, .splitWithReportingOff: return ["\u{1b}]7501;", "?\u{07}\u{1b}[c"]
            }
        }
    }

    // MARK: - The frozen bytes

    /// The identity never changes: programs key features off it, and Claude
    /// Code turns on synchronized output only when XTVERSION is answered. Each
    /// reply is written out byte by byte, so no edit to the constants can pass
    /// unseen. Each is compared as escaped text, so a failure reads as the two
    /// replies.
    @Test("The frozen DA1, DA2 and XTVERSION replies keep their bytes")
    func theFrozenIdentityKeepsItsBytes() {
        let da1: [UInt8] = [
            0x1B, 0x5B, 0x3F, 0x36, 0x35, 0x3B, 0x34, 0x3B, 0x31, 0x3B, 0x32, 0x3B, 0x36,
            0x3B, 0x32, 0x31, 0x3B, 0x32, 0x32, 0x3B, 0x31, 0x37, 0x3B, 0x32, 0x38, 0x63,
        ]
        let da2: [UInt8] = [0x1B, 0x5B, 0x3E, 0x36, 0x35, 0x3B, 0x32, 0x30, 0x3B, 0x31, 0x63]
        let xtversion: [UInt8] = [
            0x1B, 0x50, 0x3E, 0x7C, 0x53, 0x77, 0x69, 0x66, 0x74, 0x54, 0x65, 0x72, 0x6D, 0x2B,
            0x62, 0x34, 0x64, 0x62, 0x35, 0x62, 0x30, 0x65, 0x63, 0x64, 0x36, 0x32, 0x3A, 0x1B, 0x5C,
        ]
        #expect(Self.escaped(TerminalDeviceIdentity.da1Reply) == Self.escaped(da1))
        #expect(Self.escaped(TerminalDeviceIdentity.da2Reply) == Self.escaped(da2))
        #expect(Self.escaped(TerminalDeviceIdentity.xtversionReply) == Self.escaped(xtversion))
    }


    // MARK: - The adapter, headless
    /// The engine hands libghostty the frozen identity in libghostty's terms.
    /// Fed to a headless libghostty terminal, those must give the frozen bytes
    /// exactly; this runs without Metal, where the engine-level check above
    /// cannot.
    @Test("libghostty given the frozen identity answers DA1, DA2 and XTVERSION with its bytes")
    func libghosttyGivenTheFrozenIdentityAnswersWithItsBytes() throws {
        let writes = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
        let terminal = try TBDGhosttyCore.GhosttyTerminal(
            cols: 80, rows: 24, scrollbackLines: 100,
            callbacks: GhosttyTerminalCallbacks(
                writePty: { bytes in writes.withLock { $0.append(contentsOf: bytes) } },
                deviceAttributes: { TerminalDeviceIdentity.deviceAttributes },
                xtversion: { TerminalDeviceIdentity.xtversion }))
        defer { terminal.close() }

        let pairs: [(name: String, query: String, expected: [UInt8])] = [
            ("DA1", Self.da1, TerminalDeviceIdentity.da1Reply),
            ("DA2", Self.da2, TerminalDeviceIdentity.da2Reply),
            ("XTVERSION", Self.xtversion, TerminalDeviceIdentity.xtversionReply),
        ]
        for (name, query, expected) in pairs {
            writes.withLock { $0 = [] }
            Self.feed(query, into: terminal)
            let answer = writes.withLock { $0 }
            #expect(answer == expected,
                    "\(name): libghostty answered \(EngineTestSupport.describe(answer)), frozen \(EngineTestSupport.describe(expected))")
        }
    }

    /// Ties the swap to libghostty's real bytes: what it writes for the probe
    /// is recognised as its answer, whole, and nothing of it survives removal.
    @Test("libghostty's own answer to the probe is recognised and swapped whole")
    func libghosttysOwnProbeAnswerIsRecognised() throws {
        let writes = OSAllocatedUnfairLock<[UInt8]>(initialState: [])
        let terminal = try TBDGhosttyCore.GhosttyTerminal(
            cols: 80, rows: 24, scrollbackLines: 100,
            callbacks: GhosttyTerminalCallbacks(
                writePty: { bytes in writes.withLock { $0.append(contentsOf: bytes) } },
                // libghostty answers the probe only while this is set.
                programStatus: { _ in }))
        defer { terminal.close() }

        Self.feed(Self.probe, into: terminal)
        let answer = writes.withLock { $0 }
        #expect(answer.starts(with: Self.libghosttyAnswerStart),
                "libghostty's probe answer changed shape: \(EngineTestSupport.describe(answer))")
        #expect(ProgramStatusProbeAnswer.replacingLibghosttyAnswers(in: answer, with: nil).isEmpty,
                "removing libghostty's answer left \(EngineTestSupport.describe(answer))")
        #expect(ProgramStatusProbeAnswer.replacingLibghosttyAnswers(in: answer, with: Self.probeReply) == Self.probeReply)
    }

    @Test("A probe answer is swapped in place among other replies, removed when there is no replacement, and an unfinished one is left alone")
    func probeAnswerIsSwappedInPlace() {
        let reply = Array("\u{1b}[?65;1c".utf8)
        let answerST = Array("\u{1b}]7501;?:states=idle,working:kinds=permission\u{1b}\\".utf8)
        let answerBEL = Array("\u{1b}]7501;?:states=idle\u{07}".utf8)
        let unfinished = Array("\u{1b}]7501;?:states=idle".utf8)
        let report = Array("\u{1b}]7501;state=idle\u{07}".utf8)
        func swap(_ bytes: [UInt8], _ replacement: [UInt8]?) -> [UInt8] {
            ProgramStatusProbeAnswer.replacingLibghosttyAnswers(in: bytes, with: replacement)
        }

        #expect(swap(reply + answerST + reply, Self.probeReply) == reply + Self.probeReply + reply)
        #expect(swap(reply + answerST + reply, nil) == reply + reply)
        #expect(swap(answerBEL + answerST, Self.probeReply) == Self.probeReply + Self.probeReply)
        #expect(swap(reply + unfinished, Self.probeReply) == reply + unfinished)
        #expect(swap(reply, Self.probeReply) == reply)
        #expect(swap(report, nil) == report, "a reply that is not a probe answer was touched")
        #expect(swap([], Self.probeReply).isEmpty)
    }

    /// No Claude recording is committed to read reports from, so the corpus is
    /// the shapes Claude Code sends: its main entry through every state, a
    /// blocked prompt of each kind with a title and a message, a task entry
    /// with an id, its clear, progress while working, and text outside ASCII.
    nonisolated private static let claudeReports: [String] = [
        "state=working:app=claude-code",
        "state=working:app=claude-code:progress=40",
        "state=idle:app=claude-code",
        "state=done:app=claude-code:msg=\(base64("Finished the refactor"))",
        "state=blocked:kind=permission:app=claude-code:title=\(base64("Bash"))"
            + ":msg=\(base64("Allow rm -r build?"))",
        "state=blocked:kind=question:app=claude-code:msg=\(base64("Which branch should I use?"))",
        "state=blocked:kind=auth:app=claude-code:msg=\(base64("Log in to continue"))",
        "state=working:app=claude-code:id=task-1:title=\(base64("Explore the repo"))",
        "state=done:app=claude-code:id=task-1",
        "state=clear:id=task-1",
        "state=error:app=claude-code:msg=\(base64("API error: overloaded"))",
        "state=done:app=claude-code:title=\(base64("Résumé ✓"))",
    ]

    @Test("Each Claude-shaped report, parsed by libghostty and written back, parses as the raw report does")
    func rebuiltProgramStatusPayloadParsesLikeTheRawOne() throws {
        let received = OSAllocatedUnfairLock<[GhosttyTerminalCallbacks.ProgramStatus]>(initialState: [])
        let terminal = try TBDGhosttyCore.GhosttyTerminal(
            cols: 80, rows: 24, scrollbackLines: 100,
            callbacks: GhosttyTerminalCallbacks(programStatus: { status in
                received.withLock { $0.append(status) }
            }))
        defer { terminal.close() }

        for data in Self.claudeReports {
            received.withLock { $0 = [] }
            Self.feed("\u{1b}]7501;\(data)\u{1b}\\", into: terminal)
            let statuses = received.withLock { $0 }
            #expect(statuses.count == 1, "libghostty delivered \(statuses.count) reports for \(data)")
            guard let status = statuses.first else { continue }

            let raw = ProgramStatusParser.parse(Array(data.utf8))
            #expect(raw != nil, "TBD's parser rejects the corpus report \(data)")
            let rebuilt = ProgramStatusPayloadBuilder.payload(for: status)
            #expect(ProgramStatusParser.parse(rebuilt) == raw,
                    "\(data) came back as \(EngineTestSupport.describe(rebuilt))")
        }
    }

    // MARK: - Helpers

    /// Feeds `text` to a headless libghostty terminal, whose `feed` takes
    /// bytes.
    nonisolated private static func feed(_ text: String, into terminal: TBDGhosttyCore.GhosttyTerminal) {
        terminal.feed(Array(text.utf8)[...])
    }

    /// `bytes` as text, one byte at a time: printable ASCII as itself, a
    /// backslash doubled, and every other byte as `\xNN`. Different bytes give
    /// different text, so comparing two of these compares the bytes.
    nonisolated private static func escaped(_ bytes: [UInt8]) -> String {
        bytes.map { (byte: UInt8) -> String in
            switch byte {
            case UInt8(ascii: "\\"): return "\\\\"
            case 0x20...0x7E: return String(UnicodeScalar(byte))
            default: return String(format: "\\x%02X", byte)
            }
        }.joined()
    }

    nonisolated private static func base64(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    nonisolated private static func contains(_ needle: [UInt8], in haystack: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return needle.isEmpty }
        for start in 0...(haystack.count - needle.count)
        where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return true
        }
        return false
    }
}
