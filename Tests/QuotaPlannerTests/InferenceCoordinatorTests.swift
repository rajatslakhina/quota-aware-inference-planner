import XCTest
@testable import QuotaPlanner

final class InferenceCoordinatorTests: XCTestCase {
    /// Waits until `backend` has been called, giving up (instead of hanging) if it never is.
    private func waitForFirstCall(_ backend: ScriptedBackend) async -> Bool {
        for _ in 0..<100_000 {
            if await backend.calls > 0 { return true }
            await Task.yield()
        }
        return false
    }

    private func makeCoordinator(
        allowance: Int = 5, reserve: Int = 1, externalCap: Int = 20,
        onDevice: ScriptedBackend = ScriptedBackend(), privateCloud: ScriptedBackend = ScriptedBackend(),
        external: ScriptedBackend = ScriptedBackend(), clock: TestClock = TestClock(Fixture.start),
        recordCapacity: Int = 50, cooldown: TimeInterval = 30
    ) -> InferenceCoordinator {
        InferenceCoordinator(
            configuration: Fixture.configuration,
            privateCloud: Fixture.ledger(allowance: allowance, reserve: reserve),
            external: Fixture.ledger(allowance: externalCap, reserve: 0),
            backends: [.onDevice: onDevice, .privateCloud: privateCloud, .externalAPI: external],
            cooldown: cooldown, recordCapacity: recordCapacity, clock: { clock.now })
    }

    private let longDocument = Fixture.task("doc", Fixture.longDocument, input: 9_000)

