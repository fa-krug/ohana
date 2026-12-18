import SwiftUI

/// Administration → Server → Backup: how it's doing, the S3-compatible storage it goes to, its
/// encryption key and when it runs.
struct ServerBackupView: View {
    let store: ServerSettingsStore
    /// A Secret Access Key typed but not saved yet: the connection test uses it too.
    @State private var secret = ""
    @State private var keySheet: BackupKeyRequest?

    var body: some View {
        Form {
            if let backup = store.backup {
                ServerBackupStatusSection(backup: backup)
            }
            if store.saved.has("backup") {
                ServerStorageSection(store: store, secret: $secret)
                ServerConnectionTestSection(store: store, secret: secret)
                ServerEncryptionSection(store: store, keySheet: $keySheet)
                scheduleSection
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle("Backup")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $keySheet) { request in
            BackupKeySheet(request: request) { key in
                try await store.send(ServerSettingsPatch.encryptionKey(key, replacing: request.replacing))
            }
        }
        .refreshable { await store.load() }
        .task {
            // While files wait for it.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if (store.backup?.pending ?? 0) > 0 { await store.loadBackup() }
            }
        }
    }

    @ViewBuilder private var scheduleSection: some View {
        Section("Schedule") {
            if let keep = store.draft.int(.backupKeep) {
                Stepper(value: store.intBinding(.backupKeep, when: .soon), in: 0...365) {
                    LabeledContent("Nightly copies to keep",
                                   value: keep == 0 ? String(localized: "None") : keep.formatted())
                }
                ServerFieldError(store: store, path: .backupKeep)
            }
            ServerHourPicker(title: "Nightly copy at", path: .backupHour, store: store)
        }
    }
}

/// When the files and the database (the files' names and folders) last went up, what waits, why it fails.
private struct ServerBackupStatusSection: View {
    let backup: KnowledgeStatusInfo.Backup

    var body: some View {
        Section("Status") {
            if !backup.configured {
                Label("Not set up", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                LabeledContent("Files", value: Self.when(backup.lastAt))
                LabeledContent("Names and folders", value: Self.when(backup.databaseAt))
                if let pending = backup.pending, pending > 0 {
                    LabeledContent("Waiting", value: String(localized: "\(pending) files"))
                }
                if let trouble = backup.trouble() {
                    Label {
                        Text(verbatim: trouble)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    }
                    .foregroundStyle(.orange)
                }
            }
        }
    }

    private static func when(_ text: String?) -> String {
        text.flatMap(Date.server)?.formatted(.relative(presentation: .named)) ?? String(localized: "not yet")
    }
}

/// Where the backup goes: endpoint (with presets), bucket, region, folder, the keys; path style under More.
private struct ServerStorageSection: View {
    let store: ServerSettingsStore
    @Binding var secret: String
    @State private var more = false
    @State private var preset: BackupStoragePreset?
    @State private var account = ""
    @State private var saving = false
    @State private var confirmOff = false

