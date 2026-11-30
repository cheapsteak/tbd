// A one-off memory probe of the daemon's two holder emulators. It lives on a throwaway branch and
// runs only in `.github/workflows/memprobe.yml`, filtered to this suite so no other suite shares
// the process-wide malloc and VM figures. Every result is one stdout line starting `MEMPROBE `.
// Assertions are sanity checks only: a surprise is recorded and the run carries on.
import Darwin
import Foundation
import GhosttyVt
import Testing
@testable import TBDDaemonLib
@testable import TBDGhosttyCore
// Scoped, as the parity suite does: a bare `Terminal` stays unbound.
import struct TBDShared.TerminalScreen

// MARK: - Process memory

/// One reading of the process's memory. The `raw` fields are taken before
/// `malloc_zone_pressure_relief`, the rest after it.
struct MemProbeReading {
    var footprintRaw: Int
    var tagsRaw: [Int: Int]
    var mallocInUse: Int
    var mallocAllocated: Int
    var footprint: Int
    var tags: [Int: Int]
}

enum MemProbeMeter {
    /// `task_self_trap` rather than `mach_task_self_`, so nothing reads a C global.
    static let task: mach_port_t = task_self_trap()
    static let pageSize = Int(getpagesize())
    static let mib = 1_048_576.0

    static func read() -> MemProbeReading {
        let footprintRaw = footprint()
        let tagsRaw = dirtyByTag()
        _ = malloc_zone_pressure_relief(nil, 0)
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return MemProbeReading(
            footprintRaw: footprintRaw, tagsRaw: tagsRaw,
            mallocInUse: Int(stats.size_in_use), mallocAllocated: Int(stats.size_allocated),
            footprint: footprint(), tags: dirtyByTag())
    }

    /// `phys_footprint` from `TASK_VM_INFO`.
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { raw in
                task_info(task, task_flavor_t(TASK_VM_INFO), raw, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint)
    }

    /// Dirty plus swapped-out (compressed) bytes per VM user tag, over every region of this task,
    /// recursing into submaps.
    static func dirtyByTag() -> [Int: Int] {
        var totals: [Int: Int] = [:]
        var address: mach_vm_address_t = 0
        var depth: natural_t = 0
        let infoCount = MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size
        var guardCount = 0
        while guardCount < 1_000_000 {
            guardCount += 1
            var size: mach_vm_size_t = 0
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(infoCount)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: Int32.self, capacity: infoCount) { raw in
                    mach_vm_region_recurse(task, &address, &size, &depth, raw, &count)
                }
            }
            guard result == KERN_SUCCESS else { break }
            if info.is_submap != 0 {
                depth += 1
                continue
            }
            let pages = Int(info.pages_dirtied) + Int(info.pages_swapped_out)
            if pages > 0 { totals[Int(info.user_tag), default: 0] += pages * pageSize }
            guard size > 0 else { break }
            address += size
        }
        return totals
    }

    static func tagName(_ tag: Int) -> String {
        switch tag {
        case 0: return "UNTAGGED"
        case 1: return "MALLOC"
        case 2: return "MALLOC_SMALL"
        case 3: return "MALLOC_LARGE"
        case 4: return "MALLOC_HUGE"
        case 7: return "MALLOC_TINY"
        case 8: return "MALLOC_LARGE_REUSABLE"
        case 9: return "MALLOC_LARGE_REUSED"
        case 11: return "MALLOC_NANO"
        case 12: return "MALLOC_MEDIUM"
        case 13: return "MALLOC_PROB_GUARD"
        case 30: return "STACK"
        case 33: return "DYLIB"
        case 35: return "UNSHARED_PMAP"
        case 41: return "FOUNDATION"
        case 61: return "DYLD_MALLOC"
        case 73: return "OS_ALLOC_ONCE"
        case 74: return "LIBDISPATCH"
        case 82: return "SWIFT_RUNTIME"
        case 83: return "SWIFT_METADATA"
        case 240...255: return "APP_SPECIFIC_\(tag - 239)"
        default: return "TAG\(tag)"
        }
    }

    static func mb(_ bytes: Int) -> String { String(format: "%.2f", Double(bytes) / mib) }
    static func mb(_ bytes: UInt64) -> String { String(format: "%.2f", Double(bytes) / mib) }
    static func mb(_ value: Double) -> String { String(format: "%.2f", value) }

    /// Every tag whose delta is at least 256 KB, as `NAME:MB` pairs.
    static func tagDeltas(_ now: [Int: Int], _ base: [Int: Int]) -> String {
        let keys = Set(now.keys).union(base.keys).sorted()
        let parts = keys.compactMap { key -> String? in
            let delta = (now[key] ?? 0) - (base[key] ?? 0)
            guard abs(delta) >= 256 * 1024 else { return nil }
            return "\(tagName(key)):\(mb(delta))"
        }
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }

    static func fields(_ now: MemProbeReading, _ base: MemProbeReading) -> [(String, String)] {
        [
            ("mallocInUseMB", mb(now.mallocInUse - base.mallocInUse)),
            ("mallocAllocMB", mb(now.mallocAllocated - base.mallocAllocated)),
            ("footprintMB", mb(now.footprint - base.footprint)),
            ("footprintRawMB", mb(now.footprintRaw - base.footprintRaw)),
            ("footprintAbsMB", mb(now.footprint)),
            ("tags", tagDeltas(now.tags, base.tags)),
            ("tagsRaw", tagDeltas(now.tagsRaw, base.tagsRaw)),
        ]
    }

    /// The process's malloc zones by name, once per run.
    static func zoneNames() -> String {
        var addresses: UnsafeMutablePointer<vm_address_t>?
        var count: UInt32 = 0
        guard malloc_get_all_zones(task, nil, &addresses, &count) == KERN_SUCCESS, let addresses else { return "unknown" }
        var names: [String] = []
        for index in 0..<Int(count) {
            guard let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(addresses[index])),
                  let name = malloc_get_zone_name(zone) else { continue }
            names.append(String(cString: name))
        }
        return names.joined(separator: ",")
    }
}

// MARK: - Output

