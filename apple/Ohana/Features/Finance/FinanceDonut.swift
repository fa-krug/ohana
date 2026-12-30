import SwiftUI

/// A ring of slices, clockwise from the top. Drawn here, not with Swift Charts' `SectorMark`: on iOS 27
/// that trapped on a NaN in `Path.roundedSector` while the slices animated into another month's
/// amounts, with rounded corners and without.
struct FinanceDonut: View {
    struct Slice: Identifiable, Hashable {
        var id: String
        var label: String
        /// What VoiceOver reads after the label.
        var value: String
        var color: Color
        var cents: Int
    }

    let slices: [Slice]

    var body: some View {
        let ranges = Self.ranges(slices.map(\.cents))
        ZStack {
            ForEach(Array(zip(slices, ranges)), id: \.0.id) { slice, range in
                let shape = FinanceDonutSlice(start: range.lowerBound, end: range.upperBound)
                shape.fill(slice.color)
                    .contentShape(.accessibility, shape)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: slice.label))
                    .accessibilityValue(Text(verbatim: slice.value))
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// Where each amount's slice begins and ends, as shares of the ring; amounts that aren't
    /// positive get none of it.
    static func ranges(_ cents: [Int]) -> [ClosedRange<Double>] {
        let total = cents.reduce(0) { $0 + max(0, $1) }
        guard total > 0 else { return cents.map { _ in 0...0 } }
        var sum = 0
        return cents.map { cents in
            let start = Double(sum) / Double(total)
            sum += max(0, cents)
            return start...(Double(sum) / Double(total))
        }
    }
}

/// One slice of the ring, from `start` to `end` (shares of the whole turn). An animation takes both
/// through anything in between and a little beyond, so every value has to give a path.
nonisolated struct FinanceDonutSlice: Shape {
    var start: Double
    var end: Double

    /// The hole, as a share of the radius.
    static let hole = 0.62
    /// What a slice leaves free on each side, in points.
    static let inset = 1.5

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(start, end) }
        set { (start, end) = (newValue.first, newValue.second) }
    }

    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) / 2
        guard start.isFinite, end.isFinite, end > start, radius.isFinite, radius > 0 else { return Path() }
        let span = min(end - start, 1) * 2 * .pi
        let from = start * 2 * .pi - .pi / 2
        let outer = Self.gap(span: span, radius: radius)
        let inner = Self.gap(span: span, radius: radius * Self.hole)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.addArc(center: center, radius: radius, startAngle: .radians(from + outer),
                    endAngle: .radians(from + span - outer), clockwise: false)
        path.addArc(center: center, radius: radius * Self.hole, startAngle: .radians(from + span - inner),
                    endAngle: .radians(from + inner), clockwise: true)
        path.closeSubpath()
        return path
    }

    /// The angle left free on each side at `radius`: `inset` points, but never more than a quarter of
    /// the slice (a sliver stays visible) nor of what's left of the ring (the whole ring has no gap).
    static func gap(span: Double, radius: Double) -> Double {
        max(0, min(inset / radius, span / 4, (2 * .pi - span) / 4))
    }
}
