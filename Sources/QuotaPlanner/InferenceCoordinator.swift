import Foundation

/// Runs a task on one tier. The app provides one per tier: an adapter over the on-device model,
/// over Private Cloud Compute, over a third-party API. This library never calls a model itself.
public protocol InferenceBackend: Sendable {
    func perform(_ task: InferenceTask, as assignment: TierAssignment) async throws -> InferenceOutcome
}

/// What a backend reports back.
public struct InferenceOutcome: Sendable, Equatable {
    public let output: String
    /// Requests the provider says it charged. The ledger charges this, not the estimate.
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

public enum SubmissionResult: Sendable, Equatable {
    case completed(tier: InferenceTier, outcome: InferenceOutcome)
    case needsConsent(TierAssignment)
    case deferred(until: Date)
    case refused(RefusalReason)
    case cancelled
    /// Every tier that could take the task failed (each is then cooling down). Carries the last
    /// error's description.
    case failed(lastError: String)
}

/// One line of the audit log: what was planned and what happened.
public struct DecisionRecord: Sendable, Equatable, Identifiable {
    public enum Outcome: Sendable, Equatable {
        case completed(tier: InferenceTier, meteredRequests: Int)
        /// The tier was tried and failed; the coordinator planned again.
        case fellBack(from: InferenceTier, reason: String)
        case askedConsent(tier: InferenceTier)
        case deferred(until: Date)
        case refused(RefusalReason)
        case cancelled
        case failed(lastError: String)
    }

    public let id: UInt64
    public let taskID: String
    public let feature: FeatureID
    public let at: Date
    public let evaluations: [TierEvaluation]
    public let outcome: Outcome
}

/// A read-only view of the coordinator for UIs and tests.
public struct CoordinatorStatus: Sendable, Equatable {
    public let privateCloud: QuotaSnapshot
    public let external: QuotaSnapshot
    public let consent: ExternalConsent
    public let unavailableUntil: [InferenceTier: Date]
    /// Oldest first, at most `recordCapacity` entries.
    public let records: [DecisionRecord]
}

/// Plans, reserves, runs and settles. The only place ledgers are mutated.
///
/// Ordering guarantee: planning and reserving happen in one actor turn with no `await` between
/// them, so two submissions can never both be admitted on the same last request. The backend call
/// is the only suspension point; after it the coordinator settles the reservation by id and does
/// not reuse anything it read before the call.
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
    private var records: [DecisionRecord] = []

    /// At most one attempt per tier plus one re-plan after the last failure, so a submission
    /// always ends, whatever the backends do.
    public static let maximumAttempts = InferenceTier.allCases.count + 1

    /// - Parameters:
    ///   - consent: the user's saved answer about paid escalation, restored at launch.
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

    public func setConsent(_ consent: ExternalConsent) { self.consent = consent }

    /// Feeds a quota report the app obtained outside a task (for example at launch).
    public func observePrivateCloud(_ status: QuotaStatus) {
        privateCloud.advance(to: clock())
        privateCloud.observe(status)
    }

    public func status() -> CoordinatorStatus {
        advanceLedgers(to: clock())
        return CoordinatorStatus(privateCloud: privateCloud.snapshot, external: external.snapshot,
                                 consent: consent, unavailableUntil: unavailableUntil, records: records)
    }

    /// What `submit` would decide right now, without running or reserving anything.
    public func preview(_ task: InferenceTask) -> Plan {
        let now = clock()
        advanceLedgers(to: now)
        return planner.plan(task, context: context(at: now))
    }