enum MemProbeOut {
    /// One `MEMPROBE` line, written straight to fd 1 so nothing is left in a buffer if the
    /// process dies.
    static func emit(_ groups: [(String, String)]...) {
        let fields = groups.flatMap { $0 }
        let line = "MEMPROBE " + fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ") + "\n"
        let bytes = Array(line.utf8)
        bytes.withUnsafeBytes { raw in _ = Darwin.write(STDOUT_FILENO, raw.baseAddress, raw.count) }
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: ContinuousClock.now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    static func secs(_ start: ContinuousClock.Instant) -> String { String(format: "%.1f", seconds(since: start)) }

    /// Least-squares slope of `ys` over `xs`.
    static func slope(_ xs: [Double], _ ys: [Double]) -> Double {
        guard xs.count >= 2, xs.count == ys.count else { return .nan }
        let n = Double(xs.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var numerator = 0.0
        var denominator = 0.0
        for index in xs.indices {
            numerator += (xs[index] - meanX) * (ys[index] - meanY)
            denominator += (xs[index] - meanX) * (xs[index] - meanX)
        }
        return denominator == 0 ? .nan : numerator / denominator
    }

    /// Slopes in MB per unit of `xs` for footprint, malloc and every tag that moved.
    static func slopeFields(_ xs: [Double], _ readings: [MemProbeReading]) -> [(String, String)] {
        let mib = MemProbeMeter.mib
        func series(_ value: (MemProbeReading) -> Int) -> [Double] { readings.map { Double(value($0)) / mib } }
        var fields: [(String, String)] = [
            ("footprintSlope", MemProbeMeter.mb(slope(xs, series { $0.footprint }))),
            ("footprintRawSlope", MemProbeMeter.mb(slope(xs, series { $0.footprintRaw }))),
            ("mallocInUseSlope", MemProbeMeter.mb(slope(xs, series { $0.mallocInUse }))),
            ("mallocAllocSlope", MemProbeMeter.mb(slope(xs, series { $0.mallocAllocated }))),
        ]
        var tags: Set<Int> = []
        for reading in readings { tags.formUnion(reading.tags.keys) }
        var parts: [String] = []
        for tag in tags.sorted() {
            let ys = series { $0.tags[tag] ?? 0 }
            let value = slope(xs, ys)
            guard value.isFinite, abs(value) >= 0.05 else { continue }
            parts.append("\(MemProbeMeter.tagName(tag)):\(MemProbeMeter.mb(value))")
        }
        fields.append(("tagSlopes", parts.isEmpty ? "none" : parts.joined(separator: ",")))
        return fields
    }
}

// MARK: - libghostty's own accounting

struct MemProbeGhosttyUsage {
    var compressionSupported: Bool
    var pages: UInt64
    var virtualBytes: UInt64
    var residentBytes: UInt64
    var compressedPages: UInt64
    var compressedBytes: UInt64
    var altPages: UInt64
    var altResidentBytes: UInt64
    var scrollbackRows: Int
    var totalRows: Int
}

enum MemProbeGhostty {
    /// `GHOSTTY_TERMINAL_DATA_MEMORY_USAGE`, scrollback and total rows, under the terminal's lock.
    static func usage(_ terminal: TBDGhosttyCore.GhosttyTerminal) -> MemProbeGhosttyUsage? {
        let reading = terminal.withRaw { raw -> MemProbeGhosttyUsage? in
            var usage = GhosttyTerminalMemoryUsage()
            usage.size = MemoryLayout<GhosttyTerminalMemoryUsage>.stride
            guard ghostty_terminal_get(raw, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &usage) == GHOSTTY_SUCCESS else {
                return nil
            }
            var scrollback = 0
            _ = ghostty_terminal_get(raw, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &scrollback)
            var total = 0
            _ = ghostty_terminal_get(raw, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &total)
            return MemProbeGhosttyUsage(
                compressionSupported: usage.compression_supported,
                pages: usage.primary_pages,
                virtualBytes: usage.primary_virtual_bytes,
                residentBytes: usage.primary_resident_bytes,
                compressedPages: usage.primary_compressed_pages,
                compressedBytes: usage.primary_compressed_bytes,
                altPages: usage.alternate_pages,
                altResidentBytes: usage.alternate_resident_bytes,
                scrollbackRows: scrollback,
                totalRows: total)
        }
        return reading ?? nil
    }

    /// One full compression pass, under the terminal's lock.
    static func compressFull(_ terminal: TBDGhosttyCore.GhosttyTerminal) -> String {
        terminal.withRaw { raw -> String in
            var result = GHOSTTY_TERMINAL_COMPRESSION_RESULT_UNSUPPORTED
            let call = ghostty_terminal_compress(raw, GHOSTTY_TERMINAL_COMPRESSION_MODE_FULL, &result)
            return "call\(call.rawValue)-result\(result.rawValue)"
        } ?? "closed"
    }

    static func fields(_ usage: MemProbeGhosttyUsage?) -> [(String, String)] {
        guard let usage else { return [("gUsage", "none")] }
        return [
            ("gPages", "\(usage.pages)"),
            ("gVirtMB", MemProbeMeter.mb(usage.virtualBytes)),
            ("gResMB", MemProbeMeter.mb(usage.residentBytes)),
            ("gCompPages", "\(usage.compressedPages)"),
            ("gCompMB", MemProbeMeter.mb(usage.compressedBytes)),
            ("gAltPages", "\(usage.altPages)"),
            ("gAltResMB", MemProbeMeter.mb(usage.altResidentBytes)),
            ("gCompressionSupported", "\(usage.compressionSupported)"),
            ("sbRows", "\(usage.scrollbackRows)"),
            ("totalRows", "\(usage.totalRows)"),
        ]
    }
}

// MARK: - Emulators, sinks and weak references

final class MemProbeWeak {
    weak var object: AnyObject?
    init(_ object: AnyObject? = nil) { self.object = object }
}

/// Weak references to every libghostty terminal the factory made, in order.
final class MemProbeTerminalTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var boxes: [MemProbeWeak] = []

    func add(_ terminal: TBDGhosttyCore.GhosttyTerminal) {
        lock.lock()
        boxes.append(MemProbeWeak(terminal))
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return boxes.count
    }

    var liveCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return boxes.filter { $0.object != nil }.count
    }

    private func terminal(at index: Int) -> TBDGhosttyCore.GhosttyTerminal? {
        lock.lock()
        defer { lock.unlock() }
        guard index < boxes.count else { return nil }
        return boxes[index].object as? TBDGhosttyCore.GhosttyTerminal
    }

