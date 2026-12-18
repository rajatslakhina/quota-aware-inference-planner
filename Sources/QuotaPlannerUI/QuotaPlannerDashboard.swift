import SwiftUI
import Observation
import QuotaPlanner

@MainActor
@Observable
final class DashboardModel {
    let coordinator: InferenceCoordinator
    private(set) var status: CoordinatorStatus?
    private(set) var running: Set<String> = []
    private(set) var results: [String: SubmissionResult] = [:]
    /// `autoRun` runs once per model, not on every appearance of the view.
    var didAutoRun = false

    init(coordinator: InferenceCoordinator) { self.coordinator = coordinator }

    func run(_ task: InferenceTask, allowExternalOnce: Bool = false) async {
        guard !running.contains(task.id) else { return }
        running.insert(task.id)
        let result = await coordinator.submit(task, allowExternalOnce: allowExternalOnce)
        results[task.id] = result
        running.remove(task.id)
        await refresh()
    }

    var onConsentChange: (@MainActor (ExternalConsent) -> Void)?
    /// What the consent picker shows. Set synchronously on a tap, so the control does not snap
    /// back while the coordinator is being updated.
    private(set) var consentSelection: ExternalConsent = .notAsked
    private var consentWritesInFlight = 0
    private var lastConsentWrite: Task<Void, Never>?

    func refresh() async {
        let latest = await coordinator.status()
        status = latest
        if consentWritesInFlight == 0 { consentSelection = latest.consent }
    }

    /// Writes are chained, so the coordinator ends on the last value tapped, and the picker is
    /// re-synced with the coordinator once the last write lands.
    func selectConsent(_ consent: ExternalConsent) {
        consentSelection = consent
        consentWritesInFlight += 1
        let previous = lastConsentWrite
        lastConsentWrite = Task {
            await previous?.value
            await setConsent(consent)
            consentWritesInFlight -= 1
            if consentWritesInFlight == 0 { await refresh() }
        }
    }

    func setConsent(_ consent: ExternalConsent) async {
        await coordinator.setConsent(consent)
        onConsentChange?(consent)
        await refresh()
    }

    /// Re-submits, in the given order, every task whose last result was "deferred" to a time
    /// that has now passed. (The library has no scheduler; a real app would use
    /// BGTaskScheduler for this.)
    func retryDeferred(_ tasks: [InferenceTask], now: Date) async {
        for task in tasks {
            guard case .deferred(let until) = results[task.id], until <= now else { continue }
            await run(task)
        }
    }
}

/// A complete screen over an `InferenceCoordinator`: both budgets, the latest plan with its
/// per-tier reasons, a Run button per feature, the consent switch, and the audit log.
///
/// The coordinator and `onConsentChange` are read once, when the view is first created (they are
/// held in `@State`). To change either, give the view a new identity with `.id(_:)`.
public struct QuotaPlannerDashboard: View {
    @State private var model: DashboardModel
    private let tasks: [InferenceTask]
    private let autoRun: [String]
    private let onJumpToReset: (@MainActor () async -> Date)?
    private let jumpAfterAutoRun: Bool

    /// - Parameters:
    ///   - tasks: the features to offer, one row each, in this order. Their `id`s must be unique:
    ///     rows, running state and results are keyed by id.
    ///   - autoRun: task ids to submit one after another the first time the screen appears
    ///     (scripted demos). It does not run again when the view reappears; if the view
    ///     disappears part-way, SwiftUI cancels the run and the remaining ids are not submitted.
    ///   - onJumpToReset: if set, a button that asks the host to move its clock to the next reset
    ///     and return the new time; deferred tasks that can now run are then submitted again.
    ///   - onConsentChange: called when the user changes the standing answer, so the host can
    ///     save it and pass it back as `InferenceCoordinator(consent:)` at the next launch.
    ///   - jumpAfterAutoRun: after `autoRun`, do what the jump button does (scripted demos).
    public init(
        coordinator: InferenceCoordinator,
        tasks: [InferenceTask],
        autoRun: [String] = [],
        onJumpToReset: (@MainActor () async -> Date)? = nil,
        onConsentChange: (@MainActor (ExternalConsent) -> Void)? = nil,
        jumpAfterAutoRun: Bool = false
    ) {
        let model = DashboardModel(coordinator: coordinator)
        model.onConsentChange = onConsentChange
        _model = State(initialValue: model)
        self.tasks = tasks
        self.autoRun = autoRun
        self.onJumpToReset = onJumpToReset
        self.jumpAfterAutoRun = jumpAfterAutoRun
    }