    var body: some View {
        Section {
            ServerTextField(title: "Endpoint", path: .endpoint, store: store,
                            prompt: "https://s3.example.com", nullable: true, isURL: true) {
                presetMenu
            }
            ServerTextField(title: "Bucket", path: .bucket, store: store, nullable: true)
            ServerTextField(title: "Region", path: .region, store: store, prompt: "auto")
            ServerTextField(title: "Folder", path: .prefix, store: store, prompt: String(localized: "None"))
            ServerTextField(title: "Access Key ID", path: .accessKeyId, store: store, nullable: true)
            ServerSecretRow(store: store, secret: $secret)
            if store.draft.bool(.pathStyle) != nil {
                DisclosureGroup("More", isExpanded: $more) {
                    Toggle("Path-style addresses", isOn: store.boolBinding(.pathStyle))
                }
            }
            ServerFieldError(store: store, path: .storageGroup)
            if store.storageChanged || !secret.isEmpty {
                Button("Save Storage") { save() }
                    .disabled(saving)
            } else if store.saved.string(.endpoint) != nil {
                Button("Turn Off Backup", role: .destructive) { confirmOff = true }
                    .disabled(saving)
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("Any S3-compatible storage. The keys need to read, write, list and delete in the bucket.")
        }
        .alert("Turn off the backup?", isPresented: $confirmOff) {
            Button("Turn Off Backup", role: .destructive) { turnOff() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The server stops backing up. What’s in the bucket stays there.")
        }
        .alert("Cloudflare account ID", isPresented: Binding { preset != nil } set: { if !$0 { preset = nil } }) {
            TextField("Account ID", text: $account)
                .autocorrectionDisabled()
            Button("Fill In") { fill(preset, account: account) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It’s on the R2 page of the Cloudflare dashboard.")
        }
    }

    private var presetMenu: some View {
        Menu {
            ForEach(BackupStoragePreset.allCases) { preset in
                Button(preset.title) {
                    if preset.asksForAccount {
                        account = ""
                        self.preset = preset
                    } else {
                        fill(preset)
                    }
                }
            }
        } label: {
            Label("Provider", systemImage: "list.bullet")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Fill in a provider’s address")
    }

    private func save() {
        saving = true
        Task {
            if await store.saveStorage(secret: secret) { secret = "" }
            saving = false
        }
    }

    private func turnOff() {
        saving = true
        Task {
            if await store.turnOffBackup() { secret = "" }
            saving = false
        }
    }

    private func fill(_ preset: BackupStoragePreset?, account: String = "") {
        guard let filled = preset?.fill(account: account, region: store.draft.string(.region)) else { return }
        store.set([.endpoint: .string(filled.endpoint), .region: .string(filled.region)])
    }
}

/// The Secret Access Key: never shown, only whether one is saved. Typed, it goes with *Save Storage*.
private struct ServerSecretRow: View {
    let store: ServerSettingsStore
    @Binding var secret: String
    @State private var replacing = false
    @FocusState private var focused: Bool

    private var hasSecret: Bool { store.saved.bool(.hasSecretAccessKey) == true }

    var body: some View {
        if hasSecret, !replacing, secret.isEmpty {
            LabeledContent("Secret Access Key") {
                Button("Saved") {
                    replacing = true
                    focused = true
                }
                .accessibilityHint("Replaces the saved key")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Secret Access Key") {
                    SecureField("Secret Access Key", text: $secret, prompt: Text(verbatim: ""))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .focused($focused)
                }
                ServerFieldError(store: store, path: .secretAccessKey)
            }
            .onChange(of: focused) { if !focused, secret.isEmpty { replacing = false } }
        }
    }
}

/// *Test Connection* with the storage as the form has it; the answer in words.
private struct ServerConnectionTestSection: View {
    let store: ServerSettingsStore
    let secret: String
    @State private var testing = false
    @State private var result: Result?

    enum Result: Equatable {
        case works
        case problem(String)
    }

    var body: some View {
        Section {
            Button {
                test()
            } label: {
                HStack {
                    Text("Test Connection")
                    Spacer()
                    if testing { ProgressView() }
                }
            }
            .disabled(testing || store.draft.string(.endpoint) == nil || store.draft.string(.bucket) == nil)
            switch result {
            case .works:
                Label("The storage works.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case let .problem(text):
                Label {
                    Text(verbatim: text)
                } icon: {
                    Image(systemName: "xmark.octagon.fill").accessibilityHidden(true)
                }
                .foregroundStyle(.red)
            case nil:
                EmptyView()
            }
        }
        .onChange(of: store.draft) { result = nil }
    }

    private func test() {
        testing = true
        result = nil
        Task {
            defer { testing = false }
            do {
                let answer = try await store.testConnection(secret: secret)
                result = answer.trouble().map(Result.problem) ?? .works
            } catch let APIError.http(400, message?) {
                // "backup.s3: …": the reasons without the fields' names.
                let reasons = ServerSettingsPatch.reasons(message)
                result = .problem(reasons.isEmpty ? message : reasons.values.sorted().joined(separator: " "))
            } catch {
                result = .problem(error.localizedDescription)
            }
        }
    }
}