    /// Twenty interactive submissions arrive together, each needing one cloud request. The backend
    /// holds the admitted calls open until five are in flight at once, so the five reservations
    /// overlap; the other fifteen find no headroom and ask for consent. Without the reservation,
    /// all twenty would be planned onto Private Cloud Compute.
    func testConcurrentSubmissionsNeverSpendMoreThanTheAllowance() async {
        let cloud = ScriptedBackend(holdUntilInFlight: 5)
        let coordinator = makeCoordinator(allowance: 5, reserve: 0, privateCloud: cloud)
        let results = await withTaskGroup(of: SubmissionResult.self) { group in
            for index in 0..<20 {
                group.addTask { await coordinator.submit(Fixture.task("t\(index)", Fixture.longDocument, input: 9_000)) }
            }
            var all: [SubmissionResult] = []
            for await result in group { all.append(result) }
            return all
        }
        let onCloud = results.filter { if case .completed(.privateCloud, _) = $0 { true } else { false } }.count
        let askedConsent = results.filter { if case .needsConsent = $0 { true } else { false } }.count
        XCTAssertEqual(onCloud, 5)
        XCTAssertEqual(askedConsent, 15)
        let maximumInFlight = await cloud.maximumInFlight
        XCTAssertEqual(maximumInFlight, 5, "the five admitted calls overlapped, so this was a real race")
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.used, 5)
        XCTAssertEqual(status.privateCloud.reserved, 0)
    }

    func testLedgerChargesTheProvidersCountNotTheEstimate() async {
        let cloud = ScriptedBackend(steps: [.succeed(meteredRequests: 3, status: nil)])
        let coordinator = makeCoordinator(privateCloud: cloud)
        let result = await coordinator.submit(longDocument)
        guard case .completed(.privateCloud, let outcome) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(outcome.meteredRequests, 3)
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 3)
    }

    func testProviderQuotaReportReconcilesTheLedger() async {
        let reset = Fixture.start.addingTimeInterval(Fixture.day)
        let cloud = ScriptedBackend(steps: [.succeed(meteredRequests: 1, status: QuotaStatus(used: 4, allowance: 5, resetDate: reset))])
        let coordinator = makeCoordinator(privateCloud: cloud)
        _ = await coordinator.submit(longDocument)
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 4, "another process on the device had spent three; the provider's count wins")
    }

    func testProviderSayingLimitReachedFallsBackOnceAndMarksTheDaySpent() async {
        let cloud = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(nil))])
        let coordinator = makeCoordinator(privateCloud: cloud)
        let result = await coordinator.submit(longDocument)
        XCTAssertEqual(result, .needsConsent(TierAssignment(tier: .externalAPI, estimate: RequestEstimate(requests: 1, chunks: 1))))
        let calls = await cloud.calls
        XCTAssertEqual(calls, 1, "a spent tier is not retried")
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.headroom, 0)
        XCTAssertEqual(status.privateCloud.reserved, 0)
        guard status.records.count == 2 else { return XCTFail("expected 2 records, got \(status.records.count)") }
        XCTAssertEqual(status.records[0].outcome, .fellBack(.quotaLimitReached(on: .privateCloud)))
        XCTAssertEqual(status.records[1].outcome, .askedConsent(tier: .externalAPI))
    }

    func testProviderRefusalWithACountKeepsWhatIsLeftForSmallerTasks() async {
        // Another process spent 3 of 5; this task needs 3, so the provider refuses it, but 2 remain.
        let report = QuotaStatus(used: 3, allowance: 5, resetDate: Fixture.start.addingTimeInterval(Fixture.day))
        let cloud = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(report))])
        let coordinator = makeCoordinator(privateCloud: cloud)
        let contract = Fixture.task("c", Fixture.longDocument, input: 50_000)
        let result = await coordinator.submit(contract)
        XCTAssertEqual(result, .needsConsent(TierAssignment(tier: .externalAPI, estimate: RequestEstimate(requests: 1, chunks: 1))))
        let headroom = await coordinator.status().privateCloud.headroom
        XCTAssertEqual(headroom, 2)
        let small = await coordinator.submit(Fixture.task("s", Fixture.rewrite, input: 300, reasoning: true))
        guard case .completed(.privateCloud, _) = small else { return XCTFail("\(small)") }
    }

    func testProviderRefusalThatContradictsItsOwnCountStillStopsRetries() async {
        // The report says 0 used, yet the provider refused: do not believe the room it reports.
        let report = QuotaStatus(used: 0, allowance: 5, resetDate: Fixture.start.addingTimeInterval(Fixture.day))
        let cloud = ScriptedBackend(fallback: .fail(BackendFailure.quotaLimitReached(report)))
        let coordinator = makeCoordinator(privateCloud: cloud)
        _ = await coordinator.submit(longDocument)
        let calls = await cloud.calls
        XCTAssertEqual(calls, 1)
        let headroom = await coordinator.status().privateCloud.headroom
        XCTAssertEqual(headroom, 0)
    }

    func testProviderRefusalWhoseCountLeavesExactlyEnoughRoomStillStopsRetries() async {
        // The report leaves 1 request and the task needs 1, yet the provider refused it: the
        // report contradicts the refusal, so the period is treated as spent.
        let report = QuotaStatus(used: 4, allowance: 5, resetDate: Fixture.start.addingTimeInterval(Fixture.day))
        let cloud = ScriptedBackend(fallback: .fail(BackendFailure.quotaLimitReached(report)))
        let coordinator = makeCoordinator(privateCloud: cloud)
        _ = await coordinator.submit(longDocument)
        let calls = await cloud.calls
        XCTAssertEqual(calls, 1)
        let headroom = await coordinator.status().privateCloud.headroom
        XCTAssertEqual(headroom, 0)
    }

    func testProviderFiguresNeverRewriteTheAppsOwnExternalCap() async {
        // A third-party provider reports its own monthly limit with a refusal and with a success.
        let monthEnd = Fixture.start.addingTimeInterval(20 * Fixture.day)
        let providerLimits = QuotaStatus(used: 3, allowance: 1_000, resetDate: monthEnd)
        let external = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(providerLimits)),
                                               .succeed(meteredRequests: 1, status: providerLimits)])
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(allowance: 0, reserve: 0, externalCap: 20, external: external, clock: clock)
        _ = await coordinator.submit(longDocument, allowExternalOnce: true)
        clock.advance(by: 60)
        _ = await coordinator.submit(longDocument, allowExternalOnce: true)
        let cap = await coordinator.status().external
        XCTAssertEqual(cap.allowance, 20, "the cap is the app's setting")
        XCTAssertEqual(cap.resetDate, Fixture.start.addingTimeInterval(Fixture.day), "and so is its daily period")
        XCTAssertEqual(cap.used, 1)
    }

    func testProviderCountForTheSameDayDoesNotChargeTheAppsCap() async {
        // A provider's "used" usually covers the whole API key; even with a matching reset date
        // it must not be loaded into this device's cap.
        let reset = Fixture.start.addingTimeInterval(Fixture.day)
        let external = ScriptedBackend(steps: [.succeed(meteredRequests: 1, status: QuotaStatus(used: 4, allowance: 1_000, resetDate: reset))])
        let coordinator = makeCoordinator(allowance: 0, reserve: 0, externalCap: 20, external: external)
        _ = await coordinator.submit(longDocument, allowExternalOnce: true)
        let cap = await coordinator.status().external
        XCTAssertEqual(cap.used, 1)
        XCTAssertEqual(cap.allowance, 20)
    }

    func testRequestSpanningTheResetIsChargedToTheNewDay() async {
        // Nothing else touches the coordinator while the call is in flight across midnight.
        let clock = TestClock(Fixture.start)
        let cloud = ScriptedBackend(steps: [.waitForRelease(then: .succeed)])
        let coordinator = makeCoordinator(privateCloud: cloud, clock: clock)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        await cloud.release()
        _ = await pending.value
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 1, "the request must be counted on the day it completed, not lost at the reset")
    }

    func testContradictingRefusalWithALaterPeriodStillStopsRetries() async {
        // The refusal's report moves to the next period and shows plenty of room: still a
        // contradiction, so PCC must not be called again.
        let report = QuotaStatus(used: 0, allowance: 5, resetDate: Fixture.start.addingTimeInterval(2 * Fixture.day))
        let cloud = ScriptedBackend(fallback: .fail(BackendFailure.quotaLimitReached(report)))
        let coordinator = makeCoordinator(privateCloud: cloud)
        _ = await coordinator.submit(longDocument)
        let calls = await cloud.calls
        XCTAssertEqual(calls, 1)
        let headroom = await coordinator.status().privateCloud.headroom
        XCTAssertEqual(headroom, 0, "the later period must be marked spent, not merely cooled down")
    }

    func testStandingNeverWinsOverAOneTimeApproval() async {
        let external = ScriptedBackend()
        let coordinator = InferenceCoordinator(
            configuration: Fixture.configuration,
            privateCloud: Fixture.ledger(allowance: 0, reserve: 0), external: Fixture.ledger(allowance: 20, reserve: 0),
            backends: [.externalAPI: external], consent: .denied, clock: { Fixture.start })
        let result = await coordinator.submit(longDocument, allowExternalOnce: true)
        XCTAssertEqual(result, .refused(.exceedsDailyAllowance(needed: 1, allowance: 0)))
        let calls = await external.calls
        XCTAssertEqual(calls, 0, "no data may go to the third party after the user chose Never")
    }

    func testQuotaRefusalAfterAFailureIsReportedAsAQuotaRefusal() async {
        // Apple-only data, PCC refuses for quota: no other tier may take it, so the user is told
        // the quota is spent until the reset, not that the task "failed".
        let cloud = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(nil))])
        let coordinator = makeCoordinator(privateCloud: cloud)
        let task = Fixture.task("a", Fixture.longDocument, input: 9_000, policy: .appleOnly)
        let result = await coordinator.submit(task)
        XCTAssertEqual(result, .refused(.quotaInsufficient(needed: 1, available: 0,
                                                           resetDate: Fixture.start.addingTimeInterval(Fixture.day))))
    }

    func testExpiredCoolDownsDisappearFromTheStatus() async {
        let device = ScriptedBackend(steps: [.fail(TestFailure(description: "x"))])
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(onDevice: device, clock: clock, cooldown: 30)
        _ = await coordinator.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        let cooling = await coordinator.status().unavailableUntil
        XCTAssertEqual(cooling, [.onDevice: Fixture.start.addingTimeInterval(30)])
        clock.advance(by: 30)
        let after = await coordinator.status().unavailableUntil
        XCTAssertEqual(after, [:])
    }

    func testCoolDownAndRecordCapacityAreClamped() async {
        let device = ScriptedBackend(steps: [.fail(TestFailure(description: "x"))])
        let zero = makeCoordinator(onDevice: device, recordCapacity: 0, cooldown: 0)
        _ = await zero.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        let status = await zero.status()
        XCTAssertEqual(status.unavailableUntil[.onDevice], Fixture.start.addingTimeInterval(1), "cool-down is at least one second")
        XCTAssertEqual(status.records.count, 1, "the audit log keeps at least one record")

        let failing = ScriptedBackend(steps: [.fail(TestFailure(description: "x"))])
        let infinite = makeCoordinator(onDevice: failing, cooldown: .infinity)
        _ = await infinite.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        let cooling = await infinite.status().unavailableUntil[.onDevice]
        XCTAssertEqual(cooling, Fixture.start.addingTimeInterval(60), "a non-finite cool-down falls back to 60 s")
    }

    func testFailedTierCoolsDownAndTheNextTierRuns() async {
        let device = ScriptedBackend(steps: [.fail(TestFailure(description: "model assets missing"))])
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(onDevice: device, clock: clock, cooldown: 30)
        let rewrite = Fixture.task("r", Fixture.rewrite, input: 300)
        let first = await coordinator.submit(rewrite)
        guard case .completed(.privateCloud, _) = first else { return XCTFail("\(first)") }

        let second = await coordinator.submit(rewrite)
        guard case .completed(.privateCloud, _) = second else { return XCTFail("still cooling down: \(second)") }

        clock.advance(by: 30)
        let third = await coordinator.submit(rewrite)
        guard case .completed(.onDevice, _) = third else { return XCTFail("cool-down should have ended: \(third)") }
    }

    func testCancellationReleasesTheReservation() async {
        let cloud = ScriptedBackend(fallback: .hangUntilCancelled)
        let coordinator = makeCoordinator(privateCloud: cloud)
        let document = longDocument
        let task = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        let reservedWhileRunning = await coordinator.status().privateCloud.reserved
        XCTAssertEqual(reservedWhileRunning, 1)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.reserved, 0)
        XCTAssertEqual(status.privateCloud.used, 0)
    }

    func testSubmissionEndsWhenEveryTierKeepsFailing() async {
        let failing = ScriptedBackend(fallback: .fail(TestFailure(description: "down")))
        let coordinator = makeCoordinator(onDevice: failing, privateCloud: failing, external: failing)
        await coordinator.setConsent(.granted)
        let result = await coordinator.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        let calls = await failing.calls
        XCTAssertEqual(calls, 3, "one attempt per tier, then every tier is cooling down")
        let records = await coordinator.status().records
        XCTAssertEqual(records.last?.evaluations.count, 3,
                       "the submission ended on a fresh plan that saw all three tiers cooling, not on the attempt limit")
        XCTAssertEqual(result, .failed(.backendError(on: .externalAPI, description: "down")))
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.reserved, 0)
        XCTAssertEqual(status.external.reserved, 0)
    }

    func testDeferredBackgroundWorkCanBeResubmittedAfterTheReset() async {
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(allowance: 2, reserve: 1, clock: clock)
        let digest = Fixture.task("d", Fixture.digest, .background, input: 9_000)
        let first = await coordinator.submit(digest)
        guard case .completed(.privateCloud, _) = first else { return XCTFail("\(first)") }
        let second = await coordinator.submit(digest)
        XCTAssertEqual(second, .deferred(until: Fixture.start.addingTimeInterval(Fixture.day)))
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        let third = await coordinator.submit(digest)
        guard case .completed(.privateCloud, _) = third else { return XCTFail("\(third)") }
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 1, "the new period starts from zero")
    }

    func testConsentPassedAtInitIsUsed() async {
        let coordinator = InferenceCoordinator(
            configuration: Fixture.configuration,
            privateCloud: Fixture.ledger(allowance: 0, reserve: 0), external: Fixture.ledger(allowance: 20, reserve: 0),
            backends: [.externalAPI: ScriptedBackend()], consent: .granted, clock: { Fixture.start })
        let result = await coordinator.submit(longDocument)
        guard case .completed(.externalAPI, _) = result else { return XCTFail("\(result)") }
        let used = await coordinator.status().external.used
        XCTAssertEqual(used, 1)
    }

    func testObserveAfterTheResetIgnoresAReportForTheOldPeriod() async {
        // observe is the first call after midnight: a restored report for yesterday must be
        // ignored, not adopted into a ledger that has not advanced yet.
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(allowance: 5, reserve: 0, clock: clock)
        let oldReset = Fixture.start.addingTimeInterval(Fixture.day)
        clock.set(oldReset)
        await coordinator.observe(QuotaStatus(used: 0, allowance: 9, resetDate: oldReset), for: .privateCloud)
        let allowance = await coordinator.status().privateCloud.allowance
        XCTAssertEqual(allowance, 5)
    }

    func testThePaidCapIsNeverChargedLessThanItReserved() async {
        // An external adapter that reports 0 requests (the third party gives no count) must not
        // refund the reservation, or paid calls would get past the app's cap.
        let external = ScriptedBackend(fallback: .succeed(meteredRequests: 0, status: nil))
        let coordinator = InferenceCoordinator(
            configuration: Fixture.configuration,
            privateCloud: Fixture.ledger(allowance: 0, reserve: 0), external: Fixture.ledger(allowance: 20, reserve: 0),
            backends: [.externalAPI: external], consent: .granted, clock: { Fixture.start })
        _ = await coordinator.submit(longDocument)
        let status = await coordinator.status()
        XCTAssertEqual(status.external.used, 1)
        XCTAssertEqual(status.records.last?.outcome, .completed(tier: .externalAPI, meteredRequests: 1),
                       "the audit log shows what the cap charged, not the adapter's 0")
    }

    private func paidOnlyCoordinator(_ external: ScriptedBackend) async -> InferenceCoordinator {
        let coordinator = makeCoordinator(allowance: 0, reserve: 0, externalCap: 20, external: external)
        await coordinator.setConsent(.granted)
        return coordinator
    }

    func testThePaidCapChargesAnOverchargeInFull() async {
        let external = ScriptedBackend(fallback: .succeed(meteredRequests: 3, status: nil))
        let coordinator = await paidOnlyCoordinator(external)
        _ = await coordinator.submit(longDocument)
        let used = await coordinator.status().external.used
        XCTAssertEqual(used, 3)
    }

    func testAFailedPaidCallIsChargedItsReservation() async {
        // The provider may have billed a call that then failed (a timeout, a dropped connection),
        // and its counts are ignored for the app's cap, so the cap charges the reservation.
        let external = ScriptedBackend(fallback: .fail(TestFailure(description: "timed out")))
        let coordinator = await paidOnlyCoordinator(external)
        _ = await coordinator.submit(longDocument)
        let status = await coordinator.status()
        XCTAssertEqual(status.external.used, 1)
        XCTAssertEqual(status.external.reserved, 0)
    }

    func testACancelledPaidCallIsChargedItsReservation() async {
        let external = ScriptedBackend(fallback: .hangUntilCancelled)
        let coordinator = await paidOnlyCoordinator(external)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(external) else { return XCTFail("the backend was never called") }
        pending.cancel()
        let result = await pending.value
        XCTAssertEqual(result, .cancelled)
        let status = await coordinator.status()
        XCTAssertEqual(status.external.used, 1)
        XCTAssertEqual(status.external.reserved, 0)
    }

    func testAPaidCallCancelledWithTheBackendsOwnErrorIsChargedItsReservation() async {
        let external = ScriptedBackend(steps: [.waitForRelease(then: .fail(TestFailure(description: "URLError.cancelled")))])
        let coordinator = await paidOnlyCoordinator(external)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(external) else { return XCTFail("the backend was never called") }
        pending.cancel()
        await external.release()
        let result = await pending.value
        XCTAssertEqual(result, .cancelled)
        let used = await coordinator.status().external.used
        XCTAssertEqual(used, 1)
    }

    private func paidOnlyCoordinator(_ external: ScriptedBackend, clock: TestClock) async -> InferenceCoordinator {
        let coordinator = makeCoordinator(allowance: 0, reserve: 0, externalCap: 20, external: external, clock: clock)
        await coordinator.setConsent(.granted)
        return coordinator
    }

    func testAFailedPaidCallSpanningTheResetIsChargedToTheNewDay() async {
        let clock = TestClock(Fixture.start)
        let external = ScriptedBackend(steps: [.waitForRelease(then: .fail(TestFailure(description: "timed out")))])
        let coordinator = await paidOnlyCoordinator(external, clock: clock)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(external) else { return XCTFail("the backend was never called") }
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        await external.release()
        _ = await pending.value
        let status = await coordinator.status()
        XCTAssertEqual(status.external.used, 1, "charged to the new day, not wiped by the reset")
        XCTAssertEqual(status.external.reserved, 0)
    }

    func testACancelledPaidCallSpanningTheResetIsChargedToTheNewDay() async {
        let clock = TestClock(Fixture.start)
        let external = ScriptedBackend(fallback: .hangUntilCancelled)
        let coordinator = await paidOnlyCoordinator(external, clock: clock)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(external) else { return XCTFail("the backend was never called") }
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        pending.cancel()
        let result = await pending.value
        XCTAssertEqual(result, .cancelled)
        let used = await coordinator.status().external.used
        XCTAssertEqual(used, 1, "charged to the new day, not wiped by the reset")
    }

    func testAFailedPrivateCloudCallIsReleased() async {
        let cloud = ScriptedBackend(fallback: .fail(TestFailure(description: "timed out")))
        let coordinator = makeCoordinator(allowance: 5, reserve: 0, privateCloud: cloud)
        _ = await coordinator.submit(longDocument)
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.used, 0)
        XCTAssertEqual(status.privateCloud.reserved, 0)
    }

    func testPrivateCloudChargesTheProvidersLowerCount() async {
        // PCC's own count is the truth: a call reported as cheaper than its estimate is charged less.
        let cloud = ScriptedBackend(fallback: .succeed(meteredRequests: 0, status: nil))
        let coordinator = makeCoordinator(allowance: 5, reserve: 0, privateCloud: cloud)
        _ = await coordinator.submit(longDocument)
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 0)
    }

    func testQuotaReportsAreAppliedPerTierAndIgnoredForTheDevice() async {
        let coordinator = makeCoordinator(allowance: 5, reserve: 0, externalCap: 20)
        let reset = Fixture.start.addingTimeInterval(Fixture.day)
        await coordinator.observe(QuotaStatus(used: 7, allowance: 10, resetDate: reset), for: .externalAPI)
        await coordinator.observe(QuotaStatus(used: 2, allowance: 5, resetDate: reset), for: .privateCloud)
        await coordinator.observe(QuotaStatus(used: 9, allowance: 9, resetDate: reset), for: .onDevice)
        let status = await coordinator.status()
        XCTAssertEqual(status.external.used, 7)
        XCTAssertEqual(status.external.allowance, 10)
        XCTAssertEqual(status.privateCloud.used, 2)
        XCTAssertEqual(status.privateCloud.allowance, 5)
    }

    func testPreviewReservesNothing() async {
        let coordinator = makeCoordinator()
        let plan = await coordinator.preview(longDocument)
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .privateCloud, estimate: RequestEstimate(requests: 1, chunks: 1))))
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.reserved, 0)
        XCTAssertEqual(status.records, [])
    }

    func testPreviewSeesTheNewPeriodAfterTheReset() async {
        // preview is the first call after midnight: it must plan against the new day's budget,
        // not yesterday's spent one.
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(allowance: 5, reserve: 0, clock: clock)
        let reset = Fixture.start.addingTimeInterval(Fixture.day)
        await coordinator.observe(QuotaStatus(used: 5, allowance: 5, resetDate: reset), for: .privateCloud)
        clock.set(reset)
        let plan = await coordinator.preview(longDocument)
        XCTAssertEqual(plan.decision, .run(TierAssignment(tier: .privateCloud, estimate: RequestEstimate(requests: 1, chunks: 1))))
    }

    func testPreviewHonoursAOneTimeApprovalButNotOverANever() async {
        let coordinator = makeCoordinator(allowance: 0, reserve: 0)
        let asked = await coordinator.preview(longDocument)
        guard case .askConsent = asked.decision else { return XCTFail("\(asked.decision)") }
        let approved = await coordinator.preview(longDocument, allowExternalOnce: true)
        guard case .run(let assignment) = approved.decision else { return XCTFail("\(approved.decision)") }
        XCTAssertEqual(assignment.tier, .externalAPI)
        await coordinator.setConsent(.denied)
        let denied = await coordinator.preview(longDocument, allowExternalOnce: true)
        guard case .refuse = denied.decision else { return XCTFail("\(denied.decision)") }
        let reserved = await coordinator.status().external.reserved
        XCTAssertEqual(reserved, 0, "a preview reserves nothing")
    }

    func testBackgroundWorkWhoseTierFailedIsDeferredForTheCoolDown() async {
        let cloud = ScriptedBackend(steps: [.fail(TestFailure(description: "down"))])
        let coordinator = makeCoordinator(privateCloud: cloud)
        let digest = Fixture.task("d", Fixture.digest, .background, input: 9_000, policy: .appleOnly)
        let result = await coordinator.submit(digest)
        XCTAssertEqual(result, .deferred(until: Fixture.start.addingTimeInterval(30)),
                       "a failure inside the submission does not turn a background cool-down into .failed")
    }

    func testExternalCapResetsWithTheDay() async {
        let clock = TestClock(Fixture.start)
        let coordinator = makeCoordinator(allowance: 0, reserve: 0, clock: clock)
        await coordinator.setConsent(.granted)
        let result = await coordinator.submit(longDocument)
        guard case .completed(.externalAPI, _) = result else { return XCTFail("\(result)") }
        let spent = await coordinator.status().external.used
        XCTAssertEqual(spent, 1)
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        let afterReset = await coordinator.status().external.used
        XCTAssertEqual(afterReset, 0)
    }

    func testOnDeviceLimitReachedCoolsTheDeviceDownAndFallsBack() async {
        let device = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(nil))])
        let coordinator = makeCoordinator(onDevice: device)
        let result = await coordinator.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        guard case .completed(.privateCloud, _) = result else { return XCTFail("\(result)") }
        let status = await coordinator.status()
        XCTAssertEqual(status.unavailableUntil[.onDevice], Fixture.start.addingTimeInterval(30))
        let calls = await device.calls
        XCTAssertEqual(calls, 1)
    }

    func testRefusalWhoseReportLowersTheAllowanceBelowTheTaskIsARefusalNotAFailure() async {
        let report = QuotaStatus(used: 0, allowance: 2, resetDate: Fixture.start.addingTimeInterval(Fixture.day))
        let cloud = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(report))])
        let coordinator = makeCoordinator(reserve: 0, privateCloud: cloud)
        let contract = Fixture.task("c", Fixture.longDocument, input: 50_000, policy: .appleOnly)
        let result = await coordinator.submit(contract)
        XCTAssertEqual(result, .refused(.exceedsDailyAllowance(needed: 3, allowance: 2)))
    }

    func testOnlyTierFailingAndThenRefusedIsReportedAsTheFailure() async {
        // Only the external API can fit this task. While its call is in flight the user switches
        // consent to "Never"; the call then fails. The re-plan finds no eligible tier, and the
        // caller is told about the failure rather than a policy refusal.
        let external = ScriptedBackend(steps: [.waitForRelease(then: .fail(TestFailure(description: "down")))])
        let coordinator = makeCoordinator(external: external)
        await coordinator.setConsent(.granted)
        let big = Fixture.task("b", Fixture.longDocument, input: 100_000, output: 20_000)
        let pending = Task { await coordinator.submit(big) }
        var spins = 0
        while await external.calls == 0, spins < 100_000 { spins += 1; await Task.yield() }
        guard await external.calls == 1 else {
            let early = await pending.value
            return XCTFail("the external API was never called: \(early)")
        }
        await coordinator.setConsent(.denied)
        await external.release()
        let result = await pending.value
        XCTAssertEqual(result, .failed(.backendError(on: .externalAPI, description: "down")))
    }

    func testBackendsOwnCancellationErrorIsATierFailureNotACancellation() async {
        // The caller is not cancelled; the backend gave up on its own call (e.g. a timeout race).
        let device = ScriptedBackend(steps: [.fail(CancellationError())])
        let coordinator = makeCoordinator(onDevice: device)
        let result = await coordinator.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        guard case .completed(.privateCloud, _) = result else { return XCTFail("\(result)") }
        let status = await coordinator.status()
        XCTAssertEqual(status.unavailableUntil[.onDevice], Fixture.start.addingTimeInterval(30))
    }

    func testNoCountRefusalMarksTheDaySpentEvenWhenLessThanTheTaskIsLeft() async {
        // While the contract's call is held, another task is charged 3 (more than it reserved), so
        // after the contract's reservation is released only 2 of 5 are left. Apple's count-less
        // refusal must still mark the day spent; a smaller task must not be sent to a refusing tier.
        let cloud = ScriptedBackend(steps: [.waitForRelease(then: .fail(BackendFailure.quotaLimitReached(nil))),
                                            .succeed(meteredRequests: 3, status: nil)])
        let coordinator = makeCoordinator(reserve: 0, privateCloud: cloud)
        let contract = Fixture.task("c", Fixture.longDocument, input: 50_000, policy: .appleOnly)
        let pending = Task { await coordinator.submit(contract) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        let research = Fixture.task("q", Fixture.research, input: 300, policy: .appleOnly)
        _ = await coordinator.submit(research)
        await cloud.release()
        _ = await pending.value
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 5)
    }

    func testRefusalFromBeforeTheResetDoesNotSpendTheNewDay() async {
        // The request is made in one period; while it is in flight the clock jumps to the reset
        // and the ledger moves to the new day. The provider then says "limit reached" (no count):
        // only the old day may be marked spent.
        let clock = TestClock(Fixture.start)
        let cloud = ScriptedBackend(steps: [.waitForRelease(then: .fail(BackendFailure.quotaLimitReached(nil)))])
        let coordinator = makeCoordinator(privateCloud: cloud, clock: clock)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        _ = await coordinator.status()
        await cloud.release()
        let result = await pending.value
        guard case .completed(.privateCloud, _) = result else { return XCTFail("new day should still have quota: \(result)") }
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.used, 1)
        XCTAssertEqual(status.privateCloud.headroom, 4)
    }

    func testRefusalAcrossTheResetWithNothingElseTouchingTheCoordinator() async {
        // Same as above, but no status() call advances the ledger while the call is in flight.
        let clock = TestClock(Fixture.start)
        let cloud = ScriptedBackend(steps: [.waitForRelease(then: .fail(BackendFailure.quotaLimitReached(nil)))])
        let coordinator = makeCoordinator(privateCloud: cloud, clock: clock)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        await cloud.release()
        let result = await pending.value
        guard case .completed(.privateCloud, _) = result else { return XCTFail("new day should still have quota: \(result)") }
        let used = await coordinator.status().privateCloud.used
        XCTAssertEqual(used, 1)
    }

    func testRefusalAfterTheResetCarryingANewPeriodReportDoesNotSpendTheNewDay() async {
        // The refusal arrives after midnight with the provider's report for the new period. The
        // coordinator must re-read the clock before comparing periods, or it would treat the
        // refusal as same-day, adopt the new period and mark it spent.
        let clock = TestClock(Fixture.start)
        let report = QuotaStatus(used: 0, allowance: 5, resetDate: Fixture.start.addingTimeInterval(2 * Fixture.day))
        let cloud = ScriptedBackend(steps: [.waitForRelease(then: .fail(BackendFailure.quotaLimitReached(report)))])
        let coordinator = makeCoordinator(privateCloud: cloud, clock: clock)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        clock.set(Fixture.start.addingTimeInterval(Fixture.day))
        await cloud.release()
        let result = await pending.value
        guard case .completed(.privateCloud, _) = result else { return XCTFail("new day should still have quota: \(result)") }
    }

    func testCancellationReportedWithABackendsOwnErrorDoesNotCoolTheTierDown() async {
        let cloud = ScriptedBackend(steps: [.waitForRelease(then: .fail(TestFailure(description: "URLError.cancelled")))])
        let coordinator = makeCoordinator(privateCloud: cloud)
        let document = longDocument
        let pending = Task { await coordinator.submit(document) }
        guard await waitForFirstCall(cloud) else { return XCTFail("the backend was never called") }
        pending.cancel()
        await cloud.release()
        let result = await pending.value
        XCTAssertEqual(result, .cancelled)
        let status = await coordinator.status()
        XCTAssertEqual(status.unavailableUntil, [:])
        XCTAssertEqual(status.privateCloud.reserved, 0)
    }

    func testTaskCancelledBeforeSubmitRunsNothing() async {
        let cloud = ScriptedBackend()
        let coordinator = makeCoordinator(privateCloud: cloud)
        let document = longDocument
        let pending = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.submit(document)
        }
        let result = await pending.value
        XCTAssertEqual(result, .cancelled)
        let calls = await cloud.calls
        XCTAssertEqual(calls, 0)
    }

    func testExternalLimitReachedCoolsTheTierDownWithoutSpendingTheCap() async {
        let external = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(nil))])
        let coordinator = makeCoordinator(allowance: 0, reserve: 0, external: external)
        let result = await coordinator.submit(longDocument, allowExternalOnce: true)
        XCTAssertEqual(result, .failed(.quotaLimitReached(on: .externalAPI)),
                       "the user is told the external API failed, not that PCC is out until midnight")
        let status = await coordinator.status()
        XCTAssertEqual(status.external.used, 0, "a third-party rate limit must not burn the app's daily cap")
        XCTAssertEqual(status.unavailableUntil[.externalAPI], Fixture.start.addingTimeInterval(30))
    }

    func testOneTimeApprovalRunsExternallyWithoutChangingTheStandingAnswer() async {
        let coordinator = makeCoordinator(allowance: 0, reserve: 0)
        let first = await coordinator.submit(longDocument)
        guard case .needsConsent = first else { return XCTFail("\(first)") }
        let approved = await coordinator.submit(longDocument, allowExternalOnce: true)
        guard case .completed(.externalAPI, _) = approved else { return XCTFail("\(approved)") }
        let again = await coordinator.submit(longDocument)
        guard case .needsConsent = again else { return XCTFail("the next task must ask again: \(again)") }
        let consent = await coordinator.status().consent
        XCTAssertEqual(consent, .notAsked)
    }

    func testLatestSubmissionGroupsByCallNotByTask() async {
        // Two digests: the first runs, the second is deferred. They are separate submissions.
        let coordinator = makeCoordinator(allowance: 2, reserve: 1)
        let digest = Fixture.task("d", Fixture.digest, .background, input: 9_000)
        _ = await coordinator.submit(digest)
        _ = await coordinator.submit(digest)
        let latest = await coordinator.status().latestSubmission
        XCTAssertEqual(latest.map(\.outcome), [.deferred(until: Fixture.start.addingTimeInterval(Fixture.day))])

        let cloud = ScriptedBackend(steps: [.fail(BackendFailure.quotaLimitReached(nil))])
        let fallback = makeCoordinator(privateCloud: cloud)
        _ = await fallback.submit(longDocument)
        let fallbackRecords = await fallback.status().latestSubmission
        XCTAssertEqual(fallbackRecords.count, 2, "one fallback and the consent request, from one call")
    }

    func testMissingPrivateCloudBackendReleasesItsReservation() async {
        let coordinator = InferenceCoordinator(
            configuration: Fixture.configuration,
            privateCloud: Fixture.ledger(), external: Fixture.ledger(allowance: 20, reserve: 0),
            backends: [.onDevice: ScriptedBackend()], clock: { Fixture.start })
        let result = await coordinator.submit(longDocument)
        guard case .needsConsent = result else { return XCTFail("\(result)") }
        let status = await coordinator.status()
        XCTAssertEqual(status.privateCloud.reserved, 0)
        XCTAssertEqual(status.privateCloud.used, 0)
        XCTAssertEqual(status.records.first?.outcome, .fellBack(.noBackend(for: .privateCloud)))
    }

    func testMissingBackendFallsBackToTheNextTier() async {
        let coordinator = InferenceCoordinator(
            configuration: Fixture.configuration,
            privateCloud: Fixture.ledger(), external: Fixture.ledger(allowance: 20, reserve: 0),
            backends: [.privateCloud: ScriptedBackend()], clock: { Fixture.start })
        let result = await coordinator.submit(Fixture.task("r", Fixture.rewrite, input: 300))
        guard case .completed(.privateCloud, _) = result else { return XCTFail("\(result)") }
    }

    func testAuditLogKeepsOnlyTheNewestRecords() async {
        let coordinator = makeCoordinator(recordCapacity: 3)
        for index in 0..<5 {
            _ = await coordinator.submit(Fixture.task("r\(index)", Fixture.rewrite, input: 300))
        }
        let records = await coordinator.status().records
        XCTAssertEqual(records.map(\.taskID), ["r2", "r3", "r4"])
    }
}
