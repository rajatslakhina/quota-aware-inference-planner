import Foundation

/// A quota report from the provider: the server's count, which is the truth. The ledger's own
/// count is only an estimate between reports.
public struct QuotaStatus: Sendable, Equatable {
    public let used: Int
    public let allowance: Int
    public let resetDate: Date

    public init(used: Int, allowance: Int, resetDate: Date) {
        self.used = max(0, used)
        self.allowance = max(0, allowance)
        self.resetDate = resetDate
    }
}

/// A read-only view of a ledger at one instant.
public struct QuotaSnapshot: Sendable, Equatable {
    public let allowance: Int
    public let used: Int
    /// Requests promised to tasks that have started but not yet reported what they used.
    public let reserved: Int
    /// Requests background work may never take: kept for the next thing a person asks for.
    public let interactiveReserve: Int
    public let resetDate: Date

    public init(allowance: Int, used: Int, reserved: Int, interactiveReserve: Int, resetDate: Date) {
        self.allowance = max(0, allowance)
        self.used = max(0, used)
        self.reserved = max(0, reserved)
        // Never larger than the allowance, even after a provider report lowered the allowance.
        self.interactiveReserve = min(max(0, interactiveReserve), self.allowance)
        self.resetDate = resetDate
    }

    /// Requests nobody has used or been promised. Never negative, even when the provider charged
    /// more than was reserved.
    public var headroom: Int {
        max(0, Saturating.subtract(Saturating.subtract(allowance, used), reserved))
    }

    /// Requests a task of this class may reserve right now.
    public func available(for taskClass: TaskClass) -> Int {
        switch taskClass {
        case .interactive: headroom
        case .background: max(0, Saturating.subtract(headroom, interactiveReserve))
        }
    }

    /// True once only the interactive reserve (or less) is left.
    public var isApproachingLimit: Bool { headroom <= interactiveReserve }
}

/// Identifies one reservation. The coordinator hands these out; tests make their own.
public struct ReservationID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt64
    public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    public var description: String { "r\(rawValue)" }
}

public enum ReservationResult: Equatable, Sendable {
    case reserved
    case refused(ReservationRefusal)
}

public enum ReservationRefusal: Equatable, Sendable {
    case nonPositiveAmount
    case duplicateID
    /// Not enough headroom for any task class.
    case insufficient(available: Int)
    /// Enough headroom exists, but only inside the interactive reserve, and this is background work.
    case interactiveReserve(available: Int)
}

/// The accounting contract the coordinator relies on. `QuotaLedger` is the implementation;
/// the protocol exists so the invariant tests can run the same checks against deliberately
/// broken ledgers and prove the checks catch them.
public protocol QuotaAccounting: Sendable {
    var snapshot: QuotaSnapshot { get }
    /// All or nothing: either the whole amount is promised to `id`, or nothing changes.
    mutating func reserve(_ amount: Int, for taskClass: TaskClass, id: ReservationID) -> ReservationResult
    /// Ends a reservation and charges what the provider says the task actually used.
    /// Returns false (and changes nothing) for an unknown or already-settled id.
    @discardableResult mutating func commit(_ id: ReservationID, actual: Int) -> Bool
    /// Ends a reservation without charging it. Returns false for an unknown or already-settled id.
    @discardableResult mutating func release(_ id: ReservationID) -> Bool
    mutating func observe(_ status: QuotaStatus)
    mutating func advance(to now: Date)
}

/// When the allowance resets.
public struct ResetSchedule: Sendable {
    private let next: @Sendable (Date) -> Date

    public init(_ next: @escaping @Sendable (Date) -> Date) { self.next = next }

    /// The next reset strictly after `date`. A schedule that answers with a time at or before
    /// `date` is treated as "one day later", so the ledger can never get stuck in the past.
    public func nextReset(after date: Date) -> Date {
        let candidate = next(date)
        return candidate > date ? candidate : date.addingTimeInterval(86_400)
    }

    /// Local midnight in `timeZone`, captured when the schedule is made. Periods are matched by
    /// exact reset date, so this must produce the same date the provider reports: a report whose
    /// reset date is later is adopted as a new period, and one whose date is earlier is ignored.
    public static func dailyMidnight(in timeZone: TimeZone) -> ResetSchedule {
        let calendar: Calendar = {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar
        }()
        return ResetSchedule { date in
            calendar.nextDate(after: date, matching: DateComponents(hour: 0, minute: 0, second: 0),
                              matchingPolicy: .nextTime) ?? date.addingTimeInterval(86_400)
        }
    }

    /// Resets every `interval` seconds counted from `origin` (for tests and demos). A non-positive
    /// or non-finite interval falls back to one day.
    public static func every(_ interval: TimeInterval, from origin: Date) -> ResetSchedule {
        let step = interval.isFinite && interval > 0 ? interval : 86_400
        return ResetSchedule { date in
            let elapsed = date.timeIntervalSince(origin)
            // Floating point throughout: no Int conversion that could trap on a huge or NaN value.
            let periods = (elapsed / step).rounded(.down) + 1
            return origin.addingTimeInterval(periods * step)
        }
    }
}

/// A daily request budget with two-phase spending (reserve, then commit what was really used).
///
/// Value type on purpose: the coordinator actor owns it, so every mutation happens inside one
/// actor turn, and tests can copy it to compare before and after.
public struct QuotaLedger: QuotaAccounting {
    public private(set) var allowance: Int
    public private(set) var used: Int = 0
    public private(set) var resetDate: Date
    /// As configured. Snapshots cap it at the current allowance, so it takes effect again if a
    /// provider report raises an allowance that started out smaller (even at zero).
    public let interactiveReserve: Int
    private let schedule: ResetSchedule
    private var reservations: [ReservationID: Int] = [:]