    /// Runs `body` with terminal `index` held strongly for the call only.
    func with<T>(_ index: Int, _ body: (TBDGhosttyCore.GhosttyTerminal) -> T) -> T? {
        guard let terminal = terminal(at: index) else { return nil }
        return body(terminal)
    }
}

/// Counts what the emulators send, keeping nothing, so the sink costs no memory.
final class MemProbeSink: @unchecked Sendable {
    private let lock = NSLock()
    private var replyBytes = 0
    private var reports = 0

    func reply(_ bytes: ArraySlice<UInt8>) {
        lock.lock()
        replyBytes += bytes.count
        lock.unlock()
    }

    func report(_ payload: [UInt8]) {
        lock.lock()
        reports += 1
        lock.unlock()
    }

    var fields: [(String, String)] {
        lock.lock()
        defer { lock.unlock() }
        return [("replyBytes", "\(replyBytes)"), ("reports", "\(reports)")]
    }
}

enum MemProbeBuild {
    /// Builds an emulator the production way, through `HolderEmulatorKind.makeEmulator`, with the
    /// daemon's scrollback, a program-status tap and a reply sink. For libghostty the factory
    /// wraps `GhosttyHolderEmulator.makeTerminal` and keeps a weak reference to the terminal.
    static func emulator(
        _ kind: HolderEmulatorKind, cols: Int, rows: Int, sink: MemProbeSink, tracker: MemProbeTerminalTracker
    ) -> any HolderEmulator {
        let factory: GhosttyHolderEmulator.TerminalFactory = { columns, lines, scrollback, callbacks in
            let terminal = try GhosttyHolderEmulator.makeTerminal(columns, lines, scrollback, callbacks)
            tracker.add(terminal)
            return terminal
        }
        return kind.makeEmulator(
            sessionID: UUID(),
            columns: cols,
            rows: rows,
            scrollback: HolderReader.scrollbackLines,
            observedChildFromStart: true,
            monotonicNow: { ContinuousClock.now },
            programStatus: HolderProgramStatusTap(deliver: { sink.report($0) }),
            reply: { sink.reply($0) },
            makeGhosttyTerminal: factory)
    }

    /// Feeds `bytes` in reads of `chunk` bytes, as a pty would deliver them.
    static func feed(_ emulator: any HolderEmulator, _ bytes: ArraySlice<UInt8>, chunk: Int) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = min(start + chunk, bytes.endIndex)
            emulator.feed(bytes[start..<end])
            start = end
        }
    }

    /// Polls, off the cooperative pool, until every box and every tracked terminal is gone.
    static func waitForRelease(_ boxes: [MemProbeWeak], tracker: MemProbeTerminalTracker?, seconds: Double = 3) {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while ContinuousClock.now < deadline {
            let alive = boxes.contains { $0.object != nil } || (tracker?.liveCount ?? 0) > 0
            if !alive { return }
            usleep(10_000)
        }
    }
}

// MARK: - Generated output

struct MemProbeRNG {
    var state: UInt64

    init(seed: UInt64) { state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed &* 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    mutating func below(_ bound: Int) -> Int { bound <= 1 ? 0 : Int(next() % UInt64(bound)) }
}

struct MemProbeBytes {
    var bytes: [UInt8] = []

    mutating func text(_ string: String) { bytes.append(contentsOf: string.utf8) }
    mutating func number(_ value: Int) { bytes.append(contentsOf: String(value).utf8) }
    mutating func csi(_ body: String) {
        bytes.append(0x1B)
        bytes.append(0x5B)
        text(body)
    }
    mutating func osc(_ body: String) {
        bytes.append(0x1B)
        bytes.append(0x5D)
        text(body)
    }
    mutating func bel() { bytes.append(0x07) }
    mutating func st() {
        bytes.append(0x1B)
        bytes.append(0x5C)
    }
}

enum MemProbeText {
    static let words = [
        "build", "compile", "link", "warning:", "error:", "note:", "ok", "PASS", "FAIL", "streaming", "token",
        "request", "response", "cache", "miss", "hit", "HolderReader.swift:412", "scrollback", "render", "frame",
        "sync", "agent", "tool_use", "Read(file)", "Edit", "Bash(git status)", "diff", "+42", "-17", "acme-prod",
    ]
    static let wide = ["漢字", "日本", "한국", "中文"]
    static let emoji = ["🚀", "🔥", "📦", "✨"]

    struct LogBlock {
        let bytes: [UInt8]
        let lineEnds: [Int]

        var lineCount: Int { lineEnds.count }

        func slice(_ lines: Range<Int>) -> ArraySlice<UInt8> {
            let start = lines.lowerBound == 0 ? 0 : lineEnds[lines.lowerBound - 1]
            let end = lineEnds[lines.upperBound - 1]
            return bytes[start..<end]
        }
    }

    /// `count` styled log lines at most `width` cells wide, each ending CR LF: 16, 256 and
    /// truecolor SGR, bold and underline, OSC 8 links on every third line, wide characters and
    /// emoji, mixed lengths.
    static func logBlock(lines count: Int, width: Int, seed: UInt64) -> LogBlock {
        var rng = MemProbeRNG(seed: seed)
        var out = MemProbeBytes()
        out.bytes.reserveCapacity(count * 180)
        var ends: [Int] = []
        ends.reserveCapacity(count)
        for index in 0..<count {
            appendLogLine(&out, index: index, width: width, rng: &rng)
            out.text("\r\n")
            ends.append(out.bytes.count)
        }
        return LogBlock(bytes: out.bytes, lineEnds: ends)
    }

