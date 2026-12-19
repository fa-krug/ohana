import SwiftUI

/// Administration → Modules: a switch per module the server can turn off (never the
/// calendar). Turning one off asks first; the app then asks the server which modules it has.
struct ServerModulesView: View {
    let store: ServerSettingsStore
    @State private var turningOff: Module?

    private var disabled: [String] { store.draft.strings(.disabledModules) ?? [] }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Text("Always on")
                } label: {
                    FamilySettingsLabel(title: Module.calendar.title, systemImage: Module.calendar.systemImage,
                                        tint: Module.calendar.tint)
                }
                ForEach(ServerInfo.optionalModules) { module in
                    Toggle(isOn: binding(module)) {
                        FamilySettingsLabel(title: module.title, systemImage: module.systemImage, tint: module.tint)
                    }
                }
                ServerFieldError(store: store, path: .disabledModules)
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle("Modules")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .alert(Text("Turn off \(Text(turningOff?.title ?? ""))?"),
               isPresented: Binding { turningOff != nil } set: { if !$0 { turningOff = nil } },
               presenting: turningOff) { module in
            Button("Turn Off", role: .destructive) { set(module, isOn: false) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The families lose its page. Its data is kept, and it’s back when you turn it on again.")
        }
    }

    private func binding(_ module: Module) -> Binding<Bool> {
        Binding { !disabled.contains(module.rawValue) } set: { isOn in
            if isOn { set(module, isOn: true) } else { turningOff = module }
        }
    }

    private func set(_ module: Module, isOn: Bool) {
        var list = disabled.filter { $0 != module.rawValue }
        if !isOn { list.append(module.rawValue) }
        store.set(.disabledModules, .array(list.map(JSONValue.string)))
    }
}

/// Administration → Time and notifications: the server's time zone, when the daily
/// notifications and the week ahead go out, and whether event locations are looked up.
struct ServerTimeView: View {
    let store: ServerSettingsStore

