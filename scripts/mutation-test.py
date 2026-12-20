#!/usr/bin/env python3
"""Mutation check: break the library one load-bearing change at a time and require the test suite
to fail for every mutant. Run from the package root: python3 scripts/mutation-test.py

Each mutant is applied to a scratch copy of the package, so the working tree is never modified.
Each mutant must compile; a mutant that does not compile is reported as a setup error, not
counted as killed. Exit status is non-zero if any mutant survives, fails to compile, or is
killed only by the timeout or memory limit.

A test run is stopped when it passes TEST_TIMEOUT seconds or its processes together use more than
MUTATION_MEM_LIMIT_GB of memory (default 6), so a mutant that hangs or grows without bound cannot
take the machine down. Stopping a run kills every process it started, not only its process group,
because `swift test` starts xctest in a group of its own.
"""
import ctypes
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time

SRC = "Sources/QuotaPlanner/"
SCRATCH_PREFIX = "qp-mutation-"
TEST_TIMEOUT = 120
MEM_LIMIT_BYTES = int(float(os.environ.get("MUTATION_MEM_LIMIT_GB", "6")) * 1024 ** 3)

# (file, exact original text, replacement, what the mutant breaks)
MUTANTS = [
    ("QuotaLedger.swift", "case .background: max(0, Saturating.subtract(headroom, interactiveReserve))",
     "case .background: headroom", "background work may take the interactive reserve"),
    ("QuotaLedger.swift", "max(0, Saturating.subtract(Saturating.subtract(allowance, used), reserved))",
     "max(0, Saturating.subtract(allowance, used))", "headroom ignores in-flight reservations"),
    ("QuotaLedger.swift", "        reservations[id] = amount\n", "",
     "a successful reservation is not recorded"),
    ("QuotaLedger.swift", "used = Saturating.add(used, max(0, actual))", "used = Saturating.add(used, 0)",
     "commit charges nothing"),
    ("QuotaLedger.swift", "            used = max(used, status.used)\n", "            used = status.used\n",
     "a lagging same-period report moves the count backwards"),
    ("QuotaLedger.swift", "        } else {\n            return\n        }\n        allowance = status.allowance",
     "        }\n        allowance = status.allowance", "a stale report from an earlier period is applied"),
    ("QuotaLedger.swift", "guard now >= resetDate else { return }", "guard now > resetDate else { return }",
     "the reset is late by one tick at exactly the reset date"),
    ("QuotaLedger.swift", "guard reservations[id] == nil else { return .refused(.duplicateID) }", "",
     "a duplicate id overwrites an open reservation"),
    ("QuotaLedger.swift", "self.interactiveReserve = max(0, interactiveReserve)",
     "self.interactiveReserve = min(max(0, interactiveReserve), allowance)",
     "a reserve configured before the allowance was known stays clamped to zero"),
    ("Model.swift", "score >= threshold ? .passes", "score > threshold ? .passes",
     "a score exactly at the threshold fails"),
    ("Model.swift", "case (.appleOnly, .externalAPI): false", "case (.appleOnly, .externalAPI): true",
     "Apple-only data may go to a third party"),
    ("TierPlanner.swift", "if single <= context { return RequestEstimate(requests: 1, chunks: 1) }",
     "if single < context { return RequestEstimate(requests: 1, chunks: 1) }", "an exact fit is not one request"),
    ("TierPlanner.swift", "guard reduce <= context else { return nil }", "",
     "a reduce step that cannot fit is accepted"),
    ("TierPlanner.swift", "return RequestEstimate(requests: Saturating.add(chunks, 1), chunks: chunks)",
     "return RequestEstimate(requests: chunks, chunks: chunks)", "the reduce request is not counted"),
    ("TierPlanner.swift", "guard configuration.externalAllowedFor.contains(task.taskClass) else { return .skipped(.taskClassNotAllowed) }",
     "", "background work may escalate to the paid tier"),
    ("TierPlanner.swift", "let ceiling = Saturating.subtract(quota.allowance, quota.interactiveReserve)",
     "let ceiling = quota.allowance", "background work is deferred even when it can never fit"),
    ("TierPlanner.swift", "            if context.consent == .denied { return .skipped(.consentDenied) }\n", "",
     "denied consent is ignored: the paid tier runs against 'Never'"),
    ("InferenceCoordinator.swift", "        case .externalAPI: external.observe(status)\n        }", "        case .externalAPI: break\n        }",
     "an external quota report is ignored"),
    ("TierPlanner.swift", "            if let until = recovering { return .refuse(.temporarilyUnavailable(until: until)) }\n", "",
     "a tier recovering in seconds is reported as 'out until midnight'"),
    ("TierPlanner.swift", "if task.needsReasoning, !capability.supportsReasoning { return .skipped(.reasoningUnsupported) }",
     "", "reasoning work runs on a tier that cannot reason"),
    ("TierPlanner.swift", "if let until = context.unavailableUntil[tier], until > context.now {",
     "if let until = context.unavailableUntil[tier], until >= context.now {", "cool-down lasts one tick too long"),
    ("TierPlanner.swift", "        if tier == .externalAPI, context.consent == .notAsked {",
     "        if tier == .externalAPI {", "granted consent is ignored"),
    ("InferenceCoordinator.swift", "case .privateCloud: privateCloud.reserve(assignment.estimate.requests, for: taskClass, id: id)",
     "case .privateCloud: .reserved", "Private Cloud Compute work starts without a reservation"),
    ("InferenceCoordinator.swift", "case (.privateCloud, .some(let actual)): privateCloud.commit(id, actual: actual)",
     "case (.privateCloud, .some): privateCloud.commit(id, actual: 1)", "the estimate is charged, not the provider's count"),
    ("InferenceCoordinator.swift", "                if let status = outcome.quotaStatus {\n                    providerReported(status, for: assignment.tier)\n                }\n",
     "", "the provider's quota report is ignored"),
    ("InferenceCoordinator.swift", "                // timer) falls through to the tier-failure path below.\n                // Suspension point above: advance first, so a paid call that spans the reset is\n                // charged to the new day instead of to the day the reset then wipes.\n                advanceLedgers(to: clock())\n                settleUnfinished(assignment, reservation)\n",
     "                // timer) falls through to the tier-failure path below.\n", "a cancelled task keeps its reservation"),
    ("InferenceCoordinator.swift", "                privateCloud.markExhausted()\n", "",
     "a provider's limit-reached does not mark the day spent"),
    ("InferenceCoordinator.swift", "if status == nil || privateCloud.snapshot.headroom >= needed {", "if true {",
     "a refusal with a count throws away what smaller tasks could still use"),
    ("InferenceCoordinator.swift", "        unavailableUntil[tier] = now.addingTimeInterval(cooldown)\n", "",
     "a failed tier is retried immediately"),
    ("InferenceCoordinator.swift", "        self.backends = backends\n        self.consent = consent\n", "        self.backends = backends\n        self.consent = .notAsked\n",
     "the saved consent is ignored at launch"),
    ("InferenceCoordinator.swift", "            guard sameDay else { return }\n", "",
     "a refusal from before the reset spends the new day"),
    ("InferenceCoordinator.swift", "                if Task.isCancelled {\n                    // A backend", "                if false {\n                    // A backend",
     "a cancellation reported with a backend's own error cools the tier down"),
    ("InferenceCoordinator.swift", "            // users), not this app's per-device cap: ignored.\n            coolDown(tier, now: clock())\n",
     "            external.markExhausted()\n", "a third-party rate limit burns the app's daily cap"),
    ("InferenceCoordinator.swift", "(allowExternalOnce ? .granted : consent),", "(consent),",
     "a one-time approval is ignored"),
    ("InferenceCoordinator.swift", "return records.filter { $0.submissionID == last.submissionID }",
     "return records.filter { $0.taskID == last.taskID }", "separate submissions of one task are merged"),
    ("TierPlanner.swift", "if let until = recovering { return .deferUntil(min(until, quota.resetDate)) }", "",
     "background work is refused instead of waiting out a cool-down"),
    ("TierPlanner.swift", "available: quota.available(for: .interactive),", "available: 0,",
     "the refusal says 'used up' while requests are left"),
    ("QuotaLedger.swift", "self.interactiveReserve = min(max(0, interactiveReserve), self.allowance)",
     "self.interactiveReserve = max(0, interactiveReserve)", "a lowered allowance leaves the reserve larger than it"),
    ("InferenceCoordinator.swift", "privateCloud.snapshot.headroom >= needed {", "privateCloud.snapshot.headroom > needed {",
     "a refusal whose count leaves exactly enough room is retried"),
    ("TierPlanner.swift", "            return needed <= quota.allowance\n", "            return needed < quota.allowance\n",
     "a task needing exactly the whole allowance is told it never fits"),
    ("InferenceCoordinator.swift", "            // users), not this app's per-device cap: ignored.\n", "            // ignored.\n            if let status { external.observe(status) }\n",
     "a provider's refusal rewrites the app's own external cap"),
    ("InferenceCoordinator.swift", "        case .externalAPI: break\n        }\n    }\n\n    private func coolDown", "        case .externalAPI: external.observe(status)\n        }\n    }\n\n    private func coolDown",
     "a provider's response rewrites the app's own external cap"),
    ("InferenceCoordinator.swift", "                advanceLedgers(to: clock())\n                // The app's own paid cap", "                // The app's own paid cap",
     "a request that spans the reset is lost from both days"),
    ("InferenceCoordinator.swift", "            guard sameDay else { return }\n", "            guard privateCloud.resetDate == period else { return }\n",
     "a contradicting refusal that moves the period is retried"),
    ("TierPlanner.swift", "guard estimate.requests <= available else {\n                return .skipped(.dailyCapReached",
     "guard estimate.requests < available else {\n                return .skipped(.dailyCapReached", "a cap that exactly covers the task refuses it"),
    ("QuotaLedger.swift", "            if amount <= current.headroom {", "            if amount < current.headroom {",
     "a background request for exactly the headroom is reported as lack of quota"),
    ("TierPlanner.swift", "guard reduce <= context else { return nil }", "guard reduce < context else { return nil }",
     "a reduce step that exactly fills the context is rejected"),
    ("QuotaLedger.swift", "return candidate > date ? candidate : date.addingTimeInterval(86_400)", "return candidate >= date ? candidate : date.addingTimeInterval(86_400)",
     "a schedule answering with the same instant never moves the reset forward"),
    ("InferenceCoordinator.swift", "consent: consent == .denied ? .denied : (allowExternalOnce ? .granted : consent),",
     "consent: allowExternalOnce ? .granted : consent,", "a one-time approval overrides a standing 'Never'"),
    ("InferenceCoordinator.swift", "        unavailableUntil = unavailableUntil.filter { $0.value > now }\n", "",
     "expired cool-downs stay in the status"),
    ("InferenceCoordinator.swift", "self.cooldown = cooldown.isFinite ? max(1, cooldown) : 60", "self.cooldown = cooldown.isFinite ? cooldown : 60",
     "a zero cool-down is accepted"),
    ("InferenceCoordinator.swift", "self.cooldown = cooldown.isFinite ? max(1, cooldown) : 60", "self.cooldown = max(1, cooldown)",
     "a non-finite cool-down is accepted"),
    ("InferenceCoordinator.swift", "self.recordCapacity = max(1, recordCapacity)", "self.recordCapacity = recordCapacity",
     "a zero record capacity keeps no audit log"),
    ("QuotaLedger.swift", "        guard amount <= available else {", "        guard amount < available else {",
     "a reservation for exactly what is available is refused"),
    ("TierPlanner.swift", "guard estimate.requests <= available else {\n                notes.quotaShortfall", "guard estimate.requests < available else {\n                notes.quotaShortfall",
     "PCC refuses a task that exactly fits what is available"),
    ("TierPlanner.swift", "                if estimate.requests <= quota.headroom {", "                if estimate.requests < quota.headroom {",
     "background work for exactly the headroom is told quota is insufficient"),
    ("TierPlanner.swift", "            return needed <= ceiling\n", "            return needed < ceiling\n",
     "background work that exactly fits its daily ceiling is refused"),
    ("InferenceCoordinator.swift", "unavailableUntil.filter { $0.value > now }", "unavailableUntil.filter { $0.value >= now }",
     "a cool-down ending exactly now is still reported"),
    ("QuotaLedger.swift", "public var isApproachingLimit: Bool { headroom <= interactiveReserve }", "public var isApproachingLimit: Bool { headroom < interactiveReserve }",
     "approaching-limit turns on one request late"),
    ("TierPlanner.swift", "return .deferUntil(min(until, quota.resetDate))", "return .deferUntil(until)",
     "background work waits for a cool-down that ends after the reset"),
    ("QuotaLedger.swift", "        self.used = max(0, used)\n        self.allowance = max(0, allowance)\n", "        self.used = used\n        self.allowance = max(0, allowance)\n",
     "a negative reported count is kept"),
    ("QuotaLedger.swift", "        self.used = max(0, used)\n        self.allowance = max(0, allowance)\n", "        self.used = max(0, used)\n        self.allowance = allowance\n",
     "a negative reported allowance is kept"),
    ("QuotaLedger.swift", "        self.allowance = max(0, allowance)\n        self.used = max(0, used)\n", "        self.allowance = allowance\n        self.used = max(0, used)\n",
     "a snapshot keeps a negative allowance"),
    ("QuotaLedger.swift", "        self.allowance = max(0, allowance)\n        self.used = max(0, used)\n", "        self.allowance = max(0, allowance)\n        self.used = used\n",
     "a snapshot keeps a negative count"),
    ("QuotaLedger.swift", "self.reserved = max(0, reserved)", "self.reserved = reserved", "a snapshot keeps a negative reservation"),
    ("QuotaLedger.swift", "let allowance = max(0, allowance)", "let allowance = allowance", "a ledger keeps a negative allowance"),
    ("QuotaLedger.swift", "let step = interval.isFinite && interval > 0 ? interval : 86_400", "let step = interval.isFinite ? interval : 86_400",
     "a zero or negative reset interval is accepted"),
    ("Model.swift", "self.contextTokens = max(0, contextTokens)", "self.contextTokens = contextTokens", "a negative context size is kept"),
    ("Model.swift", "self.instructionTokens = max(0, instructionTokens)", "self.instructionTokens = instructionTokens", "a negative instruction size is kept"),
    ("Model.swift", "self.inputTokens = max(0, inputTokens)", "self.inputTokens = inputTokens", "a negative input size is kept"),
    ("InferenceCoordinator.swift", "self.meteredRequests = max(0, meteredRequests)", "self.meteredRequests = meteredRequests", "a negative charge refunds quota"),
    ("Saturating.swift", "return b > 0 ? Int.max : Int.min", "return b < 0 ? Int.max : Int.min", "an overflowing sum clamps to the wrong end"),
    ("Saturating.swift", "return b < 0 ? Int.max : Int.min", "return b > 0 ? Int.max : Int.min", "an overflowing difference clamps to the wrong end"),
    ("Saturating.swift", "return (a < 0) == (b < 0) ? Int.max : Int.min", "return (a < 0) != (b < 0) ? Int.max : Int.min", "an overflowing product clamps to the wrong end"),
    ("Saturating.swift", "guard denominator > 0 else { return nil }", "guard denominator > 1 else { return nil }", "dividing by one has no answer"),
    ("Saturating.swift", "guard numerator > 0 else { return 0 }", "guard numerator > 1 else { return 0 }", "a single token needs no request"),
    ("Model.swift", "self.outputTokens = max(0, outputTokens)", "self.outputTokens = outputTokens", "a negative output size is kept"),
    ("QuotaLedger.swift", "guard amount > 0 else { return .refused(.nonPositiveAmount) }", "guard amount >= 0 else { return .refused(.nonPositiveAmount) }", "a zero-request reservation is accepted"),
    ("QuotaLedger.swift", "if status.resetDate > resetDate {", "if status.resetDate >= resetDate {", "a same-period report is adopted whole and can lower the count"),
    ("TierPlanner.swift", "let overhead = max(0, instructionTokens)", "let overhead = instructionTokens", "negative instructions enlarge the slice"),
    ("TierPlanner.swift", "let recovering = notes.coolingDown.values.min()", "let recovering = notes.coolingDown.values.max()", "the latest recovery is reported instead of the earliest"),
    ("InferenceCoordinator.swift", "public static let maximumAttempts = InferenceTier.allCases.count + 1", "public static let maximumAttempts = InferenceTier.allCases.count", "the submission stops before its final fresh plan"),
    ("Model.swift", "guard let score = scores[feature]?[tier], score.isFinite,", "guard let score = scores[feature]?[tier],", "a NaN eval score is judged against the bar"),
    ("Model.swift", "let threshold = thresholds[feature], threshold.isFinite else", "let threshold = thresholds[feature] else", "a NaN quality bar is used"),
    ("Model.swift", "case (.onDeviceOnly, _): false", "case (.onDeviceOnly, _): true", "on-device-only data may leave the device"),
    ("QuotaLedger.swift", "let step = interval.isFinite && interval > 0 ? interval : 86_400", "let step = interval > 0 ? interval : 86_400", "an infinite reset interval is accepted"),
    ("QuotaLedger.swift", "if Saturating.add(after.used, after.reserved) > after.allowance {", "if Saturating.add(after.used, after.reserved) >= after.allowance {", "the invariant check flags a ledger that is exactly full"),
    ("QuotaLedger.swift", "if taskClass == .background, after.headroom < after.interactiveReserve {", "if taskClass == .background, after.headroom <= after.interactiveReserve {", "the invariant check flags background work that leaves exactly the reserve"),
    ("QuotaLedger.swift", "} else if amount > 0, amount <= before.available(for: taskClass) {", "} else if amount > 0, amount < before.available(for: taskClass) {", "the invariant check misses a refusal of exactly what is available"),
    ("QuotaLedger.swift", "self.interactiveReserve = max(0, interactiveReserve)\n", "self.interactiveReserve = interactiveReserve\n", "a ledger keeps a negative reserve"),
    ("QuotaLedger.swift", "self.interactiveReserve = min(max(0, interactiveReserve), self.allowance)", "self.interactiveReserve = min(interactiveReserve, self.allowance)", "a snapshot keeps a negative reserve"),
    ("InferenceCoordinator.swift", "records.removeFirst(records.count - recordCapacity)", "records.removeFirst(records.count - recordCapacity + 1)", "the audit log keeps one record fewer than its capacity"),
    ("InferenceCoordinator.swift", "            if Task.isCancelled {\n                record(task, submission, evaluations: [], .cancelled)", "            if false {\n                record(task, submission, evaluations: [], .cancelled)", "a task cancelled before it starts still runs"),
    ("QuotaLedger.swift", "used = max(used, allowance)", "used = allowance", "marking the day spent forgives an overcharge"),
    ("QuotaLedger.swift", "} else if amount > 0, amount <= before.available(for: taskClass) {", "} else if amount >= 0, amount <= before.available(for: taskClass) {", "the invariant check calls a refused zero-request reservation spurious"),
    ("QuotaLedger.swift", "max(0, Saturating.subtract(Saturating.subtract(allowance, used), reserved))", "Saturating.subtract(Saturating.subtract(allowance, used), reserved)", "headroom goes negative after an overcharge"),
    ("QuotaLedger.swift", "case .background: max(0, Saturating.subtract(headroom, interactiveReserve))", "case .background: Saturating.subtract(headroom, interactiveReserve)", "background availability goes negative inside the reserve"),
    ("TierPlanner.swift", "guard capability.supportsChunking else { return nil }", "guard capability.supportsChunking || true else { return nil }", "a tier that cannot chunk is planned as map-reduce"),
    ("Model.swift", "lhs.rawValue < rhs.rawValue", "lhs.rawValue > rhs.rawValue", "tiers sort most expensive first"),
    ("InferenceCoordinator.swift", "                settle(assignment.tier, reservation, charging: nil)\n                advanceLedgers(to: clock())\n", "                settle(assignment.tier, reservation, charging: nil)\n", "a refusal after the reset is compared with the old period"),
    ("TierPlanner.swift", "return slice > 0 ? slice : nil", "return slice >= 0 ? slice : nil", "a slice with no room for input is offered"),
    ("TierPlanner.swift", "                                        max(0, instructionTokens))", "                                        instructionTokens)", "the public slice size grows with negative instructions"),
    ("TierPlanner.swift", "                                        max(0, configuration.instructionTokens))", "                                        configuration.instructionTokens)", "a skip reason reports fewer tokens than the task needs"),
    ("InferenceCoordinator.swift", "        return planner.plan(task, context: context(at: now, allowExternalOnce: allowExternalOnce))\n    }\n\n    /// Plans, runs", "        return planner.plan(task, context: context(at: now, allowExternalOnce: false))\n    }\n\n    /// Plans, runs", "a preview ignores a one-time approval"),
    ("QuotaLedger.swift", "public var openReservations: Int { reservations.count }", "public var openReservations: Int { 0 }", "open reservations are not reported"),
    ("InferenceCoordinator.swift", "        external.advance(to: now)\n", "", "the app's external cap never resets"),
    ("InferenceCoordinator.swift", "        case .onDevice:\n            coolDown(tier, now: clock())\n", "        case .onDevice:\n            break\n", "an on-device limit-reached is retried on the device"),
    ("Saturating.swift", "return numerator % denominator == 0 ? quotient : quotient + 1", "return numerator % denominator != 0 ? quotient : quotient + 1", "an exact division rounds up"),
    ("QuotaLedger.swift", "} else if status.resetDate == resetDate {", "} else if status.resetDate != resetDate {", "an earlier period's report is applied as the same period"),
    ("InferenceCoordinator.swift", "        case .noEligibleTier: true\n", "        case .noEligibleTier: false\n", "a refusal after every tier failed hides the failure"),
    ("InferenceCoordinator.swift", "        case .temporarilyUnavailable: true\n", "        case .temporarilyUnavailable: false\n", "a cool-down after a failure hides the failure"),
    ("InferenceCoordinator.swift", "        case .quotaInsufficient: false\n", "        case .quotaInsufficient: true\n", "a quota refusal after a failure is reported as the failure"),
    ("InferenceCoordinator.swift", "        case .exceedsDailyAllowance: false\n", "        case .exceedsDailyAllowance: true\n", "a task bigger than the allowance is reported as a failure"),
    ("QuotaLedger.swift", "used = Saturating.add(used, max(0, actual))", "used = Saturating.add(used, actual)", "a negative charge through the ledger refunds quota"),
    ("QuotaLedger.swift", "if after.reserved != expected {", "if false {", "the invariant check misses an unrecorded reservation"),
    ("InferenceCoordinator.swift", "} catch is CancellationError where Task.isCancelled {", "} catch is CancellationError {", "a backend's own CancellationError is reported as the caller cancelling"),
    ("QuotaLedger.swift", "guard reservations.removeValue(forKey: id) != nil else { return false }", "guard reservations.removeValue(forKey: id) == nil else { return false }", "commit charges an unknown reservation and refuses a known one"),
    ("QuotaLedger.swift", "        reservations.removeValue(forKey: id) != nil\n", "        reservations.removeValue(forKey: id) == nil\n", "release reports the opposite of what it did"),
    ("InferenceCoordinator.swift", "let sameDay = privateCloud.resetDate == period", "let sameDay = privateCloud.resetDate != period", "a refusal is applied only to a period it was not made in"),
    ("TierPlanner.swift", "        if tier == .externalAPI, context.consent == .notAsked {", "        if tier != .externalAPI, context.consent == .notAsked {", "consent is asked for the wrong tiers"),
    ("QuotaLedger.swift", "if taskClass == .background, after.headroom < after.interactiveReserve {", "if taskClass != .background, after.headroom < after.interactiveReserve {", "the invariant check looks for reserve invasion by interactive work"),
    ("InferenceCoordinator.swift", "if status == nil || privateCloud.snapshot.headroom >= needed {", "if status != nil || privateCloud.snapshot.headroom >= needed {", "a refusal with a count is treated as count-less"),
    ("InferenceCoordinator.swift", "if status == nil || privateCloud.snapshot.headroom >= needed {", "if privateCloud.snapshot.headroom >= needed {", "a count-less refusal leaves a part of the day usable"),
    ("InferenceCoordinator.swift", "        advanceLedgers(to: now)\n        return planner.plan", "        return planner.plan", "a preview after the reset plans against yesterday's budget"),
    ("InferenceCoordinator.swift", "    public func observe(_ status: QuotaStatus, for tier: InferenceTier) {\n        advanceLedgers(to: clock())\n", "    public func observe(_ status: QuotaStatus, for tier: InferenceTier) {\n", "a report after the reset is applied to yesterday's ledger"),
    ("InferenceCoordinator.swift", "let charge = assignment.tier == .externalAPI", "let charge = assignment.tier != .externalAPI", "the paid floor applies to the wrong tier"),
    ("InferenceCoordinator.swift", "? max(outcome.meteredRequests, assignment.estimate.requests)", "? outcome.meteredRequests", "an under-reporting adapter refunds paid calls"),
    ("InferenceCoordinator.swift", "        privateCloud.advance(to: now)\n        external.advance", "        external.advance", "the PCC ledger never resets"),
    ("InferenceCoordinator.swift", "    public func status() -> CoordinatorStatus {\n        advanceLedgers(to: clock())\n", "    public func status() -> CoordinatorStatus {\n", "the status shows yesterday's counts after the reset"),
    ("InferenceCoordinator.swift", "            let now = clock()\n            advanceLedgers(to: now)\n            let plan", "            let now = clock()\n            let plan", "a submission after the reset plans against yesterday's budget"),
    ("InferenceCoordinator.swift", "? max(outcome.meteredRequests, assignment.estimate.requests)", "? assignment.estimate.requests", "a paid overcharge is charged only the reservation"),
    ("InferenceCoordinator.swift", "? max(outcome.meteredRequests, assignment.estimate.requests)", "? min(outcome.meteredRequests, assignment.estimate.requests)", "the paid floor becomes a ceiling"),
    ("InferenceCoordinator.swift", "meteredRequests: charge))", "meteredRequests: outcome.meteredRequests))", "the audit log shows the adapter's count instead of the charge"),
    ("InferenceCoordinator.swift", "let charge: Int? = assignment.tier == .externalAPI", "let charge: Int? = assignment.tier != .externalAPI", "unfinished calls are charged on the wrong tier"),
    ("InferenceCoordinator.swift", "                settleUnfinished(assignment, reservation)\n                record(task, submission, evaluations: plan.evaluations, .cancelled)", "                settle(assignment.tier, reservation, charging: nil)\n                record(task, submission, evaluations: plan.evaluations, .cancelled)", "a cancelled paid call is refunded"),
    ("InferenceCoordinator.swift", "                settleUnfinished(assignment, reservation)\n                if Task.isCancelled {", "                settle(assignment.tier, reservation, charging: nil)\n                if Task.isCancelled {", "a failed paid call is refunded"),
    ("InferenceCoordinator.swift", "                // charged to the new day instead of to the day the reset then wipes.\n                advanceLedgers(to: clock())\n", "                // charged to the new day instead of to the day the reset then wipes.\n", "a cancelled paid call spanning the reset is wiped by it"),
    ("InferenceCoordinator.swift", "            } catch {\n                advanceLedgers(to: clock())\n", "            } catch {\n", "a failed paid call spanning the reset is wiped by it"),
    ("InferenceCoordinator.swift", "        if records.count > recordCapacity {", "        if false {",
     "the audit log grows without bound"),
    ("InferenceCoordinator.swift", "                if let lastFailure, Self.followsFailures(reason) {",
     "                if false, let lastFailure {", "a run of failures is reported as a policy refusal"),
    ("QuotaLedger.swift", "            if Saturating.add(after.used, after.reserved) > after.allowance {",
     "            if false {", "the invariant check misses overpromising"),
    ("QuotaLedger.swift", "            if taskClass == .background, after.headroom < after.interactiveReserve {",
     "            if false {", "the invariant check misses an invaded reserve"),
    ("QuotaLedger.swift", "        } else if amount > 0, amount <= before.available(for: taskClass) {",
     "        } else if false {", "the invariant check misses spurious refusals"),
]