    /// One styled line, with no line ending.
    static func appendLogLine(_ out: inout MemProbeBytes, index: Int, width: Int, rng: inout MemProbeRNG) {
        let target = min(width, 12 + rng.below(max(1, width - 11)))
        let label = String(index)
        out.csi("2m")
        out.text("[\(label)]")
        out.csi("22m")
        var cells = label.count + 2
        while cells < target {
            switch rng.below(9) {
            case 0: out.csi("3\(rng.below(8))m")
            case 1: out.csi("9\(rng.below(8))m")
            case 2: out.csi("38;5;\(rng.below(256))m")
            case 3: out.csi("38;2;\(rng.below(256));\(rng.below(256));\(rng.below(256))m")
            case 4: out.csi("48;2;\(rng.below(64));\(rng.below(64));\(rng.below(64))m")
            case 5: out.csi("1m")
            case 6: out.csi("4m")
            case 7: out.csi("0m")
            default: break
            }
            if target - cells >= 2 {
                out.text(" ")
                cells += 1
            }
            let room = target - cells
            guard room > 0 else { break }
            let pick = rng.below(24)
            if pick == 0, room >= 2 {
                out.text(emoji[rng.below(emoji.count)])
                cells += 2
            } else if pick == 1, room >= 4 {
                out.text(wide[rng.below(wide.count)])
                cells += 4
            } else if pick == 2, room >= 4, index % 3 == 0 {
                out.osc("8;;https://example.com/log/\(index)/\(cells)")
                out.st()
                out.text("link")
                out.osc("8;;")
                out.st()
                cells += 4
            } else {
                let word = words[rng.below(words.count)].utf8
                let take = min(word.count, room)
                out.bytes.append(contentsOf: word.prefix(take))
                cells += take
            }
        }
        out.csi("0m")
    }
}

/// Claude-Code-like frames: a DEC 2026 sync frame per call with an OSC 0 title and spinner, an
/// OSC 2 title on every third, two lines committed to the scrollback on every fifth, an eight-row
/// live region redrawn with cursor moves, erase-line and heavy SGR, a unique OSC 8 link, an
/// OSC 7501 report on every fourth frame and a probe on every fiftieth.
struct MemProbeFrames {
    let cols: Int
    let rows: Int
    let templates: [[UInt8]]
    let logLines: [[UInt8]]

    static let spinner = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    static let reports = [
        "state=working:app=claude-code", "state=idle:app=claude-code",
        "state=blocked:app=claude-code:kind=permission",
    ]

    init(cols: Int, rows: Int, seed: UInt64) {
        self.cols = cols
        self.rows = rows
        var rng = MemProbeRNG(seed: seed)
        var templates: [[UInt8]] = []
        for _ in 0..<32 {
            var row = MemProbeBytes()
            var cells = 0
            let target = max(8, cols - 8 - rng.below(cols / 2))
            while cells < target {
                row.csi("38;2;\(rng.below(256));\(rng.below(256));\(rng.below(256))m")
                if rng.below(4) == 0 { row.csi("48;2;\(rng.below(48));\(rng.below(48));\(rng.below(48))m") }
                if rng.below(5) == 0 { row.csi("1m") }
                let word = MemProbeText.words[rng.below(MemProbeText.words.count)].utf8
                let take = min(word.count, target - cells)
                row.bytes.append(contentsOf: word.prefix(take))
                cells += take
                if cells < target {
                    row.text(" ")
                    cells += 1
                }
                row.csi("0m")
            }
            templates.append(row.bytes)
        }
        self.templates = templates
        var logLines: [[UInt8]] = []
        for index in 0..<64 {
            var line = MemProbeBytes()
            MemProbeText.appendLogLine(&line, index: 900_000 + index, width: cols, rng: &rng)
            logLines.append(line.bytes)
        }
        self.logLines = logLines
    }

    func append(round: Int, frame: Int, into out: inout MemProbeBytes) {
        out.csi("?2026h")
        out.osc("0;")
        out.text(Self.spinner[frame % Self.spinner.count])
        out.text(" Claude Code r\(round) f\(frame)")
        out.bel()
        if frame % 3 == 0 {
            out.osc("2;task \(round &* 1_000_003 &+ frame)")
            out.bel()
        }
        if frame % 5 == 0 {
            out.csi("\(rows);1H")
            out.text("\r\n")
            out.bytes.append(contentsOf: logLines[frame % logLines.count])
            out.text("\r\n")
            out.bytes.append(contentsOf: logLines[(frame + 7) % logLines.count])
        }
        out.csi("?25l")
        let live = min(8, rows - 1)
        for line in 0..<live {
            out.csi("\(rows - live + line);1H")
            out.csi("2K")
            out.bytes.append(contentsOf: templates[(frame + line) % templates.count])
            if line == 2 {
                out.text(" ")
                out.osc("8;id=f\(frame);https://example.com/r\(round)/f\(frame)")
                out.st()
                out.text("open")
                out.osc("8;;")
                out.st()
            }
        }
        out.csi("\(rows);3H")
        if frame % 50 == 0 {
            out.osc("7501;?")
            out.bel()
        }
        if frame % 4 == 0 {
            out.osc("7501;" + Self.reports[(frame / 4) % Self.reports.count])
            out.bel()
        }
        out.csi("?25h")
        out.csi("?2026l")
    }

    /// Feeds `count` frames, buffered to 64 KB and fed in `chunk`-byte reads.
    func feed(_ emulator: any HolderEmulator, round: Int, frames count: Int, chunk: Int) -> Int {
        var buffer = MemProbeBytes()
        buffer.bytes.reserveCapacity(80_000)
        var fed = 0
        for frame in 0..<count {
            append(round: round, frame: frame, into: &buffer)
            if buffer.bytes.count >= 65_536 {
                MemProbeBuild.feed(emulator, buffer.bytes[...], chunk: chunk)
                fed += buffer.bytes.count
                buffer.bytes.removeAll(keepingCapacity: true)
            }
        }
        MemProbeBuild.feed(emulator, buffer.bytes[...], chunk: chunk)
        return fed + buffer.bytes.count
    }
}

// MARK: - The reader's pty and internals

struct MemProbeFailure: Error, CustomStringConvertible {
    let description: String
}

enum MemProbePTY {
    /// A pty pair with the session end in raw mode and non-blocking. No child process: the
    /// probe writes the child's output to the session end itself.
    static func open() throws -> (pty: Int32, session: Int32) {
        let primary = posix_openpt(O_RDWR | O_NOCTTY)
        guard primary >= 0, grantpt(primary) == 0, unlockpt(primary) == 0, let name = ptsname(primary) else {
            throw MemProbeFailure(description: "posix_openpt failed, errno \(errno)")
        }
        let session = Darwin.open(name, O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard session >= 0 else {
            Darwin.close(primary)
            throw MemProbeFailure(description: "opening the session end failed, errno \(errno)")
        }
        _ = fcntl(primary, F_SETFD, FD_CLOEXEC)
        var attributes = termios()
        tcgetattr(session, &attributes)
        cfmakeraw(&attributes)
        tcsetattr(session, TCSANOW, &attributes)
        _ = fcntl(session, F_SETFL, fcntl(session, F_GETFL, 0) | O_NONBLOCK)
        return (primary, session)
    }

    /// Writes all of `bytes` to `fd`, polling while it is full, until `seconds` run out.
    static func writeAll(_ fd: Int32, _ bytes: ArraySlice<UInt8>, seconds: Double) -> Int {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        var offset = bytes.startIndex
        while offset < bytes.endIndex, ContinuousClock.now < deadline {
            let written = bytes[offset...].withUnsafeBytes { raw in Darwin.write(fd, raw.baseAddress, raw.count) }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0, errno != EAGAIN, errno != EINTR { break }
            var watched = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            _ = poll(&watched, 1, 100)
        }
        return offset - bytes.startIndex
    }
}

enum MemProbeMirror {
    /// Reads the reader's private emulator, and that emulator's private libghostty terminal,
    /// through reflection, into weak boxes. Returns the reader's field names.
    static func capture(_ reader: HolderReader, emulator: MemProbeWeak, terminal: MemProbeWeak) -> String {
        var labels: [String] = []
        for child in Mirror(reflecting: reader).children {
            labels.append(child.label ?? "?")
            guard child.label == "emulator", let found = child.value as? any HolderEmulator else { continue }
            emulator.object = found
            for inner in Mirror(reflecting: found).children where inner.label == "terminal" {
                if let core = inner.value as? TBDGhosttyCore.GhosttyTerminal { terminal.object = core }
            }
        }
        return labels.joined(separator: ",")
    }
}

// MARK: - The suite

@Suite("HolderEmulatorMemoryProbe", .serialized)
struct HolderEmulatorMemoryProbe {
    static let kinds: [HolderEmulatorKind] = [.ghostty, .swiftTerm]
    static let mib = 1_048_576