    var body: some View {
        Form {
            if let zone = store.draft.string(.timeZone) {
                Section {
                    NavigationLink {
                        ServerTimeZonePicker(store: store)
                    } label: {
                        LabeledContent("Time zone", value: ServerTimeZonePicker.name(zone))
                    }
                    ServerFieldError(store: store, path: .timeZone)
                }
            }
            if store.saved.has("notifications") {
                Section("Notifications") {
                    ServerHourPicker(title: "Daily notifications from", path: .notifyHour, store: store)
                }
                Section {
                    if store.draft.int(.digestWeekday) != nil {
                        Picker("Day", selection: store.intBinding(.digestWeekday)) {
                            ForEach(Array(Calendar.current.weekdaySymbols.enumerated()), id: \.offset) { day, name in
                                Text(name).tag(day)
                            }
                        }
                    }
                    ServerHourPicker(title: "Time", path: .digestHour, store: store)
                    if store.draft.bool(.digestGeocode) != nil {
                        Toggle("Look up event locations", isOn: store.boolBinding(.digestGeocode))
                    }
                } header: {
                    Text("Week ahead")
                } footer: {
                    Text("Locations are looked up on OpenStreetMap to tell travel times.")
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle("Time and notifications")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// Every time zone the device knows, by its name in the app's language; searchable.
struct ServerTimeZonePicker: View {
    let store: ServerSettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private static let zones: [(id: String, name: String)] = TimeZone.knownTimeZoneIdentifiers
        .map { ($0, name($0)) }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

    private var shown: [(id: String, name: String)] {
        let search = query.trimmingCharacters(in: .whitespaces)
        guard !search.isEmpty else { return Self.zones }
        return Self.zones.filter {
            $0.name.localizedStandardContains(search) || $0.id.localizedStandardContains(search)
        }
    }

    /// "Berlin · Central European Time".
    static func name(_ id: String) -> String {
        guard let zone = TimeZone(identifier: id) else { return id }
        let city = id.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? id
        guard let name = zone.localizedName(for: .generic, locale: .current) else { return city }
        return "\(city) · \(name)"
    }

    var body: some View {
        List(shown, id: \.id) { zone in
            Button {
                store.set(.timeZone, .string(zone.id))
                dismiss()
            } label: {
                HStack {
                    Text(verbatim: zone.name).foregroundStyle(.primary)
                    Spacer()
                    if zone.id == store.draft.string(.timeZone) {
                        Image(systemName: "checkmark").foregroundStyle(Color.ohana).accessibilityLabel("Selected")
                    }
                }
            }
            .tint(.primary)
        }
        .navigationTitle("Time zone")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $query, prompt: Text("Search"))
    }
}

/// Administration → Services: the push relay, the holidays' source, the AI on the local
/// network and the passkeys' name.
struct ServerServicesView: View {
    let store: ServerSettingsStore

    var body: some View {
        Form {
            if store.draft.string(.pushRelayUrl) != nil {
                ServerServiceSection(title: "Push notifications", path: .pushRelayUrl, store: store,
                                     fallback: "https://ohana-push.fa-krug.de") {
                    Text("Notifications reach the app through this relay.")
                }
            }
            if store.draft.string(.holidaysUrl) != nil {
                ServerServiceSection(title: "Public holidays", path: .holidaysUrl, store: store,
                                     fallback: "https://openholidaysapi.org") {
                    Text("Public and school holidays for the families’ calendars.")
                }
            }
            if store.draft.bool(.aiAllowPrivateEndpoint) != nil {
                Section {
                    Toggle("AI on the local network", isOn: store.boolBinding(.aiAllowPrivateEndpoint))
                } footer: {
                    Text("""
                    Off, the assistant can’t reach devices in the server’s network: turn it on for an AI running there.
                    """)
                }
            }
            if store.draft.string(.rpName) != nil {
                Section {
                    ServerTextField(title: "Passkey name", path: .rpName, store: store)
                } footer: {
                    Text("What password managers show beside the passkeys.")
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle("Services")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// A service at an address: on (its address) or off (""). On, a row with the address's host opens
/// a page to change it: a field beside its label had no room for an address.
private struct ServerServiceSection<Footer: View>: View {
    let title: LocalizedStringKey
    let path: ServerSettingPath
    let store: ServerSettingsStore
    let fallback: String
    @ViewBuilder var footer: () -> Footer

    private var address: String { store.draft.string(path) ?? "" }
    private var isOn: Bool { !address.isEmpty }
    private var preset: String {
        store.defaults.string(path).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
    }

    var body: some View {
        Section {
            Toggle(title, isOn: Binding { isOn } set: { turnOn in
                store.set(path, .string(turnOn ? preset : ""))
            })
            if isOn {
                NavigationLink {
                    ServerServiceAddressView(title: title, path: path, store: store, preset: preset)
                } label: {
                    LabeledContent("Address") {
                        Text(verbatim: Self.host(address)).lineLimit(1).truncationMode(.middle)
                    }
                }
                ServerFieldError(store: store, path: path)
            }
        } footer: {
            footer()
        }
    }

    /// "ohana-push.fa-krug.de" for "https://ohana-push.fa-krug.de/"; the host's port if it has one.
    static func host(_ address: String) -> String {
        guard let url = URL(string: address), let host = url.host(percentEncoded: false) else { return address }
        return url.port.map { "\(host):\($0)" } ?? host
    }
}

/// A service's address, the whole width of the page. Saved when the field is left, Return or the
/// page closed; empty puts the saved one back (the switch turns a service off).
private struct ServerServiceAddressView: View {
    let title: LocalizedStringKey
    let path: ServerSettingPath
    let store: ServerSettingsStore
    let preset: String
    @State private var text = ""
    @FocusState private var focused: Bool

    private var stored: String { store.draft.string(path) ?? "" }

    var body: some View {
        Form {
            Section {
                TextField("Address", text: $text, prompt: Text(verbatim: preset))
                    .labelsHidden()
                    .focused($focused)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .submitLabel(.done)
                    .onSubmit(save)
                ServerFieldError(store: store, path: path)
            } header: {
                Text("Address")
            }
            if text.trimmingCharacters(in: .whitespacesAndNewlines) != preset {
                Section {
                    Button("Reset to Default") {
                        text = preset
                        save()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: stored, initial: true) { if !focused { text = stored } }
        .onChange(of: focused) { if !focused { save() } }
        .onDisappear(perform: save)
    }

    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            text = stored
            return
        }
        guard trimmed != stored else { return }
        store.set(path, string: trimmed, when: .now)
    }
}

/// Administration → Advanced: the workers' tuning values, each with a way back to its default.
struct ServerAdvancedView: View {
    let store: ServerSettingsStore

    private var shown: [ServerTuning] {
        let keys = store.saved.advancedKeys
        return ServerTuning.all.filter { keys.contains($0.key) }
    }

    var body: some View {
        Form {
            Section {
                ForEach(shown) { tuning in
                    ServerTuningRow(tuning: tuning, store: store)
                }
            } footer: {
                Text("Change only if you know why.")
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle("Advanced")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

private struct ServerTuningRow: View {
    let tuning: ServerTuning
    let store: ServerSettingsStore
    @Environment(\.dynamicTypeSize) private var typeSize

    private var path: ServerSettingPath { .advanced(tuning.key) }
    private var value: Int { store.draft.int(path) ?? tuning.range.lowerBound }
    private var standard: Int? { store.defaults.int(path) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if typeSize.isAccessibilitySize {
                // The stepper under its label: beside it, the label had a word a line.
                label
                stepper.labelsHidden()
            } else {
                stepper
            }
            if let standard, standard != value {
                Button("Reset to Default (\(tuning.text(standard)))") { store.set(path, int: standard) }
                    .font(.footnote)
                    .buttonStyle(.borderless)
                    .multilineTextAlignment(.leading)
            }
            ServerFieldError(store: store, path: path)
        }
    }

    private var stepper: some View {
        Stepper(value: store.intBinding(path, when: .soon), in: tuning.range, step: tuning.step) { label }
    }

    private var label: some View {
        LabeledContent {
            Text(tuning.text(value)).monospacedDigit()
        } label: {
            Text(tuning.title)
        }
    }
}
