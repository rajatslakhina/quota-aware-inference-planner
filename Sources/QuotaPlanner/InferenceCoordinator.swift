import Foundation

/// Runs a task on one tier. The app provides one per tier: an adapter over the on-device model,
/// over Private Cloud Compute, over a third-party API. This library never calls a model itself.
///
/// Implementations should honour task cancellation and bound their own call time: a call that
/// never returns holds its reservation until it does.
public protocol InferenceBackend: Sendable {
    func perform(_ task: InferenceTask, as assignment: TierAssignment) async throws -> InferenceOutcome
}

/// What a backend reports back.
public struct InferenceOutcome: Sendable, Equatable {
    public let output: String
    /// Requests the provider says it charged. The Private Cloud Compute ledger charges this; the
    /// external API's cap charges the larger of this and the reservation. A PCC adapter must set it
    /// to the number of metered calls it made: Apple sends no count, and 0 refunds the reservation.
    public let meteredRequests: Int
    /// The provider's quota report, if the response carried one.
    public let quotaStatus: QuotaStatus?

    public init(output: String, meteredRequests: Int, quotaStatus: QuotaStatus? = nil) {
        self.output = output
        self.meteredRequests = max(0, meteredRequests)
        self.quotaStatus = quotaStatus
    }
}

/// Failures a backend can name. Anything else it throws is treated as "tier failed".
public enum BackendFailure: Error, Sendable, Equatable {
    /// The provider refused because the quota is spent, whatever the local ledger thought.
    case quotaLimitReached(QuotaStatus?)
    case unavailable
}

/// Why an attempt on a tier failed. Typed so callers can branch on it; only a backend's own
/// error is carried as text (its description), because its type is the backend's.
public enum FailureReason: Sendable, Equatable, CustomStringConvertible {
    /// The provider refused because the quota is spent.
    case quotaLimitReached(on: InferenceTier)
    /// No `InferenceBackend` is configured for the tier the planner chose.
    case noBackend(for: InferenceTier)
    /// The backend threw something other than a quota refusal or cancellation.
    case backendError(on: InferenceTier, description: String)
    /// The ledger refused a reservation the plan had just admitted (should be unreachable).
    case reservationRefused(ReservationRefusal)
    /// The attempt limit was reached without a final plan (should be unreachable).
    case attemptLimitReached

    public var description: String {
        switch self {
        case .quotaLimitReached(let tier): "quota limit reached on \(tier)"
        case .noBackend(let tier): "no backend configured for \(tier)"
        case .backendError(let tier, let text): "\(tier) failed: \(text)"
        case .reservationRefused(let refusal): "reservation refused: \(refusal)"
        case .attemptLimitReached: "attempt limit reached"
        }
    }
}

public enum SubmissionResult: Sendable, Equatable {
    case completed(tier: InferenceTier, outcome: InferenceOutcome)
    case needsConsent(TierAssignment)
    case deferred(until: Date)
    case refused(RefusalReason)
    case cancelled
    /// Every tier that could take the task failed during this call. Carries the last failure.
    /// Failed tiers cool down. A Private Cloud Compute quota refusal adopts the provider's count, and
    /// marks the period spent when it carries no count or a count that still shows room; a refusal
    /// made before the reset leaves the new period untouched.
    case failed(FailureReason)
}

/// One line of the audit log: what was planned and what happened.
public struct DecisionRecord: Sendable, Equatable, Identifiable {
    public enum Outcome: Sendable, Equatable {
        /// `meteredRequests` is what the ledger charged: the provider's count on Private Cloud
        /// Compute, and never less than the reservation on the external API.
        case completed(tier: InferenceTier, meteredRequests: Int)
        /// A tier was tried and failed; the coordinator planned again.
        case fellBack(FailureReason)
        case askedConsent(tier: InferenceTier)
        case deferred(until: Date)
        case refused(RefusalReason)
        case cancelled
        case failed(FailureReason)
    }