    public init(allowance: Int, interactiveReserve: Int, schedule: ResetSchedule, now: Date) {
        let allowance = max(0, allowance)
        self.allowance = allowance
        self.interactiveReserve = max(0, interactiveReserve)
        self.schedule = schedule
        self.resetDate = schedule.nextReset(after: now)
    }

    /// Number of reservations still open. Bounded by how many tasks are running at once.
    public var openReservations: Int { reservations.count }

    public var snapshot: QuotaSnapshot {
        let reserved = reservations.values.reduce(0) { Saturating.add($0, $1) }
        return QuotaSnapshot(allowance: allowance, used: used, reserved: reserved,
                             interactiveReserve: interactiveReserve, resetDate: resetDate)
    }

    public mutating func reserve(_ amount: Int, for taskClass: TaskClass, id: ReservationID) -> ReservationResult {
        guard amount > 0 else { return .refused(.nonPositiveAmount) }
        guard reservations[id] == nil else { return .refused(.duplicateID) }
        let current = snapshot
        let available = current.available(for: taskClass)
        guard amount <= available else {
            if taskClass == .background, amount <= current.headroom {
                return .refused(.interactiveReserve(available: available))
            }
            return .refused(.insufficient(available: available))
        }
        reservations[id] = amount
        return .reserved
    }

    @discardableResult
    public mutating func commit(_ id: ReservationID, actual: Int) -> Bool {
        guard reservations.removeValue(forKey: id) != nil else { return false }
        used = Saturating.add(used, max(0, actual))
        return true
    }

    @discardableResult
    public mutating func release(_ id: ReservationID) -> Bool {
        reservations.removeValue(forKey: id) != nil
    }

    /// Reconciles with the provider's count. The allowance is adopted too (it can rise with a
    /// storage-plan upgrade or fall); the interactive reserve is capped at it in every snapshot.
    ///
    /// Periods are identified by their exact reset date (see `ResetSchedule`).
    ///
    /// - A report for a later period than ours: the provider has reset; adopt its period and count.
    /// - A report for our period: take the larger count. Our count may be ahead (charges the
    ///   provider has not reported yet) or behind (another process on the device spent quota).
    /// - A report for an earlier period: stale, ignored.
    ///
    /// Open reservations survive a reset and are charged to the new period when they commit
    /// (conservative: a request in flight at midnight may be counted by the provider in either).
    public mutating func observe(_ status: QuotaStatus) {
        if status.resetDate > resetDate {
            resetDate = status.resetDate
            used = status.used
        } else if status.resetDate == resetDate {
            used = max(used, status.used)
        } else {
            return
        }
        allowance = status.allowance
    }

    /// Raises the count from a report without adopting its allowance or period: for budgets the
    /// app owns (such as its own cap on a paid API), where a provider's figures describe the
    /// provider's limits, not the app's. Only a report for this exact period is used.
    public mutating func raiseCount(from status: QuotaStatus) {
        guard status.resetDate == resetDate else { return }
        used = max(used, status.used)
    }

    /// Starts a new period once `now` reaches the reset date. A clock that moves backwards never
    /// un-resets: the reset date only moves forward.
    public mutating func advance(to now: Date) {
        guard now >= resetDate else { return }
        used = 0
        resetDate = schedule.nextReset(after: now)
    }

    /// The provider said "limit reached" without a count: treat the period as spent.
    public mutating func markExhausted() {
        used = max(used, allowance)
    }
}

/// Checks the two promises the ledger makes, one admission at a time.
public enum QuotaInvariants {
    public enum Violation: Equatable, Sendable {
        /// A reserve succeeded but the snapshot did not grow by exactly the amount.
        case reservationNotRecorded(expected: Int, actual: Int)
        /// After a reserve, used + reserved exceeds the allowance: the ledger promised quota it
        /// does not have.
        case overpromised(used: Int, reserved: Int, allowance: Int)
        /// A background reserve succeeded and left less than the interactive reserve.
        case reserveInvaded(headroom: Int, interactiveReserve: Int)
        /// A reserve was refused although the snapshot said the amount was available.
        case spuriousRefusal(amount: Int, available: Int)
    }

    /// Call with the snapshots around one `reserve(amount, for: taskClass, id:)` call.
    public static func check(
        before: QuotaSnapshot, after: QuotaSnapshot, amount: Int, taskClass: TaskClass, succeeded: Bool
    ) -> [Violation] {
        var violations: [Violation] = []
        if succeeded {
            let expected = Saturating.add(before.reserved, amount)
            if after.reserved != expected {
                violations.append(.reservationNotRecorded(expected: expected, actual: after.reserved))
            }
            if Saturating.add(after.used, after.reserved) > after.allowance {
                violations.append(.overpromised(used: after.used, reserved: after.reserved, allowance: after.allowance))
            }
            if taskClass == .background, after.headroom < after.interactiveReserve {
                violations.append(.reserveInvaded(headroom: after.headroom, interactiveReserve: after.interactiveReserve))
            }
        } else if amount > 0, amount <= before.available(for: taskClass) {
            violations.append(.spuriousRefusal(amount: amount, available: before.available(for: taskClass)))
        }
        return violations
    }
}