    public func submit(_ task: InferenceTask) async -> SubmissionResult {
        var lastError: String?
        for _ in 0..<Self.maximumAttempts {
            if Task.isCancelled {
                record(task, evaluations: [], .cancelled)
                return .cancelled
            }
            let now = clock()
            advanceLedgers(to: now)
            let plan = planner.plan(task, context: context(at: now))

            let assignment: TierAssignment
            switch plan.decision {
            case .run(let chosen):
                assignment = chosen
            case .askConsent(let candidate):
                record(task, evaluations: plan.evaluations, .askedConsent(tier: candidate.tier))
                return .needsConsent(candidate)
            case .deferUntil(let date):
                record(task, evaluations: plan.evaluations, .deferred(until: date))
                return .deferred(until: date)
            case .refuse(let reason):
                if reason == .noEligibleTier, let lastError {
                    // Every tier that could take it has just failed: report the failure, not a
                    // policy refusal.
                    record(task, evaluations: plan.evaluations, .failed(lastError: lastError))
                    return .failed(lastError: lastError)
                }
                record(task, evaluations: plan.evaluations, .refused(reason))
                return .refused(reason)
            }

            // Reserve in the same actor turn as the plan: nothing can run in between.
            let reservation = makeReservationID()
            switch reserve(assignment, for: task.taskClass, id: reservation) {
            case .reserved:
                break
            case .refused(let refusal):
                // Unreachable while plan and reserve read the same ledger in one turn; kept so a
                // future change that breaks that cannot overspend silently.
                let message = "reservation refused: \(refusal)"
                record(task, evaluations: plan.evaluations, .failed(lastError: message))
                return .failed(lastError: message)
            }

            guard let backend = backends[assignment.tier] else {
                settle(assignment.tier, reservation, charging: nil)
                coolDown(assignment.tier, now: now)
                lastError = "no backend configured for \(assignment.tier)"
                record(task, evaluations: plan.evaluations, .fellBack(from: assignment.tier, reason: "no backend"))
                continue
            }

            do {
                let outcome = try await backend.perform(task, as: assignment)
                // Suspension point above: other submissions may have run. Settle by id only.
                settle(assignment.tier, reservation, charging: outcome.meteredRequests)
                if assignment.tier == .privateCloud, let status = outcome.quotaStatus {
                    privateCloud.observe(status)
                }
                record(task, evaluations: plan.evaluations,
                       .completed(tier: assignment.tier, meteredRequests: outcome.meteredRequests))
                return .completed(tier: assignment.tier, outcome: outcome)
            } catch is CancellationError {
                settle(assignment.tier, reservation, charging: nil)
                record(task, evaluations: plan.evaluations, .cancelled)
                return .cancelled
            } catch BackendFailure.quotaLimitReached(let status) {
                settle(assignment.tier, reservation, charging: nil)
                exhaust(assignment.tier, reported: status, needed: assignment.estimate.requests)
                lastError = "quota limit reached on \(assignment.tier)"
                record(task, evaluations: plan.evaluations,
                       .fellBack(from: assignment.tier, reason: "provider reported quota limit reached"))
            } catch {
                settle(assignment.tier, reservation, charging: nil)
                coolDown(assignment.tier, now: clock())
                lastError = String(describing: error)
                record(task, evaluations: plan.evaluations,
                       .fellBack(from: assignment.tier, reason: String(describing: error)))
            }
        }
        let message = lastError ?? "attempt limit reached"
        record(task, evaluations: [], .failed(lastError: message))
        return .failed(lastError: message)
    }

    // MARK: - Ledger plumbing (actor-isolated, synchronous)

    private func context(at now: Date) -> PlanningContext {
        PlanningContext(privateCloud: privateCloud.snapshot, external: external.snapshot,
                        consent: consent, unavailableUntil: unavailableUntil, now: now)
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

    private func reserve(_ assignment: TierAssignment, for taskClass: TaskClass,
                         id: ReservationID) -> ReservationResult {
        switch assignment.tier {
        case .onDevice: .reserved
        case .privateCloud: privateCloud.reserve(assignment.estimate.requests, for: taskClass, id: id)
        case .externalAPI: external.reserve(assignment.estimate.requests, for: taskClass, id: id)
        }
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

    /// The provider refused for quota. With a report, adopt its count: the refusal may only mean
    /// "not enough for this task", and smaller tasks can still use what is left. Without one, or
    /// if the report still shows room for the refused task (the provider contradicting itself),
    /// treat the period as spent so the same tier is not retried in a loop.
    private func exhaust(_ tier: InferenceTier, reported status: QuotaStatus?, needed: Int) {
        switch tier {
        case .onDevice:
            break
        case .privateCloud:
            if let status { privateCloud.observe(status) }
            if status == nil || privateCloud.snapshot.headroom >= needed {
                privateCloud.markExhausted()
            }
        case .externalAPI:
            external.markExhausted()
        }
    }

    private func coolDown(_ tier: InferenceTier, now: Date) {
        unavailableUntil[tier] = now.addingTimeInterval(cooldown)
    }

    private func record(_ task: InferenceTask, evaluations: [TierEvaluation], _ outcome: DecisionRecord.Outcome) {
        nextRecord &+= 1
        records.append(DecisionRecord(id: nextRecord, taskID: task.id, feature: task.feature,
                                      at: clock(), evaluations: evaluations, outcome: outcome))
        if records.count > recordCapacity {
            records.removeFirst(records.count - recordCapacity)
        }
    }
}
