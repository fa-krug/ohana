import SwiftUI

/// The calendar (the web app's components/calendar/calendar-page.tsx): entry types per year,
/// day entries, notes, timed events and birthdays. A narrow calendar (phones, or a window or
/// split view too narrow for the year grid's weekday letters) scrolls through the year's months like the web's
/// month view; a wide one shows the year grid (12 months × 31 days, zoomable) or one month in
/// detail, with the selected days' details underneath, or beside it when there is room. On every
/// size the selection's actions and the type chips float in a glass bar at the bottom.
struct CalendarView: View {
    @Environment(FamilyContext.self) private var family
    @Environment(\.pageStores) private var pageStores
    @State private var store: CalendarStore?

    var body: some View {
        Group {
            if let store {
                CalendarPlannerView(store: store)
            } else {
                PageLoadingView()
            }
        }
        .ohanaBackground(ModuleTint.calendar)
        .navigationTitle("Calendar")
        .onAppear {
            guard store == nil else { return }
            // The shell's, so the page built again shows what it showed.
            let make = {
                let store = CalendarStore(api: family.api, readOnly: !family.canEdit,
                                          queueFile: CalendarStore.queueFile(for: family.api))
                #if os(macOS)
                // The Mac opens on today, its details beside the grid (a route selects its own day).
                if store.year == Day.today.year { store.select(.today) }
                #endif
                return store
            }
            store = pageStores?.store(for: family, make: make) ?? make()
        }
    }
}

enum CalendarMode: String {
    case year, month
}

