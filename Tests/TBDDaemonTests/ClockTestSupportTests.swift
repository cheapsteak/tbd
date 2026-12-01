import Foundation
import Testing

import TestSupport

/// Tier 1 — deterministic, in-process, no real time.
///
/// Proves that the date seam's shared helper in
/// `Tests/TestSupport/ClockTestSupport.swift`, `TestDateSource`, behaves as
/// documented. The clock seam's test clock, `EventDrivenTestClock`, has its own
/// suite, `EventDrivenTestClockSelfTests`.
@Suite
struct ClockTestSupportTests {
    @Test func testDateSourceReadsWritesAndAdvances() {
        let source = TestDateSource(Date(timeIntervalSince1970: 1_000))
        #expect(source.now == Date(timeIntervalSince1970: 1_000))

        source.now = Date(timeIntervalSince1970: 2_000)
        #expect(source.now == Date(timeIntervalSince1970: 2_000))

        source.advance(by: 90)
        #expect(source.now == Date(timeIntervalSince1970: 2_090))
    }

    @Test func testDateSourceProviderObservesLaterMutations() {
        let source = TestDateSource(Date(timeIntervalSince1970: 1_000))
        // Captured once, as a production seam would — it must still see the
        // advance that happens after injection.
        let now = source.provider
        #expect(now() == Date(timeIntervalSince1970: 1_000))

        source.advance(by: 60)
        #expect(now() == Date(timeIntervalSince1970: 1_060))
    }
}
