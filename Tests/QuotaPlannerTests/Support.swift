import Foundation
@testable import QuotaPlanner

/// A clock tests move by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

/// Deterministic generator (SplitMix64) so a failing property run can be replayed from its seed.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum Fixture {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let day: TimeInterval = 86_400

    static let rewrite: FeatureID = "Rewrite note"
    static let longDocument: FeatureID = "Analyze contract"
    static let research: FeatureID = "Deep research"
    static let digest: FeatureID = "Inbox digest"

    static let quality = QualityGate(
        scores: [
            rewrite: [.onDevice: 0.86, .privateCloud: 0.91, .externalAPI: 0.93],
            longDocument: [.onDevice: 0.55, .privateCloud: 0.88, .externalAPI: 0.92],
            research: [.privateCloud: 0.81, .externalAPI: 0.90],
            digest: [.onDevice: 0.62, .privateCloud: 0.84, .externalAPI: 0.88],
        ],
        thresholds: [rewrite: 0.80, longDocument: 0.80, research: 0.80, digest: 0.80])

    static var configuration: PlannerConfiguration { .standard(quality: quality) }

    static func ledger(allowance: Int = 5, reserve: Int = 1, now: Date = start) -> QuotaLedger {
        QuotaLedger(allowance: allowance, interactiveReserve: reserve,
                    schedule: .every(day, from: start), now: now)
    }

    static func task(_ id: String, _ feature: FeatureID, _ taskClass: TaskClass = .interactive,
                     input: Int, output: Int = 500, reasoning: Bool = false,
                     policy: DataPolicy = .anyProvider) -> InferenceTask {
        InferenceTask(id: id, feature: feature, taskClass: taskClass, inputTokens: input,
                      outputTokens: output, needsReasoning: reasoning, dataPolicy: policy)
    }

    static func context(privateCloud: QuotaLedger = ledger(), external: QuotaLedger = ledger(allowance: 20, reserve: 0),
                        consent: ExternalConsent = .notAsked, unavailable: [InferenceTier: Date] = [:],
                        now: Date = start) -> PlanningContext {
        PlanningContext(privateCloud: privateCloud.snapshot, external: external.snapshot, consent: consent,
                        unavailableUntil: unavailable, now: now)
    }
}

/// A backend whose behaviour each test scripts.
actor ScriptedBackend: InferenceBackend {
    enum Step: Sendable {
        case succeed(meteredRequests: Int?, status: QuotaStatus?)
        case fail(any Error & Sendable)
        case hangUntilCancelled
        /// Waits until the test calls `release()`, then behaves like `then`.
        case waitForRelease(then: Outcome)
    }

    enum Outcome: Sendable {
        case succeed
        case fail(any Error & Sendable)
    }

    private var steps: [Step]
    private let fallback: Step
    private let delay: Duration
    private(set) var calls = 0
    private(set) var inFlight = 0
    private(set) var maximumInFlight = 0
    private var released = false
    private var gateOpen = false
    private let holdUntilInFlight: Int?

    /// `steps` are used in order; once exhausted, every call uses `fallback`.
    /// - Parameter holdUntilInFlight: each call waits (up to 5 s) until this many calls are in
    ///   flight at once, so a test can prove its calls overlapped without depending on timing.
    init(steps: [Step] = [], fallback: Step = .succeed(meteredRequests: nil, status: nil), delay: Duration = .zero,
         holdUntilInFlight: Int? = nil) {
        self.steps = steps
        self.fallback = fallback
        self.delay = delay
        self.holdUntilInFlight = holdUntilInFlight
    }

    func release() { released = true }

    nonisolated func perform(_ task: InferenceTask, as assignment: TierAssignment) async throws -> InferenceOutcome {
        try await run(assignment)
    }

    private func run(_ assignment: TierAssignment) async throws -> InferenceOutcome {
        calls += 1
        inFlight += 1
        maximumInFlight = max(maximumInFlight, inFlight)
        defer { inFlight -= 1 }
        let step = steps.isEmpty ? fallback : steps.removeFirst()
        if delay > .zero { try await Task.sleep(for: delay) }
        if let target = holdUntilInFlight {
            let deadline = ContinuousClock.now + .seconds(5)
            // Once the target is reached the gate stays open, so callers that leave first do not
            // close it again on the ones still waiting.
            if inFlight >= target { gateOpen = true }
            while !gateOpen, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        switch step {
        case .succeed(let metered, let status):
            let charged = assignment.tier == .onDevice ? 0 : (metered ?? assignment.estimate.requests)
            return InferenceOutcome(output: "ok", meteredRequests: charged, quotaStatus: status)
        case .fail(let error):
            throw error
        case .hangUntilCancelled:
            while true { try await Task.sleep(for: .seconds(60)) }
        case .waitForRelease(let then):
            // Deliberately ignores cancellation, like a backend that only notices it late.
            while !released {
                try? await Task.sleep(for: .milliseconds(5))
                await Task.yield()
            }
            switch then {
            case .succeed:
                let charged = assignment.tier == .onDevice ? 0 : assignment.estimate.requests
                return InferenceOutcome(output: "ok", meteredRequests: charged)
            case .fail(let error):
                throw error
            }
        }
    }
}

struct TestFailure: Error, Sendable, CustomStringConvertible {
    let description: String
}
