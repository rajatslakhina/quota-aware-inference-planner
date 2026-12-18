import XCTest
@testable import QuotaPlanner

/// Drives any `QuotaAccounting` through random reserve / commit / release / observe / advance
/// sequences and checks every admission with `QuotaInvariants`.
///
/// The same harness runs against `QuotaLedger` (must find nothing) and against three deliberately
/// broken ledgers (must find the violation each one was built to have). Without the second half,
/// a harness that never finds anything would look exactly like a correct ledger.
final class QuotaInvariantTests: XCTestCase {
    private static let seeds: ClosedRange<UInt64> = 1...200
    private static let operationsPerRun = 150

    static func violations<L: QuotaAccounting>(in ledger: L, seed: UInt64) -> [QuotaInvariants.Violation] {
        var ledger = ledger
        var random = SeededGenerator(seed: seed)
        var open: [ReservationID] = []
        var nextID: UInt64 = 0
        var now = Fixture.start
        var found: [QuotaInvariants.Violation] = []

        for _ in 0..<operationsPerRun {
            switch Int.random(in: 0..<10, using: &random) {
            case 0...4:
                nextID += 1
                let id = ReservationID(nextID)
                let amount = Int.random(in: 1...3, using: &random)
                let taskClass: TaskClass = Bool.random(using: &random) ? .interactive : .background
                let before = ledger.snapshot
                let result = ledger.reserve(amount, for: taskClass, id: id)
                let after = ledger.snapshot
                found += QuotaInvariants.check(before: before, after: after, amount: amount,
                                               taskClass: taskClass, succeeded: result == .reserved)
                if result == .reserved { open.append(id) }
            case 5...6:
                guard !open.isEmpty else { continue }
                let id = open.remove(at: Int.random(in: 0..<open.count, using: &random))
                ledger.commit(id, actual: Int.random(in: 0...4, using: &random))
            case 7:
                guard !open.isEmpty else { continue }
                let id = open.remove(at: Int.random(in: 0..<open.count, using: &random))
                ledger.release(id)
            case 8:
                // Provider reports for this, an earlier or a later period, with an allowance that
                // may have been raised (storage-plan upgrade) or lowered.
                let snapshot = ledger.snapshot
                let shift = [-Fixture.day, 0, 0, Fixture.day][Int.random(in: 0..<4, using: &random)]
                let allowance = max(0, snapshot.allowance + Int.random(in: -2...3, using: &random))
                ledger.observe(QuotaStatus(used: Int.random(in: 0...allowance + 2, using: &random),
                                           allowance: allowance, resetDate: snapshot.resetDate.addingTimeInterval(shift)))
            default:
                now = now.addingTimeInterval(Double(Int.random(in: 0...20_000, using: &random)))
                ledger.advance(to: now)
            }
        }
        return found
    }

    func testRealLedgerNeverViolatesTheInvariants() {
        for seed in Self.seeds {
            let found = Self.violations(in: Fixture.ledger(allowance: 8, reserve: 2), seed: seed)
            XCTAssertEqual(found, [], "seed \(seed)")
            if !found.isEmpty { return }
        }
    }

    func testHarnessCatchesALedgerThatForgetsOpenReservations() {
        let found = Self.seeds.flatMap { Self.violations(in: ForgetsReservations(allowance: 8, interactiveReserve: 2), seed: $0) }
        XCTAssertTrue(found.contains { if case .overpromised = $0 { true } else { false } },
                      "a ledger that ignores in-flight reservations must be caught overpromising")
    }

    func testHarnessCatchesALedgerWithoutAnInteractiveReserve() {
        let found = Self.seeds.flatMap { Self.violations(in: NoInteractiveReserve(Fixture.ledger(allowance: 8, reserve: 2)), seed: $0) }
        XCTAssertTrue(found.contains { if case .reserveInvaded = $0 { true } else { false } },
                      "a ledger that lets background work take the reserve must be caught")
    }

    func testHarnessCatchesALedgerThatRefusesWhatItHas() {
        let found = Self.seeds.flatMap { Self.violations(in: RefusesEverything(Fixture.ledger(allowance: 8, reserve: 2)), seed: $0) }
        XCTAssertTrue(found.contains { if case .spuriousRefusal = $0 { true } else { false } },
                      "a ledger that is safe only because it never admits anything must be caught")
    }