    public let id: UInt64
    /// Shared by every record one `submit` call produced (a fallback produces several).
    public let submissionID: UInt64
    public let taskID: String
    public let feature: FeatureID
    public let at: Date
    public let evaluations: [TierEvaluation]
    public let outcome: Outcome

    public init(id: UInt64, submissionID: UInt64, taskID: String, feature: FeatureID, at: Date,
                evaluations: [TierEvaluation], outcome: Outcome) {
        self.id = id
        self.submissionID = submissionID
        self.taskID = taskID
        self.feature = feature
        self.at = at
        self.evaluations = evaluations
        self.outcome = outcome
    }
}

/// A read-only view of the coordinator for UIs and tests.
public struct CoordinatorStatus: Sendable, Equatable {
    public let privateCloud: QuotaSnapshot
    public let external: QuotaSnapshot
    /// The standing answer. A one-time grant passed to `submit` is not stored here.
    public let consent: ExternalConsent
    public let unavailableUntil: [InferenceTier: Date]
    /// Oldest first, at most `recordCapacity` entries.
    public let records: [DecisionRecord]

    public init(privateCloud: QuotaSnapshot, external: QuotaSnapshot, consent: ExternalConsent,
                unavailableUntil: [InferenceTier: Date], records: [DecisionRecord]) {
        self.privateCloud = privateCloud
        self.external = external
        self.consent = consent
        self.unavailableUntil = unavailableUntil
        self.records = records
    }

    /// The records of the submission that wrote the newest record, oldest first (empty if there are
    /// none). With concurrent submissions that is the one that finished or fell back last, and its
    /// earlier records may be missing if the audit log has already dropped them.
    public var latestSubmission: [DecisionRecord] {
        guard let last = records.last else { return [] }
        return records.filter { $0.submissionID == last.submissionID }
    }
}

