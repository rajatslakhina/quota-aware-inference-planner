# QuotaPlanner — five cloud requests a day

**A quota-aware, three-tier inference planner for an iOS AI feature: on-device model → Apple Private Cloud Compute → a paid third-party API, routed by data policy, eval scores, context size and a daily request budget whose last requests background work cannot reserve.**

<p align="center">
  <img src="docs/demo-asks-before-paying.png" width="280" alt="Demo app: Private Cloud Compute at 0 of 5 left. Analyze contract needs 3 cloud requests, so the app asks before sending it to the external API; each tier shows why it was or was not chosen.">
</p>

A third-party app reportedly gets **5 Private Cloud Compute (PCC) requests a day per device**, and one task can need several. QuotaPlanner budgets them: for the app's own spending it does not start work the budget cannot finish, two features cannot spend the same request, and interactive work keeps a floor (within the limits below). Treat that allowance like a free API and three things go wrong on day one:

1. A background summarizer spends the allowance at 7 a.m. and the user's first real question at 9 a.m. gets "limit reached".
2. A long document needs four requests, the app starts it with two left, the third is refused, and the work done by the first two is thrown away.
3. Two features check "is there quota left?" at the same moment, both see one request, and both spend it.

Where the numbers come from: Apple's PCC model for third-party apps is metered, and the framework throws `quotaLimitReached` once the quota is spent ([Apple: Adding server-side intelligence with Private Cloud Compute](https://developer.apple.com/documentation/foundationmodels/adding-server-side-intelligence-with-private-cloud-compute)). How big that quota is, Apple does not say. An analysis of iOS 27.3 beta 2 by the software researcher pdfu, as reported by Notebookcheck, puts the standard allowance for third-party apps at **5 tokens a day per device**, one token per metered request, raised for users with eligible iCloud+ subscriptions; a single task can need several requests, and the allowance resets around midnight ([Notebookcheck, 27 Nov 2026](https://www.notebookcheck.net/iOS-27-3-beta-reveals-how-Apple-s-daily-Siri-AI-usage-limits-work.1461666.0.html)).

QuotaPlanner makes the allowance a budget the app plans around. Before a task starts it is priced (how many requests, on which tier) and routed to the cheapest tier that is allowed and good enough, and the coordinator **never starts a metered task its ledger cannot reserve in full**.

That prevents failures 2 and 3 for this app's own spending, within one launch (or across launches if the app restores the ledger). For failure 1, the last `interactiveReserve` requests are kept for interactive work; size the reserve to your largest interactive task. Quota spent elsewhere on the device, a backend that charges any task more than it reserved (which can also use up the interactive reserve), and a task whose real size is larger than the token counts it was priced with can still get past these guarantees: see [Honest limits](#honest-limits). The allowance, reserve, context sizes and quality bars are all parameters.

> **Demo app:** (added after the companion repo is pushed)

## Why this matters

Who gets the scarce cloud requests is a product decision. An engineering lead needs it written down as one policy every feature team goes through, with an audit log that answers "why did this run on the paid API?". QuotaPlanner is that policy layer:

- **One place decides.** Feature code describes a task (tokens, class, data policy, needs reasoning); it never picks a model.
- **Every decision is explained.** Each tier the planner looks at gets a reason (`dataPolicy`, `qualityBelowThreshold(score: 0.55, threshold: 0.80)`, `interactiveReserve(needed: 1, available: 0)`, …). The coordinator keeps a bounded audit log of plans and outcomes, grouped by submission.
- **Quality gates come from offline eval scores.** A tier is used for a feature only if that feature's offline eval score on that tier meets the feature's bar. A tier with no score is never used.
- **Privacy fails closed.** Every task must declare a `DataPolicy`; there is no default that lets data reach a third party by omission.

## How it works

```
InferenceTask ──► TierPlanner (pure) ──► Plan ──► InferenceCoordinator (actor)
 tokens, class,    for each tier, in order:         │  reserve every request (same actor turn as the plan)
 data policy,      data policy · reasoning ·         │  await backend.perform(...)   ← only suspension point
 reasoning         eval score · context fit /        │  commit the charge (PCC: provider count; paid: ≥ reservation)
                   chunking · budget (class, cap,    │  on "limit reached": PCC adopts a count or
                   "Never") · cool-down · consent    │     marks the day spent, other tiers cool
                                                     │     down; re-plan (bounded)
                                                     ▼
                                     completed · needsConsent · deferred · refused · failed · cancelled
```

