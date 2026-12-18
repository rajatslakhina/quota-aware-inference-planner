import Foundation

/// Where a task can run, cheapest and most private first. The planner tries tiers in this order
/// and picks the first one that passes every gate.
public enum InferenceTier: Int, Sendable, CaseIterable, Comparable, CustomStringConvertible {
    /// The on-device model: free, private, small context, no metering.
    case onDevice = 0
    /// Apple Private Cloud Compute: larger context and reasoning, metered against a daily
    /// per-device allowance.
    case privateCloud = 1
    /// A third-party model API (for example Claude): paid, needs the user's opt-in, capped per day
    /// by the app's own budget.
    case externalAPI = 2

    public static func < (lhs: InferenceTier, rhs: InferenceTier) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .onDevice: "On device"
        case .privateCloud: "Private Cloud Compute"
        case .externalAPI: "External API"
        }
    }
}

/// Who is waiting for the result. Interactive work has a person looking at a spinner; background
/// work (summaries, prefetch, indexing) does not, so it may wait for tomorrow's quota.
public enum TaskClass: Sendable, Hashable, CaseIterable, CustomStringConvertible {
    case interactive
    case background

    public var description: String {
        switch self {
        case .interactive: "interactive"
        case .background: "background"
        }
    }
}

/// Where the task's data may go. Set per feature by whoever owns its privacy review. There is no
/// default: a feature that never had a review cannot silently send data to a third party.
public enum DataPolicy: Sendable, Hashable {
    /// Never leaves the device.
    case onDeviceOnly
    /// The device or Apple's Private Cloud Compute, never a third party.
    case appleOnly
    /// Any tier, including a third-party API. Reaching that tier still needs the user's consent,
    /// which covers both the cost and sending the task's data to that provider.
    case anyProvider

    public func permits(_ tier: InferenceTier) -> Bool {
        switch (self, tier) {
        case (_, .onDevice): true
        case (.onDeviceOnly, _): false
        case (.appleOnly, .privateCloud): true
        case (.appleOnly, .externalAPI): false
        case (.anyProvider, _): true
        }
    }
}

/// A product feature, the unit that quality evaluations and quota reports are keyed by.
public struct FeatureID: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

/// One piece of model work, described before it starts so the planner can price it.
///
/// Token counts are the caller's estimates. Negative values are clamped to zero at init, so no
/// later arithmetic sees them.
public struct InferenceTask: Sendable, Hashable, Identifiable {
    public let id: String
    public let feature: FeatureID
    public let taskClass: TaskClass
    public let inputTokens: Int
    public let outputTokens: Int
    public let needsReasoning: Bool
    public let dataPolicy: DataPolicy

    public init(
        id: String,
        feature: FeatureID,
        taskClass: TaskClass,
        inputTokens: Int,
        outputTokens: Int,
        needsReasoning: Bool = false,
        dataPolicy: DataPolicy
    ) {
        self.id = id
        self.feature = feature
        self.taskClass = taskClass
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.needsReasoning = needsReasoning
        self.dataPolicy = dataPolicy
    }
}

/// What one tier can do in a single request.
public struct TierCapability: Sendable, Equatable {
    /// Tokens one request can hold: instructions, input and output together.
    public let contextTokens: Int
    public let supportsReasoning: Bool
    /// Whether input that does not fit one request may be split into map requests plus one reduce
    /// request. Off for the on-device tier: the quality scores were measured on single-pass runs.
    public let supportsChunking: Bool

    public init(contextTokens: Int, supportsReasoning: Bool, supportsChunking: Bool) {
        self.contextTokens = max(0, contextTokens)
        self.supportsReasoning = supportsReasoning
        self.supportsChunking = supportsChunking
    }
}

/// Offline evaluation results: how well each tier does each feature, and the score a tier must
/// reach before the planner will route that feature to it.
///
/// A tier with no score for a feature is never chosen for it: an unevaluated route is an
/// unreviewed route. NaN and infinite scores count as missing.
public struct QualityGate: Sendable {
    public enum Verdict: Sendable, Equatable {
        case passes(score: Double)
        case below(score: Double, threshold: Double)
        case unevaluated
    }

    private let scores: [FeatureID: [InferenceTier: Double]]
    private let thresholds: [FeatureID: Double]

    public init(scores: [FeatureID: [InferenceTier: Double]], thresholds: [FeatureID: Double]) {
        self.scores = scores
        self.thresholds = thresholds
    }

    public func verdict(for feature: FeatureID, on tier: InferenceTier) -> Verdict {
        guard let score = scores[feature]?[tier], score.isFinite,
              let threshold = thresholds[feature], threshold.isFinite else { return .unevaluated }
        return score >= threshold ? .passes(score: score) : .below(score: score, threshold: threshold)
    }
}

/// Everything the planner knows that does not change from task to task.
public struct PlannerConfiguration: Sendable {
    public var capabilities: [InferenceTier: TierCapability]
    public var quality: QualityGate
    /// Instruction tokens repeated in every request, including each map request of a chunked task.
    public var instructionTokens: Int
    /// Task classes that may escalate to the paid external tier. Background work defaults to
    /// waiting for quota rather than spending money nobody is waiting on.
    public var externalAllowedFor: Set<TaskClass>

    public init(
        capabilities: [InferenceTier: TierCapability],
        quality: QualityGate,
        instructionTokens: Int,
        externalAllowedFor: Set<TaskClass>
    ) {
        self.capabilities = capabilities
        self.quality = quality
        self.instructionTokens = max(0, instructionTokens)
        self.externalAllowedFor = externalAllowedFor
    }

    /// Placeholder context sizes: 4K on device and 32K on Private Cloud Compute (Apple documents
    /// 4–8K and 32K), 200K on the external API (an assumption). Replace them with the numbers
    /// your SDK versions document; these defaults may change in a minor release.
    public static func standard(quality: QualityGate) -> PlannerConfiguration {
        PlannerConfiguration(
            capabilities: [
                .onDevice: TierCapability(contextTokens: 4_096, supportsReasoning: false, supportsChunking: false),
                .privateCloud: TierCapability(contextTokens: 32_768, supportsReasoning: true, supportsChunking: true),
                .externalAPI: TierCapability(contextTokens: 200_000, supportsReasoning: true, supportsChunking: true),
            ],
            quality: quality,
            instructionTokens: 512,
            externalAllowedFor: [.interactive])
    }
}