    public var body: some View {
        List {
            budgetSection
            latestSection
            featureSection
            consentSection
            logSection
        }
        .task {
            await model.refresh()
            guard !model.didAutoRun else { return }
            model.didAutoRun = true
            for id in autoRun {
                guard let task = tasks.first(where: { $0.id == id }) else { continue }
                await model.run(task)
            }
            if jumpAfterAutoRun { await jumpToResetAndRetry() }
        }
    }

    /// The jump button's action: move the host's clock to the next reset, refresh, and
    /// re-submit deferred tasks that can now run.
    private func jumpToResetAndRetry() async {
        guard let onJumpToReset else { return }
        let now = await onJumpToReset()
        await model.refresh()
        await model.retryDeferred(tasks, now: now)
    }

    @ViewBuilder private var budgetSection: some View {
        Section("Today's budget") {
            if let status = model.status {
                QuotaGauge(title: "Private Cloud Compute", snapshot: status.privateCloud)
                QuotaGauge(title: "External API (app cap)", snapshot: status.external)
            } else {
                ProgressView()
            }
            if onJumpToReset != nil {
                Button("Jump to the next reset and retry deferred work") {
                    Task { await jumpToResetAndRetry() }
                }
            }
        }
    }

    @ViewBuilder private var featureSection: some View {
        Section("Features") {
            if tasks.isEmpty {
                Text("No features configured.").foregroundStyle(.secondary)
            }
            ForEach(tasks) { task in
                FeatureRow(task: task, isRunning: model.running.contains(task.id), result: model.results[task.id],
                           run: { Task { await model.run(task) } })
            }
        }
    }

    @ViewBuilder private var consentSection: some View {
        Section {
            Picker("External API", selection: Binding(
                get: { model.consentSelection },
                set: { model.selectConsent($0) })) {
                Text("Ask").tag(ExternalConsent.notAsked)
                Text("Allow").tag(ExternalConsent.granted)
                Text("Never").tag(ExternalConsent.denied)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("External API (standing answer)")
        } footer: {
            Text("The external API sends a task's data to a third-party provider and is paid for. It is tried only after the device and Private Cloud Compute are ruled out (and, by default, only for interactive work). \"Ask\" offers a one-time approval each time.")
        }
    }

    @ViewBuilder private var latestSection: some View {
        let submission = model.status?.latestSubmission ?? []
        if let latest = submission.last {
            Section("Latest decision · \(latest.feature.rawValue)") {
                ForEach(submission) { record in
                    Text(record.outcome.explanation)
                        .font(record.id == latest.id ? .subheadline : .caption)
                        .foregroundStyle(record.id == latest.id ? .primary : .secondary)
                }
                PlanTraceView(evaluations: latest.evaluations)
                if case .askedConsent = latest.outcome, model.consentSelection == .notAsked,
                   let task = tasks.first(where: { $0.id == latest.taskID }),
                   !model.running.contains(task.id) {
                    Button("Allow once: send to the external API") {
                        Task { await model.run(task, allowExternalOnce: true) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    @ViewBuilder private var logSection: some View {
        if let records = model.status?.records, !records.isEmpty {
            Section("Decision log") {
                ForEach(records.reversed()) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.feature.rawValue).font(.subheadline.weight(.semibold))
                        Text(record.outcome.explanation).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct FeatureRow: View {
    let task: InferenceTask
    let isRunning: Bool
    let result: SubmissionResult?
    let run: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.feature.rawValue).font(.body.weight(.semibold))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if isRunning {
                    ProgressView()
                } else {
                    Button("Run", action: run).buttonStyle(.bordered)
                }
            }
            if let result {
                Text(result.explanation).font(.caption).foregroundStyle(color(for: result))
            }
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        var parts = [task.taskClass.description, "\(task.inputTokens.formatted()) tokens in"]
        if task.needsReasoning { parts.append("reasoning") }
        switch task.dataPolicy {
        case .onDeviceOnly: parts.append("stays on device")
        case .appleOnly: parts.append("Apple only")
        case .anyProvider: parts.append("external API with your OK")
        }
        return parts.joined(separator: " · ")
    }

    private func color(for result: SubmissionResult) -> Color {
        switch result {
        case .completed: .green
        case .needsConsent, .deferred: .blue
        case .refused, .failed: .orange
        case .cancelled: .secondary
        }
    }
}