    // MARK: fill

    @Test func fill() async throws {
        MemProbeOut.emit([
            ("scenario", "env"),
            ("pageSize", "\(MemProbeMeter.pageSize)"),
            ("os", ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: " ", with: "_")),
            ("physicalGB", String(format: "%.1f", Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824)),
            ("cpus", "\(ProcessInfo.processInfo.activeProcessorCount)"),
            ("zones", MemProbeMeter.zoneNames()),
            ("scrollbackLines", "\(HolderReader.scrollbackLines)"),
        ])
        try await EmulatorParity.onOwnThread {
            for (cols, rows) in [(120, 40), (200, 50)] {
                let block = MemProbeText.logBlock(lines: 10_000, width: cols, seed: UInt64(cols))
                MemProbeOut.emit([
                    ("scenario", "fill"), ("size", "\(cols)x\(rows)"), ("step", "block"),
                    ("blockLines", "\(block.lineCount)"), ("blockBytes", "\(block.bytes.count)"),
                    ("bytesPerLine", "\(block.bytes.count / block.lineCount)"),
                ])
                for kind in Self.kinds {
                    try Self.fillOne(kind: kind, cols: cols, rows: rows, block: block)
                }
            }
        }
    }

    static func fillOne(kind: HolderEmulatorKind, cols: Int, rows: Int, block: MemProbeText.LogBlock) throws {
        let head: [(String, String)] = [("scenario", "fill"), ("kind", "\(kind)"), ("size", "\(cols)x\(rows)")]
        let sink = MemProbeSink()
        let tracker = MemProbeTerminalTracker()
        let emulatorBox = MemProbeWeak()
        let base = MemProbeMeter.read()
        try fillBody(kind: kind, cols: cols, rows: rows, block: block, head: head, base: base,
                     sink: sink, tracker: tracker, emulatorBox: emulatorBox)
        MemProbeBuild.waitForRelease([emulatorBox], tracker: tracker)
        let after = MemProbeMeter.read()
        let emulatorFreed = emulatorBox.object == nil
        let terminalsLive = tracker.liveCount
        MemProbeOut.emit(head, [
            ("step", "released"), ("emulatorFreed", "\(emulatorFreed)"),
            ("terminalsLive", "\(terminalsLive)/\(tracker.count)"),
        ], MemProbeMeter.fields(after, base))
        if !emulatorFreed || terminalsLive > 0 {
            Issue.record("fill \(kind) \(cols)x\(rows): emulator freed \(emulatorFreed), terminals live \(terminalsLive)")
        }
    }

    static func fillBody(
        kind: HolderEmulatorKind, cols: Int, rows: Int, block: MemProbeText.LogBlock, head: [(String, String)],
        base: MemProbeReading, sink: MemProbeSink, tracker: MemProbeTerminalTracker, emulatorBox: MemProbeWeak
    ) throws {
        let emulator = MemProbeBuild.emulator(kind, cols: cols, rows: rows, sink: sink, tracker: tracker)
        emulatorBox.object = emulator
        if emulator.kind != kind { Issue.record("asked for \(kind), got \(emulator.kind)") }
        let start = ContinuousClock.now
        let budget = kind == .ghostty ? 300.0 : 180.0
        MemProbeOut.emit(head, [("step", "built"), ("builtKind", "\(emulator.kind)")]
            , MemProbeGhostty.fields(tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil)
            , MemProbeMeter.fields(MemProbeMeter.read(), base))
        var fed = 0
        var fedBytes = 0
        for checkpoint in [1_000, 5_000, 10_000, 20_000, 50_000, 100_000] {
            while fed < checkpoint {
                let first = fed % block.lineCount
                let last = min(block.lineCount, first + (checkpoint - fed))
                let slice = block.slice(first..<last)
                MemProbeBuild.feed(emulator, slice, chunk: 4_096)
                fedBytes += slice.count
                fed += last - first
            }
            let retained = try emulator.screen(maxLines: 10_000_000, source: .daemon).lines.count
            let usage = tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil
            let reading = MemProbeMeter.read()
            MemProbeOut.emit(head, [
                ("step", "lines\(checkpoint)"), ("linesFed", "\(fed)"), ("fedMB", MemProbeMeter.mb(fedBytes)),
                ("retained", "\(retained)"), ("elapsedS", MemProbeOut.secs(start)),
            ], MemProbeGhostty.fields(usage), MemProbeMeter.fields(reading, base))
            if MemProbeOut.seconds(since: start) > budget {
                MemProbeOut.emit(head, [("step", "truncated"), ("atLines", "\(fed)")])
                break
            }
        }
        if emulator.kind == .ghostty {
            let outcome = tracker.with(0) { MemProbeGhostty.compressFull($0) } ?? "noTerminal"
            let usage = tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil
            let reading = MemProbeMeter.read()
            MemProbeOut.emit(head, [("step", "compressed"), ("compress", outcome)]
                , MemProbeGhostty.fields(usage), MemProbeMeter.fields(reading, base))
        }
        MemProbeOut.emit(head, [("step", "sent")], sink.fields)
    }

