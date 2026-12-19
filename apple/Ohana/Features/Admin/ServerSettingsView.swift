import SwiftUI

/// Settings → Administration → Server: what used to be the server's environment, for
/// administrators. Its pages share one store.
struct ServerSettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var store: ServerSettingsStore?

    var body: some View {
        Form {
            if let store {
                ServerSettingsSections(store: store)
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle("Server")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await store?.load() }
        .task {
            if store == nil, ServerSettingsAccess.isShown(account: app.me, isDemo: app.isDemo),
               let client = app.client {
                store = ServerSettingsStore(client: client, serverInfoChanged: { [app] in await app.refresh() })
            }
            await store?.load()
        }
    }
}

/// The server page's sections: backup, modules, time and notifications, services, advanced. Their pages share
/// one store; while it loads, fails or the server is too old for it, one row says so.
struct ServerSettingsSections: View {
    let store: ServerSettingsStore

    var body: some View {
        switch store.phase {
        case .loading:
            Section {
                ProgressView().frame(maxWidth: .infinity)
            }
        case .tooOld:
            Section {
                Label("Update the server", systemImage: "server.rack")
            } footer: {
                Text("This server is too old to change its settings in the app.")
            }
        case let .failed(message):
            Section {
                Button("Try again") { Task { await store.load() } }
            } header: {
                Text("Couldn’t load")
            } footer: {
                Text(message)
            }
        case .loaded:
            loaded
        }
    }

    @ViewBuilder
    private var loaded: some View {
        Section {
            NavigationLink {
                ServerBackupView(store: store)
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Backup")
                        if let summary = ServerBackupSummary(backup: store.backup) {
                            Text(summary.text)
                                .font(.caption)
                                .foregroundStyle(summary.isProblem ? .orange : .secondary)
                        }
                    }
                } icon: {
                    TintedIcon(systemImage: "externaldrive.fill.badge.icloud", tint: .teal, size: 28)
                }
            }
        }
        Section {
            if store.saved.has("modules") {
                link("Modules", systemImage: "square.grid.2x2.fill", tint: .ohana) {
                    ServerModulesView(store: store)
                }
            }
            link("Time and notifications", systemImage: "clock.fill", tint: .red) { ServerTimeView(store: store) }
            link("Services", systemImage: "network", tint: .blue) { ServerServicesView(store: store) }
        }
        if store.saved.has("advanced") {
            Section {
                link("Advanced", systemImage: "slider.horizontal.3", tint: .gray) {
                    ServerAdvancedView(store: store)
                }
            }
        }
    }

    private func link(_ title: LocalizedStringKey, systemImage: String, tint: Color,
                      @ViewBuilder destination: @escaping () -> some View) -> some View {
        NavigationLink(destination: destination) {
            FamilySettingsLabel(title: title, systemImage: systemImage, tint: tint)
        }
    }
}

/// The backup in a line: when it last went through, or what's wrong.
struct ServerBackupSummary {
    let text: String
    let isProblem: Bool

    init?(backup: KnowledgeStatusInfo.Backup?) {
        guard let backup else { return nil }
        if !backup.configured {
            text = String(localized: "Not set up")
            isProblem = true
        } else if let trouble = backup.trouble(), !backup.isIncomplete {
            text = trouble
            isProblem = true
        } else if let last = backup.lastAt.flatMap(Date.server) {
            text = String(localized: "Last backup \(last.formatted(.relative(presentation: .named)))")
            isProblem = backup.isIncomplete
        } else {
            text = String(localized: "None yet")
            isProblem = false
        }
    }
}

// MARK: - Shared rows

/// A text setting, saved when the field is left (or Return): the server's value while it isn't
/// being edited, its reason below when it refused. The title beside the field, as the system's settings.
struct ServerTextField<Accessory: View>: View {
    let title: LocalizedStringKey
    let path: ServerSettingPath
    let store: ServerSettingsStore
    var prompt: String?
    /// Empty is null (the endpoint, the bucket); else "" is sent as it is.
    var nullable = false
    var isURL = false
    /// Beside the field (the endpoint's providers).
    @ViewBuilder var accessory: () -> Accessory
    @State private var text = ""
    @FocusState private var focused: Bool

    private var stored: String { store.draft.string(path) ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent {
                HStack {
                    field
                    accessory()
                }
            } label: {
                Text(title)
            }
            ServerFieldError(store: store, path: path)
        }
        .onChange(of: stored, initial: true) { if !focused { text = stored } }
        .onChange(of: focused) { if !focused { save() } }
    }

    private var field: some View {
        TextField(title, text: $text, prompt: Text(verbatim: prompt ?? ""))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .focused($focused)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(isURL ? .URL : .default)
            #endif
            .submitLabel(.done)
            .onSubmit(save)
    }

    private func save() {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != stored else { return }
        if nullable {
            store.set(path, optional: text, when: .now)
        } else {
            store.set(path, string: text, when: .now)
        }
    }
}

extension ServerTextField where Accessory == EmptyView {
    init(title: LocalizedStringKey, path: ServerSettingPath, store: ServerSettingsStore, prompt: String? = nil,
         nullable: Bool = false, isURL: Bool = false) {
        self.init(title: title, path: path, store: store, prompt: prompt, nullable: nullable, isURL: isURL) {
            EmptyView()
        }
    }
}

/// The server's reason for refusing a field's value.
struct ServerFieldError: View {
    let store: ServerSettingsStore
    let path: ServerSettingPath

    var body: some View {
        if let error = store.error(path) {
            Text(verbatim: error)
                .font(.footnote)
                .foregroundStyle(.red)
        }
    }
}

/// An hour of the day, as the device writes it ("07:00", "7 AM").
struct ServerHourPicker: View {
    let title: LocalizedStringKey
    let path: ServerSettingPath
    let store: ServerSettingsStore

    var body: some View {
        if store.draft.int(path) != nil {
            Picker(title, selection: store.intBinding(path)) {
                ForEach(0..<24, id: \.self) { hour in
                    Text(Self.text(hour)).tag(hour)
                }
            }
            ServerFieldError(store: store, path: path)
        }
    }

    static func text(_ hour: Int) -> String {
        let day = Calendar.current.startOfDay(for: .now)
        let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
        return date.formatted(date: .omitted, time: .shortened)
    }
}

extension ServerSettingsStore {
    /// A number setting for a picker or stepper; `when` `.soon` waits until the stepper rests.
    func intBinding(_ path: ServerSettingPath, when: When = .now) -> Binding<Int> {
        Binding { self.draft.int(path) ?? 0 } set: { self.set(path, int: $0, when: when) }
    }

    func boolBinding(_ path: ServerSettingPath) -> Binding<Bool> {
        Binding { self.draft.bool(path) ?? false } set: { self.set(path, bool: $0) }
    }
}