    func testRecordedReservationMustMatchTheAmount() {
        let before = QuotaSnapshot(allowance: 5, used: 0, reserved: 0, interactiveReserve: 0, resetDate: Fixture.start)
        let after = QuotaSnapshot(allowance: 5, used: 0, reserved: 1, interactiveReserve: 0, resetDate: Fixture.start)
        XCTAssertEqual(QuotaInvariants.check(before: before, after: after, amount: 2, taskClass: .interactive, succeeded: true),
                       [.reservationNotRecorded(expected: 2, actual: 1)])
    }

    func testRefusingExactlyWhatIsAvailableIsASpuriousRefusal() {
        let snapshot = QuotaSnapshot(allowance: 5, used: 2, reserved: 0, interactiveReserve: 0, resetDate: Fixture.start)
        XCTAssertEqual(QuotaInvariants.check(before: snapshot, after: snapshot, amount: 3, taskClass: .interactive, succeeded: false),
                       [.spuriousRefusal(amount: 3, available: 3)])
        XCTAssertEqual(QuotaInvariants.check(before: snapshot, after: snapshot, amount: 4, taskClass: .interactive, succeeded: false), [])
        XCTAssertEqual(QuotaInvariants.check(before: snapshot, after: snapshot, amount: 0, taskClass: .interactive, succeeded: false), [],
                       "refusing a zero-request reservation is correct, not spurious")
    }
}

// MARK: - Deliberately broken ledgers

/// Admits against `used` only, as if nothing were in flight: the bug a two-phase ledger exists
/// to prevent.
private struct ForgetsReservations: QuotaAccounting {
    let allowance: Int
    let interactiveReserve: Int
    var used = 0
    var resetDate: Date
    let schedule = ResetSchedule.every(Fixture.day, from: Fixture.start)
    var open: [ReservationID: Int] = [:]

    init(allowance: Int, interactiveReserve: Int) {
        self.allowance = allowance
        self.interactiveReserve = interactiveReserve
        self.resetDate = schedule.nextReset(after: Fixture.start)
    }

    var snapshot: QuotaSnapshot {
        QuotaSnapshot(allowance: allowance, used: used, reserved: open.values.reduce(0, +),
                      interactiveReserve: interactiveReserve, resetDate: resetDate)
    }

    mutating func reserve(_ amount: Int, for taskClass: TaskClass, id: ReservationID) -> ReservationResult {
        let free = max(0, allowance - used) // the bug: open reservations are not subtracted
        let available = taskClass == .interactive ? free : max(0, free - interactiveReserve)
        guard amount > 0, amount <= available, open[id] == nil else { return .refused(.insufficient(available: available)) }
        open[id] = amount
        return .reserved
    }

    mutating func commit(_ id: ReservationID, actual: Int) -> Bool {
        guard open.removeValue(forKey: id) != nil else { return false }
        used += max(0, actual)
        return true
    }

    mutating func release(_ id: ReservationID) -> Bool { open.removeValue(forKey: id) != nil }

    mutating func observe(_ status: QuotaStatus) {
        if status.resetDate == resetDate { used = max(used, status.used) }
    }

    mutating func advance(to now: Date) {
        guard now >= resetDate else { return }
        used = 0
        resetDate = schedule.nextReset(after: now)
    }
}

/// Treats every task as interactive.
private struct NoInteractiveReserve: QuotaAccounting {
    var inner: QuotaLedger
    init(_ inner: QuotaLedger) { self.inner = inner }
    var snapshot: QuotaSnapshot { inner.snapshot }
    mutating func reserve(_ amount: Int, for taskClass: TaskClass, id: ReservationID) -> ReservationResult {
        inner.reserve(amount, for: .interactive, id: id)
    }
    mutating func commit(_ id: ReservationID, actual: Int) -> Bool { inner.commit(id, actual: actual) }
    mutating func release(_ id: ReservationID) -> Bool { inner.release(id) }
    mutating func observe(_ status: QuotaStatus) { inner.observe(status) }
    mutating func advance(to now: Date) { inner.advance(to: now) }
}

/// Never admits anything: trivially "safe", useless in practice.
private struct RefusesEverything: QuotaAccounting {
    var inner: QuotaLedger
    init(_ inner: QuotaLedger) { self.inner = inner }
    var snapshot: QuotaSnapshot { inner.snapshot }
    mutating func reserve(_ amount: Int, for taskClass: TaskClass, id: ReservationID) -> ReservationResult {
        .refused(.insufficient(available: 0))
    }
    mutating func commit(_ id: ReservationID, actual: Int) -> Bool { inner.commit(id, actual: actual) }
    mutating func release(_ id: ReservationID) -> Bool { inner.release(id) }
    mutating func observe(_ status: QuotaStatus) { inner.observe(status) }
    mutating func advance(to now: Date) { inner.advance(to: now) }
}
