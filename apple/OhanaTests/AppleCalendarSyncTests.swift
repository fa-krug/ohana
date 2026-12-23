import EventKit
import Foundation
import Testing
@testable import Ohana

private func d(_ s: String) -> Day { Day(s)! }

private let family = "fam1"
private let window = d("2026-10-01")...d("2027-11-01")

private func fields(_ day: String = "2026-11-05", last: String? = nil, start: String? = "09:00", end: String? = "10:00",
                    title: String = "Swimming", person: String = "", note: String = "", url: String = "",
                    rrule: String? = nil) -> OhanaSyncFields {
    OhanaSyncFields(date: d(day), endDate: d(last ?? day), start: start, end: end, title: title, person: person,
                    note: note, url: url, rrule: rrule)
}

private func ohana(_ id: String, _ f: OhanaSyncFields = fields(), externalId: String? = nil,
                   inWindow: Bool? = nil) -> OhanaSyncItem {
    OhanaSyncItem(id: id, externalId: externalId, fields: f, inWindow: inWindow ?? window.contains(f.date))
}

private func apple(_ id: String, key: String? = nil, _ f: AppleSyncFields? = nil, url: URL? = nil,
                   occurrences: [Day: AppleOccurrence]? = nil) -> AppleSyncEvent {
    AppleSyncEvent(localID: id, key: key ?? "ext-\(id)", url: url, fields: f ?? AppleSyncMapping.apple(fields()),
                   occurrences: occurrences)
}

private func copy(of o: OhanaSyncItem, id: String, occurrences: [Day: AppleOccurrence]? = nil) -> AppleSyncEvent {
    apple(id, AppleSyncMapping.apple(o.fields), url: AppleSyncMark.url(family: family, day: o.fields.date, .event(o.id)),
          occurrences: occurrences)
}

private func link(_ o: OhanaSyncItem, _ a: AppleSyncEvent, exceptions: [Day: AppleSyncException] = [:]) -> AppleSyncLink {
    AppleSyncLink(ohanaID: o.id, appleID: a.localID, appleKey: a.key, ohana: o.fields, apple: a.fields, exceptions: exceptions)
}

private func plan(ohana: [OhanaSyncItem] = [], apple: [AppleSyncEvent] = [], links: [AppleSyncLink] = [],
                  canEdit: Bool = true, spans: [AppleSyncSpan]? = nil, entryIDs: Set<String> = [],
                  entryRuns: [String: AppleSyncSpan] = [:], lookup: [String: AppleSyncLookup] = [:]) -> AppleSyncPlan {
    AppleSyncPlanner.plan(family: family, ohana: ohana, apple: apple, window: window, links: links, canEdit: canEdit,
                          spans: spans, entryIDs: entryIDs, entryRuns: entryRuns) { lookup[$0.appleID] ?? .gone }
}

/// A weekly series on Thursdays from 5 Nov 2026, its first three occurrences listed.
private func weekly(_ id: String = "s1", occurrences: [Day: OhanaOccurrence]? = nil) -> OhanaSyncItem {
    var item = ohana(id, fields(rrule: "FREQ=WEEKLY"))
    for day in ["2026-11-05", "2026-11-12", "2026-11-19"] {
        item.occurrences[d(day)] = .normal
        item.occurrenceFields[d(day)] = fields(day)
    }
    for (day, state) in occurrences ?? [:] {
        item.occurrences[day] = state
        if case let .changed(f) = state { item.occurrenceFields[day] = f }
    }
    return item
}

private let allThere: [Day: AppleOccurrence] = [d("2026-11-05"): .normal, d("2026-11-12"): .normal, d("2026-11-19"): .normal]

struct AppleSyncMappingTests {
    @Test func carriesThePersonAndTheLinkThere() {
        let o = fields(title: "Dentist", person: "Mia", note: "Bring the card", url: "https://doc.example")
        let a = AppleSyncMapping.apple(o)
        #expect(a.title == "Dentist (Mia)")
        #expect(a.notes == "Bring the card\n\nhttps://doc.example")
        // And back: the person and the link stay out of the title and the note.
        #expect(AppleSyncMapping.ohana(a, current: o) == o)
        var edited = a
        edited.title = "Dentist, new (Mia)"
        edited.notes = "Bring the card and the form\n\nhttps://doc.example"
        let back = AppleSyncMapping.ohana(edited, current: o)
        #expect(back.title == "Dentist, new")
        #expect(back.note == "Bring the card and the form")
        #expect(back.person == "Mia")
        #expect(back.url == "https://doc.example")
    }

