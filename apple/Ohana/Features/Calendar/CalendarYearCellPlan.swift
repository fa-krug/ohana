import SwiftUI

/// The calendar's smallest text: what the system calls the least that reads (11 pt, on the Mac 10).
/// Nothing in a grid is drawn smaller; what doesn't fit is left out.
nonisolated enum CalendarTextSize {
    #if os(macOS)
    static let minimum: CGFloat = 10
    #else
    static let minimum: CGFloat = 11
    #endif

    /// The sizes to try, largest first: the one Dynamic Type asks for, then the smallest.
    static func tries(_ scaled: CGFloat) -> [CGFloat] {
        scaled > minimum ? [scaled, minimum] : [minimum]
    }

    /// The largest size up to `scaled` at which `ems` (a text's width per point of its size) fit into
    /// `width`; nil when not even the smallest does.
    static func fitting(_ scaled: CGFloat, ems: CGFloat, width: CGFloat) -> CGFloat? {
        let size = min(max(scaled, minimum), width / ems)
        return size >= minimum ? size : nil
    }

    /// Two bold digits, and the widest weekday letter.
    static let twoDigits: CGFloat = 1.3
    static let letter: CGFloat = 1

    /// How far a text of a fixed style may shrink (`minimumScaleFactor`).
    static func scaleFactor(from size: CGFloat) -> CGFloat { min(1, minimum / size) }
}

/// What tells a type apart without its color (Differentiate Without Color): its symbol, and its
/// member's initial when another type of the year has the same one.
nonisolated struct CalendarTypeMark: Equatable {
    var icon: String
    var initial: String?

    /// A type as its mark is made from it: the symbol it draws, its member's name.
    struct Source {
        var id: String
        var icon: String
        var member: String?
    }

    /// The marks of a year's types by id.
    static func marks(_ types: [Source]) -> [String: CalendarTypeMark] {
        let shared = Dictionary(grouping: types, by: \.icon).mapValues(\.count)
        return Dictionary(types.map { type in
            let initial = type.member?.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() }
            let isShared = shared[type.icon, default: 0] > 1
            return (type.id, CalendarTypeMark(icon: type.icon, initial: isShared ? initial : nil))
        }, uniquingKeysWith: { first, _ in first })
    }
}