BUILD_TIMEOUT = 900


def builds(root: str) -> bool:
    try:
        result = subprocess.run(["swift", "build", "--build-tests"], cwd=root, capture_output=True, text=True,
                                timeout=BUILD_TIMEOUT)
    except subprocess.TimeoutExpired:
        print(f"     build exceeded {BUILD_TIMEOUT} s")
        return False
    return result.returncode == 0


def process_table():
    """(pid, ppid, command line) for every live process; zombies are skipped, as they hold no
    memory and a kill would always "succeed" on them."""
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,stat=,command="], capture_output=True, text=True).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 3)
        if len(parts) >= 3 and parts[0].isdigit() and parts[1].isdigit() and not parts[2].startswith("Z"):
            rows.append((int(parts[0]), int(parts[1]), parts[3] if len(parts) > 3 else ""))
    return rows


def run_processes(root: str, pid=None) -> set:
    """Processes started for one run: descendants of pid, plus anything whose command line names the
    scratch copy (xctest runs the bundle by path and outlives swift-test if swift-test dies first)."""
    rows = process_table()
    found = {p for p, _, command in rows if root in command and p != os.getpid()}
    if pid is not None:
        if any(p == pid for p, _, _ in rows):
            found.add(pid)
        children = {}
        for p, parent, _ in rows:
            children.setdefault(parent, []).append(p)
        stack = [pid]
        while stack:
            for child in children.get(stack.pop(), []):
                if child not in found:
                    found.add(child)
                    stack.append(child)
    return found


