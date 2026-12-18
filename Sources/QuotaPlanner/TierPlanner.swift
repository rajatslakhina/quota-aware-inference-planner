import Foundation

/// How many requests a task costs on one tier.
public struct RequestEstimate: Sendable, Equatable {
    /// Requests the provider will meter: 1 for a single pass; map requests plus one reduce
    /// request for a chunked task.
    public let requests: Int
    /// Map requests (1 for a single pass).
    public let chunks: Int
}

/// The tier a task will run on and what it is expected to cost there.
public struct TierAssignment: Sendable, Equatable {
    public let tier: InferenceTier
    public let estimate: RequestEstimate
}

/// Why the planner passed over a tier. Every skipped tier carries one, so the UI and the audit
/// log can say *why* a task went where it went.
public enum SkipReason: Sendable, Equatable {
    case notConfigured
    case dataPolicy
    case unavailable(until: Date)
    case reasoningUnsupported
    case qualityBelowThreshold(score: Double, threshold: Double)
    case unevaluated
    /// `neededTokens` is the single-request size; the tier could not take it in one request and
    /// could not chunk it either.
    case contextTooLarge(neededTokens: Int, limit: Int)
    case quotaInsufficient(needed: Int, available: Int)
    /// The quota has room, but only inside the interactive reserve, and this is background work.
    case interactiveReserve(needed: Int, available: Int)
    /// This task class may not use the paid tier.
    case taskClassNotAllowed
    case consentDenied
    /// The tier would work, but the user has not been asked yet.
    case consentNotAsked
    case dailyCapReached(needed: Int, available: Int)
}

public struct TierEvaluation: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case selected(TierAssignment)
        case skipped(SkipReason)
    }

    public let tier: InferenceTier
    public let outcome: Outcome
}

public enum RefusalReason: Sendable, Equatable {
    /// Interactive work that needs more cloud requests than are left today (possibly none), and
    /// no other tier will take it. Shown to the user with the reset time; never retried silently.
    case quotaInsufficient(needed: Int, available: Int, resetDate: Date)
    /// Interactive work whose only eligible tiers are cooling down after failures.
    case temporarilyUnavailable(until: Date)
    /// The task costs more requests than this task class can ever have in one period, so waiting
    /// for the reset would not help.
    case exceedsDailyAllowance(needed: Int, allowance: Int)
    case noEligibleTier
}

public enum PlanDecision: Sendable, Equatable {
    case run(TierAssignment)
    /// The external tier would take it, but only after the user opts in.
    case askConsent(TierAssignment)
    /// Background work that cannot run now but will be able to at this time: after the quota
    /// reset, or when a tier that would take it ends its failure cool-down.
    case deferUntil(Date)
    case refuse(RefusalReason)
}

public struct Plan: Sendable, Equatable {
    public let decision: PlanDecision
    /// One entry per tier the planner looked at, in order. Tiers after the selected one are not
    /// evaluated.
    public let evaluations: [TierEvaluation]
}

public enum ExternalConsent: Sendable, Hashable {
    case notAsked
    case granted
    case denied
}

/// The state the planner reads. A value, so a plan is a pure function of its inputs.
public struct PlanningContext: Sendable {
    public var privateCloud: QuotaSnapshot
    public var external: QuotaSnapshot
    public var consent: ExternalConsent
    /// Tiers in a failure cool-down, and until when. A tier is only reported as cooling down if
    /// it would otherwise pass the data-policy, reasoning, quality and context gates.
    public var unavailableUntil: [InferenceTier: Date]
    public var now: Date

    public init(privateCloud: QuotaSnapshot, external: QuotaSnapshot, consent: ExternalConsent,
                unavailableUntil: [InferenceTier: Date] = [:], now: Date) {
        self.privateCloud = privateCloud
        self.external = external
        self.consent = consent
        self.unavailableUntil = unavailableUntil
        self.now = now
    }
}

