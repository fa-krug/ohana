import SwiftUI

/// The days of the year grid, drawn as one view. As 365
/// cell views the year took long to lay out again at every change of its width (the assistant
/// panel sliding in, the window being resized), and as one canvas per month each canvas waited
/// for a new surface of its size. The grid's gestures find the days by position; VoiceOver (and
/// Switch Control) gets one element per day (`accessibilityChildren`, only built while one of them
/// is on), the Mac the tooltip and menu of the day under the pointer (`CalendarYearPointer`), the
/// iPad a menu per day.
/// Its text is never smaller than `CalendarTextSize.minimum`: which details a day has room for is
/// `CalendarYearCellPlan`'s to say. With Differentiate Without Color on, the types' marks
/// (`CalendarTypeMark`) are drawn on their colors.
/// The days themselves don't read the selection: what follows it (the selection, the fill
/// handle's preview, a drop and the focus) is drawn over them by `CalendarYearMarks`, so a drag
/// across the days redraws only those marks, not the year.
struct CalendarYearDays: View, Equatable {
    let store: CalendarStore
    let year: Int
    /// Where the days sit: the grid's layout without its labels and header (the days' own
    /// coordinates), plain or with the weekdays aligned.
    let layout: CalendarGridLayout.Year
    /// Plain: the weekday letter in each cell (with the weekdays aligned, the day's number instead).
    let showWeekday: Bool
    let iconSize: CGFloat

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColor
    /// Any assistive technology (VoiceOver, Switch Control, Voice Control…): only then are the
    /// days' accessibility elements built.
    @Environment(\.accessibilityEnabled) private var assistiveTechnology
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    static func == (a: Self, b: Self) -> Bool {
        a.store === b.store && a.year == b.year && a.layout == b.layout && a.showWeekday == b.showWeekday
            && a.iconSize == b.iconSize
    }

    /// The days of each month, January first, each month from the 1st, without the selection's marks.
    private var months: [[CalendarDayCell.Info]] {
        let context = store.contentContext()
        return (1...12).map { month in
            (1...CalendarMath.daysInMonth(year: year, month: month)).map {
                store.contentCell(Day(year: year, month: month, day: $0), context)
            }
        }
    }

    var body: some View {
        let months = months
        // Today read with the days (their `isToday` comes from the same redraw).
        CalendarYearCanvas(year: year, months: months, layout: layout,
                           showWeekday: showWeekday, iconSize: iconSize, scheme: scheme, today: CurrentDay.shared.day,
                           typeMarks: withoutColor ? store.typeMarks : [:])
            .equatable()
            .overlay(alignment: .topLeading) {
                CalendarYearMarks(store: store, year: year, layout: layout)
            }
            .frame(width: layout.cellWidth * CGFloat(layout.columns), height: layout.rowHeight * 12, alignment: .topLeading)
            .accessibilityElement(children: .contain)
            .modifier(CalendarYearAccessibility(enabled: assistiveTechnology || voiceOver || switchControl, store: store, year: year,
                                                layout: layout, months: months))
            #if os(iOS)
            .overlay(alignment: .topLeading) {
                // Touch has no pointer to follow: a menu per day (a long press).
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(months.indices, id: \.self) { month in
                        HStack(spacing: 0) {
                            CalendarYearLead(layout: layout, year: year, month: month)  // blank: no menu there
                            ForEach(months[month].indices, id: \.self) { index in
                                Color.clear
                                    .frame(width: layout.cellWidth, height: layout.rowHeight)
                                    .contentShape(.rect)
                                    .modifier(CalendarCellMenu(store: store,
                                                               day: Day(year: year, month: month + 1, day: index + 1)))
                            }
                        }
                    }
                }
            }
            #endif
    }
}

/// The blank columns before a month's 1st (aligned weekdays), as space.
private struct CalendarYearLead: View {
    let layout: CalendarGridLayout.Year
    let year: Int
    /// 0 = January.
    let month: Int

