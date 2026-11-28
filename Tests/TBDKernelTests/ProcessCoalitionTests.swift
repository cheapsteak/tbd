import Foundation
import Testing
import TBDKernel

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
