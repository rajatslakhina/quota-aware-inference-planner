import SwiftUI
import QuotaPlanner

/// Why a task went where it went: one row per tier the planner looked at.
public struct PlanTraceView: View {
    private let evaluations: [TierEvaluation]

    public init(evaluations: [TierEvaluation]) { self.evaluations = evaluations }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if evaluations.isEmpty {
                Text("No tiers were evaluated.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(evaluations, id: \.tier) { evaluation in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: symbol(for: evaluation.outcome))
                        .foregroundStyle(color(for: evaluation.outcome))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(evaluation.tier.description).font(.subheadline.weight(.semibold))
                        Text(text(for: evaluation.outcome)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func symbol(for outcome: TierEvaluation.Outcome) -> String {
        switch outcome {
        case .selected: "checkmark.circle.fill"
        case .skipped(.consentNotAsked): "questionmark.circle"
        case .skipped: "xmark.circle"
        }
    }

    private func color(for outcome: TierEvaluation.Outcome) -> Color {
        switch outcome {
        case .selected: .green
        case .skipped(.consentNotAsked): .blue
        case .skipped: .secondary
        }
    }

    private func text(for outcome: TierEvaluation.Outcome) -> String {
        switch outcome {
        case .selected(let assignment):
            switch assignment.tier {
            case .onDevice: "Chosen. Free and private."
            case .privateCloud, .externalAPI:
                assignment.estimate.chunks > 1
                    ? "Chosen: \(assignment.estimate.chunks) map requests + 1 reduce, all reserved before starting."
                    : "Chosen: 1 request, reserved before starting."
            }
        case .skipped(let reason): reason.explanation
        }
    }
}
