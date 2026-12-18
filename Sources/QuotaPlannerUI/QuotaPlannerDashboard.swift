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

    init(coordinator: InferenceCoordinator) { self.coordinator = coordinator }

    func refresh() async {
        status = await coordinator.status()
    }

    func run(_ task: InferenceTask) async {
        guard !running.contains(task.id) else { return }
        running.insert(task.id)
        let result = await coordinator.submit(task)
        results[task.id] = result
        running.remove(task.id)
        await refresh()
    }

    func setConsent(_ consent: ExternalConsent) async {
        await coordinator.setConsent(consent)
        await refresh()
    }
}

/// A complete screen over an `InferenceCoordinator`: both budgets, the latest plan with its
/// per-tier reasons, a Run button per feature, the consent switch, and the audit log.
public struct QuotaPlannerDashboard: View {
    @State private var model: DashboardModel
    private let tasks: [InferenceTask]
    private let autoRun: [String]
    private let onJumpToReset: (@MainActor () async -> Void)?

    /// - Parameters:
    ///   - tasks: the features to offer, one row each, in this order.
    ///   - autoRun: task ids to submit one after another when the screen appears (scripted demos).
    ///   - onJumpToReset: if set, a button that asks the host to move its clock to the next reset.
    public init(
        coordinator: InferenceCoordinator,
        tasks: [InferenceTask],
        autoRun: [String] = [],
        onJumpToReset: (@MainActor () async -> Void)? = nil
    ) {
        _model = State(initialValue: DashboardModel(coordinator: coordinator))
        self.tasks = tasks
        self.autoRun = autoRun
        self.onJumpToReset = onJumpToReset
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
            for id in autoRun {
                guard let task = tasks.first(where: { $0.id == id }) else { continue }
                await model.run(task)
            }
        }
    }

    @ViewBuilder private var budgetSection: some View {
        Section("Today's budget") {
            if let status = model.status {
                QuotaGauge(title: "Private Cloud Compute", snapshot: status.privateCloud)
                QuotaGauge(title: "External API (app cap)", snapshot: status.external)
            } else {
                ProgressView()
            }
            if let onJumpToReset {
                Button("Jump to the next reset") {
                    Task {
                        await onJumpToReset()
                        await model.refresh()
                    }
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
                           run: { Task { await model.run(task) } },
                           allowAndRun: {
                               Task {
                                   await model.setConsent(.granted)
                                   await model.run(task)
                               }
                           })
            }
        }
    }

    @ViewBuilder private var consentSection: some View {
        Section {
            Picker("Paid escalation", selection: Binding(
                get: { model.status?.consent ?? .notAsked },
                set: { newValue in Task { await model.setConsent(newValue) } })) {
                Text("Ask").tag(ExternalConsent.notAsked)
                Text("Allow").tag(ExternalConsent.granted)
                Text("Never").tag(ExternalConsent.denied)
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Paid escalation")
        } footer: {
            Text("Used only for interactive work, after on-device and Private Cloud Compute are ruled out.")
        }
    }

    /// The records of the most recent submission: the trailing run of records for one task
    /// (a fallback produces one record per attempt).
    private var latestSubmission: [DecisionRecord] {
        guard let records = model.status?.records, let last = records.last else { return [] }
        var run: [DecisionRecord] = []
        for record in records.reversed() {
            guard record.taskID == last.taskID, run.count < InferenceCoordinator.maximumAttempts else { break }
            run.insert(record, at: 0)
        }
        return run
    }

    @ViewBuilder private var latestSection: some View {
        let submission = latestSubmission
        if let latest = submission.last {
            Section("Latest decision · \(latest.feature.rawValue)") {
                ForEach(submission) { record in
                    Text(record.outcome.explanation)
                        .font(record.id == latest.id ? .subheadline : .caption)
                        .foregroundStyle(record.id == latest.id ? .primary : .secondary)
                }
                PlanTraceView(evaluations: latest.evaluations)
                if case .askedConsent = latest.outcome,
                   let task = tasks.first(where: { $0.id == latest.taskID }),
                   !model.running.contains(task.id) {
                    Button("Allow paid escalation and run") {
                        Task {
                            await model.setConsent(.granted)
                            await model.run(task)
                        }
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
    let allowAndRun: () -> Void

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
                if case .needsConsent = result, !isRunning {
                    Button("Allow paid escalation and run", action: allowAndRun)
                        .font(.caption)
                        .buttonStyle(.borderedProminent)
                }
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
        case .anyProvider: break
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