_libproc = ctypes.CDLL("/usr/lib/libproc.dylib") if sys.platform == "darwin" else None


def footprint(pid: int) -> int:
    """Bytes of memory a process holds, counting compressed and swapped pages (resident size does
    not: the 85 GB runaway showed a few hundred MB resident)."""
    if _libproc is not None:
        info = (ctypes.c_uint64 * 32)()
        if _libproc.proc_pid_rusage(pid, 0, ctypes.byref(info)) == 0:
            return info[9]  # rusage_info_v0.ri_phys_footprint (after the 16-byte uuid and 7 fields)
        return 0
    total = 0
    try:
        with open(f"/proc/{pid}/status") as handle:
            for line in handle:
                if line.startswith(("VmRSS:", "VmSwap:")):
                    total += int(line.split()[1]) * 1024
    except OSError:
        pass
    return total


def kill_run(root: str, pid=None) -> None:
    """SIGKILL every process of a run until none is left."""
    for _ in range(20):
        victims = run_processes(root, pid)
        if pid is not None:
            try:
                os.killpg(pid, signal.SIGKILL)
            except OSError:
                pass
        alive = False
        for victim in victims:
            try:
                os.kill(victim, signal.SIGKILL)
                alive = True
            except OSError:
                pass
        if not alive:
            return
        time.sleep(0.2)