/// Chooses a tier for a task. Pure: no clock, no I/O, no shared state.
///
/// Policy, in order: the cheapest tier that the data policy allows, that can reason if the task
/// needs it, whose evaluated quality passes the feature's threshold, whose context fits (chunking
/// where the tier allows it), that is not cooling down, and that the budget can pay for in full.
/// The coordinator never starts a task on a metered tier unless the ledger can reserve every
/// request it needs first. (The provider can still refuse part-way if something outside this
/// coordinator spent the same quota; see the README's limits.)
public struct TierPlanner: Sendable {
    public let configuration: PlannerConfiguration

    public init(configuration: PlannerConfiguration) { self.configuration = configuration }

    /// Requests `task` would cost on a tier with `capability`, or nil if it cannot fit.
    ///
    /// Chunked tasks are planned as map-reduce: each map request carries the instructions, a slice
    /// of the input and room for `outputTokens`; one reduce request then reads every map output.
    /// If the reduce request would not fit either, the task does not fit (no multi-level reduce).
    public static func estimate(_ task: InferenceTask, on capability: TierCapability,
                                instructionTokens: Int) -> RequestEstimate? {
        let context = capability.contextTokens
        let overhead = max(0, instructionTokens)
        let single = Saturating.add(Saturating.add(task.inputTokens, task.outputTokens), overhead)
        if single <= context { return RequestEstimate(requests: 1, chunks: 1) }
        guard capability.supportsChunking else { return nil }
        let sliceTokens = Saturating.subtract(Saturating.subtract(context, task.outputTokens), overhead)
        guard sliceTokens > 0, let chunks = Saturating.ceilDivide(task.inputTokens, by: sliceTokens) else {
            return nil
        }
        // Each map output is up to outputTokens; the reduce request reads all of them.
        let reduceInput = Saturating.multiply(chunks, task.outputTokens)
        let reduce = Saturating.add(Saturating.add(reduceInput, task.outputTokens), overhead)
        guard reduce <= context else { return nil }
        return RequestEstimate(requests: Saturating.add(chunks, 1), chunks: chunks)
    }

    public func plan(_ task: InferenceTask, context: PlanningContext) -> Plan {
        var evaluations: [TierEvaluation] = []
        var notes = Notes()

        for tier in InferenceTier.allCases {
            let outcome = evaluate(task, on: tier, context: context, notes: &notes)
            evaluations.append(TierEvaluation(tier: tier, outcome: outcome))
            if case .selected(let assignment) = outcome {
                return Plan(decision: .run(assignment), evaluations: evaluations)
            }
        }

        return Plan(decision: fallbackDecision(for: task, context: context, notes: notes), evaluations: evaluations)
    }

    /// What the tier loop learned besides "no tier selected".
    private struct Notes {
        var consentCandidate: TierAssignment?
        /// Requests PCC would need, if PCC was skipped only for budget.
        var quotaShortfall: Int?
        /// Requests PCC would need, whenever the task passes PCC's policy, quality and fit gates
        /// (whether or not PCC then had the budget or was cooling down).
        var privateCloudRequests: Int?
        /// Tiers that would otherwise have been eligible but are cooling down, and until when.
        var coolingDown: [InferenceTier: Date] = [:]
    }

    /// Requests a task class can ever have from PCC in one period.
    private static func ceiling(for taskClass: TaskClass, quota: QuotaSnapshot) -> Int {
        switch taskClass {
        case .interactive: quota.allowance
        case .background: max(0, Saturating.subtract(quota.allowance, quota.interactiveReserve))
        }
    }

