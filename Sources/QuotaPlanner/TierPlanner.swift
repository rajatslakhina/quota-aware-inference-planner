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
    /// Interactive work, quota spent, and no other tier will take it. Shown to the user with the
    /// reset time; never retried silently.
    case quotaExhausted(resetDate: Date)
    /// The task costs more requests than this task class can ever have in one period, so waiting
    /// for the reset would not help.
    case exceedsDailyAllowance(needed: Int, allowance: Int)
    case noEligibleTier
}

public enum PlanDecision: Sendable, Equatable {
    case run(TierAssignment)
    /// The external tier would take it, but only after the user opts in.
    case askConsent(TierAssignment)
    /// Background work that fits the next period: run it after the reset instead of now.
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
    /// Tiers in a failure cool-down, and until when.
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
/// Policy, in order: the cheapest tier that the data policy allows, that is not cooling down,
/// that can reason if the task needs it, whose evaluated quality passes the feature's threshold,
/// whose context fits (chunking where the tier allows it), and that the budget can pay for in
/// full. A task is never started on a metered tier unless every request it needs is reserved
/// first: work that would run out of quota half-way is deferred or refused up front.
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
        var consentCandidate: TierAssignment?
        var quotaShortfall: Int?

        for tier in InferenceTier.allCases {
            let outcome = evaluate(task, on: tier, context: context,
                                   consentCandidate: &consentCandidate, quotaShortfall: &quotaShortfall)
            evaluations.append(TierEvaluation(tier: tier, outcome: outcome))
            if case .selected(let assignment) = outcome {
                return Plan(decision: .run(assignment), evaluations: evaluations)
            }
        }

        if let candidate = consentCandidate {
            return Plan(decision: .askConsent(candidate), evaluations: evaluations)
        }
        guard let needed = quotaShortfall else {
            return Plan(decision: .refuse(.noEligibleTier), evaluations: evaluations)
        }
        let quota = context.privateCloud
        switch task.taskClass {
        case .background:
            // After the reset this task class can have everything except the interactive reserve.
            let ceiling = max(0, Saturating.subtract(quota.allowance, quota.interactiveReserve))
            let decision: PlanDecision = needed <= ceiling
                ? .deferUntil(quota.resetDate)
                : .refuse(.exceedsDailyAllowance(needed: needed, allowance: ceiling))
            return Plan(decision: decision, evaluations: evaluations)
        case .interactive:
            let decision: PlanDecision = needed <= quota.allowance
                ? .refuse(.quotaExhausted(resetDate: quota.resetDate))
                : .refuse(.exceedsDailyAllowance(needed: needed, allowance: quota.allowance))
            return Plan(decision: decision, evaluations: evaluations)
        }
    }

    private func evaluate(
        _ task: InferenceTask, on tier: InferenceTier, context: PlanningContext,
        consentCandidate: inout TierAssignment?, quotaShortfall: inout Int?
    ) -> TierEvaluation.Outcome {
        guard let capability = configuration.capabilities[tier] else { return .skipped(.notConfigured) }
        guard task.dataPolicy.permits(tier) else { return .skipped(.dataPolicy) }
        if let until = context.unavailableUntil[tier], until > context.now { return .skipped(.unavailable(until: until)) }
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

        switch tier {
        case .onDevice:
            return .selected(assignment)
        case .privateCloud:
            let quota = context.privateCloud
            let available = quota.available(for: task.taskClass)
            guard estimate.requests <= available else {
                quotaShortfall = estimate.requests
                if task.taskClass == .background, estimate.requests <= quota.headroom {
                    return .skipped(.interactiveReserve(needed: estimate.requests, available: available))
                }
                return .skipped(.quotaInsufficient(needed: estimate.requests, available: available))
            }
            return .selected(assignment)
        case .externalAPI:
            guard configuration.externalAllowedFor.contains(task.taskClass) else { return .skipped(.taskClassNotAllowed) }
            let available = context.external.available(for: task.taskClass)
            guard estimate.requests <= available else {
                return .skipped(.dailyCapReached(needed: estimate.requests, available: available))
            }
            switch context.consent {
            case .granted: return .selected(assignment)
            case .denied: return .skipped(.consentDenied)
            case .notAsked:
                consentCandidate = assignment
                return .skipped(.consentNotAsked)
            }
        }
    }
}