def reap_abandoned_runs() -> None:
    """Kill test processes left by an earlier run of this script that died without cleaning up."""
    marker = os.path.join(tempfile.gettempdir(), SCRATCH_PREFIX)
    for pid, _, command in process_table():
        if pid == os.getpid():
            continue
        for real in (marker, os.path.realpath(tempfile.gettempdir()) + "/" + SCRATCH_PREFIX):
            at = command.find(real)
            if at < 0:
                continue
            owner = command[at + len(real):].split("-", 1)[0]
            if owner.isdigit() and not pid_alive(int(owner)):
                print(f"killing pid {pid} left over from an earlier run (owner {owner} is gone)")
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
            break


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def run_tests(root: str) -> str:
    """"passed", "failed", "timeout" or "memory". A suite that hangs past the timeout, or grows past
    the memory limit, counts as failing: a mutant can make a test hang or let
    memory grow without bound."""
    process = subprocess.Popen(["swift", "test", "--skip-build"], cwd=root, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + TEST_TIMEOUT
    try:
        while True:
            try:
                code = process.wait(timeout=0.5)
                kill_run(root)  # a passing swift-test can still leave an xctest behind
                return "passed" if code == 0 else "failed"
            except subprocess.TimeoutExpired:
                pass
            used = sum(footprint(p) for p in run_processes(root, process.pid))
            if used > MEM_LIMIT_BYTES:
                print(f"     test run stopped at {used / 1024 ** 3:.1f} GB (limit {MEM_LIMIT_BYTES / 1024 ** 3:.1f} GB)")
                return "memory"
            if time.monotonic() > deadline:
                return "timeout"
    finally:
        # Only signal by pid while swift-test is still ours: once reaped, its pid may be reused.
        kill_run(root, process.pid if process.returncode is None else None)
        process.wait()


def _exit_on_signal(signum, _frame):
    raise SystemExit(128 + signum)  # unwinds through run_tests and main, which kill the test run


def main() -> int:
    here = os.getcwd()
    head = subprocess.run(["git", "rev-parse", "--verify", "HEAD"], capture_output=True, text=True).stdout.strip()
    if not head:
        print("run this from a git checkout with at least one commit, so the result names the commit it tested")
        return 2
    dirty = subprocess.run(["git", "status", "--porcelain"], capture_output=True, text=True).stdout.strip()
    if dirty:
        print("the working tree has uncommitted changes; commit first so the result describes the commit it names")
        return 2
    version = subprocess.run(["swift", "--version"], capture_output=True, text=True).stdout.strip().splitlines()
    print(f"commit: {head}")
    print(f"toolchain: {version[0] if version else 'unknown'}")
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, _exit_on_signal)
    reap_abandoned_runs()
    survivors = []
    with tempfile.TemporaryDirectory(prefix=f"{SCRATCH_PREFIX}{os.getpid()}-") as scratch:
        root = os.path.join(scratch, "pkg")
        try:
            return mutate(here, root, survivors)
        finally:
            kill_run(root)