    // MARK: steady

    @Test func steady() async throws {
        let stub = try EmulatorParity.Recordings.bytes(of: EmulatorParity.Recordings.entry(named: "claude-stub"))
        try await EmulatorParity.onOwnThread {
            let cols = 200
            let rows = 50
            let block = MemProbeText.logBlock(lines: 10_000, width: cols, seed: 7)
            let frames = MemProbeFrames(cols: cols, rows: rows, seed: 11)
            for kind in Self.kinds {
                try Self.steadyOne(kind: kind, block: block, frames: frames, stub: stub)
            }
        }
    }

    static func steadyOne(
        kind: HolderEmulatorKind, block: MemProbeText.LogBlock, frames: MemProbeFrames, stub: [UInt8]
    ) throws {
        let head: [(String, String)] = [("scenario", "steady"), ("kind", "\(kind)"), ("size", "\(frames.cols)x\(frames.rows)")]
        let sink = MemProbeSink()
        let tracker = MemProbeTerminalTracker()
        let emulatorBox = MemProbeWeak()
        let base = MemProbeMeter.read()
        try steadyBody(kind: kind, block: block, frames: frames, stub: stub, head: head, base: base,
                       sink: sink, tracker: tracker, emulatorBox: emulatorBox)
        MemProbeBuild.waitForRelease([emulatorBox], tracker: tracker)
        let after = MemProbeMeter.read()
        MemProbeOut.emit(head, [
            ("step", "released"), ("emulatorFreed", "\(emulatorBox.object == nil)"),
            ("terminalsLive", "\(tracker.liveCount)/\(tracker.count)"),
        ], MemProbeMeter.fields(after, base))
    }

    static func steadyBody(
        kind: HolderEmulatorKind, block: MemProbeText.LogBlock, frames: MemProbeFrames, stub: [UInt8],
        head: [(String, String)], base: MemProbeReading, sink: MemProbeSink, tracker: MemProbeTerminalTracker,
        emulatorBox: MemProbeWeak
    ) throws {
        let emulator = MemProbeBuild.emulator(kind, cols: frames.cols, rows: frames.rows, sink: sink, tracker: tracker)
        emulatorBox.object = emulator
        if emulator.kind != kind { Issue.record("asked for \(kind), got \(emulator.kind)") }
        let start = ContinuousClock.now
        MemProbeBuild.feed(emulator, block.bytes[...], chunk: 4_096)
        MemProbeOut.emit(head, [("step", "warm"), ("fedMB", MemProbeMeter.mb(block.bytes.count))]
            , MemProbeGhostty.fields(tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil)
            , MemProbeMeter.fields(MemProbeMeter.read(), base))

        let roundBytes = kind == .ghostty ? 20 * mib : 4 * mib
        let budget = kind == .ghostty ? 600.0 : 300.0
        var buffer = MemProbeBytes()
        buffer.bytes.reserveCapacity(80_000)
        var totalFed = 0
        var frame = 0
        var xs: [Double] = []
        var readings: [MemProbeReading] = []
        for round in 1...12 {
            let chunk = round % 2 == 0 ? 64 : 4_096
            let roundStart = ContinuousClock.now
            var roundFed = 0
            while roundFed < roundBytes {
                frames.append(round: round, frame: frame, into: &buffer)
                frame += 1
                if frame % 100 == 0 { buffer.bytes.append(contentsOf: stub) }
                if buffer.bytes.count >= 65_536 {
                    MemProbeBuild.feed(emulator, buffer.bytes[...], chunk: chunk)
                    roundFed += buffer.bytes.count
                    buffer.bytes.removeAll(keepingCapacity: true)
                }
            }
            totalFed += roundFed
            let roundSeconds = MemProbeOut.seconds(since: roundStart)
            let usage = tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil
            let reading = MemProbeMeter.read()
            if round >= 3 {
                xs.append(Double(totalFed) / Double(mib) / 100)
                readings.append(reading)
            }
            MemProbeOut.emit(head, [
                ("step", "round\(round)"), ("chunk", "\(chunk)"), ("fedMB", MemProbeMeter.mb(totalFed)),
                ("frames", "\(frame)"), ("roundS", String(format: "%.1f", roundSeconds)),
                ("MBps", String(format: "%.1f", Double(roundFed) / Double(mib) / max(roundSeconds, 0.001))),
            ], sink.fields, MemProbeGhostty.fields(usage), MemProbeMeter.fields(reading, base))
            if MemProbeOut.seconds(since: start) > budget {
                MemProbeOut.emit(head, [("step", "truncated"), ("atRound", "\(round)")])
                break
            }
        }
        let retained = try emulator.screen(maxLines: 10_000_000, source: .daemon).lines.count
        MemProbeOut.emit(head, [
            ("step", "slope"), ("unit", "MB_per_100MB_fed"), ("fromRound", "3"), ("points", "\(xs.count)"),
            ("retained", "\(retained)"),
        ], MemProbeOut.slopeFields(xs, readings))
    }

    // MARK: attach and readings (libghostty)

    @Test func attach() async throws {
        try await EmulatorParity.onOwnThread {
            let cols = 200
            let rows = 50
            let block = MemProbeText.logBlock(lines: 10_000, width: cols, seed: 13)
            let frames = MemProbeFrames(cols: cols, rows: rows, seed: 17)
            let sink = MemProbeSink()
            let tracker = MemProbeTerminalTracker()
            let emulatorBox = MemProbeWeak()
            let base0 = MemProbeMeter.read()
            try Self.attachBody(block: block, frames: frames, base0: base0, sink: sink, tracker: tracker,
                                emulatorBox: emulatorBox)
            MemProbeBuild.waitForRelease([emulatorBox], tracker: tracker)
            MemProbeOut.emit([
                ("scenario", "attach"), ("kind", "ghostty"), ("step", "released"),
                ("emulatorFreed", "\(emulatorBox.object == nil)"),
                ("terminalsLive", "\(tracker.liveCount)/\(tracker.count)"),
            ], MemProbeMeter.fields(MemProbeMeter.read(), base0))
        }
    }