    var body: some View {
        Color.clear
            .frame(width: CGFloat(layout.offset(year: year, month: month + 1)) * layout.cellWidth,
                   height: layout.rowHeight)
            .accessibilityHidden(true)
    }
}

/// VoiceOver's (and Switch Control's) elements for the drawn days: one per day, with its label,
/// whether it is selected and its actions. Only while one of them is on (`enabled`): the 365
/// elements and their labels are built again at every change of the selection.
private struct CalendarYearAccessibility: ViewModifier {
    let enabled: Bool
    let store: CalendarStore
    let year: Int
    let layout: CalendarGridLayout.Year
    let months: [[CalendarDayCell.Info]]

    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityChildren {
                CalendarYearAccessibilityDays(store: store, year: year, layout: layout, months: months)
            }
        } else {
            content
        }
    }
}

/// The elements of `CalendarYearAccessibility`; reads the selection itself.
private struct CalendarYearAccessibilityDays: View {
    let store: CalendarStore
    let year: Int
    let layout: CalendarGridLayout.Year
    let months: [[CalendarDayCell.Info]]
    @Environment(CalendarActions.self) private var actions: CalendarActions?

    var body: some View {
        let selection = store.selection
        let selectionTypes = selection.isEmpty ? [] : store.selectionTypes
        VStack(alignment: .leading, spacing: 0) {
            ForEach(months.indices, id: \.self) { month in
                HStack(spacing: 0) {
                    CalendarYearLead(layout: layout, year: year, month: month)
                    ForEach(months[month].indices, id: \.self) { index in
                        let day = Day(year: year, month: month + 1, day: index + 1)
                        let info = withSelection(months[month][index], selected: selection.contains(day),
                                                 selectionTypes: selectionTypes)
                        Color.clear
                            .frame(width: layout.cellWidth, height: layout.rowHeight)
                            .accessibilityElement()
                            .accessibilityLabel(CalendarDayCell.accessibilityText(
                                day: day, types: info.types, note: info.note, events: info.events,
                                holidays: info.holidays, birthdays: info.birthdays, gap: info.gap))
                            .accessibilityAddTraits(info.selected ? [.isButton, .isSelected] : .isButton)
                            .modifier(CalendarDayAccessibilityActions(store: store, actions: actions, day: day,
                                                                      info: info))
                    }
                }
            }
        }
    }

    private func withSelection(_ info: CalendarDayCell.Info, selected: Bool, selectionTypes: Set<String>) -> CalendarDayCell.Info {
        guard selected else { return info }
        var info = info
        info.selected = true
        info.onTypes = selectionTypes
        return info
    }
}

/// What follows the selection on the year grid's days, drawn over them: the selection's tint and
/// border, the fill handle's preview, an event dragged over a day and the focused day's outline.
/// It alone reads them, so a change of the selection redraws only these marks.
private struct CalendarYearMarks: View {
    let store: CalendarStore
    let year: Int
    let layout: CalendarGridLayout.Year
    @Environment(\.calendarGridFocused) private var gridFocused

