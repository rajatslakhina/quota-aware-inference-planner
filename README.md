# QuotaPlanner — five cloud requests a day

**A quota-aware, three-tier inference planner for an iOS AI feature: on-device model → Apple Private Cloud Compute → a paid third-party API, routed by data policy, eval scores, context size and a daily request budget that background work cannot drain.**

With iOS 27.3, Apple's Private Cloud Compute (PCC) model for third-party apps comes with a daily request limit, and the framework throws `quotaLimitReached` once it is spent ([Apple: Adding server-side intelligence with Private Cloud Compute](https://developer.apple.com/documentation/foundationmodels/adding-server-side-intelligence-with-private-cloud-compute.md)). An analysis of iOS 27.3 beta 2 puts the standard allowance for third-party apps at **5 metered requests per device per day**; a single task can need several requests, and the allowance resets around midnight ([Notebookcheck, 27 Nov 2026](https://www.notebookcheck.net/iOS-27-3-beta-reveals-how-Apple-s-daily-Siri-AI-usage-limits-work.1461666.0.html)). Treat that like a free API and three things go wrong on day one:

1. A background summarizer spends the allowance at 7 a.m. and the user's first real question at 9 a.m. gets "limit reached".
2. A long document is split into four requests, the third one is refused, and the work done by the first two is thrown away.
3. Two features check "is there quota left?" at the same moment, both see one request, and both spend it.

QuotaPlanner makes the allowance a budget the app plans around. Before a task starts it is priced (how many requests, on which tier), routed to the cheapest tier that is allowed and good enough, and **every request it needs is reserved up front**. The numbers above are configuration, not assumptions baked into the code: the allowance, reserve, context sizes and quality bars are all parameters.

> **Demo app:** (added after the companion repo is pushed — see below)

## Why this matters

Who gets the scarce cloud requests is a product decision, and today it is usually made by accident: whichever code path happens to run first. An engineering lead needs that decision written down as policy that every feature team goes through, and needs to be able to answer "why did this run on the paid API?" from a log rather than from a guess. QuotaPlanner is that policy layer:

- **One place decides.** Feature code describes a task (tokens, class, data policy, needs reasoning); it never picks a model.
- **Every decision is explained.** Each tier the planner looks at gets a reason (`dataPolicy`, `qualityBelowThreshold(0.55, 0.80)`, `interactiveReserve(needed: 1, available: 0)`, …). The coordinator keeps a bounded audit log of plans and outcomes.
- **Quality gates come from evals, not vibes.** A tier is used for a feature only if that feature's offline eval score on that tier meets the feature's bar. A tier with no score is never used.

## How it works

```
InferenceTask ──► TierPlanner (pure) ──► Plan ──► InferenceCoordinator (actor)
 tokens, class,    for each tier, in order:         │  reserve every request (same actor turn as the plan)
 data policy,      data policy · cool-down ·        │  await backend.perform(...)   ← only suspension point
 reasoning         reasoning · eval score ·          │  commit the provider's count, or release
                   context fit / chunking ·          │  on "limit reached": adopt the provider's count,
                   budget · consent                  │     re-plan (bounded attempts)
                                                     ▼
                                     completed · needsConsent · deferred · refused · failed
```

| Type | Role |
|---|---|
| `InferenceTask` | What the work is: feature, `TaskClass` (`.interactive` / `.background`), input and output tokens, `needsReasoning`, `DataPolicy` (`.onDeviceOnly`, `.appleOnly`, `.anyProvider`). |
| `PlannerConfiguration`, `TierCapability`, `QualityGate` | Context size, reasoning and chunking support per tier; eval scores and thresholds per feature. `.standard(quality:)` uses 4K / 32K / 200K contexts. |
| `TierPlanner` | Pure function from task + `PlanningContext` to a `Plan`: a `PlanDecision` plus one `TierEvaluation` per tier it looked at. Also `estimate(_:on:instructionTokens:)`: single request, or map-reduce (N map requests + 1 reduce). |
| `QuotaLedger` | The budget: two-phase (`reserve` → `commit(actual:)` / `release`), an interactive reserve, reconciliation with provider reports (`observe`), resets (`advance`, `ResetSchedule`). Used twice: once for PCC requests, once as the app's own daily cap on the paid API. |
| `QuotaInvariants` | Checks one admission against the ledger's promises. Used by the property tests, which also run it against deliberately broken ledgers. |
| `InferenceCoordinator` | Actor that plans, reserves, calls the app's `InferenceBackend` for the tier, settles, falls back, cools failed tiers down, and records `DecisionRecord`s. |
| `QuotaPlannerUI` | `QuotaGauge`, `PlanTraceView` and a complete `QuotaPlannerDashboard` (SwiftUI). |

The decision rules, in the order the planner applies them:

1. Try tiers cheapest first: on device, then PCC, then the external API. Pick the first that passes every gate.
2. Skip a tier the task's `DataPolicy` forbids, one cooling down after a failure, one that cannot reason when the task needs it, and one whose eval score for the feature is missing or below the bar.
3. Skip a tier the task does not fit. On device means one request (the eval scores were measured single-pass). PCC and the external API may chunk: map requests over input slices plus one reduce request that must itself fit.
4. On PCC, admit only if **all** the requests fit what this task class may use. Background work may not take the last `interactiveReserve` requests.
5. The external API is for interactive work only (configurable), needs the user's consent, and has its own daily cap.
6. If nothing ran: ask for consent if the paid tier would work; otherwise defer background work to the reset if it will fit then, or refuse with the reason (quota spent until a given time, or the task is bigger than any single day allows).

