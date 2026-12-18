import SwiftUI
import QuotaPlanner

/// A ledger at a glance: one cell per request when the allowance is small enough to count,
/// a proportional bar otherwise. Used cells are orange, in-flight cells are yellow, free cells are
/// green, and the cells kept for interactive work are outlined in blue.
public struct QuotaGauge: View {
    private let title: String
    private let snapshot: QuotaSnapshot

    /// Above this many requests a row of cells stops being readable.
    static let maximumCells = 30

    public init(title: String, snapshot: QuotaSnapshot) {
        self.title = title
        self.snapshot = snapshot
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                Text("\(snapshot.headroom) of \(snapshot.allowance) left")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(snapshot.isApproachingLimit ? .orange : .secondary)
            }
            if snapshot.allowance == 0 {
                Text("No allowance.").font(.caption).foregroundStyle(.secondary)
            } else if snapshot.allowance <= Self.maximumCells {
                cells
            } else {
                bar
            }
            Text(caption).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var caption: String {
        var parts = ["\(snapshot.used) used", "\(snapshot.reserved) in flight"]
        if snapshot.interactiveReserve > 0 {
            parts.append("last \(snapshot.interactiveReserve) kept for what you ask next")
        }
        parts.append("resets \(snapshot.resetDate.shortDayTime)")
        return parts.joined(separator: " · ")
    }

    private enum CellState { case used, inFlight, free }

    /// Cell `index` (0-based) in fill order: used first, then in flight, then free. Written with
    /// subtractions of non-negative values so no sum can overflow.
    private func state(of index: Int) -> CellState {
        if index < snapshot.used { return .used }
        if index - snapshot.used < snapshot.reserved { return .inFlight }
        return .free
    }

    private func isKeptForInteractive(_ index: Int) -> Bool {
        snapshot.allowance - index <= snapshot.interactiveReserve
    }

    private var cells: some View {
        HStack(spacing: 4) {
            ForEach(0..<snapshot.allowance, id: \.self) { index in
                let kept = isKeptForInteractive(index)
                RoundedRectangle(cornerRadius: 4)
                    .fill(fill(for: state(of: index)))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(kept ? Color.blue : Color.clear, lineWidth: 2)
                    }
                    .frame(height: 22)
            }
        }
    }

    private func fill(for state: CellState) -> Color {
        switch state {
        case .used: .orange
        case .inFlight: .yellow.opacity(0.6)
        case .free: .green.opacity(0.35)
        }
    }

    private var bar: some View {
        GeometryReader { proxy in
            let total = Double(snapshot.allowance)
            let usedFraction = min(1, Double(snapshot.used) / total)
            let flightFraction = min(1 - usedFraction, Double(snapshot.reserved) / total)
            HStack(spacing: 0) {
                Rectangle().fill(Color.orange).frame(width: proxy.size.width * usedFraction)
                Rectangle().fill(Color.yellow.opacity(0.6)).frame(width: proxy.size.width * flightFraction)
                Rectangle().fill(Color.green.opacity(0.35))
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .frame(height: 14)
    }
}
