import Foundation
import QuotaPlanner

/// Plain-English text for the planner's decisions, so the UI never shows an enum case name.
public extension SkipReason {
    var explanation: String {
        switch self {
        case .notConfigured: "Not configured in this app."
        case .dataPolicy: "This feature's data may not go there."
        case .unavailable(let until): "Cooling down after a failure until \(until.shortTime)."
        case .reasoningUnsupported: "Needs reasoning, which this tier does not do."
        case .qualityBelowThreshold(let score, let threshold):
            "Eval score \(score.formatted(.number.precision(.fractionLength(2)))) is below the \(threshold.formatted(.number.precision(.fractionLength(2)))) bar."
        case .unevaluated: "No eval score for this feature here, so it is not trusted."
        case .contextTooLarge(let needed, let limit): "Needs \(needed.formatted()) tokens; holds \(limit.formatted())."
        case .quotaInsufficient(let needed, let available): "Needs \(needed) cloud \(needed.requestsWord); \(available) available to this task today."
        case .interactiveReserve(let needed, let available):
            "Needs \(needed) cloud \(needed.requestsWord); background work may use \(available). The rest is kept for what you ask next."
        case .taskClassNotAllowed: "This kind of task may not use the paid tier."
        case .consentDenied: "You chose never to use the external API."
        case .consentNotAsked: "Would work, but sends this task's data to a third party and costs money, so it needs your OK."
        case .dailyCapReached(let needed, let available): "Needs \(needed) paid \(needed.requestsWord); the app's cap leaves \(available)."
        }
    }
}

public extension RefusalReason {
    var explanation: String {
        switch self {
        case .quotaInsufficient(let needed, let available, let resetDate):
            available == 0
                ? "No cloud requests are available to this task today (used, in flight or kept for what you ask next). More at \(resetDate.shortDayTime)."
                : "Needs \(needed) cloud \(needed.requestsWord); only \(available) available to this task today. More at \(resetDate.shortDayTime)."
        case .temporarilyUnavailable(let until): "The tiers that could run this are recovering from a failure until \(until.shortTime)."
        case .exceedsDailyAllowance(let needed, let allowance):
            "Needs \(needed) cloud \(needed.requestsWord); at most \(allowance) are available to this kind of task in a day at the current allowance."
        case .noEligibleTier: "No tier can run this task."
        }
    }
}

public extension DecisionRecord.Outcome {
    var explanation: String {
        switch self {
        case .completed(let tier, let requests):
            requests == 0 ? "Ran \(tier.where) (free)." : "Ran \(tier.where), charged \(requests) request\(requests == 1 ? "" : "s")."
        case .fellBack(let failure): "\(failure.explanation); planning again."
        case .askedConsent(let tier): "Asked for your OK to use \(tier.name)."
        case .deferred(let until): "Deferred: can run from \(until.shortDayTime)."
        case .refused(let reason): reason.explanation
        case .cancelled: "Cancelled."
        case .failed(let failure): "Failed: \(failure.explanation)."
        }
    }
}

public extension FailureReason {
    var explanation: String {
        switch self {
        case .quotaLimitReached(let tier): "\(tier.name.capitalizedFirst) refused: quota limit reached"
        case .noBackend(let tier): "No backend is set up for \(tier.name)"
        case .backendError(let tier, let text): "\(tier.name.capitalizedFirst) failed (\(text))"
        case .reservationRefused: "The budget refused a reservation it had just admitted"
        case .attemptLimitReached: "Gave up after the attempt limit"
        }
    }
}

public extension SubmissionResult {
    var explanation: String {
        switch self {
        case .completed(let tier, let outcome):
            outcome.meteredRequests == 0
                ? "Done \(tier.where)."
                : "Done \(tier.where) · \(outcome.meteredRequests) request\(outcome.meteredRequests == 1 ? "" : "s")"
        case .needsConsent(let assignment): "Needs your OK to use \(assignment.tier.name)."
        case .deferred(let until): "Deferred: can run from \(until.shortDayTime)."
        case .refused(let reason): reason.explanation
        case .cancelled: "Cancelled."
        case .failed(let failure): "Failed: \(failure.explanation)."
        }
    }
}

extension InferenceTier {
    /// "on device", "on Private Cloud Compute", "on the external API".
    var `where`: String {
        switch self {
        case .onDevice: "on device"
        case .privateCloud: "on Private Cloud Compute"
        case .externalAPI: "on the external API"
        }
    }

    /// The tier as the object of a sentence: "the external API".
    var name: String {
        switch self {
        case .onDevice: "the on-device model"
        case .privateCloud: "Private Cloud Compute"
        case .externalAPI: "the external API"
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

extension Date {
    var shortTime: String { formatted(date: .omitted, time: .shortened) }
    /// Weekday and time ("Sat, 12:00 AM"), so a reset that has happened is visible on screen.
    var shortDayTime: String { formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
}

extension Int {
    /// "request" for one, "requests" otherwise.
    var requestsWord: String { self == 1 ? "request" : "requests" }
}