/// Plans, reserves, runs and settles. The only place ledgers are mutated.
///
/// Ordering guarantee: planning and reserving happen in one actor turn with no `await` between
/// them, so two submissions can never both be admitted on the same last request. The backend call
/// is the only suspension point. After it, the coordinator settles the reservation by id and
/// re-reads every ledger instead of trusting what it read before the call; in particular, a quota
/// refusal for a period that has since reset does not mark the new period spent (a count it
/// carries is still reconciled like any report).
public actor InferenceCoordinator {
    private let planner: TierPlanner
    private var privateCloud: QuotaLedger
    private var external: QuotaLedger
    private let backends: [InferenceTier: any InferenceBackend]
    private let clock: @Sendable () -> Date
    private let cooldown: TimeInterval
    private let recordCapacity: Int
    private var consent: ExternalConsent
    private var unavailableUntil: [InferenceTier: Date] = [:]
    private var nextReservation: UInt64 = 0
    private var nextRecord: UInt64 = 0
    private var nextSubmission: UInt64 = 0
    private var records: [DecisionRecord] = []

    /// At most this many plans per submission (normally one attempt per tier, then a final
    /// re-plan), so a submission always ends, whatever the backends do.
    public static let maximumAttempts = InferenceTier.allCases.count + 1

    /// - Parameters:
    ///   - consent: the user's saved standing answer about the external tier, restored at launch.
    ///   - cooldown: how long a tier that failed is skipped. Clamped to at least one second.
    ///   - recordCapacity: audit-log length; older records are dropped. Clamped to at least one.
    public init(
        configuration: PlannerConfiguration,
        privateCloud: QuotaLedger,
        external: QuotaLedger,
        backends: [InferenceTier: any InferenceBackend],
        consent: ExternalConsent = .notAsked,
        cooldown: TimeInterval = 60,
        recordCapacity: Int = 50,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.planner = TierPlanner(configuration: configuration)
        self.privateCloud = privateCloud
        self.external = external
        self.backends = backends
        self.consent = consent
        self.cooldown = cooldown.isFinite ? max(1, cooldown) : 60
        self.recordCapacity = max(1, recordCapacity)
        self.clock = clock
    }

    /// Sets the standing answer. Prefer `submit(_:allowExternalOnce:)` for a single task.
    public func setConsent(_ consent: ExternalConsent) { self.consent = consent }

    /// Feeds a quota report the app obtained outside a task (for example at launch). This is the
    /// only way the external API's cap can change: there the report is the app's own setting
    /// (say, a new daily cap from remote config), so its allowance and period are adopted.
    /// Reports for the on-device tier are ignored: it is not metered.
    public func observe(_ status: QuotaStatus, for tier: InferenceTier) {
        advanceLedgers(to: clock())
        switch tier {
        case .onDevice: break
        case .privateCloud: privateCloud.observe(status)
        case .externalAPI: external.observe(status)
        }
    }

    public func status() -> CoordinatorStatus {
        advanceLedgers(to: clock())
        return CoordinatorStatus(privateCloud: privateCloud.snapshot, external: external.snapshot,
                                 consent: consent, unavailableUntil: unavailableUntil, records: records)
    }

    /// What `submit` would decide right now, without running or reserving anything.
    public func preview(_ task: InferenceTask, allowExternalOnce: Bool = false) -> Plan {
        let now = clock()
        advanceLedgers(to: now)
        return planner.plan(task, context: context(at: now, allowExternalOnce: allowExternalOnce))
    }

    /// Plans, runs and settles one task.
    ///
    /// - Parameter allowExternalOnce: the user approved the external tier for this task only
    ///   (its cost, and sending its data to that provider). The standing consent is unchanged,
    ///   and a standing "Never" still wins.
    public func submit(_ task: InferenceTask, allowExternalOnce: Bool = false) async -> SubmissionResult {
        nextSubmission &+= 1
        let submission = nextSubmission
        var lastFailure: FailureReason?
        for _ in 0..<Self.maximumAttempts {
            if Task.isCancelled {
                record(task, submission, evaluations: [], .cancelled)
                return .cancelled
            }
            let now = clock()
            advanceLedgers(to: now)
            let plan = planner.plan(task, context: context(at: now, allowExternalOnce: allowExternalOnce))

            let assignment: TierAssignment
            switch plan.decision {
            case .run(let chosen):
                assignment = chosen
            case .askConsent(let candidate):
                record(task, submission, evaluations: plan.evaluations, .askedConsent(tier: candidate.tier))
                return .needsConsent(candidate)
            case .deferUntil(let date):
                record(task, submission, evaluations: plan.evaluations, .deferred(until: date))
                return .deferred(until: date)
            case .refuse(let reason):
                if let lastFailure, Self.followsFailures(reason) {
                    // Every tier that could take it has just failed: report the failure, not a
                    // policy refusal.
                    record(task, submission, evaluations: plan.evaluations, .failed(lastFailure))
                    return .failed(lastFailure)
                }
                record(task, submission, evaluations: plan.evaluations, .refused(reason))
                return .refused(reason)
            }

            // Reserve in the same actor turn as the plan: nothing can run in between.
            let reservation = makeReservationID()
            let reservedPeriod = period(of: assignment.tier)
            switch reserve(assignment, for: task.taskClass, id: reservation) {
            case .reserved:
                break
            case .refused(let refusal):
                // Unreachable while plan and reserve read the same ledger in one turn; kept so a
                // future change that breaks that cannot overspend silently.
                record(task, submission, evaluations: plan.evaluations, .failed(.reservationRefused(refusal)))
                return .failed(.reservationRefused(refusal))
            }

            guard let backend = backends[assignment.tier] else {
                settle(assignment.tier, reservation, charging: nil)
                coolDown(assignment.tier, now: now)
                lastFailure = .noBackend(for: assignment.tier)
                record(task, submission, evaluations: plan.evaluations, .fellBack(.noBackend(for: assignment.tier)))
                continue
            }

            do {
                let outcome = try await backend.perform(task, as: assignment)
                // Suspension point above: other calls may have run and the period may have reset.
                // Advance first, so a request that spans the reset is charged to the new day.
                advanceLedgers(to: clock())
                // The app's own paid cap never charges a call less than it reserved: an adapter that
                // under-reports (or reports 0 because the third party gives no count) must not refund
                // paid calls and let more of them past the cap.
                let charge = assignment.tier == .externalAPI
                    ? max(outcome.meteredRequests, assignment.estimate.requests)
                    : outcome.meteredRequests
                settle(assignment.tier, reservation, charging: charge)
                if let status = outcome.quotaStatus {
                    providerReported(status, for: assignment.tier)
                }
                record(task, submission, evaluations: plan.evaluations,
                       .completed(tier: assignment.tier, meteredRequests: charge))
                return .completed(tier: assignment.tier, outcome: outcome)
            } catch is CancellationError where Task.isCancelled {
                // Only the caller's own cancellation counts as cancelled. A backend that throws
                // CancellationError on its own (for example after racing its call against a
                // timer) falls through to the tier-failure path below.
                // Suspension point above: advance first, so a paid call that spans the reset is
                // charged to the new day instead of to the day the reset then wipes.
                advanceLedgers(to: clock())
                settleUnfinished(assignment, reservation)
                record(task, submission, evaluations: plan.evaluations, .cancelled)
                return .cancelled
            } catch BackendFailure.quotaLimitReached(let status) {
                advanceLedgers(to: clock())
                settle(assignment.tier, reservation, charging: nil)
                quotaRefused(assignment.tier, reported: status, needed: assignment.estimate.requests,
                             reservedIn: reservedPeriod)
                lastFailure = .quotaLimitReached(on: assignment.tier)
                record(task, submission, evaluations: plan.evaluations, .fellBack(.quotaLimitReached(on: assignment.tier)))
            } catch {
                advanceLedgers(to: clock())
                settleUnfinished(assignment, reservation)
                if Task.isCancelled {
                    // A backend that reports cancellation with its own error type (for example
                    // URLError.cancelled) has not shown that the tier is unhealthy.
                    record(task, submission, evaluations: plan.evaluations, .cancelled)
                    return .cancelled
                }
                coolDown(assignment.tier, now: clock())
                let failure = FailureReason.backendError(on: assignment.tier, description: String(describing: error))
                lastFailure = failure
                record(task, submission, evaluations: plan.evaluations, .fellBack(failure))
            }
        }
        let failure = lastFailure ?? .attemptLimitReached
        record(task, submission, evaluations: [], .failed(failure))
        return .failed(failure)
    }

    // MARK: - Ledger plumbing (actor-isolated, synchronous)

    /// Refusals that, right after failed attempts, mean "the tiers that could take it all failed".
    private static func followsFailures(_ reason: RefusalReason) -> Bool {
        switch reason {
        case .noEligibleTier: true
        case .temporarilyUnavailable: true
        case .quotaInsufficient: false
        case .exceedsDailyAllowance: false
        }
    }

    private func context(at now: Date, allowExternalOnce: Bool) -> PlanningContext {
        PlanningContext(privateCloud: privateCloud.snapshot, external: external.snapshot,
                        // A standing "Never" wins over a one-time approval.
                        consent: consent == .denied ? .denied : (allowExternalOnce ? .granted : consent),
                        unavailableUntil: unavailableUntil, now: now)
    }

    private func advanceLedgers(to now: Date) {
        privateCloud.advance(to: now)
        external.advance(to: now)
        unavailableUntil = unavailableUntil.filter { $0.value > now }
    }

    private func makeReservationID() -> ReservationID {
        nextReservation &+= 1
        return ReservationID(nextReservation)
    }

    /// The quota period a reservation is made in, identified by its reset date (nil for the
    /// unmetered tier).
    private func period(of tier: InferenceTier) -> Date? {
        switch tier {
        case .onDevice: nil
        case .privateCloud: privateCloud.resetDate
        case .externalAPI: external.resetDate
        }
    }

    private func reserve(_ assignment: TierAssignment, for taskClass: TaskClass,
                         id: ReservationID) -> ReservationResult {
        switch assignment.tier {
        case .onDevice: .reserved
        case .privateCloud: privateCloud.reserve(assignment.estimate.requests, for: taskClass, id: id)
        case .externalAPI: external.reserve(assignment.estimate.requests, for: taskClass, id: id)
        }
    }

    /// Settles a call whose backend threw or was cancelled, whether or not the provider received it.
    /// Private Cloud Compute: the reservation is released (if Apple billed it, its own count catches
    /// up). External API: the reservation is charged, because the provider may have billed the call and
    /// its counts are ignored for the app's cap, so nothing else would ever count it. A quota refusal
    /// is not settled here: it means the provider did not run the call.
    private func settleUnfinished(_ assignment: TierAssignment, _ id: ReservationID) {
        let charge: Int? = assignment.tier == .externalAPI ? assignment.estimate.requests : nil
        settle(assignment.tier, id, charging: charge)
    }

    /// Commits `charging` requests, or releases the reservation when `charging` is nil.
    private func settle(_ tier: InferenceTier, _ id: ReservationID, charging: Int?) {
        switch (tier, charging) {
        case (.onDevice, _): break
        case (.privateCloud, .some(let actual)): privateCloud.commit(id, actual: actual)
        case (.privateCloud, .none): privateCloud.release(id)
        case (.externalAPI, .some(let actual)): external.commit(id, actual: actual)
        case (.externalAPI, .none): external.release(id)
        }
    }

    /// The provider refused for quota.
    ///
    /// Private Cloud Compute: with a report, adopt its count. The refusal may only mean "not
    /// enough for this task", and smaller tasks can still use what is left. Without one, or if
    /// the report still shows room for the refused task (the provider contradicting itself),
    /// treat the period as spent so the same tier is not retried in a loop. Either way, this
    /// applies only if the ledger has not reset since the request was made (if it has, the new day
    /// is untouched). A report that moves the period forward is adopted, and if it contradicts the
    /// refusal, that later period is the one marked spent.
    ///
    /// External API: a third-party "limit reached" is usually a rate limit rather than the app's
    /// own daily cap, so the tier cools down instead of spending the cap.
    private func quotaRefused(_ tier: InferenceTier, reported status: QuotaStatus?, needed: Int,
                              reservedIn period: Date?) {
        switch tier {
        case .onDevice:
            coolDown(tier, now: clock())
        case .privateCloud:
            // Decide before adopting the report: a report can itself move the period forward.
            let sameDay = privateCloud.resetDate == period
            if let status { privateCloud.observe(status) }
            guard sameDay else { return }
            if status == nil || privateCloud.snapshot.headroom >= needed {
                privateCloud.markExhausted()
            }
        case .externalAPI:
            // Provider figures describe the provider's limits (often per API key, across all
            // users), not this app's per-device cap: ignored.
            coolDown(tier, now: clock())
        }
    }

    /// A quota report that came back with a backend's response. PCC's quota is the provider's,
    /// so its report is adopted. The external API's budget is the app's own cap, and a third
    /// party's figures describe its own limits (often per API key, across all users), so they are
    /// ignored; only `observe(_:for: .externalAPI)` changes the cap.
    private func providerReported(_ status: QuotaStatus, for tier: InferenceTier) {
        switch tier {
        case .onDevice: break
        case .privateCloud: privateCloud.observe(status)
        case .externalAPI: break
        }
    }

    private func coolDown(_ tier: InferenceTier, now: Date) {
        unavailableUntil[tier] = now.addingTimeInterval(cooldown)
    }

    private func record(_ task: InferenceTask, _ submission: UInt64, evaluations: [TierEvaluation],
                        _ outcome: DecisionRecord.Outcome) {
        nextRecord &+= 1
        records.append(DecisionRecord(id: nextRecord, submissionID: submission, taskID: task.id,
                                      feature: task.feature, at: clock(), evaluations: evaluations,
                                      outcome: outcome))
        if records.count > recordCapacity {
            records.removeFirst(records.count - recordCapacity)
        }
    }
}