def mutate(here: str, root: str, survivors: list) -> int:
    resource_kills = []
    shutil.copytree(here, root, ignore=shutil.ignore_patterns(".build", ".git", ".swiftpm"))
    if not builds(root):
        print("baseline does not build; fix it before mutating")
        return 2
    baseline = run_tests(root)
    if baseline != "passed":
        print(f"baseline tests did not pass ({baseline}); fix them before mutating")
        return 2
    for index, (name, original, replacement, meaning) in enumerate(MUTANTS, start=1):
        path = os.path.join(root, SRC, name)
        with open(path) as handle:
            source = handle.read()
        if source.count(original) != 1:
            print(f"[{index:02d}] SETUP ERROR: pattern not found exactly once in {name}: {meaning}")
            survivors.append(meaning)
            continue
        with open(path, "w") as handle:
            handle.write(source.replace(original, replacement))
        if not builds(root):
            # A mutant that does not compile proves nothing about the tests.
            with open(path, "w") as handle:
                handle.write(source)
            print(f"[{index:02d}] SETUP ERROR: mutant does not compile: {meaning}")
            survivors.append(meaning)
            continue
        outcome = run_tests(root)
        killed = outcome != "passed"
        if outcome in ("timeout", "memory"):
            resource_kills.append(meaning)
        with open(path, "w") as handle:
            handle.write(source)
        reason = "" if outcome in ("passed", "failed") else f" ({outcome})"
        print(f"[{index:02d}] {'killed  ' if killed else 'SURVIVED'} {meaning}{reason}")
        if not killed:
            survivors.append(meaning)
    print(f"\n{len(MUTANTS) - len(survivors)} of {len(MUTANTS)} mutants killed")
    print(f"timeout/memory kills: {len(resource_kills)}")
    # A kill by timeout or memory limit only shows that something hung or grew; it does not show
    # that a test caught the bug. Treat it as a failure so it is fixed rather than counted.
    return 1 if survivors or resource_kills else 0


if __name__ == "__main__":
    sys.exit(main())
