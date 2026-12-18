import XCTest
@testable import QuotaPlanner

final class TierPlannerTests: XCTestCase {
    private let planner = TierPlanner(configuration: Fixture.configuration)

    private func spent(_ used: Int, allowance: Int = 5, reserve: Int = 1) -> QuotaLedger {
        var ledger = Fixture.ledger(allowance: allowance, reserve: reserve)
        if used > 0 {
            _ = ledger.reserve(used, for: .interactive, id: ReservationID(999))
            ledger.commit(ReservationID(999), actual: used)
        }
        return ledger
    }

    private func skip(_ plan: Plan, _ tier: InferenceTier) -> SkipReason? {
        for evaluation in plan.evaluations where evaluation.tier == tier {
            if case .skipped(let reason) = evaluation.outcome { return reason }
        }
        return nil
    }

    func testShortInteractiveTaskRunsOnDevice() {
        let plan = planner.plan(Fixture.task("t", Fixture.rewrite, input: 800), context: Fixture.context())
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .onDevice, estimate: RequestEstimate(requests: 1, chunks: 1))))
        XCTAssertEqual(plan.evaluations.count, 1, "tiers after the chosen one are not evaluated")
    }

    func testLongDocumentGoesToPrivateCloudChunked() {
        let plan = planner.plan(Fixture.task("t", Fixture.longDocument, input: 50_000, output: 1_000), context: Fixture.context())
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .privateCloud, estimate: RequestEstimate(requests: 3, chunks: 2))))
        XCTAssertEqual(skip(plan, .onDevice), .qualityBelowThreshold(score: 0.55, threshold: 0.80))
    }

    func testOnDeviceIsSkippedForContextWhenQualityWouldPass() {
        let plan = planner.plan(Fixture.task("t", Fixture.rewrite, input: 5_000), context: Fixture.context())
        XCTAssertEqual(skip(plan, .onDevice), .contextTooLarge(neededTokens: 6_012, limit: 4_096))
        var negative = Fixture.configuration
        negative.instructionTokens = -10_000
        let clamped = TierPlanner(configuration: negative).plan(Fixture.task("t", Fixture.rewrite, input: 5_000), context: Fixture.context())
        XCTAssertEqual(skip(clamped, .onDevice), .contextTooLarge(neededTokens: 5_500, limit: 4_096),
                       "instructions set negative after init count as zero in the reason")
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .privateCloud, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testReasoningTaskSkipsTheOnDeviceTier() {
        let plan = planner.plan(Fixture.task("t", Fixture.rewrite, input: 300, reasoning: true), context: Fixture.context())
        XCTAssertEqual(skip(plan, .onDevice), .reasoningUnsupported)
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .privateCloud, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testUnevaluatedTierIsNeverChosen() {
        let plan = planner.plan(Fixture.task("t", Fixture.research, input: 300), context: Fixture.context())
        XCTAssertEqual(skip(plan, .onDevice), .unevaluated)
        let unknown = planner.plan(Fixture.task("t", "Unreviewed feature", input: 300), context: Fixture.context())
        XCTAssertEqual(unknown.decision, .refuse(.noEligibleTier))
    }

    func testScoreExactlyAtTheThresholdPasses() {
        let gate = QualityGate(scores: ["f": [.onDevice: 0.8]], thresholds: ["f": 0.8])
        XCTAssertEqual(gate.verdict(for: "f", on: .onDevice), .passes(score: 0.8))
        let nanGate = QualityGate(scores: ["f": [.onDevice: .nan]], thresholds: ["f": 0.8])
        XCTAssertEqual(nanGate.verdict(for: "f", on: .onDevice), .unevaluated)
        let nanThreshold = QualityGate(scores: ["f": [.onDevice: 0.9]], thresholds: ["f": .nan])
        XCTAssertEqual(nanThreshold.verdict(for: "f", on: .onDevice), .unevaluated)
    }

    func testAppleOnlyDataNeverReachesTheExternalTier() {
        let plan = planner.plan(Fixture.task("t", Fixture.longDocument, input: 50_000, policy: .appleOnly),
                                context: Fixture.context(privateCloud: spent(5), consent: .granted))
        XCTAssertEqual(skip(plan, .externalAPI), .dataPolicy)
        XCTAssertEqual(plan.decision, .refuse(.quotaInsufficient(needed: 3, available: 0,
                                                                 resetDate: Fixture.start.addingTimeInterval(Fixture.day))))
    }

    func testOnDeviceOnlyDataThatDoesNotFitIsRefused() {
        let plan = planner.plan(Fixture.task("t", Fixture.rewrite, input: 9_000, policy: .onDeviceOnly), context: Fixture.context())
        XCTAssertEqual(skip(plan, .privateCloud), .dataPolicy)
        XCTAssertEqual(plan.decision, .refuse(.noEligibleTier))
    }

    func testBackgroundTaskDefersInsteadOfTakingTheInteractiveReserve() {
        // 4 of 5 used, 1 kept for interactive work.
        let plan = planner.plan(Fixture.task("t", Fixture.digest, .background, input: 9_000),
                                context: Fixture.context(privateCloud: spent(4)))
        XCTAssertEqual(skip(plan, .privateCloud), .interactiveReserve(needed: 1, available: 0))
        XCTAssertEqual(skip(plan, .externalAPI), .taskClassNotAllowed)
        XCTAssertEqual(plan.decision, .deferUntil(Fixture.start.addingTimeInterval(Fixture.day)))
    }

    func testInteractiveTaskMayUseTheReserve() {
        let plan = planner.plan(Fixture.task("t", Fixture.digest, input: 9_000), context: Fixture.context(privateCloud: spent(4)))
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .privateCloud, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testBackgroundTaskLargerThanItsDailyCeilingIsRefusedNotDeferred() {
        // 150_000 tokens cost 6 requests on PCC; background can never have more than 5 - 1 = 4.
        let task = Fixture.task("t", Fixture.longDocument, .background, input: 150_000, output: 1_000)
        let plan = planner.plan(task, context: Fixture.context())
        XCTAssertEqual(plan.decision, .refuse(.exceedsDailyAllowance(needed: 6, allowance: 4)))
    }

    func testBackgroundTaskThatFitsTheCeilingIsDeferred() {
        // 4 requests is exactly the background ceiling (5 - 1): defer, do not refuse.
        let task = Fixture.task("t", Fixture.longDocument, .background, input: 90_000, output: 1_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(2)))
        XCTAssertEqual(skip(plan, .privateCloud), .quotaInsufficient(needed: 4, available: 2))
        XCTAssertEqual(plan.decision, .deferUntil(Fixture.start.addingTimeInterval(Fixture.day)))
    }

    func testExhaustedInteractiveTaskAsksForConsentBeforeEscalating() {
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(5)))
        XCTAssertEqual(skip(plan, .privateCloud), .quotaInsufficient(needed: 3, available: 0))
        XCTAssertEqual(plan.decision, .askConsent(TierAssignment(tier: .externalAPI, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testGrantedConsentEscalatesAndDeniedConsentRefuses() {
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let granted = planner.plan(task, context: Fixture.context(privateCloud: spent(5), consent: .granted))
        XCTAssertEqual(granted.decision, .run(TierAssignment(tier: .externalAPI, estimate: RequestEstimate(requests: 1, chunks: 1))))
        let denied = planner.plan(task, context: Fixture.context(privateCloud: spent(5), consent: .denied))
        XCTAssertEqual(skip(denied, .externalAPI), .consentDenied)
        XCTAssertEqual(denied.decision, .refuse(.quotaInsufficient(needed: 3, available: 0,
                                                                   resetDate: Fixture.start.addingTimeInterval(Fixture.day))))
    }

    func testExternalCapThatExactlyCoversTheTaskAdmitsIt() {
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(5), external: Fixture.ledger(allowance: 1, reserve: 0),
                                                               consent: .granted))
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .externalAPI, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testSpentExternalCapAsTheOnlyPassingTierIsReportedAsNoEligibleTier() {
        // Only the PCC budget is priced into the refusal; a spent external cap is a plain skip.
        let gate = QualityGate(scores: ["f": [.externalAPI: 0.9]], thresholds: ["f": 0.8])
        let onlyExternal = TierPlanner(configuration: .standard(quality: gate))
        var cap = Fixture.ledger(allowance: 1, reserve: 0)
        _ = cap.reserve(1, for: .interactive, id: ReservationID(1))
        let task = Fixture.task("t", "f", input: 300)
        let plan = onlyExternal.plan(task, context: Fixture.context(external: cap, consent: .granted))
        XCTAssertEqual(plan.decision, .refuse(.noEligibleTier))
    }

    func testExternalDailyCapIsEnforced() {
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        var cap = Fixture.ledger(allowance: 1, reserve: 0)
        _ = cap.reserve(1, for: .interactive, id: ReservationID(1))
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(5), external: cap, consent: .granted))
        XCTAssertEqual(skip(plan, .externalAPI), .dailyCapReached(needed: 1, available: 0))
    }

    func testTierInCoolDownIsSkippedUntilItEnds() {
        let task = Fixture.task("t", Fixture.rewrite, input: 300)
        let until = Fixture.start.addingTimeInterval(30)
        let cooling = planner.plan(task, context: Fixture.context(unavailable: [.onDevice: until]))
        XCTAssertEqual(skip(cooling, .onDevice), .unavailable(until: until))
        let recovered = planner.plan(task, context: Fixture.context(unavailable: [.onDevice: until], now: until))
        XCTAssertEqual(recovered.decision, .run(TierAssignment(tier: .onDevice, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testRefusalReportsTheRequestsThatAreLeftWhenSomeAre() {
        // 2 left, the contract needs 3, consent denied: say "only 2 left", not "used up".
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(3), consent: .denied))
        XCTAssertEqual(plan.decision, .refuse(.quotaInsufficient(needed: 3, available: 2,
                                                                 resetDate: Fixture.start.addingTimeInterval(Fixture.day))))
    }

    func testBackgroundTaskDefersUntilACoolDownEndsInsteadOfBeingRefused() {
        let until = Fixture.start.addingTimeInterval(30)
        let plan = planner.plan(Fixture.task("t", Fixture.digest, .background, input: 9_000),
                                context: Fixture.context(unavailable: [.privateCloud: until]))
        XCTAssertEqual(skip(plan, .privateCloud), .unavailable(until: until))
        XCTAssertEqual(plan.decision, .deferUntil(until))
    }

    func testBackgroundTaskWaitsForTheResetWhenItComesBeforeTheCoolDownEnds() {
        let cooling = Fixture.start.addingTimeInterval(2 * Fixture.day)
        let plan = planner.plan(Fixture.task("t", Fixture.digest, .background, input: 9_000),
                                context: Fixture.context(unavailable: [.privateCloud: cooling]))
        XCTAssertEqual(plan.decision, .deferUntil(Fixture.start.addingTimeInterval(Fixture.day)))
    }

    func testInteractiveTaskWhoseOnlyTierIsCoolingDownSaysWhenItRecovers() {
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.research, input: 300, policy: .appleOnly)
        let plan = planner.plan(task, context: Fixture.context(unavailable: [.privateCloud: until]))
        XCTAssertEqual(plan.decision, .refuse(.temporarilyUnavailable(until: until)))
    }

    func testInteractiveTaskIsToldTheEarliestRecoveryWhenSeveralTiersAreCoolingDown() {
        let soon = Fixture.start.addingTimeInterval(30)
        let later = Fixture.start.addingTimeInterval(90)
        let task = Fixture.task("t", Fixture.research, input: 300)
        let plan = planner.plan(task, context: Fixture.context(consent: .granted,
                                                               unavailable: [.privateCloud: later, .externalAPI: soon]))
        XCTAssertEqual(plan.decision, .refuse(.temporarilyUnavailable(until: soon)))
    }

    func testCoolDownIsReportedOnlyForATierThatWouldOtherwiseBeEligible() {
        // On device fails the quality bar for the contract; its cool-down must not make the task wait.
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.longDocument, .background, input: 50_000, policy: .onDeviceOnly)
        let plan = planner.plan(task, context: Fixture.context(unavailable: [.onDevice: until]))
        XCTAssertEqual(skip(plan, .onDevice), .qualityBelowThreshold(score: 0.55, threshold: 0.80))
        XCTAssertEqual(plan.decision, .refuse(.noEligibleTier))
    }

    func testBackgroundTaskThatCanNeverFitIsRefusedEvenWhileTiersCoolDown() {
        // 6 requests; background may never have more than 4. Neither PCC's nor the external
        // API's cool-down (a tier background work may not use) should turn that into a wait.
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.longDocument, .background, input: 150_000, output: 1_000)
        let externalCooling = planner.plan(task, context: Fixture.context(unavailable: [.externalAPI: until]))
        XCTAssertEqual(skip(externalCooling, .externalAPI), .taskClassNotAllowed)
        XCTAssertEqual(externalCooling.decision, .refuse(.exceedsDailyAllowance(needed: 6, allowance: 4)))
        let cloudCooling = planner.plan(task, context: Fixture.context(unavailable: [.privateCloud: until]))
        XCTAssertEqual(skip(cloudCooling, .privateCloud), .quotaInsufficient(needed: 6, available: 4))
        XCTAssertEqual(cloudCooling.decision, .refuse(.exceedsDailyAllowance(needed: 6, allowance: 4)))
    }

    func testInteractiveTaskPrefersARecoveringTierOverAQuotaRefusal() {
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(5), consent: .granted,
                                                               unavailable: [.externalAPI: until]))
        XCTAssertEqual(skip(plan, .privateCloud), .quotaInsufficient(needed: 3, available: 0))
        XCTAssertEqual(plan.decision, .refuse(.temporarilyUnavailable(until: until)))
    }

    func testCoolDownOnATierTheUserRefusedIsNotReportedAsRecovering() {
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(5), consent: .denied,
                                                               unavailable: [.externalAPI: until]))
        XCTAssertEqual(skip(plan, .externalAPI), .consentDenied)
        XCTAssertEqual(plan.decision, .refuse(.quotaInsufficient(needed: 3, available: 0,
                                                                 resetDate: Fixture.start.addingTimeInterval(Fixture.day))))
    }

    func testBackgroundTaskWithNoQuotaWaitsForTheResetNotForACoolDown() {
        // PCC is cooling down and also has no room for background work: waking at the end of the
        // cool-down would only defer again.
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.digest, .background, input: 9_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(4), unavailable: [.privateCloud: until]))
        XCTAssertEqual(skip(plan, .privateCloud), .interactiveReserve(needed: 1, available: 0))
        XCTAssertEqual(plan.decision, .deferUntil(Fixture.start.addingTimeInterval(Fixture.day)))
    }

    func testCoolingExternalTierStillAwaitingConsentIsReportedAsRecovering() {
        // The user is asked once the tier has recovered, not while it would fail anyway.
        let until = Fixture.start.addingTimeInterval(30)
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(5), consent: .notAsked,
                                                               unavailable: [.externalAPI: until]))
        XCTAssertEqual(skip(plan, .externalAPI), .unavailable(until: until))
        XCTAssertEqual(plan.decision, .refuse(.temporarilyUnavailable(until: until)))
    }

    func testTaskNeedingExactlyTheWholeAllowanceCanRunAfterTheReset() {
        // Allowance 3, all spent, the contract needs 3: refuse for today, not "never fits".
        let task = Fixture.task("t", Fixture.longDocument, input: 50_000, policy: .appleOnly)
        let plan = planner.plan(task, context: Fixture.context(privateCloud: spent(3, allowance: 3, reserve: 0)))
        XCTAssertEqual(plan.decision, .refuse(.quotaInsufficient(needed: 3, available: 0,
                                                                 resetDate: Fixture.start.addingTimeInterval(Fixture.day))))
    }

    func testInteractiveTaskLargerThanTheWholeAllowanceSaysSo() {
        let task = Fixture.task("t", Fixture.longDocument, input: 150_000, output: 1_000, policy: .appleOnly)
        let plan = planner.plan(task, context: Fixture.context())
        XCTAssertEqual(plan.decision, .refuse(.exceedsDailyAllowance(needed: 6, allowance: 5)))
    }

    func testMissingCapabilityIsSkippedAsNotConfigured() {
        var configuration = Fixture.configuration
        configuration.capabilities[.onDevice] = nil
        let plan = TierPlanner(configuration: configuration).plan(Fixture.task("t", Fixture.rewrite, input: 300), context: Fixture.context())
        XCTAssertEqual(skip(plan, .onDevice), .notConfigured)
    }
}
