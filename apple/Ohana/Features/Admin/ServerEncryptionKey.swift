import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#else
import AppKit
#endif

/// The backup's encryption key: made on this device and shown once, or one the administrator has.
/// Changing or removing it starts a new backup folder in the bucket, so the app asks first and tells
/// the server it may (`confirmEncryptionKeyChange`).
struct ServerEncryptionSection: View {
    let store: ServerSettingsStore
    /// The key sheet, presented by the page (a sheet hung on a form's row is built again as it scrolls).
    @Binding var keySheet: BackupKeyRequest?
    @State private var confirm: Confirm?

    enum Confirm { case change, remove }

    private var hasKey: Bool { store.saved.bool(.hasEncryptionKey) == true }

    var body: some View {
        Section {
            if hasKey {
                LabeledContent("Key ID", value: store.saved.string(.encryptionKeyId) ?? String(localized: "Saved"))
                Button("Change Key") { confirm = .change }
                Button("Remove Key", role: .destructive) { confirm = .remove }
            } else {
                Button("Create Key") { keySheet = BackupKeyRequest(replacing: false) }
            }
        } header: {
            Text("Encryption")
        } footer: {
            if !hasKey {
                Text("Without a key the backup isn’t encrypted.")
            }
        }
        .alert(confirm == .remove ? "Remove the encryption key?" as LocalizedStringKey : "Change the encryption key?",
               isPresented: Binding { confirm != nil } set: { if !$0 { confirm = nil } }, presenting: confirm) { what in
            switch what {
            case .change:
                Button("Change Key") { keySheet = BackupKeyRequest(replacing: true) }
            case .remove:
                Button("Remove Key", role: .destructive) { remove() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { what in
            switch what {
            case .change:
                Text("""
                A new backup folder starts with the new key. The old one stays in the bucket until you delete it.
                """)
            case .remove:
                Text("""
                The backup is no longer encrypted and starts in a new folder. \
                The old one stays in the bucket until you delete it.
                """)
            }
        }
    }

    private func remove() {
        perform { try await store.send(ServerSettingsPatch.encryptionKey(nil, replacing: true)) }
    }
}

/// Opens the key sheet with a key made now, kept while it shows.
struct BackupKeyRequest: Identifiable {
    let id = UUID()
    let key = BackupEncryptionKey.generate()
    /// A key is saved already: the server needs the confirmation.
    let replacing: Bool
}

/// A new key, shown once: saved only after the administrator ticked that they kept it. Or a key they
/// have (a server restored from this backup).
struct BackupKeySheet: View {
    let request: BackupKeyRequest
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entering = false
    @State private var typed = ""
    @State private var kept = false
    @State private var copied = false
    @State private var saving = false
    @State private var error: String?

    private var generated: String { request.key }
    private var key: String? { entering ? BackupEncryptionKey.normalized(typed) : (kept ? generated : nil) }

    var body: some View {
        NavigationStack {
            Form {
                if entering { enterSection } else { newKeySection }
                Section {
                    Button(entering ? "Create a New Key" as LocalizedStringKey : "Use a Key You Have") {
                        entering.toggle()
                        error = nil
                    }
                }
                if let error {
                    Text(verbatim: error).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Backup Key")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CancelButton(hasChanges: false)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(key == nil || saving)
                }
            }
        }
        .errorBanner()
        .interactiveDismissDisabled(kept || !typed.isEmpty)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private var newKeySection: some View {
        Section {
            // In two lines of its own: never broken (or hyphenated) anywhere else.
            Text(verbatim: "\(generated.prefix(22))\n\(generated.dropFirst(22))")
                .font(.body.monospaced())
                .lineLimit(2)
                .minimumScaleFactor(0.4)
                .textSelection(.enabled)
                .accessibilityLabel("Encryption key")
            Button(copied ? "Copied" as LocalizedStringKey : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                BackupKeyPasteboard.copy(generated)
                copied = true
            }
            Toggle("I saved it", isOn: $kept)
        } footer: {
            Text("Save this in your password manager: without it the backup can’t be restored. It isn’t shown again.")
                .fontWeight(.semibold)
                .foregroundStyle(.primary)
        }
    }

    private var enterSection: some View {
        Section {
            SecureField("Key", text: $typed)
                .autocorrectionDisabled()
            if !typed.isEmpty, BackupEncryptionKey.normalized(typed) == nil {
                Text("A key is 32 bytes in base64 (44 characters).").font(.footnote).foregroundStyle(.red)
            }
        } footer: {
            Text("The key a backup was made with, to go on with it.")
        }
    }

    private func submit() {
        guard let key else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await save(key)
                typed = ""
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// The key on the clipboard: only on this device, gone after two minutes, hidden from clipboard managers.
enum BackupKeyPasteboard {
    static func copy(_ key: String) {
        #if os(iOS)
        UIPasteboard.general.setItems([[UTType.plainText.identifier: key]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
        #else
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(key, forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        #endif
    }
}