/// Where the details of a day of the year grid go, and which of them have room: worked out from their
/// sizes, in the cell's own coordinates. The types' marks come first, then the note's icon, the
/// weekday letter (or the day's number), the events and the birthday; one that would lie over an
/// earlier one moves aside, else a smaller size is tried, else it's left out (the day's details, its
/// tooltip and VoiceOver have it). Two or more events fall back to the dot, which always shows.
nonisolated struct CalendarYearCellPlan: Equatable {
    /// The details' sizes; several of one: its versions, the best first.
    struct Content: Equatable {
        var letter: [CGSize] = []
        /// The types' marks, only with Differentiate Without Color on; one per type.
        var types: [[CGSize]] = []
        var note: CGSize?
        var events = false
        /// The events' count in its capsule; empty for one event.
        var count: [CGSize] = []
        var dot: CGFloat = 0
        var cake: [CGSize] = []
    }

    /// A detail with room: the version that fits and where.
    struct Placed: Equatable {
        var version: Int
        var frame: CGRect
    }

    private(set) var letter: Placed?
    /// By type; nil: no room for it.
    private(set) var types: [Placed?] = []
    /// The types' bands are too thin for their marks: those with room are in a row over them.
    private(set) var typesInRow = false
    private(set) var note: CGRect?
    private(set) var count: Placed?
    private(set) var dot: CGRect?
    private(set) var cake: Placed?

    static let inset: CGFloat = 2
    /// How far two details may reach into each other: their boxes have air above and below the drawing,
    /// hardly any beside it.
    private static let overlap = CGSize(width: 0.5, height: 2)

    // swiftlint:disable:next cyclomatic_complexity function_body_length - one placement after the other
    init(size: CGSize, content: Content) {
        let cell = CGRect(origin: .zero, size: size)
        var taken: [CGRect] = []
        func fits(_ frame: CGRect, _ others: [CGRect]) -> Bool {
            cell.insetBy(dx: -0.5, dy: -0.5).contains(frame) && !others.contains { Self.meet($0, frame) }
        }
        let letters = content.letter.map { CGRect(origin: CGPoint(x: Self.inset, y: Self.inset), size: $0) }
        // What the marks and the icon keep clear of, if they can: the letter at its smallest.
        let wish = letters.last(where: { fits($0, []) }).map { [$0] } ?? []

        /// The first place that leaves the letter alone, else the first free one.
        func place(_ size: CGSize, in area: CGRect) -> CGRect? {
            let center = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                width: size.width, height: size.height)
            let trailing = area.maxX - 1 - size.width
            let places = [center, center.moved(left: trailing),
                          center.moved(left: trailing, top: area.maxY - 1 - size.height),
                          center.moved(left: trailing, top: area.minY + 1)]
            return places.first { fits($0, taken + wish) } ?? places.first { fits($0, taken) }
        }

        if !content.types.isEmpty {
            let bands = CGFloat(content.types.count)
            let band = (size.height - (bands - 1)) / bands
            if content.types.allSatisfy({ ($0.last?.height ?? 0) <= band }) {
                for (index, versions) in content.types.enumerated() {
                    let area = CGRect(x: 0, y: CGFloat(index) * (band + 1), width: size.width, height: band)
                    let placed = Self.first(versions) { place($0, in: area) }
                    types.append(placed)
                    if let placed { taken.append(placed.frame) }
                }
            } else {
                // Thin bands: the marks without their initials side by side, as many as fit.
                typesInRow = true
                let sizes = content.types.map { $0.last ?? .zero }
                var shown = 0, width: CGFloat = 0
                for mark in sizes where shown == types.count {
                    let next = width + (shown > 0 ? 2 : 0) + mark.width
                    if next <= size.width { width = next; shown += 1 }
                    types.append(nil)
                }
                var left = (size.width - width) / 2
                for index in 0..<shown {
                    let mark = sizes[index]
                    let frame = CGRect(x: left, y: (size.height - mark.height) / 2,
                                       width: mark.width, height: mark.height)
                    types[index] = Placed(version: content.types[index].count - 1, frame: frame)
                    taken.append(frame)
                    left = frame.maxX + 2
                }
                types += Array(repeating: nil, count: content.types.count - types.count)
            }
        }
        if let size = content.note, let frame = place(size, in: cell) {
            note = frame
            taken.append(frame)
        }
        if let version = letters.firstIndex(where: { fits($0, taken) }) {
            letter = Placed(version: version, frame: letters[version])
            taken.append(letters[version])
        }
        if content.events {
            func bottom(_ mark: CGSize) -> CGRect {
                CGRect(x: Self.inset, y: size.height - Self.inset - mark.height, width: mark.width, height: mark.height)
            }
            count = Self.first(content.count) { mark in fits(bottom(mark), taken) ? bottom(mark) : nil }
            if count == nil { dot = bottom(CGSize(width: content.dot, height: content.dot)) }
            if let frame = count?.frame ?? dot { taken.append(frame) }
        }
        cake = Self.first(content.cake) { mark in
            let frame = CGRect(x: size.width - 1 - mark.width, y: size.height - mark.height,
                               width: mark.width, height: mark.height)
            return fits(frame, taken) ? frame : nil
        }
    }

    /// Whether two details would lie over each other.
    static func meet(_ one: CGRect, _ other: CGRect) -> Bool {
        let common = one.intersection(other)
        return !common.isNull && common.width > overlap.width && common.height > overlap.height
    }

    private static func first(_ versions: [CGSize], _ place: (CGSize) -> CGRect?) -> Placed? {
        for (version, size) in versions.enumerated() {
            if let frame = place(size) { return Placed(version: version, frame: frame) }
        }
        return nil
    }
}

private nonisolated extension CGRect {
    func moved(left: CGFloat? = nil, top: CGFloat? = nil) -> CGRect {
        CGRect(x: left ?? minX, y: top ?? minY, width: width, height: height)
    }
}