| Type | Role |
|---|---|
| `InferenceTask` | What the work is: feature, `TaskClass` (`.interactive` / `.background`), input and output tokens, `needsReasoning`, and a required `DataPolicy` (`.onDeviceOnly`, `.appleOnly`, `.anyProvider`). |
| `PlannerConfiguration`, `TierCapability`, `QualityGate` | Context size, reasoning and chunking support per tier; eval scores and thresholds per feature. `.standard(quality:)` uses placeholder 4K / 32K / 200K contexts (Apple documents 4–8K on device and 32K on PCC; 200K is an assumption for the external API); these defaults may change in a minor release. |
| `TierPlanner` | Pure function from task + `PlanningContext` to a `Plan`: a `PlanDecision` plus one `TierEvaluation` per tier it looked at. Also `estimate(_:on:instructionTokens:)`: one request, or map-reduce (N map requests + 1 reduce), and `sliceTokens(for:on:instructionTokens:)`, the slice size the app's adapter must split by. |
| `QuotaLedger` | The budget: two-phase (`reserve` → `commit(actual:)` / `release`), an interactive reserve, reconciliation with provider reports (`observe`), resets (`advance`, `ResetSchedule`). Used twice: once for PCC requests, once as the app's own daily cap on the paid API. |
| `QuotaInvariants` | The ledger's promises as a checkable function. The property tests run it against the real ledger and against deliberately broken ones. |
| `InferenceCoordinator` | Actor that plans, reserves, calls the app's `InferenceBackend` for the tier, settles, falls back, cools failed tiers down, and records `DecisionRecord`s (`CoordinatorStatus.latestSubmission` gives one call's records). |
| `QuotaPlannerUI` | `QuotaGauge`, `PlanTraceView` and a complete `QuotaPlannerDashboard` (SwiftUI). |

The decision rules, in the order the planner applies them:

1. Try tiers cheapest first: on device, then PCC, then the external API. Pick the first that passes every gate.
2. Skip a tier with no `TierCapability` configured (`notConfigured`), one the task's `DataPolicy` forbids, one that cannot reason when the task needs it, one whose eval score for the feature is missing or below the bar, and one the task does not fit. In `.standard`, the on-device tier does not chunk, so it means one request (the eval scores were measured single-pass); chunking is set per tier. PCC and the external API may chunk: map requests over input slices plus one reduce request that must itself fit. The planner prices the split; the app's adapter performs it (see the limits).
3. On PCC, admit only if **all** the requests fit what this task class may use. Background work may not reserve the last `interactiveReserve` requests.
4. The external API is for interactive work only (configurable), has its own daily cap, and is skipped if the user chose "Never"; otherwise it needs consent. Consent is either a standing answer or a one-time approval for a single task (`submit(_:allowExternalOnce:)`), and a standing "Never" always wins over a one-time approval; either way it covers both the cost and sending that task's data to the third-party provider.
5. Skip a tier that passes all of the above but is cooling down after a failure; only then ask for consent.
6. If nothing ran, the result depends on why:

| Why nothing ran | Interactive task | Background task |
|---|---|---|
| The external API would work but needs consent | Ask for consent | Ask for consent, only if background work is allowed on the external API (off by default) |
| A tier that passes every gate (budget included, consent not refused) is only cooling down | Told when it recovers | Deferred until it recovers, or the reset if sooner |
| PCC was ruled out only by its budget | Refused with how many requests it needs and how many are left (or that no day is big enough) | Deferred to the reset (refused if no day can ever fit it) |
| Anything else, including a spent external cap as the only passing tier | `noEligibleTier` | `noEligibleTier` |

If a tier already failed during the same `submit` call, the interactive cool-down case and `noEligibleTier` come back as `.failed` with the last failure instead; background work in a cool-down is still deferred.

## Design decisions and trade-offs

**Reserve before the call, settle after it.** Planning and reserving happen in one actor turn with no `await` between them, and the backend call is the only suspension point. After it, the coordinator settles by reservation id and re-reads the ledgers; a refusal that arrives after the midnight reset does not mark the new day spent (a count it carries is still reconciled like any report). Rejected: checking the balance and charging on completion, which lets every concurrent submission see the same last request. `testConcurrentSubmissionsNeverSpendMoreThanTheAllowance` submits twenty tasks at once against an allowance of five; the backend holds the five admitted calls open together, and exactly five run on PCC.

**All-or-nothing for chunked work.** A 4-request task waits (or asks to escalate) even when 3 requests are free. Rejected: starting and hoping, which wastes the first chunks when a later one is refused. The cost is some idle quota late in the day; a smaller task can still use it.

