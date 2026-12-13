import Darwin
import Foundation
import Testing
@testable import TBDKernel

@Suite("Process coalition")
struct ProcessCoalitionTests {
    @Test func ownProcessHasAResourceCoalition() {
        let id = ProcessCoalition.resourceCoalitionID(of: getpid())
        #expect(id != nil)
        #expect(id != 0)
    }

    @Test func listingContainsOwnProcess() {
        #expect(ProcessCoalition.allProcessIDs()?.contains(getpid()) == true)
    }

    @Test func listingContainsLaunchd() {
        #expect(ProcessCoalition.allProcessIDs()?.contains(1) == true)
    }

    /// A process table that grew past the first buffer between the sizing call
    /// and the filling one: the full buffers are taken again, larger, until
    /// one comes back with room to spare.
    @Test func aListingThatFillsItsBufferIsTakenAgainLarger() {
        let table = FixedProcessTable(sizedAs: 10, population: 200)
        let pids = ProcessCoalition.allProcessIDs(list: table.list)
        #expect(pids == Array(1...200))
        // 74 and 148 come back full; 296 holds all 200.
        #expect(table.fillCapacities == [74, 148, 296])
    }

    @Test func aListingThatFillsEveryBufferIsNoAnswer() {
        let table = FixedProcessTable(sizedAs: 10, population: 100_000)
        let pids = ProcessCoalition.allProcessIDs(list: table.list)
        #expect(pids == nil)
        #expect(table.fillCapacities.count == ProcessCoalition.listingAttempts)
    }

    @Test func aListingWithRoomToSpareIsTakenOnce() {
        let table = FixedProcessTable(sizedAs: 50, population: 50)
        let pids = ProcessCoalition.allProcessIDs(list: table.list)
        #expect(pids == Array(1...50))
        #expect(table.fillCapacities == [114])
    }

    @Test func aListingThatFailsIsNoAnswer() {
        let noSize = ProcessCoalition.allProcessIDs { _, _ in 0 }
        #expect(noSize == nil)
        let noFill = ProcessCoalition.allProcessIDs { buffer, _ in buffer == nil ? 10 : -1 }
        #expect(noFill == nil)
    }

    @Test func anImpossiblePidReadsNil() {
        #expect(ProcessCoalition.resourceCoalitionID(of: -1) == nil)
    }

    @Test func responsibleProcessIsReadableForSelfWhenTheSymbolExists() {
        if ResponsibleProcess.isReadable {
            #expect((ResponsibleProcess.pid(responsibleFor: getpid()) ?? 0) > 0)
        }
        #expect(ResponsibleProcess.pid(responsibleFor: -1) == nil)
    }
}

/// A process table of `population` pids, 1 through `population`, that stays
/// fixed for the whole listing, as `proc_listallpids` sees one: the sizing
/// call answers `sizedAs`, and each fill writes as many pids as fit and
/// returns how many it wrote.
private final class FixedProcessTable: @unchecked Sendable {
    private let sizedAs: Int32
    private let population: Int
    /// The capacity, in pids, of each buffer the listing asked to fill.
    private(set) var fillCapacities: [Int] = []

    init(sizedAs: Int32, population: Int) {
        self.sizedAs = sizedAs
        self.population = population
    }

    func list(_ buffer: UnsafeMutableRawPointer?, _ bytes: Int32) -> Int32 {
        guard let buffer else { return sizedAs }
        let capacity = Int(bytes) / MemoryLayout<pid_t>.size
        fillCapacities.append(capacity)
        let written = min(capacity, population)
        let pids = buffer.bindMemory(to: pid_t.self, capacity: capacity)
        for index in 0..<written {
            pids[index] = pid_t(index + 1)
        }
        return Int32(written)
    }
}