## Design decisions and trade-offs

**Reserve before the call, settle after it.** Planning and reserving happen in one actor turn with no `await` between them, and the backend call is the only suspension point. Rejected: checking the balance and charging on completion, which lets every concurrent submission see the same last request. `testConcurrentSubmissionsNeverSpendMoreThanTheAllowance` holds twenty overlapping submissions against an allowance of five and requires exactly five on PCC; the mutation check removes the reservation and that test fails.

**All-or-nothing for chunked work.** A 4-request task waits (or escalates) even when 3 requests are free. Rejected: starting and hoping, which wastes the first chunks when a later one is refused. The cost is some idle quota late in the day; a smaller task can still use it.

**An interactive reserve, not a priority queue.** The budget is per day, not per second, so there is nothing to queue for: what matters is that background work cannot spend the last requests. A floor is one comparison and easy to test. Rejected: weighted fair queueing, which solves a throughput problem this budget does not have.

**The provider's count wins.** The ledger's count is an estimate between reports. A report for the current period can only raise the count (another process on the device may have spent quota; a lagging report must not refund it), a report for a later period is adopted whole, and a report for an earlier period is ignored. A "limit reached" refusal that carries a count is adopted as-is, so a smaller task can still use what is left; one without a count, or one whose count contradicts the refusal, marks the period spent so the same tier is not retried in a loop.

**Cheapest passing tier, not best tier.** If the on-device score clears the bar, the task runs on device even when PCC scores higher. Raising a feature's bar is how a team says "this one deserves the cloud". Rejected: always taking the best score, which spends quota on tasks the device already does well enough.

**Paid escalation is explicit.** Consent is a three-state value (`notAsked`, `granted`, `denied`); `notAsked` produces a `needsConsent` result the UI turns into a button, never a silent charge. The cap is a second `QuotaLedger`, so the same tested accounting guards money.

**The planner is a pure function.** No clock, no I/O: every decision in the tests is a table lookup with no mocks. State lives in the actor.

## Honest limits

- **This library calls no model.** It does not import FoundationModels or any third-party SDK. The app writes one `InferenceBackend` adapter per tier; the PCC numbers above come from a beta-period analysis and may change. The demo uses simulated backends.
- **Apple reports a state, not a count.** Apple's `QuotaUsage` says below / approaching / reached, with a reset date that can be empty. A PCC adapter maps `quotaLimitReached` to `BackendFailure.quotaLimitReached(nil)` (the coordinator then treats the day as spent) and can only report a `QuotaStatus` when it has a count. Between reports, the ledger's own count of what this app spent is the estimate.
- **Context sizes are defaults.** Apple documents 4–8K on device and 32K on PCC; `.standard` uses 4K on device to stay on the safe side. Pass your own `TierCapability` values.
- **Token counts are the caller's estimates.** The planner prices what it is told. The ledger charges what the backend reports (`meteredRequests`), so an underestimate shows up as an overcharge, not as an overrun of the reservation check. Headroom never goes negative.
- **One reduce level only.** If the map outputs do not fit one reduce request, the task does not fit that tier.
- **The ledger lives in memory, in one process.** It does not persist across launches, and quota spent by an extension or another app is only seen through provider reports. Feed one at launch with `observePrivateCloud(_:)` if your provider offers it.
- **A failed call is released, not charged.** If the provider charged for a failed request, the ledger learns it at the next report.
- **A reservation open at the reset is charged to the new period** (conservative: the provider may count it in either).
- **Cool-down is a fixed interval** (default 60 s), not exponential backoff, and the external cap counts requests, not money.

## Verification

- **66 XCTest tests**, passing locally with a clean build (`rm -rf .build`, then `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors`, Xcode 27.3 / Swift 6.4.4, Swift 6 language mode).
- **Property tests:** 200 seeded runs × 150 random reserve / commit / release / observe / advance operations against `QuotaLedger` find no invariant violation. The same harness, run against three deliberately broken ledgers (one ignores in-flight reservations, one has no interactive reserve, one refuses everything), must find the violation each was built to have.
- **Mutation check:** `scripts/mutation-test.py` applies 32 mutants to the library, one at a time (dropping the reservation, charging the estimate, ignoring the reserve, off-by-one boundaries, a blind invariant checker, …) and requires the test suite to fail for every one. Locally: 32 of 32 killed.
- **CI** (`.github/workflows/ci.yml`, `macos-26`): build and test with warnings as errors; build both modules for the iOS Simulator; run the mutation check.

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/quota-aware-inference-planner.git", from: "1.0.0")
```

```swift
import QuotaPlanner

let coordinator = InferenceCoordinator(
    configuration: .standard(quality: myEvalResults),
    privateCloud: QuotaLedger(allowance: 5, interactiveReserve: 1,
                              schedule: .dailyMidnight(in: .current), now: .now),
    external: QuotaLedger(allowance: 20, interactiveReserve: 0,
                          schedule: .dailyMidnight(in: .current), now: .now),
    backends: [.onDevice: OnDeviceAdapter(), .privateCloud: PCCAdapter(), .externalAPI: ClaudeAdapter()])

switch await coordinator.submit(task) {
case .completed(let tier, let outcome): show(outcome.output, from: tier)
case .needsConsent(let assignment):     askToUsePaidTier(assignment)
case .deferred(let date):               scheduleBackgroundRetry(at: date)
case .refused(let reason):              explain(reason)
case .failed, .cancelled:               break
}
```

Requires iOS 17 / macOS 14 and Swift 6 tools. MIT licensed.
