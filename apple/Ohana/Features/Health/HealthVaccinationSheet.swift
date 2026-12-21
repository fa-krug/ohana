import SwiftUI

/// Adds a vaccination the schedule doesn't have (travel vaccines, FSME, hepatitis, a catch-up …)
/// for a member: its name (common ones and the member's own offered as they type), when, a note
/// and, if wanted, when the next dose is due (then it's due and reminded from that day).
/// The server keeps it as "other:<name>" (server/lib/health/schedule.ts); the same name again
/// (case ignored) is another dose of it. Works without a birthday.
struct HealthVaccinationSheet: View {
    @Environment(FamilyContext.self) private var family
    @Environment(HealthStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let member: HealthMember
    @State private var name = ""
    @State private var date = Date()
    @State private var unknownDate = false
    @State private var note = ""
    @State private var remind = false
    @State private var nextDate = Day.today.adding(months: 12).date
    @State private var saving = false
    @FocusState private var nameFocused: Bool

    /// The server's limit (`MAX_CUSTOM_NAME`).
    static let maxName = 60

    private var trimmedName: String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private var range: ClosedRange<Date> {
        (member.birthday?.date ?? .distantPast)...max(Date(), member.birthday?.date ?? .distantPast)
    }

    private var canSave: Bool {
        !saving && store.canChange && !trimmedName.isEmpty && trimmedName.count <= Self.maxName
    }

    /// The member's own first, then the common ones; those containing what's typed, not what's
    /// typed itself.
    private var suggestions: [String] {
        let own = member.items.filter(\.custom).map(\.title)
        var seen = Set<String>()
        let all = (own + Self.common).filter { seen.insert($0.lowercased()).inserted }
        let typed = trimmedName
        guard !typed.isEmpty else { return all }
        return all.filter {
            $0.localizedStandardContains(typed)
                && $0.compare(typed, options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Vaccination", text: $name, prompt: Text("e.g. FSME, Hepatitis A"))
                        .focused($nameFocused)
                        .submitLabel(.done)
                    if trimmedName.count > Self.maxName {
                        Text("At most \(Self.maxName) characters")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    let what = Text("For vaccinations outside the usual schedule, like travel vaccines.")
                    Text("\(what) \(Text("Each dose is added on its own."))")
                }

                if !suggestions.isEmpty {
                    Section("Suggestions") {
                        ForEach(suggestions.prefix(8), id: \.self) { suggestion in
                            Button(suggestion) { pick(suggestion) }
                                .foregroundStyle(.primary)
                        }
                    }
                }

                Section {
                    Toggle("Date unknown", isOn: $unknownDate)
                    if !unknownDate {
                        DatePicker("Date", selection: $date, in: range, displayedComponents: .date)
                    }
                    TextField("Note (e.g. the vaccine or the doctor)", text: $note, axis: .vertical)
                }

                HealthNextDoseSection(remind: $remind, date: $nextDate, after: unknownDate ? Date() : date)
            }
            .formStyle(.grouped)
            .navigationTitle(Text(verbatim: "\(String(localized: "Add Vaccination")) · \(member.name)"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CancelButton(hasChanges: !trimmedName.isEmpty || !note.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { save() }
                        .disabled(!canSave)
                }
            }
            .onAppear { nameFocused = true }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    /// A suggestion taken: one of the member's own brings its interval along.
    private func pick(_ suggestion: String) {
        name = suggestion
        let own = member.items.first { $0.custom && $0.title.lowercased() == suggestion.lowercased() }
        if let next = own?.nextDose(after: unknownDate ? .today : Day(date)) {
            remind = true
            nextDate = next.date
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        let input = HealthRecordInput(
            code: HealthItem.customCode(trimmedName),
            day: unknownDate ? nil : Day(date),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            next: HealthNextDoseSection.next(remind: remind, date: nextDate, after: unknownDate ? nil : Day(date)))
        perform {
            defer { saving = false }
            try await store.record(family, member: member.id, [input])
            dismiss()
        }
    }

    /// Vaccinations people commonly add that the schedule doesn't have.
    static var common: [String] {
        [
            String(localized: "Tick-borne encephalitis (TBE)"),
            String(localized: "Hepatitis A"),
            String(localized: "Hepatitis B"),
            String(localized: "Hepatitis A + B"),
            String(localized: "Rabies"),
            String(localized: "Typhoid"),
            String(localized: "Yellow fever"),
            String(localized: "Cholera"),
            String(localized: "Japanese encephalitis"),
            String(localized: "Meningococcal ACWY"),
            String(localized: "Dengue"),
            String(localized: "Chikungunya"),
            String(localized: "Mpox"),
            String(localized: "Polio"),
            String(localized: "Whooping cough")
        ]
    }
}

/// The next dose of a vaccination added by hand: none, or a day after the dose (`after`). From
/// that day the vaccination is due and its reminder comes.
struct HealthNextDoseSection: View {
    @Binding var remind: Bool
    @Binding var date: Date
    /// The dose's day (today when it isn't known).
    let after: Date

    private var earliest: Date { Day(after).adding(days: 1).date }

    var body: some View {
        Section {
            Toggle("Remind of the Next Dose", isOn: $remind)
            if remind {
                DatePicker("Next dose", selection: $date, in: earliest..., displayedComponents: .date)
                Menu {
                    ForEach(Self.intervals, id: \.months) { interval in
                        Button(interval.label) { date = Day(after).adding(months: interval.months).date }
                    }
                } label: {
                    Text("Set by Interval")
                }
            }
        } footer: {
            if remind {
                Text("From that day it shows as due and you get a reminder.")
            }
        }
    }

    /// The next dose as sent: none, or at least the day after the dose.
    static func next(remind: Bool, date: Date, after day: Day?) -> Day? {
        guard remind else { return nil }
        return max(Day(date), (day ?? .today).adding(days: 1))
    }

    private static var intervals: [(months: Int, label: String)] {
        [
            (1, String(localized: "In 1 month")),
            (6, String(localized: "In 6 months")),
            (12, String(localized: "In 1 year")),
            (36, String(localized: "In 3 years")),
            (60, String(localized: "In 5 years")),
            (120, String(localized: "In 10 years"))
        ]
    }
}