**A floor for interactive work.** The budget is counted per day, with no per-second rate to smooth, so there is nothing to queue for: what matters is that background work cannot reserve the last requests. A floor is one comparison and easy to test. Rejected: weighted fair queueing, which solves a throughput problem this budget does not have.

**The higher count wins.** The ledger's count is an estimate between reports.

- A report for the current period can only raise the count (another process may have spent quota; a lagging report must not refund it). A report for a later period is adopted whole; one for an earlier period is ignored.
- When PCC refuses with a count, the ledger raises its count to the provider's, so a smaller task can still use what is left. When it refuses without one (Apple's framework reports none), or with a count that contradicts the refusal, the period is marked spent so the same tier is not retried in a loop. A refusal made before the reset leaves the new period alone.
- A "limit reached" from the external API is treated as a rate limit: the tier cools down and the app's daily cap is left alone. The cap is the app's own setting, and a third party's figures describe its own limits (often per API key, across all users). So quota reports from the external API are ignored; only `observe(_:for: .externalAPI)` changes the cap.

**The cheapest tier that clears the bar wins.** If the on-device score clears the bar, the task runs on device even when PCC scores higher. Raising a feature's bar is how a team says "this one deserves the cloud". Rejected: always taking the best score, which spends quota on tasks the device already does well enough.