    private func fallbackDecision(for task: InferenceTask, context: PlanningContext, notes: Notes) -> PlanDecision {
        if let candidate = notes.consentCandidate { return .askConsent(candidate) }
        let quota = context.privateCloud
        let ceiling = Self.ceiling(for: task.taskClass, quota: quota)
        // A cooling PCC only matters if this task could ever fit this class's share of a day.
        let privateCloudCanEverTakeIt = notes.privateCloudRequests.map { $0 <= ceiling } ?? false
        let recovering = notes.coolingDown
            .filter { $0.key != .privateCloud || privateCloudCanEverTakeIt }
            .values.min()

        switch task.taskClass {
        case .background:
            // Retry at the earliest time something changes: a cool-down ending, or the reset.
            if let until = recovering { return .deferUntil(min(until, quota.resetDate)) }
            guard let needed = notes.quotaShortfall ?? notes.privateCloudRequests else { return .refuse(.noEligibleTier) }
            // After the reset this task class can have everything except the interactive reserve.
            return needed <= ceiling
                ? .deferUntil(quota.resetDate)
                : .refuse(.exceedsDailyAllowance(needed: needed, allowance: ceiling))
        case .interactive:
            // A tier that recovers in seconds beats "come back after midnight".
            if let until = recovering { return .refuse(.temporarilyUnavailable(until: until)) }
            if let needed = notes.quotaShortfall ?? notes.privateCloudRequests {
                return needed <= ceiling
                    ? .refuse(.quotaInsufficient(needed: needed, available: quota.available(for: .interactive),
                                                 resetDate: quota.resetDate))
                    : .refuse(.exceedsDailyAllowance(needed: needed, allowance: ceiling))
            }
            return .refuse(.noEligibleTier)
        }
    }

    private func evaluate(
        _ task: InferenceTask, on tier: InferenceTier, context: PlanningContext, notes: inout Notes
    ) -> TierEvaluation.Outcome {
        guard let capability = configuration.capabilities[tier] else { return .skipped(.notConfigured) }
        guard task.dataPolicy.permits(tier) else { return .skipped(.dataPolicy) }
        if task.needsReasoning, !capability.supportsReasoning { return .skipped(.reasoningUnsupported) }
        switch configuration.quality.verdict(for: task.feature, on: tier) {
        case .passes: break
        case .below(let score, let threshold): return .skipped(.qualityBelowThreshold(score: score, threshold: threshold))
        case .unevaluated: return .skipped(.unevaluated)
        }
        guard let estimate = Self.estimate(task, on: capability, instructionTokens: configuration.instructionTokens) else {
            let single = Saturating.add(Saturating.add(task.inputTokens, task.outputTokens), configuration.instructionTokens)
            return .skipped(.contextTooLarge(neededTokens: single, limit: capability.contextTokens))
        }
        let assignment = TierAssignment(tier: tier, estimate: estimate)
        if tier == .externalAPI, !configuration.externalAllowedFor.contains(task.taskClass) {
            return .skipped(.taskClassNotAllowed)
        }
        if tier == .privateCloud { notes.privateCloudRequests = estimate.requests }
        if let until = context.unavailableUntil[tier], until > context.now {
            notes.coolingDown[tier] = until
            return .skipped(.unavailable(until: until))
        }

        switch tier {
        case .onDevice:
            return .selected(assignment)
        case .privateCloud:
            let quota = context.privateCloud
            let available = quota.available(for: task.taskClass)
            guard estimate.requests <= available else {
                notes.quotaShortfall = estimate.requests
                if task.taskClass == .background, estimate.requests <= quota.headroom {
                    return .skipped(.interactiveReserve(needed: estimate.requests, available: available))
                }
                return .skipped(.quotaInsufficient(needed: estimate.requests, available: available))
            }
            return .selected(assignment)
        case .externalAPI:
            let available = context.external.available(for: task.taskClass)
            guard estimate.requests <= available else {
                return .skipped(.dailyCapReached(needed: estimate.requests, available: available))
            }
            switch context.consent {
            case .granted: return .selected(assignment)
            case .denied: return .skipped(.consentDenied)
            case .notAsked:
                notes.consentCandidate = assignment
                return .skipped(.consentNotAsked)
            }
        }
    }
}