struct CalendarPlannerView: View {
    @Environment(FamilyContext.self) private var family
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.undoManager) private var undoManager
    /// False while the iPhone's family page covers the page (`shellPageVisible`).
    @Environment(\.shellPageVisible) private var pageVisible
    @Bindable var store: CalendarStore
    @State private var actions: CalendarActions
    @AppStorage("ohana.calendar.mode") private var mode: CalendarMode = .year
    @AppStorage(CalendarZoom.key) private var zoom = CalendarZoom.initial
    @AppStorage(CalendarWeekdayAlignment.key) private var alignWeekdays = false
    @State private var month = Day.today.month
    @State private var reveal: CalendarReveal?
    /// The last step went to a later month: the grid slides in from the trailing edge.
    @State private var steppedForward = true
    /// The year a step from month to month went over to: that month stays, the year doesn't open
    /// on its start day.
    @State private var steppedIntoYear: Int?
    /// The year whose list of months has scrolled to the month it opens on: hidden until then, so
    /// it shows neither January first nor the last year's place, and then jumps.
    @State private var positionedYear: Int?
    /// Which layout the calendar's width allows (nil until measured). Only that, not the width:
    /// a width in the state would draw the whole page again at every step of a resize (the
    /// assistant panel sliding in), its toolbar and menus too.
    @State private var pageWidth: CalendarPageWidth?
    @State private var monthFrames = CalendarMonthFrames()
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .caption2) private var detailRowHeight: CGFloat = 104

    /// The web month view's gap between the days.
    static let monthSpacing: CGFloat = 3

    init(store: CalendarStore) {
        self.store = store
        _actions = State(initialValue: CalendarActions(store: store))
    }

    private var compact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    /// The list of months instead of the year grid: by the calendar's own width.
    private var monthList: Bool { compact || pageWidth == .list }

    /// The selected days' details in a column beside the grid instead of under it.
    private var sideColumn: Bool { pageWidth == .side }

    private var listPositioned: Bool { positionedYear == store.year }

    private var reloadKey: [Int] { [family.revision(.calendar), family.revision(.events), family.revision(.family)] }

    var body: some View {
        @Bindable var actions = actions
        LoadStateView(state: loadState, retry: { await store.load() }) { _ in
            if monthList { listLayout } else { wideLayout }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CalendarPageWidth.self) {
            CalendarLayoutRule.pageWidth($0.size.width)
        } action: { pageWidth = $0 }
        .toolbar { toolbar }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $actions.sheet) { sheet in
            switch sheet {
            case let .note(days): CalendarNoteSheet(store: store, days: days)
            case let .event(draft): CalendarEventSheet(store: store, draft: draft)
            case .details: CalendarDetailsSheet(store: store, actions: actions)
            case .repeatDays: CalendarRepeatSheet(store: store)
            case .help: CalendarHelpSheet()
            }
        }
        .environment(actions)
        .environment(\.calendarGridFocused, focused)
        .background { zoomShortcuts }
        .focusedSceneValue(\.newItem, store.readOnly ? nil : NewItemAction(title: "New Event") {
            actions.addEvent(on: store.selection.isEmpty ? nil : store.focus)
        })
        .focusedSceneValue(\.moduleMenu, moduleMenu)
        .task(id: reloadKey) { await store.load(quiet: store.isLoaded) }
        // Not while the iPhone keeps the page hidden; back on screen, what changed meanwhile.
        .task(id: pageVisible) {
            guard pageVisible else { return }
            if store.isLoaded { await store.load(quiet: true) }
            await store.poll()
        }
        .onAppear {
            let family = family
            store.notify = { area in family.didChange(area) }
            store.undoManager = undoManager
            // With a keyboard the arrows work right away, without a click into the grid first.
            if !compact { focused = true }
        }
        .onChange(of: undoManager) { _, manager in store.undoManager = manager }
        .onChange(of: family.pendingRoute, initial: true) {
            if let route = family.takeRoute(for: .calendar) { open(route) }
        }
        .background { CalendarFocusedMonth(store: store) { showMonth($0) } }
    }

    /// The saved copy shows as loaded.
    private var loadState: LoadState<Bool> {
        switch store.phase {
        case .loading: .loading
        case .loaded: .loaded(true)
        case let .failed(message): .failed(message)
        case .notFound:
            .failed(String(localized: "This calendar can’t be loaded: the family doesn’t exist (anymore), or you’re not a member of it."))
        }
    }

    // MARK: Routes

    /// `.calendarDay`: the day's year and month, the day selected with its details.
    private func open(_ route: AppRoute) {
        guard case let .calendarDay(day) = route else { return }
        showMonth(day.month, year: day.year)
        store.show(day)
        reveal = CalendarReveal(day)
        if monthList { actions.showDetails() } else { actions.sheet = nil }
    }

    private func jumpToGap() {
        if let day = store.nextGap() { reveal = CalendarReveal(day) }
    }

    /// The day to show when a year opens: the selected one, else today in its year.
    private var startDay: Day? {
        if let focus = store.focus, focus.year == store.year { return focus }
        return store.year == Day.today.year ? Day.today : nil
    }

    /// Back to today: its year, and its month in view.
    private func showToday() {
        showMonth(Day.today.month, year: Day.today.year)
        reveal = CalendarReveal(Day.today)
    }

    /// Shows a month (of another year too: `store.setYear`). On screen in detail it slides in from
    /// the side it lies on.
    private func showMonth(_ newMonth: Int, year: Int? = nil, animated: Bool = true) {
        let year = year ?? store.year
        guard newMonth != month || year != store.year else { return }
        // Before the step: the month leaving takes its side from it too.
        steppedForward = (year, newMonth) > (store.year, month)
        withAnimation(animated && mode == .month && !monthList ? Motion.step : nil) {
            store.setYear(year)
            month = newMonth
        }
    }

    /// The floating bar with the toast above it, at the bottom of the calendar.
    /// Given as a safe-area inset, so its real height (the toast's too) is what the scroll views
    /// leave free at their end: their last rows scroll clear of it.
    private func bottomBar(showDetails: Bool) -> some View {
        VStack(spacing: 0) {
            CalendarToast(store: store)
            CalendarSelectionBar(store: store, actions: actions, showDetails: showDetails)
        }
        // The assistant's button (iPhone) floats above it, not over its right end.
        .liftsAssistantButton()
    }

    // MARK: List of months (phones, narrow windows)

    /// The web's month view: one calendar per month for the whole year, the month's title
    /// sticking to the top while its days scroll by.
    private var listLayout: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if store.isViewer { readOnlyNote }
                    CalendarCoveragePill(store: store, onJump: { reveal = CalendarReveal($0) })
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .calendarYearHold(store)
                .modifier(CalendarListPositioned(positioned: listPositioned))
                let list = monthListHit
                LazyVStack(alignment: .leading, spacing: 6, pinnedViews: .sectionHeaders) {
                    ForEach(1...12, id: \.self) { m in
                        Section {
                            VStack(spacing: 0) {
                                CalendarWeekdayHeader(spacing: Self.monthSpacing)
                                CalendarMonthGrid(store: store, year: store.year, month: m, style: .month,
                                                  spacing: Self.monthSpacing, touch: calendarTouchInput, list: list,
                                                  onBegin: { focused = true }, onDoubleTap: { _ in actions.editNote() })
                                    .onGeometryChange(for: CGRect.self) {
                                        $0.frame(in: .named(CalendarMonthList.space))
                                    } action: { monthFrames.frames[m] = $0 }
                            }
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                        } header: {
                            monthTitle(m)
                        }
                    }
                }
                .frame(maxWidth: 736)
                .frame(maxWidth: .infinity)
                .coordinateSpace(.named(CalendarMonthList.space))
                .modifier(keyboard(enabled: !compact))
                .calendarYearFade(store)
                .modifier(CalendarListPositioned(positioned: listPositioned))
            }
            .refreshable { await store.load() }
            .safeAreaInset(edge: .bottom) { bottomBar(showDetails: true) }
            .task(id: store.year) {
                try? await Task.sleep(for: .milliseconds(80))
                // Another year meanwhile: its own task shows the list.
                guard !Task.isCancelled else { return }
                proxy.scrollTo(Self.monthID(startDay?.month ?? 1), anchor: .top)
                positionedYear = store.year
            }
            .onChange(of: reveal) { _, reveal in
                guard let reveal, reveal.day.year == store.year else { return }
                withAnimation(reveal.animated ? Motion.scroll : nil) {
                    proxy.scrollTo(Self.monthID(reveal.day.month), anchor: reveal.center ? .top : nil)
                }
            }
        }
    }

    private static func monthID(_ month: Int) -> String { "calendar-month-\(month)" }

    /// A month's sticking title (the web's `.mv-title`): in the accent color for this month.
    private func monthTitle(_ m: Int) -> some View {
        let current = m == CurrentDay.shared.day.month && store.year == CurrentDay.shared.day.year
        return Text(CalendarText.month(year: store.year, month: m))
            .font(.headline)
            .foregroundStyle(current ? Color.accentColor : .primary)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .accessibilityAddTraits(.isHeader)
            .id(Self.monthID(m))
    }

    /// Finds days across the months on screen, so a drag can select a range over several.
    private var monthListHit: CalendarMonthList {
        let frames = monthFrames
        let year = store.year
        let firstWeekday = Calendar.current.firstWeekday
        return CalendarMonthList(hit: { point, clamp in
            CalendarGridLayout.day(at: point, inMonths: frames.frames, year: year, firstWeekday: firstWeekday,
                                   spacing: Self.monthSpacing, clamp: clamp)
        })
    }

    // MARK: Year grid and month (iPad and Mac)

    /// Wide enough (`sideColumn`), the details are a column of their own beside the grid, top
    /// to top with it and scrolling on their own, the header above both; otherwise they follow
    /// the grid, no wider than a page of text. The bar's inset reaches both scroll views.
    private var wideLayout: some View {
        let side = sideColumn
        return VStack(alignment: .leading, spacing: 0) {
            if side {
                wideHeader
                    .padding([.horizontal, .top])
                    .padding(.bottom, 14)
            }
            HStack(alignment: .top, spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if !side { wideHeader }
                            VStack(alignment: .leading, spacing: 0) {
                                // The year and the month in detail cross-fade.
                                ZStack(alignment: .topLeading) {
                                    if mode == .year {
                                        CalendarYearGrid(store: store, reveal: reveal, onBegin: { focused = true },
                                                         onDoubleTap: { _ in actions.editNote() })
                                            .calendarYearFade(store)
                                            .transition(.opacity)
                                    } else {
                                        monthDetail
                                            .transition(.opacity)
                                    }
                                }
                                .animation(Motion.fade, value: mode)
                                // The year's types: what the colors mean, a click highlights a type's days.
                                CalendarLegend(store: store)
                                    .padding(.top, 12)
                                    .calendarYearFade(store)
                                    .calendarYearHold(store)
                            }
                            .contentCard(cornerRadius: 22, padding: 12)
                            .modifier(keyboard(enabled: true))
                            if !side {
                                CalendarSelectionDetailsCard(store: store, actions: actions,
                                                             maxWidth: CalendarLayoutRule.detailsMaxWidth)
                            }
                        }
                        // The card takes the other view's height, what's under it follows.
                        .animation(Motion.change, value: mode)
                        .padding(side ? [.horizontal, .bottom] : .all)
                    }
                    .refreshable { await store.load() }
                    .task(id: store.year) {
                        try? await Task.sleep(for: .milliseconds(80))
                        guard !Task.isCancelled else { return }
                        let stepped = steppedIntoYear == store.year
                        steppedIntoYear = nil
                        if stepped && mode == .month { return }
                        if let day = startDay { reveal = CalendarReveal(day, animated: false) }
                    }
                    .onChange(of: reveal) { _, reveal in
                        guard let reveal, reveal.day.year == store.year else { return }
                        if mode == .year {
                            withAnimation(reveal.animated ? Motion.scroll : nil) {
                                proxy.scrollTo(CalendarYearGrid.rowID(reveal.day.month), anchor: reveal.center ? .center : nil)
                            }
                        } else {
                            showMonth(reveal.day.month, animated: reveal.animated)
                        }
                    }
                }
                if side {
                    ScrollView {
                        CalendarSelectionDetailsCard(store: store, actions: actions, placeholder: true)
                            .padding([.trailing, .bottom])
                    }
                    .frame(width: CalendarLayoutRule.sideColumnWidth + 16)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { bottomBar(showDetails: false) }
    }

    /// The viewer's note and the coverage pill.
    private var wideHeader: some View {
        HStack {
            if store.isViewer { readOnlyNote }
            Spacer(minLength: 0)
            CalendarCoveragePill(store: store, onJump: { reveal = CalendarReveal($0) })
        }
        .calendarYearHold(store)
    }

    private var monthDetail: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(CalendarText.month(year: store.year, month: month))
                    .font(.title2.bold())
                    .contentTransition(.numericText(countsDown: !steppedForward))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    stepMonth(-1)
                } label: {
                    Label("Previous month", systemImage: "chevron.left")
                }
                Button("Today") { showToday() }
                Button {
                    stepMonth(1)
                } label: {
                    Label("Next month", systemImage: "chevron.right")
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            CalendarWeekdayHeader()
            // Another month slides in from the side it lies on. Each has a coordinate space of its
            // own (`CalendarMonthGrid.space`), so the two on screen meanwhile don't mix up.
            ZStack(alignment: .top) {
                CalendarMonthGrid(store: store, year: store.year, month: month, style: .detail,
                                  rowHeight: detailRowHeight, touch: calendarTouchInput,
                                  onBegin: { focused = true }, onDoubleTap: { _ in actions.editNote() })
                    .id(CalendarMonthGrid.space(year: store.year, month: month))
                    .transition(.step(forward: steppedForward))
            }
            .calendarYearFade(store)
            // Within the card, with room for the fill handle at the grid's corner.
            .clipShape(Rectangle().inset(by: -8))
        }
    }

    private func stepMonth(_ delta: Int) {
        let next = store.year * 12 + month - 1 + delta
        let year = next / 12
        if year != store.year { steppedIntoYear = year }
        showMonth(next % 12 + 1, year: year)
    }

    private var readOnlyNote: some View {
        Label("You are a viewer in this family: you can look at the calendar but not change it.", systemImage: "eye")
            .font(.subheadline)
            .contentCard(cornerRadius: 16, padding: 12, tint: ModuleTint.calendar)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        #if os(macOS)
        // Beside the title: centred, it left too little room on its right in a narrower window,
        // and the buttons (More among them) didn't show.
        ToolbarItem(placement: .navigation) {
            CalendarYearSwitcher(store: store)
        }
        #else
        ToolbarItem(placement: .principal) {
            CalendarYearSwitcher(store: store)
        }
        #endif
        if !monthList {
            ToolbarItem {
                Picker("View", selection: $mode) {
                    Label("Year", systemImage: "calendar").tag(CalendarMode.year)
                    Label("Month", systemImage: "calendar.day.timeline.left").tag(CalendarMode.month)
                }
                .pickerStyle(.segmented)
                .labelStyle(.titleOnly)
                .fixedSize()
            }
        }
        if !store.readOnly {
            ToolbarItem {
                Button {
                    store.performUndo()
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .disabled(!store.canUndo)
                .help("Undo (⌘Z)")
            }
            #if os(iOS)
            ToolbarSpacer(.fixed)
            #endif
        }
        ToolbarItem {
            Menu {
                CalendarDeferred { moreMenu }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    /// The toolbar's More menu. Its items read the selection, so they are built in a view of
    /// their own (`CalendarDeferred`): built with the toolbar, every change of the selection
    /// would redraw the whole calendar.
    @ViewBuilder
    private var moreMenu: some View {
        if !store.readOnly {
            // ⇧⌘Z stays in the Edit menu (the window's undo manager) and the grid's keys.
            Button("Redo", systemImage: "arrow.uturn.forward") { store.performRedo() }
                .disabled(!store.canRedo)
            Divider()
            Button("Add event", systemImage: "calendar.badge.plus") { actions.addEvent() }
            Divider()
        }
        Button("Select all", systemImage: "checkmark.circle") { store.selectAll() }
        Divider()
        Button("Copy days", systemImage: "doc.on.doc") { copy() }
            .disabled(store.selection.isEmpty)
        if !store.readOnly {
            Button("Cut days", systemImage: "scissors") { copy(); store.clearSelectedDays() }
                .disabled(store.selection.isEmpty)
            Button("Paste", systemImage: "doc.on.clipboard") { store.paste(text: CalendarPasteboard.string) }
                .disabled(store.selection.isEmpty)
        }
        if !monthList && mode == .year {
            Divider()
            Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom = CalendarZoom.step(zoom, 1) }
                .disabled(CalendarZoom.clamp(zoom) <= CalendarZoom.min)
            Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom = CalendarZoom.step(zoom, -1) }
                .disabled(CalendarZoom.clamp(zoom) >= CalendarZoom.max)
            Toggle(isOn: $alignWeekdays) {
                Label("Align weekdays", systemImage: "tablecells")
            }
        }
        Divider()
        Button("Help & shortcuts", systemImage: "questionmark.circle") { actions.showHelp() }
        Button("Calendar settings", systemImage: "slider.horizontal.3") { family.open(.settings(.calendar)) }
    }

    private var canZoom: Bool { !monthList && mode == .year }

    /// The Calendar menu (Mac menu bar, iPad ⌘-hold list): its commands with ⌘ shortcuts. The
    /// grid's own keys without ⌘ (N, E, G, 1–9…) only work while it has the focus.
    private var moduleMenu: ModuleMenu {
        ModuleMenu(title: "Calendar") {
            Button("Today") { showToday() }
                .keyboardShortcut("t", modifiers: .command)
            Button("Previous Year") { store.setYear(store.year - 1) }
                .keyboardShortcut("[", modifiers: .command)
            Button("Next Year") { store.setYear(store.year + 1) }
                .keyboardShortcut("]", modifiers: .command)
            Button("Next Gap") { jumpToGap() }
                .disabled(store.needsCoverTypes.isEmpty)
            Button("Reload") { Task { await store.load() } }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
            Button("Details") { actions.showDetails() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(store.selection.isEmpty)
            if !store.readOnly {
                Button("Icon & Note") { actions.editNote() }
                    .disabled(store.selection.isEmpty)
                Button("Repeat") { actions.repeatSelection() }
                    .disabled(!store.canRepeat)
                Button("Clear Days") { store.clearSelectedDays() }
                    .disabled(store.selection.isEmpty)
            }
            Button("Clear Selection") { store.deselect() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(store.selection.isEmpty)
            if !store.readOnly && !store.types.isEmpty {
                Divider()
                ForEach(Array(store.types.enumerated()), id: \.element.id) { index, type in
                    Toggle(type.name, isOn: Binding(get: { store.selectionHas(type.id) },
                                                    set: { _ in store.toggleOnSelection(type.id) }))
                        .keyboardShortcut(index < 9 ? KeyboardShortcut(KeyEquivalent(Character(String(index + 1))),
                                                                       modifiers: [.command, .option]) : nil)
                        .disabled(store.selection.isEmpty)
                }
            }
            Divider()
            Button("Zoom In") { zoom = CalendarZoom.step(zoom, 1) }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!canZoom || CalendarZoom.clamp(zoom) <= CalendarZoom.min)
            Button("Zoom Out") { zoom = CalendarZoom.step(zoom, -1) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!canZoom || CalendarZoom.clamp(zoom) >= CalendarZoom.max)
            Button("Actual Size") { zoom = CalendarZoom.step(zoom, 0) }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(!canZoom)
            Toggle("Align Weekdays", isOn: $alignWeekdays)
                .disabled(!canZoom)
            Divider()
            Button("Calendar Help") { actions.showHelp() }
        }
    }

    /// ⌘= zooms in too (the + key without Shift, like the web); a hidden button carries it.
    @ViewBuilder
    private var zoomShortcuts: some View {
        if canZoom {
            Button("Zoom In") { zoom = CalendarZoom.step(zoom, 1) }
                .keyboardShortcut("=", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    // MARK: Keyboard and clipboard

    private func keyboard(enabled: Bool) -> CalendarKeyboard {
        CalendarKeyboard(enabled: enabled, focused: $focused, handle: handleKey, copy: { store.copySelection() },
                         cut: {
                             let text = store.copySelection()
                             if text != nil { store.clearSelectedDays() }
                             return text
                         },
                         paste: { store.paste(text: $0) }, delete: { store.clearSelectedDays() })
    }

    private func copy() {
        if let text = store.copySelection() { CalendarPasteboard.copy(text) }
    }

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        let shift = press.modifiers.contains(.shift)
        let command = press.modifiers.contains(.command)
        let week = monthList || mode == .month ? 7 : 31
        let move = { (delta: Int) in
            if let day = store.moveFocus(delta, extend: shift) { reveal = CalendarReveal(day, center: false) }
        }
        switch press.key {
        case .leftArrow: move(-1)
        case .rightArrow: move(1)
        case .upArrow: move(-week)
        case .downArrow: move(week)
        case .escape:
            // The fill first, then the selection, then the legend's highlight.
            if store.cancelFill() { break }
            if !store.selection.isEmpty { store.deselect() } else { _ = store.clearHighlight() }
        case .delete, .deleteForward: store.clearSelectedDays()
        case .pageUp: store.setYear(store.year - 1)
        case .pageDown: store.setYear(store.year + 1)
        default:
            if press.characters == "?" {
                actions.showHelp()
                return .handled
            }
            let key = press.characters.lowercased()
            if command {
                switch key {
                case "z": shift ? store.performRedo() : store.performUndo()
                case "y": store.performRedo()
                case "a": store.selectAll()
                #if os(iOS)
                case "c": copy()
                case "x": copy(); store.clearSelectedDays()
                case "v": store.paste(text: CalendarPasteboard.string)
                #endif
                default: return .ignored
                }
            } else if let n = Int(key), (1...9).contains(n) {
                guard n <= store.types.count else { return .ignored }
                store.toggleOnSelection(store.types[n - 1].id)
            } else if key == "n" {
                actions.editNote()
            } else if key == "g" {
                jumpToGap()
            } else if key == "e" {
                actions.addEvent()
            } else if key == "i" || key == "\r" {
                if !store.selection.isEmpty { actions.showDetails() }
            } else {
                return .ignored
            }
        }
        return .handled
    }
}

/// Builds its content in a body of its own, so what the content reads of the store redraws
/// only it.
private struct CalendarDeferred<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// The month view follows the focused day. A view of its own: the focus changes with every
/// click and arrow key, and watched by the calendar it would redraw all of it each time.
private struct CalendarFocusedMonth: View {
    let store: CalendarStore
    let show: (Int) -> Void

    var body: some View {
        Color.clear.onChange(of: store.focus) { _, day in
            if let day, day.year == store.year { show(day.month) }
        }
    }
}

extension View {
    /// Fades the days as soon as another year is asked for and back in once it's there
    /// (`CalendarStore.yearLoading`), instead of showing an empty grid in between.
    func calendarYearFade(_ store: CalendarStore) -> some View { modifier(CalendarYearFade(store: store)) }

    /// Keeps the height while another year's types aren't there yet: what is under it doesn't jump
    /// up and down again.
    func calendarYearHold(_ store: CalendarStore) -> some View { modifier(CalendarYearHold(store: store)) }
}

/// Reads the store itself: the grid it's on isn't built again for the fade.
private struct CalendarYearFade: ViewModifier {
    let store: CalendarStore

    func body(content: Content) -> some View {
        let loading = store.yearLoading
        content.animation(loading ? nil : Motion.fade) { $0.opacity(loading ? 0.35 : 1) }
    }
}

private struct CalendarYearHold: ViewModifier {
    let store: CalendarStore
    /// Only used while the year loads, when it's this very height that is measured: no loop.
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        // A stack, as without types the content may be nothing at all, which has no frame.
        ZStack(alignment: .topLeading) { content }
            .frame(minHeight: store.yearLoading ? height : nil, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }
}

/// The list of months: gone at once when it has to scroll to another year's month, faded in there.
private struct CalendarListPositioned: ViewModifier {
    let positioned: Bool

    func body(content: Content) -> some View {
        content.animation(positioned ? Motion.fade : nil) { $0.opacity(positioned ? 1 : 0) }
    }
}

/// Where the months of the list are, for the drag across them: the gesture reads it, so
/// updating it doesn't redraw the calendar.
final class CalendarMonthFrames {
    var frames: [Int: CGRect] = [:]
}

/// The calendar's keys (arrows, 1–9, N, G, ?, …) and, on the Mac, the Edit menu's copy, cut,
/// paste and delete, while the grid has the focus (which it has from the start).
struct CalendarKeyboard: ViewModifier {
    let enabled: Bool
    let focused: FocusState<Bool>.Binding
    let handle: (KeyPress) -> KeyPress.Result
    let copy: () -> String?
    let cut: () -> String?
    let paste: (String?) -> Void
    let delete: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            // The focused day draws its own outline (`calendarGridFocused`), like the web's.
            content
                .focusable()
                .focused(focused)
                .defaultFocus(focused, true)
                .focusEffectDisabled()
                .onKeyPress(phases: .down) { handle($0) }
                #if os(macOS)
                .onCopyCommand { items(copy()) }
                .onCutCommand { items(cut()) }
                .onPasteCommand(of: [.plainText]) { _ in paste(CalendarPasteboard.string) }
                .onDeleteCommand { delete() }
                #endif
        } else {
            content
        }
    }

    private func items(_ text: String?) -> [NSItemProvider] {
        guard let text else { return [] }
        return [NSItemProvider(object: text as NSString)]
    }
}

/// What the calendar's own width allows: the list of months, the year grid with the details
/// under it, or with them in a column beside it.
nonisolated enum CalendarPageWidth: Equatable, Sendable {
    case list, stacked, side
}

nonisolated extension CalendarLayoutRule {
    static func pageWidth(_ width: CGFloat) -> CalendarPageWidth {
        if monthList(width: width, compact: false) { return .list }
        return width >= sideColumnFrom ? .side : .stacked
    }

    /// The details column beside the grid.
    static let sideColumnWidth: CGFloat = 340
    /// From this width on the details go beside the grid: the grid keeps the width it needs for
    /// its weekday letters (`monthListBelow`), the column and the gap come on top.
    static let sideColumnFrom: CGFloat = monthListBelow + sideColumnWidth + 16
    /// The details under the grid stay this narrow: their buttons stay near their text.
    static let detailsMaxWidth: CGFloat = 720
}