    @Test func keepsTheDaysAndTheRule() {
        let o = fields("2026-11-05", last: "2026-11-07", start: "18:00", end: "11:00", rrule: "BYDAY=FR;FREQ=WEEKLY")
        #expect(o.rrule == "FREQ=WEEKLY;BYDAY=FR") // the server's way
        let a = AppleSyncMapping.apple(o)
        #expect(a.lastDay == d("2026-11-07"))
        #expect(a.rrule == "FREQ=WEEKLY;BYDAY=FR")
        #expect(AppleSyncMapping.ohana(a, current: o) == o)
        // An end before the start on one day isn't one.
        var oneDay = a
        oneDay.lastDay = oneDay.day
        #expect(AppleSyncMapping.ohana(oneDay, current: nil).end == nil)
    }

    @Test func leavesALongNoteAsAppleHasIt() {
        let long = String(repeating: "Dial in: 0800 123 456\n", count: 600) // longer than the server takes
        let a = AppleSyncFields(day: d("2026-11-05"), lastDay: d("2026-11-05"), start: "09:00", end: "10:00",
                                title: "Team call", location: "", notes: long)
        let imported = AppleSyncMapping.ohana(a, current: nil)
        #expect(imported.note.count == AppleSyncMapping.maxNote)
        // Moved in Ohana: the times are written, the cut note is not.
        var moved = imported
        moved.start = "10:00"
        moved.end = "11:00"
        #expect(AppleSyncMapping.unchangedTexts(moved, over: a) == (true, true, true))
        // The note edited in Ohana is.
        var edited = imported
        edited.note = "Dial in moved"
        #expect(AppleSyncMapping.unchangedTexts(edited, over: a).notes == false)
    }

    @Test func importsAnAppleEventWithinTheServersLimits() {
        let a = AppleSyncFields(day: d("2026-11-05"), lastDay: d("2026-11-05"), start: nil, end: nil,
                                title: "  ", location: String(repeating: "x", count: 400), notes: "")
        let o = AppleSyncMapping.ohana(a, url: URL(string: "https://club.example/plan"), current: nil)
        #expect(o.title == "Event")
        #expect(o.location.count == 300)
        #expect(o.url == "https://club.example/plan")
        #expect(AppleSyncMapping.ohana(a, url: URL(string: "ohana://f/x/calendar/2026-11-05"), current: nil).url == "")
    }

    @Test func marksOnlyItsOwnFamily() {
        let url = AppleSyncMark.url(family: family, day: d("2026-11-05"), .event("e1"))
        #expect(url.absoluteString == "ohana://f/fam1/calendar/2026-11-05?event=e1")
        #expect(AppleSyncMark(url, family: family) == .event("e1"))
        #expect(AppleSyncMark(url, family: "other") == nil)
        let entry = AppleSyncMark.url(family: family, day: d("2026-11-05"), .entry(["vacation"]))
        #expect(AppleSyncMark(entry, family: family) == .entry(["vacation"]))
        #expect(AppleSyncMark(URL(string: "https://example.com"), family: family) == nil)
        // The link opens the day in the app.
        #expect(AppRoute.parse(webPath: "/f/fam1/calendar/2026-11-05", tab: nil)?.1 == .calendarDay(d("2026-11-05")))
    }