**Escalation is explicit and one-shot by default.** `notAsked` produces a `needsConsent` result; the dashboard turns it into "Allow once", which approves that one task. A standing "always" is a separate setting (in QuotaPlannerUI's `QuotaPlannerDashboard`, which the demo uses, it is one tap on the consent picker, with no confirmation; an app that ships this should confirm it and list the features it releases). The cap is a second `QuotaLedger`, so the same tested accounting caps paid requests, and a paid call is never charged less than it reserved: an adapter that reports fewer requests, or none, cannot refund its way past the cap, and a paid call whose backend throws or is cancelled is charged its reservation, whether or not the provider received it (it may have billed the call, and its counts are ignored for the cap). The exception is `BackendFailure.quotaLimitReached`, which is released, because the provider did not run the call. The standing answer applies to every feature whose policy is `.anyProvider`; it is not per feature.

**The planner is a pure function.** No clock, no I/O: every decision in the tests is a table lookup with no mocks. State lives in the actor.

## Questions you'll ask

- **Isn't this just a rate limiter?** No. A rate limiter spaces requests out over seconds; this is a daily budget shared by features of different value, where the question is *which* task gets a scarce request, whether a multi-request task can finish at all, and when to stop and ask before spending money or sending data elsewhere.
- **Does it work with other providers or models?** Yes. The tiers are on device, a metered cloud and a paid external API; each is an `InferenceBackend` the app writes, so the external tier can be any third-party API and the on-device tier any local model. The quota numbers are configuration.
- **Has it run against Apple's real PCC or a real third-party API?** No. The tests and the demo use simulated backends; the Honest limits below say what an adapter for Apple's framework must do. It has not been exercised on a device with a real quota.
- **What does it cost at runtime?** Planning is a pure function over three tiers with no I/O; the coordinator adds one actor hop per submission. The work you write is one backend adapter per tier and the eval scores per feature.
- **How do I add it?** See [Use it](#use-it) below.

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/quota-aware-inference-planner.git", from: "1.0.39")
```

```swift
import QuotaPlanner

let coordinator = InferenceCoordinator(
    configuration: .standard(quality: myEvalResults),
    privateCloud: QuotaLedger(allowance: 5, interactiveReserve: 1,   // size to your largest interactive task's request count
                              schedule: .dailyMidnight(in: .current), now: .now),
    external: QuotaLedger(allowance: 20, interactiveReserve: 0,
                          schedule: .dailyMidnight(in: .current), now: .now),
    backends: [.onDevice: OnDeviceAdapter(), .privateCloud: PCCAdapter(), .externalAPI: ClaudeAdapter()])

switch await coordinator.submit(task) {
case .completed(let tier, let outcome): show(outcome.output, from: tier)
case .needsConsent(let assignment):     askOnce(assignment)   // then submit(task, allowExternalOnce: true)
case .deferred(let date):               scheduleBackgroundRetry(at: date)
case .refused(let reason):              explain(reason)
case .failed, .cancelled:               break
}
```

Requires Xcode 16 or later (Swift 6 package tools), iOS 17 / macOS 14; tested with Xcode 27.3. MIT licensed.

## Honest limits

**Apple and the provider**

- **This library calls no model.** It does not import FoundationModels or any third-party SDK. The app writes one `InferenceBackend` adapter per tier; the PCC numbers above come from a beta-period analysis and may change. The demo uses simulated backends.
- **Apple reports only a state.** Apple's `quotaUsage.status` says whether a person is below their quota (and whether they are approaching it) or has reached it; it carries no count. A PCC adapter maps `quotaLimitReached` to `BackendFailure.quotaLimitReached(nil)`, and can only report a `QuotaStatus` when it has a count. It must set `meteredRequests` to the number of metered calls it made: reporting 0 refunds the reservation, and later tasks are then admitted against quota already spent. Between reports, the ledger's own count of what this app spent is the estimate.
- **Quota spent outside this coordinator can still cut a task short.** The allowance is per device (and grows with iCloud+), so an extension, another app or another coordinator instance can spend it; the iCloud+ extra is also shared across the user's devices and Family Sharing members, so they can spend that part too. If PCC refuses a chunked task part-way for that reason, the coordinator releases the reservation, keeps none of the earlier chunks' output and re-plans the whole task. When the refusal carries no count (Apple's case), it also marks the day spent and does not record the requests the earlier chunks used; with a count, the ledger adopts the provider's count instead, which includes them. The reservation prevents this only for spending this coordinator knows about.
- **One request, one unit.** The ledger counts metered requests. pdfu's tracker says cost-based accounting is coming for Siri AI's allowance, so simple requests may use less of it; if Apple applies that to third-party apps, the estimates and the all-or-nothing check will no longer match what is charged ([pdfu.dev/pcc-vault](https://pdfu.dev/pcc-vault), update of 9 Dec 2026).
- **The allowance is configuration.** Apple gives apps no count, so `allowance: 5` is the app's assumption. A user on an iCloud+ plan may have more, and the app will under-use it unless it feeds a report with the real allowance (`observe(_:for:)`).
- **Periods are matched by exact reset date.** The app's `ResetSchedule` must produce the date the provider reports (`dailyMidnight` captures the time zone when it is made). A report whose reset date differs is treated as another period: a later one is adopted, which can lower the count; an earlier one is ignored. A report's reset date is trusted as given: a wrong future date suspends resets until that date (and, after a refusal that contradicts its own count, keeps PCC marked spent until then).

**Accounting**

- **A shortfall caused only by in-flight work still waits for the reset.** If a task is short only because other tasks' reservations are open, background work is deferred to the reset and interactive work is refused until then, even if those reservations are released or settle lower seconds later. Re-submit when a running task finishes if that matters.
- **The adapter does the splitting.** The planner decides how many map requests a task needs; the app's backend adapter splits the input, in slices of at most `TierPlanner.sliceTokens(for:on:instructionTokens:)`, and must make no more than `estimate.requests` metered calls. An adapter that splits differently can spend more than was reserved. If the real input needs more slices than `estimate.chunks`, throw instead of making extra calls, then re-submit with corrected token counts (on the external API this throw is charged its reservation). Map only true quota or rate-limit refusals to `BackendFailure.quotaLimitReached`: on the external API it is the one failure that is not charged.
- **Token counts are the caller's estimates.** The planner prices what it is told. The ledger charges what the backend reports (`meteredRequests`; on the external API, never less than the reservation), so an underestimate shows up as an overcharge after the call; the reservation check itself is never overrun. Headroom never goes negative, but an overcharge by background work can use up the interactive reserve.
- **One reduce level only.** If the map outputs do not fit one reduce request, the task does not fit that tier.
- **Failed and cancelled PCC calls are released without charge.** If Apple charged for a failed or cancelled request, the ledger only learns it from a later report (Apple sends none with its responses, so it may not learn it until a refusal). On the external API the opposite holds: a call whose backend throws or is cancelled is charged its reservation, whether or not the provider received it, which can over-count calls the provider never billed (including an adapter's own validation errors). A quota refusal is released on both tiers, because the provider did not run the call.
- **Concurrent tasks can be counted twice until the reset.** A report that arrives while other metered tasks are in flight may already include their requests, and those tasks are charged again when they commit. The error is conservative (fewer admissions, never more), and it cannot happen with a provider that reports no counts, as Apple's does not.
- **A reservation open at the reset is charged to the new period** (conservative: the provider may count it in either).

**Lifecycle and failure**

- **The audit log keeps backend error text.** A failure is recorded as `backendError(on:description:)` with the error's description, and the dashboard shows it. Adapters must not put task data or credentials in the errors they throw; map provider errors to your own type first. A failed or cancelled paid call's charge is not in its log line ("The external API failed (…); planning again." or "Cancelled."); the cap gauge shows it.
- **The dashboard's consent prompt names no amount.** "Allow once: send to the external API" does not say how many paid requests the task needs or what is left of the app's cap (the gauge above it shows the cap), and the one-time approval is not bound to the estimate on screen: `submit(_:allowExternalOnce: true)` plans again when tapped, and the cap still applies. An app that ships the dashboard should put the amount in its prompt.
- **The ledger lives in memory, in one process.** It does not persist across launches, so after a relaunch the count starts at zero: until a report or refusal arrives, neither the interactive reserve nor the all-or-nothing check covers requests spent before the relaunch (Apple's framework sends no counts). To carry the count across launches, save each tier's snapshot and restore it at launch with `coordinator.observe(QuotaStatus(used:allowance:resetDate:), for:)` (a report for the current period only raises the count; a saved earlier period is ignored):
  1. PCC: restore the saved `used` and `resetDate`; restore the saved allowance only if it came from a provider report, otherwise pass the allowance the app is configured with now.
  2. External API: restore the saved `used` and `resetDate` with the cap the app is configured with now; without a restore, each relaunch gives the cap back in full.
  3. Requests in flight when the app was terminated are not restored, so if the provider charged them the restored count is low by that much.
- **A count-less refusal just after the local reset spends the whole new day.** The ledger's period ends at local midnight; Apple's limits reset "around midnight". If PCC refuses without a count shortly after the local reset (the provider has not reset yet, or the device clock is ahead), the new period is marked spent and PCC stays unused until the next reset. Nothing un-marks it, because Apple sends no count.
- **The ledgers trust the device clock.** Moving it forward starts a new period early: the PCC estimate and the external API's daily cap refill (the provider's own count does not). Use a trusted time source for `clock:` if the cap guards real spend.
- **No call timeout.** A backend that never returns holds its reservation until it does (reservations also survive the reset). Backends should bound their own call time and honour cancellation. To signal their own timeout, a backend may throw any error, including `CancellationError`: unless the caller's task was cancelled, the coordinator treats it as a tier failure (cool-down and fallback); only the caller's own cancellation returns `.cancelled`.
- **No scheduler.** A deferred task comes back with the time it can run; re-submitting it then (for example from `BGTaskScheduler`) is the app's job.
- **Any tier failure moves work to the next tier for the cool-down.** If the on-device model or PCC fails for any reason (not only a spent quota), that tier cools down and work moves on: background work from the device to PCC (within its share, spending quota), and interactive work from the device to PCC and from PCC to the external API for an `.anyProvider` task (with a standing "allow" it runs there at once, otherwise the user is asked). The planner does not wait for a cheaper tier to recover, and `needsConsent` does not say whether PCC was out of quota or only cooling down.
- **Cool-down is a fixed interval** (default 60 s) with no backoff, and the external cap counts requests; it does not track spend.

## Verification

- **133 XCTest tests**, passing locally from a clean build (`rm -rf .build`, then `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors`, Xcode 27.3 / Swift 6.4.4, Swift 6 language mode) on the commit tagged v1.0.39.
- **Property tests:** 200 seeded runs × 150 random reserve / commit / release / observe / advance operations against `QuotaLedger` find no invariant violation. The random provider reports cover the current, an earlier and a later period, with raised and lowered allowances. The same harness, run against three deliberately broken ledgers (one ignores in-flight reservations, one has no interactive reserve, one refuses everything), must find the violation each was built to have.
- **Mutation check:** `scripts/mutation-test.py` applies 143 mutants to the QuotaPlanner module (QuotaPlannerUI has none; see Not unit-tested), one at a time (dropping the reservation, charging the estimate, ignoring the reserve, applying a stale refusal to the new day, a blind invariant checker, off-by-one boundaries, …) and requires the test suite to fail for every one: 143 of 143 killed locally on the same commit. It does not record which test killed each mutant.
- **Not unit-tested:** `QuotaPlannerUI` (the SwiftUI views and their text). It is exercised only by the demo app's Simulator runs and screenshots, and those runs only launch scripted states: no run taps "Allow once", the consent picker or any other button.
- **CI** (`.github/workflows/ci.yml`, `macos-26`): build and test with warnings as errors; build both modules for the iOS Simulator; run the mutation check. Runs are listed on the [Actions tab](https://github.com/rajatslakhina/quota-aware-inference-planner/actions). CI_RESULT_FOR_RELEASE (replaced at release with the result of the CI run on the released commit, from `gh run view`).