    var body: some View {
        let marks = CalendarYearMarksCanvas.Marks(
            selection: store.selection, preview: store.fill?.targetSet ?? [], drop: store.dropTarget,
            focus: gridFocused || store.dragging ? store.focus : nil)
        CalendarYearMarksCanvas(year: year, layout: layout, marks: marks)
            .equatable()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct CalendarYearMarksCanvas: View, Equatable {
    struct Marks: Equatable {
        var selection: Set<Day>
        var preview: Set<Day>
        var drop: Day?
        var focus: Day?
    }

    let year: Int
    let layout: CalendarGridLayout.Year
    let marks: Marks

    /// Where a day's shapes start, nil for a day of another year.
    private func origin(_ day: Day?) -> CGPoint? {
        guard let day, day.year == year else { return nil }
        let frame = layout.frame(of: day)
        return CGPoint(x: frame.minX + 1, y: frame.minY + 1)
    }

    var body: some View {
        let selected = marks.selection.compactMap(origin)
        let preview = marks.preview.subtracting(marks.selection).compactMap(origin)
        let drop = origin(marks.drop), focus = origin(marks.focus)
        let size = CGSize(width: layout.cellWidth - 2, height: layout.rowHeight - 2)
        Canvas { context, _ in
            let shapes = CalendarYearShapes(size: size)
            for o in selected {
                // A tint and a border, like `CalendarDayCell`.
                context.fill(shapes.shape.offsetBy(dx: o.x, dy: o.y), with: .color(Color.accentColor.opacity(0.3)))
                context.stroke(shapes.today.offsetBy(dx: o.x, dy: o.y), with: .color(.accentColor), lineWidth: 2)
            }
            for o in preview {
                context.fill(shapes.shape.offsetBy(dx: o.x, dy: o.y), with: .color(Color.accentColor.opacity(0.1)))
                context.stroke(shapes.border.offsetBy(dx: o.x, dy: o.y), with: .color(.accentColor),
                               style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
            }
            if let o = drop {
                // An event dragged over the grid would land here (shows on selected days too).
                context.fill(shapes.shape.offsetBy(dx: o.x, dy: o.y), with: .color(Color.accentColor.opacity(0.15)))
                context.stroke(shapes.border.offsetBy(dx: o.x, dy: o.y), with: .color(.accentColor),
                               style: StrokeStyle(lineWidth: 2, dash: [4, 2]))
            }
            if let o = focus {
                context.stroke(shapes.focus.offsetBy(dx: o.x, dy: o.y), with: .color(.accentColor), lineWidth: 3)
                context.stroke(shapes.focusInner.offsetBy(dx: o.x, dy: o.y), with: .color(.white), lineWidth: 1)
            }
        }
    }
}

/// The rounded shapes of a year grid's day (all days have the same size), at its origin.
private struct CalendarYearShapes {
    let shape: Path
    let border: Path
    let today: Path
    let focus: Path
    let focusInner: Path

    init(size: CGSize) {
        func rounded(_ inset: CGFloat) -> Path {
            RoundedRectangle(cornerRadius: max(0, 4 - inset), style: .continuous)
                .path(in: CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset))
        }
        shape = rounded(0)
        border = rounded(0.75)
        today = rounded(1)
        focus = rounded(1.5)
        focusInner = rounded(3.5)
    }
}

/// The drawing of `CalendarYearDays`: one canvas, drawn again when the days, the size, the color
/// scheme (dark mode draws grays darker), today (past days are faded) or the types' marks change.
private struct CalendarYearCanvas: View, Equatable {
    let year: Int
    let months: [[CalendarDayCell.Info]]
    let layout: CalendarGridLayout.Year
    let showWeekday: Bool
    let iconSize: CGFloat
    let scheme: ColorScheme
    let today: Day
    /// By type id, only with Differentiate Without Color on.
    let typeMarks: [String: CalendarTypeMark]

    private var cellWidth: CGFloat { layout.cellWidth }
    private var rowHeight: CGFloat { layout.rowHeight }

    /// The letters, the events' count and the cake.
    @ScaledMetric(relativeTo: .caption2) private var textSize: CGFloat = CalendarTextSize.minimum
    /// The comment's corner and the events' dot: marks, no text.
    @ScaledMetric(relativeTo: .caption2) private var cornerSize: CGFloat = 9
    @ScaledMetric(relativeTo: .caption2) private var dotSize: CGFloat = 8

    static func == (a: Self, b: Self) -> Bool {
        a.year == b.year && a.months == b.months && a.layout == b.layout
            && a.showWeekday == b.showWeekday && a.iconSize == b.iconSize && a.scheme == b.scheme
            && a.today == b.today && a.typeMarks == b.typeMarks
    }

    private func day(_ month: Int, _ index: Int) -> Day { Day(year: year, month: month + 1, day: index + 1) }

    var body: some View {
        Canvas { context, _ in
            var cache = DrawCache(size: CGSize(width: cellWidth - 2, height: rowHeight - 2), scheme: scheme)
            for (month, infos) in months.enumerated() {
                // The month's first column (aligned weekdays: its 1st's weekday; blanks stay empty).
                let offset = layout.offset(year: year, month: month + 1)
                for (index, info) in infos.enumerated() {
                    let origin = CGPoint(x: CGFloat(offset + index) * cellWidth + 1, y: CGFloat(month) * rowHeight + 1)
                    draw(day(month, index), info, at: origin, context, cache: &cache)
                }
            }
        }
    }

    // MARK: Drawing

    /// A text to draw, and its size: the height of what's drawn (the line's has air around it).
    private struct Glyphs {
        let text: GraphicsContext.ResolvedText
        let size: CGSize
    }

    /// What every day of a drawing shares, made once: the cell's rounded shapes (all days have
    /// the same size), the types' colors, the texts and where a day's details go.
    private struct DrawCache {
        /// A text with its font and ink.
        struct TextKey: Hashable { // swiftlint:disable:this nesting - only the cache has it
            var text = ""
            var icon: String?
            var size: CGFloat
            var weight: Font.Weight
            var ink: Color
            /// How high it draws, per point of its size: digits and capitals 0.75.
            var height: CGFloat = 0.75
        }

        /// What decides where a day's details go.
        struct PlanKey: Hashable { // swiftlint:disable:this nesting - only the cache has it
            var letter: String?
            var note: String?
            var types: [String]
            var events: Int
            var birthday: Bool
        }

        let size: CGSize
        let scheme: ColorScheme
        let shape: Path
        let border: Path
        let today: Path
        private var colors: [String: CalendarTypeColor] = [:]
        private var texts: [TextKey: Glyphs] = [:]
        var plans: [PlanKey: CalendarYearCellPlan] = [:]

        init(size: CGSize, scheme: ColorScheme) {
            self.size = size
            self.scheme = scheme
            let shapes = CalendarYearShapes(size: size)
            shape = shapes.shape
            border = shapes.border
            today = shapes.today
        }

        /// A type's color as drawn in the scheme, and its ink.
        mutating func color(_ hex: String) -> CalendarTypeColor {
            if let color = colors[hex] { return color }
            let color = CalendarTypeColor(hex, scheme: scheme)
            colors[hex] = color
            return color
        }

        mutating func glyphs(_ key: TextKey, in context: GraphicsContext) -> Glyphs {
            if let glyphs = texts[key] { return glyphs }
            let text: Text = if let icon = key.icon, key.text.isEmpty {
                Text(Image(systemName: icon))
            } else if let icon = key.icon {
                Text("\(Image(systemName: icon))\(Text(verbatim: key.text))")
            } else {
                Text(verbatim: key.text)
            }
            let resolved = context.resolve(text.font(.system(size: key.size, weight: key.weight).monospacedDigit())
                .foregroundStyle(key.ink))
            let width = resolved.measure(in: CGSize(width: 200, height: 200)).width
            let glyphs = Glyphs(text: resolved, size: CGSize(width: width, height: key.size * key.height))
            texts[key] = glyphs
            return glyphs
        }
    }

    /// A day whose details are drawn: where, over its types' colors (`filled`) in their ink or not.
    private struct DrawnDay {
        let day: Day
        let info: CalendarDayCell.Info
        let rect: CGRect
        let ink: Color
        let filled: Bool
        let context: GraphicsContext

        /// A frame of the cell's own coordinates in the drawing.
        func placed(_ frame: CGRect) -> CGRect { frame.offsetBy(dx: rect.minX, dy: rect.minY) }
    }

    /// The versions of a day's texts `CalendarYearCellPlan` chooses from (the cake's: `cakeKeys`).
    private struct DayTexts {
        let letter: [DrawCache.TextKey]
        let note: DrawCache.TextKey?
        let types: [[DrawCache.TextKey]]
        let count: [DrawCache.TextKey]
    }

    /// The texts of a day, their inks aside: the versions `CalendarYearCellPlan` chooses from.
    private func letterKeys(_ text: String, ink: Color) -> [DrawCache.TextKey] {
        CalendarTextSize.tries(textSize).map { DrawCache.TextKey(text: text, size: $0, weight: .medium, ink: ink) }
    }

    private func countKeys(_ events: Int) -> [DrawCache.TextKey] {
        let zoomed = textSize * markZoom
        return ([zoomed] + CalendarTextSize.tries(textSize)).map {
            DrawCache.TextKey(text: CalendarDayLook.eventCount(events), size: $0, weight: .bold, ink: .white)
        }
    }

    private var cakeKeys: [DrawCache.TextKey] {
        CalendarTextSize.tries(textSize).map {
            DrawCache.TextKey(text: "🎂", size: $0, weight: .regular, ink: .primary, height: 1.1)
        }
    }

    /// The mark's symbol with its initial, then without.
    private func markKeys(_ mark: CalendarTypeMark, ink: Color, types: Int) -> [DrawCache.TextKey] {
        let band = (rowHeight - 2 - CGFloat(types - 1)) / CGFloat(types)
        // Symbols draw a little higher than their size.
        let size = max(CalendarTextSize.minimum, min(iconSize, band / 1.2))
        let plain = DrawCache.TextKey(icon: mark.icon, size: size, weight: .semibold, ink: ink, height: 1.05)
        guard let initial = mark.initial else { return [plain] }
        var both = plain
        both.text = initial
        return [both, plain]
    }

    /// The events' mark grows a little with the zoom (up to 1.5 ×), so it stays easy to see.
    private var markZoom: CGFloat { min(1.5, max(1, min(cellWidth, rowHeight) / 30)) }

    private func capsule(_ count: CGSize) -> CGSize {
        let height = count.height + 4
        return CGSize(width: max(height, count.width + 5), height: height)
    }

    private func draw(_ day: Day, _ info: CalendarDayCell.Info, at origin: CGPoint, _ context: GraphicsContext,
                      cache: inout DrawCache) {
        let rect = CGRect(origin: origin, size: cache.size)
        let types = info.types
        let filled = !types.isEmpty
        let weekend = CalendarMath.isWeekend(day)
        let ink: Color = filled ? cache.color(types[0].color).ink : .primary
        let shape = cache.shape.offsetBy(dx: origin.x, dy: origin.y)

        // The day's content; before today and outside the legend's highlight faded (drawn into the
        // same context at a lower opacity: no layer per day). The marks of the selection, focus,
        // today and drops stay as they are.
        var cell = context
        cell.opacity = CalendarDayLook.contentOpacity(past: day < today, dimmed: info.dimmed)
        let faded = cell
        cell.clip(to: shape)
        cell.fill(shape, with: .color(CalendarDayLook.base(weekend: weekend, scheme: cache.scheme)))
        if filled {
            // Stacked bands with a point between them, "needs cover" ones striped in their ink.
            let count = CGFloat(types.count)
            let band = (rect.height - (count - 1)) / count
            for (i, type) in types.enumerated() {
                let r = CGRect(x: rect.minX, y: rect.minY + CGFloat(i) * (band + 1), width: rect.width, height: band)
                let color = cache.color(type.color)
                cell.fill(Path(r), with: .color(color.fill))
                if type.role == .needsCover {
                    var stripes = cell
                    stripes.clip(to: Path(r))
                    stripes.stroke(CalendarStripes.path(in: r), with: .color(color.ink.opacity(CalendarDayLook.stripeOpacity)),
                                   lineWidth: CalendarDayLook.stripeWidth)
                }
            }
            if weekend { cell.fill(Path(rect), with: .color(CalendarDayLook.weekendShade)) }
        }
        drawInfo(DrawnDay(day: day, info: info, rect: rect, ink: ink, filled: filled, context: cell), cache: &cache)

        if info.gap {
            faded.stroke(cache.border.offsetBy(dx: origin.x, dy: origin.y), with: .color(.red),
                         style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
        }
        if info.isToday {
            context.stroke(cache.today.offsetBy(dx: origin.x, dy: origin.y), with: .color(.accentColor), lineWidth: 2)
        }
        // The selection, the fill's preview, drops and the focus: `CalendarYearMarks`, on top.
    }
}

// MARK: A day's details

extension CalendarYearCanvas {
    /// The weekday letter (top left; with the weekdays aligned the day's number), the types' marks and
    /// the note's icon (in the middle, aside when the letter is there), a comment (a triangle top
    /// right), events (a dot bottom left; from two on their count in a capsule), a birthday (a cake
    /// bottom right): what has room.
    private func drawInfo(_ drawn: DrawnDay, cache: inout DrawCache) {
        let info = drawn.info
        if let note = info.note, !note.comment.isEmpty { drawComment(drawn) }
        let letter = letter(drawn.day)
        let note = info.note.flatMap { CalendarSymbol.drawable($0.icon) }
        let marks = info.types.map { typeMarks[$0.id] }
        let marked = marks.contains { $0 != nil }
        let key = DrawCache.PlanKey(letter: letter, note: note, types: marked ? info.types.map(\.id) : [],
                                    events: min(info.events.count, 10), birthday: !info.birthdays.isEmpty)
        guard letter != nil || note != nil || marked || key.events > 0 || key.birthday else { return }

        let texts = texts(drawn, letter: letter, note: note, marks: marked ? marks : [], cache: &cache)
        let plan = plan(key, texts, drawn.context, cache: &cache)
        drawMarks(plan, texts.types, drawn, cache: &cache)
        if let frame = plan.note, let note = texts.note {
            draw(note, in: drawn.placed(frame), drawn.context, cache: &cache)
        }
        if let letter = plan.letter {
            draw(texts.letter[letter.version], in: drawn.placed(letter.frame), drawn.context, cache: &cache)
        }
        drawEvents(plan, texts.count, drawn, cache: &cache)
        if let cake = plan.cake {
            draw(cakeKeys[cake.version], in: drawn.placed(cake.frame), drawn.context, cache: &cache)
        }
    }

    /// The weekday's letter, or aligned, where the header has the weekdays, which day of the month it is.
    private func letter(_ day: Day) -> String? {
        if layout.aligned { return String(day.day) }
        guard showWeekday else { return nil }
        return CalendarText.weekdayLetters[(CalendarMath.weekday(day) - (Calendar.current.firstWeekday - 1) + 7) % 7]
    }

    private func drawComment(_ drawn: DrawnDay) {
        let rect = drawn.rect
        var triangle = Path()
        triangle.move(to: CGPoint(x: rect.maxX - cornerSize, y: rect.minY))
        triangle.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        triangle.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + cornerSize))
        triangle.closeSubpath()
        drawn.context.fill(triangle, with: .color(drawn.filled ? drawn.ink.opacity(0.85) : .accentColor))
    }

    /// `marks`: the types', empty without any.
    private func texts(_ drawn: DrawnDay, letter: String?, note: String?, marks: [CalendarTypeMark?],
                       cache: inout DrawCache) -> DayTexts {
        let types = drawn.info.types, events = drawn.info.events.count
        // The theme color; on a type's color the cell's ink, which reads on it.
        let noteInk: Color = drawn.filled ? drawn.ink : .accentColor
        return DayTexts(
            letter: letter.map { letterKeys($0, ink: drawn.filled ? drawn.ink : .primary.opacity(0.65)) } ?? [],
            note: note.map {
                DrawCache.TextKey(icon: $0, size: iconSize, weight: .semibold, ink: noteInk, height: 1)
            },
            types: zip(types, marks).map { type, mark in
                mark.map { markKeys($0, ink: cache.color(type.color).ink, types: types.count) } ?? []
            },
            count: events > 1 ? countKeys(events) : []
        )
    }

    /// Where the details go: days that show the same share it.
    private func plan(_ key: DrawCache.PlanKey, _ texts: DayTexts, _ context: GraphicsContext,
                      cache: inout DrawCache) -> CalendarYearCellPlan {
        if let kept = cache.plans[key] { return kept }
        var content = CalendarYearCellPlan.Content(events: key.events > 0, dot: dotSize * markZoom)
        content.letter = texts.letter.map { cache.glyphs($0, in: context).size }
        content.note = texts.note.map { cache.glyphs($0, in: context).size }
        content.types = texts.types.map { $0.map { cache.glyphs($0, in: context).size } }
        content.count = texts.count.map { capsule(cache.glyphs($0, in: context).size) }
        content.cake = key.birthday ? cakeKeys.map { cache.glyphs($0, in: context).size } : []
        let plan = CalendarYearCellPlan(size: cache.size, content: content)
        cache.plans[key] = plan
        return plan
    }

    private func draw(_ key: DrawCache.TextKey, in frame: CGRect, _ context: GraphicsContext, cache: inout DrawCache) {
        context.draw(cache.glyphs(key, in: context).text, at: CGPoint(x: frame.midX, y: frame.midY))
    }

    private func drawMarks(_ plan: CalendarYearCellPlan, _ keys: [[DrawCache.TextKey]], _ drawn: DrawnDay,
                           cache: inout DrawCache) {
        for (index, mark) in plan.types.enumerated() {
            guard let mark, index < keys.count else { continue }
            let frame = drawn.placed(mark.frame)
            if plan.typesInRow {
                // Over the bands: each on its own color, a hairline of the card's color around it.
                let tile = frame.insetBy(dx: -1, dy: -1)
                drawn.context.fill(Path(roundedRect: tile.insetBy(dx: -1, dy: -1), cornerRadius: 4),
                                   with: .color(.cardBackground))
                drawn.context.fill(Path(roundedRect: tile, cornerRadius: 3),
                                   with: .color(cache.color(drawn.info.types[index].color).fill))
            }
            draw(keys[index][mark.version], in: frame, drawn.context, cache: &cache)
        }
    }

    /// The accent color with a hairline of the card's color around it, apart from the bands.
    private func drawEvents(_ plan: CalendarYearCellPlan, _ keys: [DrawCache.TextKey], _ drawn: DrawnDay,
                            cache: inout DrawCache) {
        let context = drawn.context
        if let count = plan.count {
            let frame = drawn.placed(count.frame)
            let radius = frame.height / 2
            context.fill(Path(roundedRect: frame.insetBy(dx: -1, dy: -1), cornerRadius: radius + 1),
                         with: .color(.cardBackground))
            context.fill(Path(roundedRect: frame, cornerRadius: radius), with: .color(.accentColor))
            draw(keys[count.version], in: frame, context, cache: &cache)
        } else if let dot = plan.dot.map(drawn.placed) {
            context.fill(Path(ellipseIn: dot.insetBy(dx: -1, dy: -1)), with: .color(.cardBackground))
            context.fill(Path(ellipseIn: dot), with: .color(.accentColor))
        }
    }
}

#if os(macOS)
/// The Mac's tooltip and menu for the year grid's days, which are drawn rows: one view follows
/// the pointer to the day under it. It lies over the grid, in its coordinate space `space`; the
/// grid's own gestures (selection, double click) still get the clicks.
struct CalendarYearPointer: View {
    let store: CalendarStore
    let layout: CalendarGridLayout.Year
    let space: String
    @State private var day: Day?

    var body: some View {
        Color.clear
            .contentShape(.rect)
            .onContinuousHover(coordinateSpace: .named(space)) { phase in
                switch phase {
                case let .active(point): day = layout.day(at: point, year: store.year)
                case .ended: day = nil
                }
            }
            .overlay(alignment: .topLeading) {
                if let day {
                    let frame = layout.frame(of: day)
                    Color.clear
                        .frame(width: frame.width, height: frame.height)
                        .help(tooltip(day))
                        .offset(x: frame.minX, y: frame.minY)
                        .id(day)
                }
            }
            .contextMenu {
                if let day { CalendarCellMenuItems(store: store, day: day) }
            }
    }

    private func tooltip(_ day: Day) -> String {
        CalendarDayCell.tooltip(day: day, types: store.cellTypes(on: day), note: store.notes[day],
                                events: store.events[day] ?? [], holidays: store.holidays[day] ?? [],
                                birthdays: store.birthdays[day] ?? [])
    }
}
#endif
