import Foundation

// A step's instruction, in which the step's ingredients are objects: highlighted, passed over by the
// cursor, and deleted as a whole, which takes the ingredient out of the step. What's stored stays
// plain text: an ingredient is wherever the text has its name as words of their own.

/// Where a step's ingredients are in its instruction, and what an edit or a cursor move does there.
/// Ranges and offsets are UTF-16, as the text views count.
enum RecipeStepText {
    struct Name: Equatable {
        /// The ingredient's row.
        let id: UUID
        let name: String
    }

    struct Mention: Equatable {
        /// The rows with this name (a recipe can have an ingredient twice).
        let ids: [UUID]
        let range: NSRange
    }

    /// The ingredients in `text`, first to last; a longer name goes before one inside it.
    static func mentions(of names: [Name], in text: String) -> [Mention] {
        var found: [Mention] = []
        for entry in names.sorted(by: { $0.name.count > $1.name.count }) where !entry.name.isEmpty {
            var from = text.startIndex
            while let range = text.range(of: entry.name, options: folding, range: from..<text.endIndex) {
                from = range.upperBound
                guard standsAlone(range, in: text) else { continue }
                let place = NSRange(range, in: text)
                if let same = found.firstIndex(where: { $0.range == place }) {
                    found[same] = Mention(ids: found[same].ids + [entry.id], range: place)
                } else if !found.contains(where: { NSIntersectionRange($0.range, place).length > 0 }) {
                    found.append(Mention(ids: [entry.id], range: place))
                }
            }
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    /// `selection` with no end inside an ingredient. An end that comes from the ingredient's edge
    /// goes on to its other side, so the cursor passes over it; else it goes to the nearer one.
    static func snapped(_ selection: NSRange, from old: NSRange, mentions: [Mention]) -> NSRange {
        func inside(_ offset: Int) -> NSRange? {
            mentions.first { $0.range.location < offset && offset < NSMaxRange($0.range) }?.range
        }
        func snap(_ offset: Int, from old: Int) -> Int {
            guard let range = inside(offset) else { return offset }
            if old == range.location { return NSMaxRange(range) }
            if old == NSMaxRange(range) { return range.location }
            return offset - range.location < NSMaxRange(range) - offset ? range.location : NSMaxRange(range)
        }
        let end = NSMaxRange(selection)
        guard selection.length > 0 else {
            return NSRange(location: snap(selection.location, from: old.location), length: 0)
        }
        // A word of the name picked with a double tap: the whole name.
        if let whole = mentions.first(where: { NSUnionRange($0.range, selection) == $0.range })?.range,
           old.length == 0 { return whole }
        let start = snap(selection.location, from: old.location)
        return NSRange(location: start, length: max(0, snap(end, from: NSMaxRange(old)) - start))
    }

    /// What replacing `range` does to the ingredients there.
    struct Edit: Equatable {
        /// What's replaced instead of the range asked for; nil: nothing, the edit is refused.
        var range: NSRange?
        /// The ingredients that go with it (unless the text names them elsewhere too).
        var touched: Set<UUID> = []
    }

    static func edit(_ range: NSRange, with replacement: String, mentions: [Mention]) -> Edit {
        if range.length == 0 {
            let isInside = mentions.contains {
                $0.range.location < range.location && range.location < NSMaxRange($0.range)
            }
            return Edit(range: isInside ? nil : range)
        }
        let hit = mentions.filter { NSIntersectionRange($0.range, range).length > 0 }
        let whole = hit.reduce(range) { NSUnionRange($0, $1.range) }
        // Part of a name replaced (a correction) would change its letters.
        guard whole == range || replacement.isEmpty else { return Edit(range: nil) }
        return Edit(range: whole, touched: Set(hit.flatMap(\.ids)))
    }

    static let folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    static func isWordPart(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func standsAlone(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex, isWordPart(text[text.index(before: range.lowerBound)]) { return false }
        if range.upperBound < text.endIndex, isWordPart(text[range.upperBound]) { return false }
        return true
    }
}