    static func attachBody(
        block: MemProbeText.LogBlock, frames: MemProbeFrames, base0: MemProbeReading, sink: MemProbeSink,
        tracker: MemProbeTerminalTracker, emulatorBox: MemProbeWeak
    ) throws {
        let head: [(String, String)] = [("scenario", "attach"), ("kind", "ghostty"), ("size", "\(frames.cols)x\(frames.rows)")]
        let emulator = MemProbeBuild.emulator(.ghostty, cols: frames.cols, rows: frames.rows, sink: sink, tracker: tracker)
        emulatorBox.object = emulator
        if emulator.kind != .ghostty { Issue.record("libghostty fell back to \(emulator.kind)") }
        MemProbeBuild.feed(emulator, block.bytes[...], chunk: 4_096)
        MemProbeBuild.feed(emulator, block.bytes[...], chunk: 4_096)
        _ = frames.feed(emulator, round: 0, frames: 200, chunk: 4_096)
        let base = MemProbeMeter.read()
        MemProbeOut.emit(head, [("step", "filled"), ("vs", "preBuild")]
            , MemProbeGhostty.fields(tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil)
            , MemProbeMeter.fields(base, base0))

        // Attach snapshot, handback and take-back, 500 times.
        var start = ContinuousClock.now
        var xs: [Double] = []
        var readings: [MemProbeReading] = []
        var snapshotBytes = 0
        for cycle in 1...500 {
            let snapshot = emulator.snapshotPreamble(maxScrollbackLines: HolderReader.scrollbackLines)
            snapshotBytes = snapshot.count
            emulator.feedPreamble([UInt8](snapshot)[...])
            emulator.abandonOpenSequence()
            if cycle % 100 == 0 || cycle == 1 || cycle == 10 {
                let usage = tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil
                let reading = MemProbeMeter.read()
                if cycle >= 100 {
                    xs.append(Double(cycle) / 100)
                    readings.append(reading)
                }
                MemProbeOut.emit(head, [
                    ("step", "snapshot\(cycle)"), ("snapshotBytes", "\(snapshotBytes)"),
                    ("elapsedS", MemProbeOut.secs(start)),
                ], MemProbeGhostty.fields(usage), MemProbeMeter.fields(reading, base))
            }
            if MemProbeOut.seconds(since: start) > 300 {
                MemProbeOut.emit(head, [("step", "snapshotTruncated"), ("atCycle", "\(cycle)")])
                break
            }
        }
        MemProbeOut.emit(head, [("step", "snapshotSlope"), ("unit", "MB_per_100_cycles"), ("points", "\(xs.count)")]
            , MemProbeOut.slopeFields(xs, readings))

        // Readings: screen, styledCapture, viewport lines and modes, 2,000 times, with a
        // full-depth screen and capture every hundredth.
        start = ContinuousClock.now
        xs = []
        readings = []
        let readingBase = MemProbeMeter.read()
        for cycle in 1...2_000 {
            _ = try emulator.screen(maxLines: 200, source: .daemon)
            _ = emulator.styledCapture(maxScrollbackLines: 200)
            _ = emulator.renderScreen()
            _ = emulator.modeReading(source: .daemon)
            if cycle % 100 == 0 {
                let full = try emulator.screen(maxLines: HolderReader.scrollbackLines + frames.rows, source: .daemon)
                let capture = emulator.styledCapture(maxScrollbackLines: HolderReader.scrollbackLines)
                let usage = tracker.with(0) { MemProbeGhostty.usage($0) } ?? nil
                let reading = MemProbeMeter.read()
                if cycle >= 200 {
                    xs.append(Double(cycle) / 100)
                    readings.append(reading)
                }
                MemProbeOut.emit(head, [
                    ("step", "readings\(cycle)"), ("fullLines", "\(full.lines.count)"),
                    ("captureBytes", "\(capture.utf8.count)"), ("elapsedS", MemProbeOut.secs(start)),
                ], MemProbeGhostty.fields(usage), MemProbeMeter.fields(reading, readingBase))
            }
            if MemProbeOut.seconds(since: start) > 300 {
                MemProbeOut.emit(head, [("step", "readingsTruncated"), ("atCycle", "\(cycle)")])
                break
            }
        }
        MemProbeOut.emit(head, [("step", "readingsSlope"), ("unit", "MB_per_100_cycles"), ("points", "\(xs.count)")]
            , MemProbeOut.slopeFields(xs, readings), sink.fields)
    }

    // MARK: twelve

    @Test func twelve() async throws {
        try await EmulatorParity.onOwnThread {
            let cols = 200
            let rows = 50
            let block = MemProbeText.logBlock(lines: 10_000, width: cols, seed: 19)
            let frames = MemProbeFrames(cols: cols, rows: rows, seed: 29)
            for kind in Self.kinds {
                let tracker = MemProbeTerminalTracker()
                let boxes = (0..<12).map { _ in MemProbeWeak() }
                let base = MemProbeMeter.read()
                try Self.twelveBody(kind: kind, block: block, frames: frames, base: base, tracker: tracker, boxes: boxes)
                MemProbeBuild.waitForRelease(boxes, tracker: tracker)
                let after = MemProbeMeter.read()
                let freed = boxes.filter { $0.object == nil }.count
                MemProbeOut.emit([
                    ("scenario", "twelve"), ("kind", "\(kind)"), ("step", "released"),
                    ("emulatorsFreed", "\(freed)/12"), ("terminalsLive", "\(tracker.liveCount)/\(tracker.count)"),
                ], MemProbeMeter.fields(after, base))
                if freed != 12 || tracker.liveCount > 0 {
                    Issue.record("twelve \(kind): \(freed)/12 emulators freed, \(tracker.liveCount) terminals live")
                }
            }
        }
    }

