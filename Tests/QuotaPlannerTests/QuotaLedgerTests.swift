import XCTest
@testable import QuotaPlanner

final class QuotaLedgerTests: XCTestCase {
    private let id1 = ReservationID(1)
    private let id2 = ReservationID(2)

    func testReserveIsAllOrNothing() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        XCTAssertEqual(ledger.reserve(6, for: .interactive, id: id1), .refused(.insufficient(available: 5)))
        XCTAssertEqual(ledger.snapshot.reserved, 0, "a refused reservation must not take part of the amount")
        XCTAssertEqual(ledger.reserve(5, for: .interactive, id: id1), .reserved)
        XCTAssertEqual(ledger.snapshot.headroom, 0)
    }

    func testBackgroundWorkCannotReserveTheInteractiveReserve() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 2)
        XCTAssertEqual(ledger.reserve(4, for: .background, id: id1), .refused(.interactiveReserve(available: 3)))
        XCTAssertEqual(ledger.reserve(3, for: .background, id: id1), .reserved)
        XCTAssertEqual(ledger.reserve(1, for: .background, id: id2), .refused(.interactiveReserve(available: 0)))
        XCTAssertEqual(ledger.reserve(2, for: .interactive, id: id2), .reserved,
                       "interactive work may use the reserve")
    }

    func testBackgroundRequestForExactlyTheHeadroomIsRefusedForTheReserveNotForLackOfQuota() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 1)
        XCTAssertEqual(ledger.reserve(5, for: .background, id: id1), .refused(.interactiveReserve(available: 4)))
    }

    func testRefusesNonPositiveAmountsAndDuplicateIDs() {
        var ledger = Fixture.ledger()
        XCTAssertEqual(ledger.reserve(0, for: .interactive, id: id1), .refused(.nonPositiveAmount))
        XCTAssertEqual(ledger.reserve(-1, for: .interactive, id: id1), .refused(.nonPositiveAmount))
        XCTAssertEqual(ledger.reserve(1, for: .interactive, id: id1), .reserved)
        XCTAssertEqual(ledger.reserve(1, for: .interactive, id: id1), .refused(.duplicateID))
        XCTAssertEqual(ledger.snapshot.reserved, 1)
    }

    func testNegativeChargeThroughTheLedgerRefundsNothing() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        XCTAssertEqual(ledger.reserve(1, for: .interactive, id: id1), .reserved)
        XCTAssertTrue(ledger.commit(id1, actual: -3))
        XCTAssertEqual(ledger.used, 0)
        XCTAssertEqual(ledger.snapshot.headroom, 5)
    }

    func testCommitChargesWhatTheProviderReportedNotTheEstimate() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(1, for: .interactive, id: id1)
        XCTAssertTrue(ledger.commit(id1, actual: 3))
        XCTAssertEqual(ledger.used, 3)
        XCTAssertEqual(ledger.snapshot.reserved, 0)
    }

    func testSecondCommitOfTheSameReservationChargesNothing() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(2, for: .interactive, id: id1)
        XCTAssertTrue(ledger.commit(id1, actual: 2))
        XCTAssertFalse(ledger.commit(id1, actual: 2))
        XCTAssertFalse(ledger.release(id1))
        XCTAssertEqual(ledger.used, 2)
    }

    func testReleaseReturnsTheReservationWithoutCharging() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(4, for: .interactive, id: id1)
        XCTAssertEqual(ledger.openReservations, 1)
        XCTAssertTrue(ledger.release(id1))
        XCTAssertEqual(ledger.openReservations, 0)
        XCTAssertEqual(ledger.used, 0)
        XCTAssertEqual(ledger.snapshot.headroom, 5)
    }

    func testOverchargeLeavesZeroHeadroomNotNegative() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 1)
        _ = ledger.reserve(1, for: .interactive, id: id1)
        ledger.commit(id1, actual: 9)
        XCTAssertEqual(ledger.snapshot.headroom, 0)
        XCTAssertEqual(ledger.snapshot.available(for: .background), 0)
        XCTAssertEqual(ledger.reserve(1, for: .interactive, id: id2), .refused(.insufficient(available: 0)))
    }

    func testSamePeriodReportNeverMovesTheCountBackwards() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(3, for: .interactive, id: id1)
        ledger.commit(id1, actual: 3)
        ledger.observe(QuotaStatus(used: 1, allowance: 5, resetDate: ledger.resetDate))
        XCTAssertEqual(ledger.used, 3, "a lagging report must not refund requests")
        ledger.observe(QuotaStatus(used: 4, allowance: 5, resetDate: ledger.resetDate))
        XCTAssertEqual(ledger.used, 4, "another process spent quota: adopt the higher count")
    }

    func testReportForALaterPeriodIsAdoptedWholesale() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(5, for: .interactive, id: id1)
        ledger.commit(id1, actual: 5)
        let next = ledger.resetDate.addingTimeInterval(Fixture.day)
        ledger.observe(QuotaStatus(used: 1, allowance: 10, resetDate: next))
        XCTAssertEqual(ledger.used, 1)
        XCTAssertEqual(ledger.allowance, 10)
        XCTAssertEqual(ledger.resetDate, next)
    }

    func testReportForAnEarlierPeriodIsIgnored() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(2, for: .interactive, id: id1)
        ledger.commit(id1, actual: 2)
        let stale = ledger.resetDate.addingTimeInterval(-Fixture.day)
        ledger.observe(QuotaStatus(used: 5, allowance: 1, resetDate: stale))
        XCTAssertEqual(ledger.used, 2)
        XCTAssertEqual(ledger.allowance, 5)
    }

    func testAdvanceResetsExactlyAtTheResetDateAndNotBefore() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(2, for: .interactive, id: id1)
        ledger.commit(id1, actual: 2)
        let reset = ledger.resetDate
        ledger.advance(to: reset.addingTimeInterval(-1))
        XCTAssertEqual(ledger.used, 2)
        ledger.advance(to: reset)
        XCTAssertEqual(ledger.used, 0)
        XCTAssertEqual(ledger.resetDate, reset.addingTimeInterval(Fixture.day))
    }

    func testClockMovingBackwardsDoesNotUndoAReset() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        let reset = ledger.resetDate
        ledger.advance(to: reset)
        _ = ledger.reserve(3, for: .interactive, id: id1)
        ledger.commit(id1, actual: 3)
        ledger.advance(to: reset.addingTimeInterval(-3_600))
        XCTAssertEqual(ledger.used, 3)
        XCTAssertEqual(ledger.resetDate, reset.addingTimeInterval(Fixture.day))
    }

    func testReservationOpenAtResetIsChargedToTheNewPeriod() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        _ = ledger.reserve(2, for: .interactive, id: id1)
        ledger.advance(to: ledger.resetDate)
        XCTAssertEqual(ledger.snapshot.reserved, 2)
        ledger.commit(id1, actual: 2)
        XCTAssertEqual(ledger.used, 2)
    }

    func testInteractiveReserveIsClampedToTheAllowance() {
        let ledger = Fixture.ledger(allowance: 3, reserve: 10)
        XCTAssertEqual(ledger.snapshot.interactiveReserve, 3)
        XCTAssertEqual(ledger.snapshot.available(for: .background), 0)
        XCTAssertEqual(ledger.snapshot.available(for: .interactive), 3)
    }

    func testReserveStaysWithinAnAllowanceTheProviderLowered() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 2)
        ledger.observe(QuotaStatus(used: 0, allowance: 1, resetDate: ledger.resetDate))
        XCTAssertEqual(ledger.snapshot.interactiveReserve, 1)
        XCTAssertEqual(ledger.snapshot.available(for: .background), 0)
        XCTAssertEqual(ledger.reserve(1, for: .interactive, id: id1), .reserved)
    }

    func testReserveTakesEffectWhenAReportRaisesAZeroAllowance() {
        // The app starts with no known count (allowance 0) and learns the real one later.
        var ledger = Fixture.ledger(allowance: 0, reserve: 1)
        ledger.observe(QuotaStatus(used: 0, allowance: 5, resetDate: ledger.resetDate))
        XCTAssertEqual(ledger.snapshot.interactiveReserve, 1)
        XCTAssertEqual(ledger.snapshot.available(for: .background), 4)
    }

    func testMarkExhaustedNeverLowersAnOvercharge() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        XCTAssertEqual(ledger.reserve(1, for: .interactive, id: id1), .reserved)
        XCTAssertTrue(ledger.commit(id1, actual: 9))
        ledger.markExhausted()
        XCTAssertEqual(ledger.used, 9)
    }

    func testTiersAreOrderedCheapestFirst() {
        XCTAssertLessThan(InferenceTier.onDevice, .privateCloud)
        XCTAssertLessThan(InferenceTier.privateCloud, .externalAPI)
        XCTAssertFalse(InferenceTier.externalAPI < .onDevice)
    }

    func testMarkExhaustedSpendsTheRestOfThePeriod() {
        var ledger = Fixture.ledger(allowance: 5, reserve: 0)
        ledger.markExhausted()
        XCTAssertEqual(ledger.snapshot.headroom, 0)
        XCTAssertEqual(ledger.used, 5)
    }

    func testDailyMidnightScheduleUsesTheGivenTimeZone() throws {
        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        let schedule = ResetSchedule.dailyMidnight(in: kolkata)
        // 2027-01-04 18:29:59 UTC is 23:59:59 in Kolkata; midnight there is 18:30:00 UTC.
        let justBefore = Date(timeIntervalSince1970: 1_799_087_399)
        XCTAssertEqual(schedule.nextReset(after: justBefore), Date(timeIntervalSince1970: 1_799_087_400))
    }

    func testDailyMidnightScheduleWorksWestOfUTC() throws {
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let schedule = ResetSchedule.dailyMidnight(in: losAngeles)
        // 2027-01-05 07:59:59 UTC is 23:59:59 on 4 Jan in Los Angeles (PST, UTC-8); midnight there
        // is 08:00:00 UTC.
        let justBefore = Date(timeIntervalSince1970: 1_799_135_999)
        XCTAssertEqual(schedule.nextReset(after: justBefore), Date(timeIntervalSince1970: 1_799_136_000))
    }

    func testScheduleThatAnswersWithTheSameInstantFallsBackToOneDay() {
        let stuck = ResetSchedule { $0 }
        XCTAssertEqual(stuck.nextReset(after: Fixture.start), Fixture.start.addingTimeInterval(Fixture.day))
    }

    func testInitializersClampNegativeValuesToZero() {
        let status = QuotaStatus(used: -1, allowance: -1, resetDate: Fixture.start)
        XCTAssertEqual(status.used, 0)
        XCTAssertEqual(status.allowance, 0)
        let snapshot = QuotaSnapshot(allowance: -1, used: -1, reserved: -1, interactiveReserve: -1, resetDate: Fixture.start)
        XCTAssertEqual(snapshot.allowance, 0)
        XCTAssertEqual(snapshot.used, 0)
        XCTAssertEqual(snapshot.reserved, 0)
        XCTAssertEqual(snapshot.interactiveReserve, 0)
        XCTAssertEqual(Fixture.ledger(allowance: -3, reserve: 0).allowance, 0)
        XCTAssertEqual(Fixture.ledger(allowance: 5, reserve: -2).interactiveReserve, 0)
        XCTAssertEqual(TierCapability(contextTokens: -5, supportsReasoning: false, supportsChunking: false).contextTokens, 0)
        XCTAssertEqual(PlannerConfiguration(capabilities: [:], quality: Fixture.quality, instructionTokens: -5,
                                            externalAllowedFor: []).instructionTokens, 0)
        XCTAssertEqual(InferenceOutcome(output: "", meteredRequests: -2).meteredRequests, 0)
    }

    func testApproachingLimitTurnsOnExactlyAtTheReserve() {
        let atReserve = QuotaSnapshot(allowance: 5, used: 4, reserved: 0, interactiveReserve: 1, resetDate: Fixture.start)
        XCTAssertTrue(atReserve.isApproachingLimit)
        let aboveReserve = QuotaSnapshot(allowance: 5, used: 3, reserved: 0, interactiveReserve: 1, resetDate: Fixture.start)
        XCTAssertFalse(aboveReserve.isApproachingLimit)
    }

    func testEveryScheduleFallsBackToOneDayForAZeroOrNegativeInterval() {
        XCTAssertEqual(ResetSchedule.every(0, from: Fixture.start).nextReset(after: Fixture.start),
                       Fixture.start.addingTimeInterval(Fixture.day))
        XCTAssertEqual(ResetSchedule.every(-5, from: Fixture.start).nextReset(after: Fixture.start),
                       Fixture.start.addingTimeInterval(Fixture.day))
        // Away from the origin the fallback schedule still resets one day after the origin.
        let later = Fixture.start.addingTimeInterval(100)
        XCTAssertEqual(ResetSchedule.every(0, from: Fixture.start).nextReset(after: later),
                       Fixture.start.addingTimeInterval(Fixture.day))
        XCTAssertEqual(ResetSchedule.every(-3_600, from: Fixture.start).nextReset(after: later),
                       Fixture.start.addingTimeInterval(Fixture.day))
        XCTAssertEqual(ResetSchedule.every(.nan, from: Fixture.start).nextReset(after: later),
                       Fixture.start.addingTimeInterval(Fixture.day))
        XCTAssertEqual(ResetSchedule.every(.infinity, from: Fixture.start).nextReset(after: later),
                       Fixture.start.addingTimeInterval(Fixture.day))
    }

    func testScheduleThatAnswersInThePastFallsBackToOneDay() {
        let broken = ResetSchedule { $0.addingTimeInterval(-10) }
        XCTAssertEqual(broken.nextReset(after: Fixture.start), Fixture.start.addingTimeInterval(Fixture.day))
    }

    func testEveryScheduleIsAlignedToItsOrigin() {
        let schedule = ResetSchedule.every(100, from: Fixture.start)
        XCTAssertEqual(schedule.nextReset(after: Fixture.start), Fixture.start.addingTimeInterval(100))
        XCTAssertEqual(schedule.nextReset(after: Fixture.start.addingTimeInterval(150)), Fixture.start.addingTimeInterval(200))
        XCTAssertEqual(ResetSchedule.every(.nan, from: Fixture.start).nextReset(after: Fixture.start),
                       Fixture.start.addingTimeInterval(Fixture.day))
    }
}
