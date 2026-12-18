import XCTest
@testable import QuotaPlanner

final class SaturatingTests: XCTestCase {
    func testAddClampsAtBothEnds() {
        XCTAssertEqual(Saturating.add(Int.max, 1), Int.max)
        XCTAssertEqual(Saturating.add(Int.min, -1), Int.min)
        XCTAssertEqual(Saturating.add(2, 3), 5)
    }

    func testSubtractClampsAtBothEnds() {
        XCTAssertEqual(Saturating.subtract(Int.min, 1), Int.min)
        XCTAssertEqual(Saturating.subtract(Int.max, -1), Int.max)
        XCTAssertEqual(Saturating.subtract(2, 5), -3)
    }

    func testMultiplyClampsWithTheSignOfTheTrueProduct() {
        XCTAssertEqual(Saturating.multiply(Int.max, 2), Int.max)
        XCTAssertEqual(Saturating.multiply(Int.min, 2), Int.min)
        XCTAssertEqual(Saturating.multiply(Int.min, -1), Int.max)
        XCTAssertEqual(Saturating.multiply(-3, 4), -12)
        XCTAssertEqual(Saturating.multiply(Int.max, -2), Int.min)
    }

    func testCeilDivideRoundsUpAndRefusesNonPositiveDenominators() {
        XCTAssertEqual(Saturating.ceilDivide(10, by: 5), 2)
        XCTAssertEqual(Saturating.ceilDivide(11, by: 5), 3)
        XCTAssertEqual(Saturating.ceilDivide(0, by: 5), 0)
        XCTAssertEqual(Saturating.ceilDivide(1, by: 3), 1)
        XCTAssertEqual(Saturating.ceilDivide(5, by: 1), 5)
        XCTAssertEqual(Saturating.ceilDivide(-7, by: 5), 0)
        XCTAssertEqual(Saturating.ceilDivide(Int.max, by: 1), Int.max)
        XCTAssertEqual(Saturating.ceilDivide(Int.max, by: 2), Int.max / 2 + 1)
        XCTAssertNil(Saturating.ceilDivide(5, by: 0))
        XCTAssertNil(Saturating.ceilDivide(5, by: -1))
    }
}

final class RequestEstimateTests: XCTestCase {
    private let cloud = TierCapability(contextTokens: 32_768, supportsReasoning: true, supportsChunking: true)
    private let device = TierCapability(contextTokens: 4_096, supportsReasoning: false, supportsChunking: false)

    func testTaskThatExactlyFillsTheContextIsOneRequest() {
        // 3_584 input + 0 output + 512 instructions = 4_096 exactly.
        let task = Fixture.task("t", Fixture.rewrite, input: 3_584, output: 0)
        XCTAssertEqual(TierPlanner.estimate(task, on: device, instructionTokens: 512),
                       RequestEstimate(requests: 1, chunks: 1))
    }

    func testOneTokenOverTheContextDoesNotFitATierThatCannotChunk() {
        let task = Fixture.task("t", Fixture.rewrite, input: 3_585, output: 0)
        XCTAssertNil(TierPlanner.estimate(task, on: device, instructionTokens: 512))
    }

    func testLongInputIsChunkedIntoMapRequestsPlusOneReduce() {
        // Slice = 32_768 - 1_000 - 512 = 31_256 tokens; 70_000 tokens need 3 slices.
        let task = Fixture.task("t", Fixture.longDocument, input: 70_000, output: 1_000)
        XCTAssertEqual(TierPlanner.estimate(task, on: cloud, instructionTokens: 512),
                       RequestEstimate(requests: 4, chunks: 3))
    }

    func testTaskWhoseReduceStepCannotFitIsRejected() {
        // Output 16_000 leaves a slice of 16_256; 40_000 tokens need 3 maps whose 48_000 tokens of
        // output cannot fit one reduce request.
        let task = Fixture.task("t", Fixture.longDocument, input: 40_000, output: 16_000)
        XCTAssertNil(TierPlanner.estimate(task, on: cloud, instructionTokens: 512))
    }