    static func twelveBody(
        kind: HolderEmulatorKind, block: MemProbeText.LogBlock, frames: MemProbeFrames, base: MemProbeReading,
        tracker: MemProbeTerminalTracker, boxes: [MemProbeWeak]
    ) throws {
        let head: [(String, String)] = [("scenario", "twelve"), ("kind", "\(kind)"), ("size", "\(frames.cols)x\(frames.rows)")]
        let start = ContinuousClock.now
        let budget = kind == .ghostty ? 300.0 : 240.0
        let sink = MemProbeSink()
        var emulators: [any HolderEmulator] = []
        for index in 0..<12 {
            let emulator = MemProbeBuild.emulator(kind, cols: frames.cols, rows: frames.rows, sink: sink, tracker: tracker)
            boxes[index].object = emulator
            emulators.append(emulator)
            MemProbeBuild.feed(emulator, block.bytes[...], chunk: 4_096)
            MemProbeBuild.feed(emulator, block.bytes[...], chunk: 4_096)
            _ = frames.feed(emulator, round: index, frames: 200, chunk: 4_096)
            let reading = MemProbeMeter.read()
            MemProbeOut.emit(head, [("step", "session\(index + 1)"), ("elapsedS", MemProbeOut.secs(start))]
                , MemProbeGhostty.fields(tracker.with(index) { MemProbeGhostty.usage($0) } ?? nil)
                , MemProbeMeter.fields(reading, base))
            if MemProbeOut.seconds(since: start) > budget {
                MemProbeOut.emit(head, [("step", "truncated"), ("sessions", "\(index + 1)")])
                break
            }
        }
        let count = emulators.count
        let reading = MemProbeMeter.read()
        var residentSum: UInt64 = 0
        var virtualSum: UInt64 = 0
        var pageSum: UInt64 = 0
        for index in 0..<tracker.count {
            guard let usage = tracker.with(index, { MemProbeGhostty.usage($0) }) ?? nil else { continue }
            residentSum += usage.residentBytes + usage.altResidentBytes
            virtualSum += usage.virtualBytes
            pageSum += usage.pages + usage.altPages
        }
        let perSession = { (bytes: Int) in MemProbeMeter.mb(Double(bytes) / Double(Self.mib) / Double(max(count, 1))) }
        MemProbeOut.emit(head, [
            ("step", "all"), ("sessions", "\(count)"),
            ("perSessionFootprintMB", perSession(reading.footprint - base.footprint)),
            ("perSessionMallocInUseMB", perSession(reading.mallocInUse - base.mallocInUse)),
            ("perSessionMallocSmallMB", perSession((reading.tags[2] ?? 0) - (base.tags[2] ?? 0))),
            ("gResMBSum", MemProbeMeter.mb(residentSum)), ("gVirtMBSum", MemProbeMeter.mb(virtualSum)),
            ("gPagesSum", "\(pageSum)"),
        ], sink.fields, MemProbeMeter.fields(reading, base))
    }

    // MARK: reader lifecycle

    @Test func readerLifecycle() async throws {
        let block = MemProbeText.logBlock(lines: 10_000, width: 200, seed: 23)
        for cycle in 1...3 {
            let readerBox = MemProbeWeak()
            let emulatorBox = MemProbeWeak()
            let terminalBox = MemProbeWeak()
            let base = MemProbeMeter.read()
            try await Self.readerBody(
                cycle: cycle, block: block, base: base, readerBox: readerBox, emulatorBox: emulatorBox,
                terminalBox: terminalBox)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline,
                  readerBox.object != nil || emulatorBox.object != nil || terminalBox.object != nil {
                try? await Task.sleep(for: .milliseconds(20))
            }
            let after = MemProbeMeter.read()
            let readerFreed = readerBox.object == nil
            let emulatorFreed = emulatorBox.object == nil
            let terminalFreed = terminalBox.object == nil
            MemProbeOut.emit([
                ("scenario", "reader"), ("kind", "ghostty"), ("cycle", "\(cycle)"), ("step", "released"),
                ("readerFreed", "\(readerFreed)"), ("emulatorFreed", "\(emulatorFreed)"),
                ("terminalFreed", "\(terminalFreed)"),
            ], MemProbeMeter.fields(after, base))
            if !readerFreed || !emulatorFreed || !terminalFreed {
                Issue.record("reader cycle \(cycle): reader \(readerFreed), emulator \(emulatorFreed), terminal \(terminalFreed)")
            }
        }
    }

    static func readerBody(
        cycle: Int, block: MemProbeText.LogBlock, base: MemProbeReading, readerBox: MemProbeWeak,
        emulatorBox: MemProbeWeak, terminalBox: MemProbeWeak
    ) async throws {
        let head: [(String, String)] = [("scenario", "reader"), ("kind", "ghostty"), ("cycle", "\(cycle)")]
        let fds = try MemProbePTY.open()
        defer { Darwin.close(fds.session) }
        let reader = HolderReader(
            sessionID: UUID(),
            ptyFD: fds.pty,
            columns: 200,
            rows: 50,
            programStatus: HolderProgramStatusTap(deliver: { _ in }),
            emulator: .ghostty,
            observedChildFromStart: true)
        readerBox.object = reader
        let labels = MemProbeMirror.capture(reader, emulator: emulatorBox, terminal: terminalBox)
        MemProbeOut.emit(head, [
            ("step", "built"), ("emulatorKind", "\(reader.emulatorKind)"), ("fields", labels),
            ("emulatorSeen", "\(emulatorBox.object != nil)"), ("terminalSeen", "\(terminalBox.object != nil)"),
        ])
        try await reader.start()
        let marker = "MEMPROBE-MARK-\(cycle)"
        var written = MemProbePTY.writeAll(fds.session, block.bytes[...], seconds: 60)
        written += MemProbePTY.writeAll(fds.session, block.bytes[...], seconds: 60)
        written += MemProbePTY.writeAll(fds.session, Array((marker + "\r\n").utf8)[...], seconds: 10)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        var seen = false
        while ContinuousClock.now < deadline {
            if await reader.renderScreen().contains(marker) {
                seen = true
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if !seen { Issue.record("reader cycle \(cycle): the marker never reached the emulator") }
        let usage = (terminalBox.object as? TBDGhosttyCore.GhosttyTerminal).flatMap { MemProbeGhostty.usage($0) }
        let loaded = MemProbeMeter.read()
        MemProbeOut.emit(head, [("step", "loaded"), ("writtenMB", MemProbeMeter.mb(written)), ("markerSeen", "\(seen)")]
            , MemProbeGhostty.fields(usage), MemProbeMeter.fields(loaded, base))
        await reader.stop()
        let draining = await reader.isDraining
        MemProbeOut.emit(head, [("step", "stopped"), ("isDraining", "\(draining)")])
    }
}