    @Test func makesRunsOfEntryDaysPerYear() {
        let types: [Int: [CalendarEntryType]] = [
            2026: [CalendarEntryType(id: "vac", year: 2026, name: "Vacation", color: "#0f0", role: .covers)],
            2027: [CalendarEntryType(id: "vac", year: 2027, name: "Urlaub", color: "#0f0", role: .covers)],
        ]
        let entries: [Day: [String]] = [
            d("2026-12-30"): ["vac"], d("2026-12-31"): ["vac"], d("2027-01-01"): ["vac"],
            d("2027-01-04"): ["vac"], d("2026-01-02"): ["vac"], // before the window
            d("2026-11-02"): ["gone"], // a type that isn't there
        ]
        let spans = AppleSyncMapping.spans(entries: entries, types: types, window: window)
        #expect(spans == [
            AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-12-30"), last: d("2026-12-31")),
            AppleSyncSpan(typeIDs: ["vac"], title: "Urlaub", first: d("2027-01-01"), last: d("2027-01-01")),
            AppleSyncSpan(typeIDs: ["vac"], title: "Urlaub", first: d("2027-01-04"), last: d("2027-01-04"))
        ])
    }

    @Test func leavesOutTypesKeptOutOfAppleCalendar() {
        let types: [Int: [CalendarEntryType]] = [2026: [
            CalendarEntryType(id: "vac", year: 2026, name: "Vacation", color: "#0f0", role: .covers),
            CalendarEntryType(id: "shift", year: 2026, name: "Shift", color: "#00f", role: .none, appleSync: false),
            CalendarEntryType(id: "sick", year: 2026, name: "Sick", color: "#f00", role: .none, appleSync: true),
        ]]
        let entries: [Day: [String]] = [d("2026-11-02"): ["vac", "shift", "sick"]]
        let spans = AppleSyncMapping.spans(entries: entries, types: types, window: window)
        #expect(spans.map(\.typeIDs) == [["sick"], ["vac"]])
    }

    @Test func leavesOutTheDaysACoverOnlyTypeDoesntCover() {
        let types: [Int: [CalendarEntryType]] = [2026: [
            CalendarEntryType(id: "grandma", year: 2026, name: "Grandma", color: "#0f0", role: .covers, coverOnly: true),
            CalendarEntryType(id: "kita", year: 2026, name: "Kita closed", color: "#8b8d98", role: .needsCover),
        ]]
        let entries: [Day: [String]] = [
            d("2026-11-02"): ["grandma"], d("2026-11-03"): ["grandma", "kita"], d("2026-11-04"): ["grandma", "kita"],
            d("2026-11-05"): ["grandma"],
        ]
        let spans = AppleSyncMapping.spans(entries: entries, types: types, window: window)
        #expect(spans == [
            AppleSyncSpan(typeIDs: ["grandma"], title: "Grandma", first: d("2026-11-03"), last: d("2026-11-04")),
            AppleSyncSpan(typeIDs: ["kita"], title: "Kita closed", first: d("2026-11-03"), last: d("2026-11-04"))
        ])
    }

    @Test func namesTheMemberOfARunsType() {
        let types: [Int: [CalendarEntryType]] = [2026: [
            CalendarEntryType(id: "vac", year: 2026, name: "Vacation", memberId: "p1", color: "#30a46c", role: .covers),
            CalendarEntryType(id: "kita", year: 2026, name: "Kita closed", color: "#8b8d98", role: .needsCover),
            CalendarEntryType(id: "off", year: 2026, name: "Off", memberId: "gone", color: "#0090ff", role: .covers),
        ]]
        let entries: [Day: [String]] = [d("2026-11-02"): ["vac", "kita", "off"]]
        let spans = AppleSyncMapping.spans(entries: entries, types: types, members: ["p1": "Mia"], window: window)
        // "Type (Member)" like an event's person; nobody's type (or a member who's gone) by its name.
        #expect(spans.map(\.title) == ["Kita closed", "Vacation (Mia), Off"])
    }

    @Test func mergesTheEntriesThatMeanTheSame() {
        let types: [Int: [CalendarEntryType]] = [2026: [
            CalendarEntryType(id: "k1", year: 2026, name: "Closed", memberId: "mia", color: "#1", role: .needsCover),
            CalendarEntryType(id: "vac", year: 2026, name: "Vacation", memberId: "ann", color: "#2", role: .covers),
            CalendarEntryType(id: "k2", year: 2026, name: "Closed", memberId: "leo", color: "#3", role: .needsCover),
            CalendarEntryType(id: "off", year: 2026, name: "Off", memberId: "bob", color: "#4", role: .covers),
            CalendarEntryType(id: "sick", year: 2026, name: "Sick", memberId: "ann", color: "#5", role: .none),
            CalendarEntryType(id: "trip", year: 2026, name: "Trip", memberId: "bob", color: "#6", role: .none)
        ]]
        let entries: [Day: [String]] = [
            // Stored in any order: the types' counts.
            d("2026-11-02"): ["k2", "off", "k1", "vac"], d("2026-11-03"): ["k1", "vac", "k2", "off"],
            d("2026-11-04"): ["k2", "vac", "off"], d("2026-11-09"): ["sick", "trip"]
        ]
        let spans = AppleSyncMapping.spans(entries: entries, types: types,
                                           members: ["mia": "Mia", "leo": "Leo", "ann": "Ann", "bob": "Bob"],
                                           window: window)
        #expect(spans == [
            AppleSyncSpan(typeIDs: ["k1", "k2"], title: "Closed (Mia, Leo)",
                          first: d("2026-11-02"), last: d("2026-11-03")),
            AppleSyncSpan(typeIDs: ["vac", "off"], title: "Vacation (Ann), Off (Bob)",
                          first: d("2026-11-02"), last: d("2026-11-04")),
            // Mia's is over: from here on only Leo's.
            AppleSyncSpan(typeIDs: ["k2"], title: "Closed (Leo)", first: d("2026-11-04"), last: d("2026-11-04")),
            // Without a role they have nothing in common.
            AppleSyncSpan(typeIDs: ["sick"], title: "Sick (Ann)", first: d("2026-11-09"), last: d("2026-11-09")),
            AppleSyncSpan(typeIDs: ["trip"], title: "Trip (Bob)", first: d("2026-11-09"), last: d("2026-11-09"))
        ])
    }

    @Test func takesAMergedRunDeletedInAppleOutOfOhanaForEveryone() {
        let run = AppleSyncSpan(typeIDs: ["k1", "k2"], title: "Closed (Mia, Leo)",
                                first: d("2026-11-02"), last: d("2026-11-03"))
        let mark = AppleSyncMark.url(family: family, day: run.first, .entry(run.typeIDs))
        #expect(AppleSyncMark(mark, family: family) == .entry(["k1", "k2"]))
        let current = apple("m1", AppleSyncMapping.apple(run), url: mark)
        #expect(plan(apple: [current], spans: [run]).keepEntries == ["m1": run])
        #expect(plan(apple: [], spans: [run], entryRuns: ["m1": run]).steps == [.deleteOhanaEntries(run)])
        // Another device replaced it with one per type: put right, nothing deleted in Ohana.
        let single = AppleSyncSpan(typeIDs: ["k1"], title: "Closed (Mia)", first: run.first, last: run.last)
        let other = apple("m2", AppleSyncMapping.apple(single),
                          url: AppleSyncMark.url(family: family, day: single.first, .entry(single.typeIDs)))
        #expect(plan(apple: [other], spans: [run], entryRuns: ["m1": run]).steps
                == [.deleteEntry(appleID: "m2"), .createEntry(run)])
    }

    @Test func readsRunsRecordedOnePerType() throws {
        let run = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-11-02"), last: d("2026-11-03"))
        let data = try JSONEncoder().encode(run)
        #expect(try JSONDecoder().decode(AppleSyncSpan.self, from: data) == run)
        let old = try #require(String(data: data, encoding: .utf8))
            .replacingOccurrences(of: "\"typeIDs\":[\"vac\"]", with: "\"typeID\":\"vac\"")
        #expect(old.contains("\"typeID\""))
        #expect(try JSONDecoder().decode(AppleSyncSpan.self, from: Data(old.utf8)) == run)
    }

    @Test func groupsADaysTypesByNameAndSymbol() {
        let types = [
            CalendarEntryType(id: "k1", name: "Closed", memberId: "mia", color: "#1", role: .needsCover),
            CalendarEntryType(id: "vac", name: "Vacation", color: "#2", role: .covers),
            CalendarEntryType(id: "k2", name: "Closed", memberId: "leo", color: "#3", role: .needsCover)
        ]
        #expect(CalendarMath.byName(types).map { $0.map(\.id) } == [["k1", "k2"], ["vac"]])
    }

    @Test func turnsOhanasSeriesIntoAppleEventsAndBack() {
        let events = [
            CalendarEventSeries(id: "s1", date: d("2026-11-05"), start: "09:00", end: "10:00", title: "Swimming",
                                rrule: "FREQ=WEEKLY", exdates: [d("2026-11-19"), d("2030-01-01")],
                                overrides: [CalendarEventOverride(occurrence: d("2026-11-12"), date: d("2026-11-13"),
                                                                  endDate: d("2026-11-13"), start: "10:00", end: "11:00",
                                                                  title: "Swimming late")]),
            CalendarEventSeries(id: "e1", date: d("2025-01-01"), start: nil, end: nil, title: "Old"),
        ]
        let listed = [
            CalendarEvent(id: "s1", occurrence: d("2026-11-05"), date: d("2026-11-05"), start: "09:00", end: "10:00",
                          title: "Swimming", rrule: "FREQ=WEEKLY"),
            CalendarEvent(id: "s1", occurrence: d("2026-11-12"), date: d("2026-11-13"), start: "10:00", end: "11:00",
                          title: "Swimming late", rrule: "FREQ=WEEKLY"),
        ]
        let items = AppleCalendarSync.items(events, occurrences: listed, window: window, reach: AppleCalendarSync.reach(window))
        #expect(items[0].inWindow)
        #expect(items[0].occurrences == [
            d("2026-11-05"): .normal,
            d("2026-11-12"): .changed(fields("2026-11-13", start: "10:00", end: "11:00", title: "Swimming late")),
            d("2026-11-19"): .deleted,
        ])
        #expect(!items[1].inWindow)
        #expect(items[1].occurrences.isEmpty)
    }

    @Test func convertsRulesToEventKitAndBack() {
        for text in ["FREQ=DAILY", "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE", "FREQ=MONTHLY;BYDAY=-1FR",
                     "FREQ=MONTHLY;BYMONTHDAY=15;COUNT=10", "FREQ=YEARLY;BYDAY=2SU;BYMONTH=3",
                     "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1", "FREQ=WEEKLY;UNTIL=20271231"] {
            let rule = RepeatRule(text)!
            let back = RepeatRule(eventKit: rule.ekRule)?.string
            #expect(back == text, "\(text) came back as \(back ?? "nil")")
        }
    }

    @Test func readsAndWritesMultiDayEvents() {
        let store = EKEventStore()
        let event = EKEvent(eventStore: store)
        // Timed over three days.
        let o = fields("2026-11-05", last: "2026-11-07", start: "18:00", end: "11:00")
        AppleCalendarSync.write(o, to: event, isNew: true, rule: true)
        #expect(AppleCalendarSync.fields(event, rule: true) == AppleSyncMapping.apple(o))
        // Without an end: until the end of the last day.
        let open = fields("2026-11-05", last: "2026-11-07", start: "18:00", end: nil)
        AppleCalendarSync.write(open, to: event, isNew: false, rule: true)
        #expect(AppleCalendarSync.fields(event, rule: true) == AppleSyncMapping.apple(open))
        // All day, repeating.
        let allDay = fields("2026-11-05", last: "2026-11-06", start: nil, end: nil, rrule: "FREQ=YEARLY")
        AppleCalendarSync.write(allDay, to: event, isNew: false, rule: true)
        #expect(event.isAllDay)
        #expect(AppleCalendarSync.fields(event, rule: true) == AppleSyncMapping.apple(allDay))
    }
}