    func testOutputThatLeavesNoRoomForInputIsRejectedInsteadOfDividingByZero() {
        // 32_256 output + 512 instructions fill the 32_768 context exactly: the input slice is 0.
        let task = Fixture.task("t", Fixture.longDocument, input: 100_000, output: 32_256)
        XCTAssertNil(TierPlanner.estimate(task, on: cloud, instructionTokens: 512))
        let larger = Fixture.task("t", Fixture.longDocument, input: 100_000, output: 40_000)
        XCTAssertNil(TierPlanner.estimate(larger, on: cloud, instructionTokens: 512))
    }

    func testReduceStepThatExactlyFillsTheContextFits() {
        // Context 1_000, no instructions, output 250: slices of 750, so 2_250 tokens need 3 maps,
        // and the reduce request holds 3 × 250 + 250 = 1_000 tokens exactly.
        let small = TierCapability(contextTokens: 1_000, supportsReasoning: true, supportsChunking: true)
        let task = Fixture.task("t", Fixture.longDocument, input: 2_250, output: 250)
        XCTAssertEqual(TierPlanner.estimate(task, on: small, instructionTokens: 0), RequestEstimate(requests: 4, chunks: 3))
    }

    func testSliceSizeIsWhatTheEstimateChunksBy() {
        let task = Fixture.task("t", Fixture.longDocument, input: 100_000, output: 500)
        let slice = TierPlanner.sliceTokens(for: task, on: cloud, instructionTokens: 0)
        XCTAssertEqual(slice, cloud.contextTokens - 500)
        XCTAssertEqual(TierPlanner.sliceTokens(for: task, on: cloud, instructionTokens: -5_000), cloud.contextTokens - 500,
                       "negative instructions count as zero")
        let chunks = TierPlanner.estimate(task, on: cloud, instructionTokens: 0)?.chunks
        XCTAssertEqual(chunks, Saturating.ceilDivide(100_000, by: cloud.contextTokens - 500))
        let full = Fixture.task("f", Fixture.longDocument, input: 10, output: cloud.contextTokens)
        XCTAssertNil(TierPlanner.sliceTokens(for: full, on: cloud, instructionTokens: 0), "no room left for input")
        let oneLeft = Fixture.task("o", Fixture.longDocument, input: 10, output: cloud.contextTokens - 1)
        XCTAssertEqual(TierPlanner.sliceTokens(for: oneLeft, on: cloud, instructionTokens: 0), 1)
    }

    func testNegativeInstructionTokensCountAsZero() {
        let task = Fixture.task("t", Fixture.longDocument, input: 100_000, output: 500)
        XCTAssertEqual(TierPlanner.estimate(task, on: cloud, instructionTokens: -50_000),
                       TierPlanner.estimate(task, on: cloud, instructionTokens: 0))
        // Just over one request's context: negative instructions must not make it fit in one.
        let nearlyOne = Fixture.task("n", Fixture.longDocument, input: cloud.contextTokens, output: 500)
        XCTAssertEqual(TierPlanner.estimate(nearlyOne, on: cloud, instructionTokens: -5_000),
                       TierPlanner.estimate(nearlyOne, on: cloud, instructionTokens: 0))
    }

    func testExtremeTokenCountsSaturateInsteadOfTrapping() {
        let task = Fixture.task("t", Fixture.longDocument, input: Int.max, output: 0)
        let estimate = TierPlanner.estimate(task, on: cloud, instructionTokens: Int.max)
        XCTAssertNil(estimate, "instructions alone exceed the context")
        let noOverhead = TierPlanner.estimate(task, on: cloud, instructionTokens: 0)
        XCTAssertEqual(noOverhead?.requests, Saturating.add(Int.max / 32_768 + 1, 1))
    }

    func testNegativeTokenCountsAreClampedAtInit() {
        let task = InferenceTask(id: "t", feature: Fixture.rewrite, taskClass: .interactive,
                                 inputTokens: -10, outputTokens: -10, dataPolicy: .appleOnly)
        XCTAssertEqual(task.inputTokens, 0)
        XCTAssertEqual(task.outputTokens, 0)
    }
}
