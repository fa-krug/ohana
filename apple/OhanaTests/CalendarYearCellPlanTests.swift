import CoreGraphics
import Testing
@testable import Ohana

/// What a day of the year grid has room for: nothing smaller than the smallest text, nothing over
/// something else; what doesn't fit is left out.
struct CalendarYearCellPlanTests {
    private typealias Plan = CalendarYearCellPlan
    /// An iPad's or a Mac window's cell at the whole year, and one zoomed in.
    private let small = CGSize(width: 26, height: 24)
    private let large = CGSize(width: 90, height: 80)

    /// Everything a day can have, two days' digits.
    private func everything(types: Int = 0) -> Plan.Content {
        let mark = [CGSize(width: 21, height: 12), CGSize(width: 13, height: 12)]
        return Plan.Content(letter: [CGSize(width: 14, height: 8)], types: Array(repeating: mark, count: types),
                     note: CGSize(width: 13, height: 12), events: true, count: [CGSize(width: 15, height: 12)], dot: 8,
                     cake: [CGSize(width: 14, height: 12)])
    }

    private func frames(_ plan: Plan) -> [CGRect] {
        let others = [plan.note, plan.letter?.frame, plan.count?.frame, plan.cake?.frame]
        return (plan.types.map { $0?.frame } + others).compactMap(\.self)
    }

    private func isTidy(_ plan: Plan, in size: CGSize) -> Bool {
        let all = frames(plan), cell = CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5)
        return all.allSatisfy(cell.contains) && all.indices.allSatisfy { index in
            all.indices.allSatisfy { $0 == index || !Plan.meet(all[index], all[$0]) }
        }
    }

    @Test func textIsNeverSmallerThanTheSystemsLeast() {
        #if os(macOS)
        #expect(CalendarTextSize.minimum == 10)
        #else
        #expect(CalendarTextSize.minimum == 11)
        #endif
        let least = CalendarTextSize.minimum
        #expect(CalendarTextSize.tries(least - 3) == [least])
        #expect(CalendarTextSize.tries(least) == [least])
        #expect(CalendarTextSize.tries(20) == [20, least])
        // The header: as large as the column allows, or not at all.
        #expect(CalendarTextSize.fitting(20, ems: CalendarTextSize.twoDigits, width: 100) == 20)
        #expect(CalendarTextSize.fitting(20, ems: 1.25, width: 15) == 12)
        #expect(CalendarTextSize.fitting(least, ems: CalendarTextSize.twoDigits, width: 10) == nil)
        #expect(CalendarTextSize.fitting(8, ems: 1, width: 100) == least)
        #expect(abs(15 * CalendarTextSize.scaleFactor(from: 15) - least) < 0.001)
        #expect(CalendarTextSize.scaleFactor(from: 8) == 1)
    }

    @Test func aRoomyDayHasEverything() {
        let plan = Plan(size: large, content: everything(types: 1))
        #expect(plan.letter != nil && plan.note != nil && plan.count != nil && plan.cake != nil)
        #expect(plan.types.first??.version == 0) // with the member's initial
        #expect(isTidy(plan, in: large))
    }

    @Test func aSmallDayLeavesOutWhatHasNoRoom() {
        for types in 0...4 {
            let plan = Plan(size: small, content: everything(types: types))
            #expect(isTidy(plan, in: small), "\(types) types")
            // There is always a sign of the events.
            #expect(plan.count != nil || plan.dot != nil)
        }
        // Too small for any text: only the dot.
        let tiny = Plan(size: CGSize(width: 9, height: 9), content: everything(types: 2))
        #expect(frames(tiny).isEmpty && tiny.dot != nil)
        // Two or more events: their count where it fits.
        let counts = [CGSize(width: 40, height: 20), CGSize(width: 15, height: 12)]
        let events = Plan(size: small, content: Plan.Content(events: true, count: counts, dot: 8))
        #expect(events.count?.version == 1 && events.dot == nil)
    }

    @Test func theIconGoesAsideForTheLetter() throws {
        var content = Plan.Content(note: CGSize(width: 13, height: 12))
        let alone = try #require(Plan(size: small, content: content).note)
        #expect(alone.midX == 13 && alone.midY == 12)
        content.letter = [CGSize(width: 9, height: 8)]
        let plan = Plan(size: small, content: content)
        let icon = try #require(plan.note)
        #expect(plan.letter != nil && icon.minX > alone.minX)
        // No room for both: the icon, someone chose it.
        content.letter = [CGSize(width: 14, height: 8)]
        let narrow = Plan(size: CGSize(width: 16, height: 16), content: content)
        #expect(narrow.note != nil && narrow.letter == nil)
    }

    @Test func aLargerTextFallsBackToTheSmallest() {
        let content = Plan.Content(letter: [CGSize(width: 40, height: 20), CGSize(width: 14, height: 8)])
        #expect(Plan(size: small, content: content).letter?.version == 1)
        #expect(Plan(size: large, content: content).letter?.version == 0)
    }

    @Test func everyBandHasItsMarkOrTheyStandInARow() throws {
        let mark = [CGSize(width: 11, height: 10)]
        let two = Plan(size: CGSize(width: 40, height: 30), content: Plan.Content(types: [mark, mark]))
        let first = try #require(two.types[0]?.frame), second = try #require(two.types[1]?.frame)
        #expect(!two.typesInRow && first.maxY <= 15 && second.minY >= 15)
        // Three bands of 7 points: side by side, as many as fit (two of 11 in 26).
        let three = Plan(size: small, content: Plan.Content(types: [mark, mark, mark]))
        #expect(three.typesInRow && three.types.count == 3)
        #expect(three.types.compactMap(\.self).count == 2 && three.types[2] == nil)
        #expect(isTidy(three, in: small))
    }

    @Test func aMarkNamesTheMemberWhereSymbolsAreShared() {
        let marks = CalendarTypeMark.marks([
            .init(id: "a", icon: "sun.max", member: "Anna Parker"), .init(id: "b", icon: "sun.max", member: "ben"),
            .init(id: "c", icon: "airplane", member: "Anna Parker"), .init(id: "d", icon: "sun.max", member: nil)
        ])
        #expect(marks["a"] == CalendarTypeMark(icon: "sun.max", initial: "A"))
        #expect(marks["b"] == CalendarTypeMark(icon: "sun.max", initial: "B"))
        #expect(marks["c"] == CalendarTypeMark(icon: "airplane"))
        #expect(marks["d"] == CalendarTypeMark(icon: "sun.max"))
    }
}