struct AppleSyncPlannerTests {
    @Test func copiesNewEventsBothWays() {
        let o = ohana("e1")
        let a = apple("a1", AppleSyncMapping.apple(fields(title: "Football")))
        let p = plan(ohana: [o, ohana("old", fields("2026-01-10"))], apple: [a])
        #expect(p.steps == [.createOhana(a), .createApple(o)]) // not the one before the window
    }

    @Test func leavesUnchangedLinksAlone() {
        let o = ohana("e1")
        let a = copy(of: o, id: "a1")
        let p = plan(ohana: [o], apple: [a], links: [link(o, a)])
        #expect(p.steps.isEmpty)
        #expect(p.keep == [link(o, a)])
    }

    @Test func sendsTheSideThatChanged() {
        let o = ohana("e1")
        let a = copy(of: o, id: "a1")
        let l = link(o, a)
        // Ohana made it three days long.
        let longer = ohana("e1", fields(last: "2026-11-07"))
        #expect(plan(ohana: [longer], apple: [a], links: [l]).steps == [.updateApple(longer, appleID: "a1")])
        // Apple moved it.
        var later = a
        later.fields.start = "11:00"
        later.fields.end = "12:00"
        #expect(plan(ohana: [o], apple: [later], links: [l]).steps
                == [.updateOhana(id: "e1", fields(start: "11:00", end: "12:00"), later)])
        // Apple made it repeat.
        var repeating = a
        repeating.fields.rrule = "FREQ=DAILY"
        #expect(plan(ohana: [o], apple: [repeating], links: [l]).steps
                == [.updateOhana(id: "e1", fields(rrule: "FREQ=DAILY"), repeating)])
        // Both: Ohana's wins.
        #expect(plan(ohana: [longer], apple: [later], links: [l]).steps == [.updateApple(longer, appleID: "a1")])
        // A viewer's Apple edit is put back.
        #expect(plan(ohana: [o], apple: [later], links: [l], canEdit: false).steps == [.updateApple(o, appleID: "a1")])
    }

    @Test func deletesWhatWentOnTheOtherSide() {
        let o = ohana("e1")
        let a = copy(of: o, id: "a1")
        let l = link(o, a)
        #expect(plan(ohana: [], apple: [a], links: [l]).steps == [.deleteApple(appleID: "a1")])
        #expect(plan(ohana: [o], apple: [], links: [l]).steps == [.deleteOhana(id: "e1")])
        // A viewer gets the copy back.
        #expect(plan(ohana: [o], apple: [], links: [l], canEdit: false).steps == [.createApple(o)])
        // Outside the window it is looked up.
        #expect(plan(ohana: [o], apple: [], links: [l], lookup: ["a1": .found(a)]).steps.isEmpty)
    }

    @Test func forgetsLinksOfPastEvents() {
        let o = ohana("e1", fields("2026-01-10"))
        let a = copy(of: o, id: "a1")
        let p = plan(ohana: [o], apple: [], links: [link(o, a)], lookup: ["a1": .found(a)])
        #expect(p.steps.isEmpty)
        #expect(p.keep.isEmpty)
    }

    @Test func findsALinkedEventByItsKeyWhenItsIDChanged() {
        let o = ohana("e1")
        let a = copy(of: o, id: "a1")
        var renamed = a
        renamed.localID = "a1-new"
        #expect(plan(ohana: [o], apple: [renamed], links: [link(o, a)]).steps.isEmpty)
    }

    @Test func holdsBackDeletingManyOhanaEventsAtOnce() {
        let events = (1...12).map { ohana("e\($0)") }
        let links = events.enumerated().map { i, o in link(o, copy(of: o, id: "a\(i)")) }
        let p = plan(ohana: events, apple: [], links: links)
        #expect(p.heldBack == 12)
        #expect(!p.steps.contains { if case .deleteOhana = $0 { true } else { false } })
        #expect(p.keep.count == 12)
    }

    @Test func linksWhatAnotherDeviceSynced() {
        // Another device copied the Ohana event into the same (iCloud) calendar.
        let o = ohana("e1")
        let a = copy(of: o, id: "a1")
        #expect(plan(ohana: [o], apple: [a]).steps == [.link(o, a, exceptions: [:])])
        // Another device imported the Apple event.
        let native = apple("a2", key: "uid-2", AppleSyncMapping.apple(fields(title: "Football")))
        let imported = ohana("e2", fields(title: "Football"), externalId: "uid-2")
        #expect(plan(ohana: [imported], apple: [native]).steps == [.link(imported, native, exceptions: [:])])
        // … and it differs: Ohana's wins.
        let renamed = ohana("e2", fields(title: "Football training"), externalId: "uid-2")
        #expect(plan(ohana: [renamed], apple: [native]).steps == [.updateApple(renamed, appleID: "a2")])
    }

    @Test func removesStaleAndDoubleCopies() {
        let o = ohana("e1")
        let a = copy(of: o, id: "a1")
        let twin = copy(of: o, id: "a2")
        let gone = copy(of: ohana("deleted"), id: "a3")
        let p = plan(ohana: [o], apple: [a, twin, gone], links: [link(o, a)])
        #expect(Set(p.steps.map { "\($0)" }) == Set([AppleSyncStep.deleteApple(appleID: "a2"),
                                                     .deleteApple(appleID: "a3")].map { "\($0)" }))
    }

    @Test func leavesOtherFamiliesCopiesAlone() {
        let other = apple("a1", url: AppleSyncMark.url(family: "fam2", day: d("2026-11-05"), .event("x")))
        #expect(plan(apple: [other]).steps.isEmpty)
    }

    @Test func aViewerImportsNothing() {
        #expect(plan(apple: [apple("a1")], canEdit: false).steps.isEmpty)
    }

    @Test func importsASeriesOnceAndItsOccurrencesInTheNextPass() {
        let series = apple("a1", AppleSyncMapping.apple(fields(rrule: "FREQ=WEEKLY")), occurrences: allThere)
        let p = plan(apple: [series])
        #expect(p.steps == [.createOhana(series)])
        #expect(p.needsAnotherPass)
    }

    @Test func syncsOccurrencesDeletedOrChangedOnOneSide() {
        let o = weekly()
        let a = copy(of: o, id: "a1", occurrences: allThere)
        // Deleted in Apple: deleted in Ohana.
        var deletedThere = a
        deletedThere.occurrences![d("2026-11-12")] = nil
        let p1 = plan(ohana: [o], apple: [deletedThere], links: [link(o, a)])
        #expect(p1.steps == [.deleteOhanaOccurrence(id: "s1", day: d("2026-11-12"))])
        #expect(p1.keep[0].exceptions == [d("2026-11-12"): AppleSyncException(ohana: .deleted, apple: .deleted)])
        // Changed in Apple: that occurrence changed in Ohana (the person kept).
        var moved = AppleSyncMapping.apple(fields("2026-11-13"))
        moved.rrule = nil
        var changedThere = a
        changedThere.occurrences![d("2026-11-12")] = .changed(moved)
        #expect(plan(ohana: [o], apple: [changedThere], links: [link(o, a)]).steps
                == [.updateOhanaOccurrence(id: "s1", day: d("2026-11-12"), fields("2026-11-13"))])
        // Deleted and changed in Ohana: in Apple too.
        let changedHere = weekly(occurrences: [d("2026-11-12"): .deleted, d("2026-11-19"): .changed(fields("2026-11-20"))])
        #expect(plan(ohana: [changedHere], apple: [a], links: [link(o, a)]).steps == [
            .deleteAppleOccurrence(appleID: "a1", day: d("2026-11-12"), ohanaID: "s1"),
            .updateAppleOccurrence(appleID: "a1", day: d("2026-11-19"), fields("2026-11-20"), ohanaID: "s1"),
        ])
    }

    @Test func leavesSettledOccurrencesAlone() {
        let o = weekly(occurrences: [d("2026-11-12"): .deleted])
        var a = copy(of: o, id: "a1", occurrences: allThere)
        a.occurrences![d("2026-11-12")] = nil
        let settled = [d("2026-11-12"): AppleSyncException(ohana: .deleted, apple: .deleted)]
        let p = plan(ohana: [o], apple: [a], links: [link(o, a, exceptions: settled)])
        #expect(p.steps.isEmpty)
        #expect(p.keep[0].exceptions == settled)
        // An Apple deletion Ohana took back can't be undone there: they stay apart, quietly.
        let restored = weekly()
        let apart = plan(ohana: [restored], apple: [a], links: [link(o, a, exceptions: settled)])
        #expect(apart.steps.isEmpty)
        #expect(apart.keep[0].exceptions == [d("2026-11-12"): AppleSyncException(ohana: .normal, apple: .deleted)])
    }

    @Test func aViewerPutsOccurrencesBack() {
        let o = weekly()
        var a = copy(of: o, id: "a1", occurrences: allThere)
        var moved = AppleSyncMapping.apple(fields("2026-11-13"))
        moved.rrule = nil
        a.occurrences![d("2026-11-12")] = .changed(moved)
        #expect(plan(ohana: [o], apple: [a], links: [link(o, a)], canEdit: false).steps
                == [.updateAppleOccurrence(appleID: "a1", day: d("2026-11-12"), fields("2026-11-12"), ohanaID: "s1")])
    }

    @Test func keepsTheEntryRunsInStep() {
        let span = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-11-02"), last: d("2026-11-06"))
        let current = apple("m1", AppleSyncMapping.apple(span),
                            url: AppleSyncMark.url(family: family, day: d("2026-11-02"), .entry(["vac"])))
        // As it should be: kept, and never imported.
        let kept = plan(apple: [current], spans: [span])
        #expect(kept.steps.isEmpty)
        #expect(kept.keepEntries == ["m1": span])
        // Shortened in Ohana: made again.
        let shorter = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-11-02"), last: d("2026-11-04"))
        #expect(plan(apple: [current], spans: [shorter]).steps == [.deleteEntry(appleID: "m1"), .createEntry(shorter)])
        // Entries turned off: removed.
        #expect(plan(apple: [current], spans: nil).steps == [.deleteEntry(appleID: "m1")])
        // A calendar that lost the link: known by its id.
        var unmarked = current
        unmarked.url = nil
        #expect(plan(apple: [unmarked], spans: [span], entryIDs: ["m1"]).steps.isEmpty)
    }

    @Test func remakesARunWhenItsTypeChangesMember() {
        let mia = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation (Mia)",
                                first: d("2026-11-02"), last: d("2026-11-06"))
        let current = apple("m1", AppleSyncMapping.apple(mia),
                            url: AppleSyncMark.url(family: family, day: d("2026-11-02"), .entry(["vac"])))
        #expect(plan(apple: [current], spans: [mia]).keepEntries == ["m1": mia])
        // Without its link (known by its id) it's still matched by its day and title.
        var unmarked = current
        unmarked.url = nil
        #expect(plan(apple: [unmarked], spans: [mia], entryIDs: ["m1"]).keepEntries == ["m1": mia])
        // Given to Leo: the title says so.
        let leo = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation (Leo)",
                                first: d("2026-11-02"), last: d("2026-11-06"))
        #expect(plan(apple: [current], spans: [leo]).steps == [.deleteEntry(appleID: "m1"), .createEntry(leo)])
    }

    @Test func takesARunDeletedInAppleOutOfOhana() {
        let span = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-11-02"), last: d("2026-11-06"))
        let other = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-12-21"), last: d("2026-12-23"))
        let kept = apple("m2", AppleSyncMapping.apple(other),
                         url: AppleSyncMark.url(family: family, day: other.first, .entry(["vac"])))
        let runs = ["m1": span, "m2": other]
        // m1 is gone from Apple: its days lose the type, and it isn't made again.
        let deleted = plan(apple: [kept], spans: [span, other], entryIDs: ["m1", "m2"], entryRuns: runs)
        #expect(deleted.steps == [.deleteOhanaEntries(span)])
        #expect(deleted.keepEntries == ["m2": other])
        // A viewer gets it back.
        let viewer = plan(apple: [kept], canEdit: false, spans: [span, other], entryRuns: runs)
        #expect(viewer.steps == [.createEntry(span)])
        // Changed in Ohana meanwhile: Ohana's run wins and is made.
        let longer = AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: d("2026-11-02"), last: d("2026-11-08"))
        #expect(plan(apple: [kept], spans: [longer, other], entryRuns: runs).steps == [.createEntry(longer)])
        // Another device made it again (a new copy): not a deletion.
        let copy = apple("m3", AppleSyncMapping.apple(span),
                         url: AppleSyncMark.url(family: family, day: span.first, .entry(["vac"])))
        #expect(plan(apple: [kept, copy], spans: [span, other], entryRuns: runs).steps.isEmpty)
        // Entries not synced any more: nothing deleted in Ohana.
        #expect(plan(apple: [kept], spans: nil, entryRuns: runs).steps == [.deleteEntry(appleID: "m2")])
    }

    @Test func holdsBackRunsMissingFromACalendarThatDidNotLoad() {
        let runs = Dictionary(uniqueKeysWithValues: (0..<3).map { index in
            let day = d("2026-11-0\(index + 2)")
            return ("m\(index)", AppleSyncSpan(typeIDs: ["vac"], title: "Vacation", first: day, last: day))
        })
        let spans = runs.values.sorted { $0.first < $1.first }
        let held = plan(apple: [], spans: spans, entryRuns: runs)
        #expect(held.heldBack == 3)
        #expect(!held.steps.contains { if case .deleteOhanaEntries = $0 { true } else { false } })
        // One run deleted from an otherwise empty calendar is the user's.
        let one = ["m0": spans[0]]
        #expect(plan(apple: [], spans: [spans[0]], entryRuns: one).steps == [.deleteOhanaEntries(spans[0])])
    }
}
