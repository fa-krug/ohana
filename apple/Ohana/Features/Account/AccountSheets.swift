import SwiftUI

/// The frame of the account's and the administration's small editors: a grouped form in a
/// sheet with Cancel (asking before it throws `hasChanges` away; the sheet can't be swiped away
/// with them either) and a confirm button; the save runs here and a failure shows in the form.
struct AccountSheetForm<Content: View>: View {
    let title: LocalizedStringKey
    var confirmTitle: LocalizedStringKey = "Save"
    var confirmRole: ButtonRole?
    /// False when there is nothing to confirm here (only Cancel then).
    var canConfirm = true
    /// False when the sheet shows something else after saving (a new token).
    var dismissOnSave = true
    let canSave: Bool
    let hasChanges: Bool
    let save: () async throws -> Void
    @ViewBuilder var content: Content

    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                content
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .readableWidth()
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    CancelButton(hasChanges: hasChanges)
                }
                if canConfirm {
                    ToolbarItem(placement: .confirmationAction) {
                        if busy {
                            ProgressView()
                        } else {
                            Button(confirmTitle, role: confirmRole, action: run)
                                .buttonStyle(.glassProminent)
                                .disabled(!canSave)
                                .keyboardShortcut(.defaultAction)
                        }
                    }
                }
            }
        }
        .discardGuard(hasChanges: hasChanges)
        .errorBanner()
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 440, idealWidth: 480, minHeight: 300)
        #endif
    }

    private func run() {
        guard canSave, !busy else { return }
        busy = true
        error = nil
        Task {
            do {
                try await save()
                if dismissOnSave { dismiss() }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

/// Changing the email: the new one, confirmed with the current password.
struct AccountEmailSheet: View {
    let current: String
    let save: (AccountEmailInput) async throws -> Void
    @State private var email = ""
    @State private var password = ""

    private var newEmail: String? { AccountRules.trimmed(email) }

    var body: some View {
        AccountSheetForm(title: "Change email",
                         canSave: newEmail != nil && newEmail?.lowercased() != current.lowercased() && !password.isEmpty,
                         hasChanges: !email.isEmpty || !password.isEmpty,
                         save: { try await save(AccountEmailInput(newEmail: newEmail ?? "", currentPassword: password)) }) {
            Section {
                LabeledContent("Current email", value: current)
                TextField("New email", text: $email)
                    .textContentType(.emailAddress)
                    #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            Section {
                SecureField("Current password", text: $password)
                    .textContentType(.password)
            } footer: {
                Text("Confirm the change with your password.")
            }
        }
    }
}

/// Setting a first password or changing it (with the current one).
struct AccountPasswordSheet: View {
    let hasPassword: Bool
    let save: (AccountPasswordInput) async throws -> Void
    @State private var current = ""
    @State private var new = ""
    @State private var repeated = ""

    private var mismatch: Bool { !repeated.isEmpty && repeated != new }

    var body: some View {
        AccountSheetForm(title: hasPassword ? "Change password" : "Set a password",
                         canSave: !new.isEmpty && new == repeated && (!hasPassword || !current.isEmpty),
                         hasChanges: !current.isEmpty || !new.isEmpty || !repeated.isEmpty,
                         save: {
                             try await save(AccountPasswordInput(currentPassword: hasPassword ? current : nil, newPassword: new))
                         }) {
            if hasPassword {
                Section {
                    SecureField("Current password", text: $current)
                        .textContentType(.password)
                }
            }
            Section {
                SecureField("New password", text: $new)
                    .textContentType(.newPassword)
                SecureField("Repeat the new password", text: $repeated)
                    .textContentType(.newPassword)
            } footer: {
                if mismatch {
                    Text("The passwords don’t match.").foregroundStyle(.red)
                } else {
                    Text("At least 8 characters. Your browsers are signed out afterwards; this device stays signed in.")
                }
            }
        }
    }
}

/// Deleting the account: what goes with it and what stays, confirmed with the password, or for an account
/// without one with a passkey on the server's page (`openServerPage`).
struct AccountDeleteSheet: View {
    let deletion: AccountDeletion
    let delete: (String) async throws -> Void
    let openServerPage: () -> Void
    @State private var password = ""

    private var blocked: Bool { deletion.blocked != nil }

    private func deleteAccount() async throws { try await delete(password) }

    var body: some View {
        AccountSheetForm(title: "Delete Account", confirmTitle: "Delete", confirmRole: .destructive,
                         canConfirm: !blocked && deletion.byPassword, canSave: !password.isEmpty,
                         hasChanges: !password.isEmpty, save: deleteAccount) {
            if blocked {
                Section {
                    Label(blockedText, systemImage: "exclamationmark.triangle.fill").labelStyle(.status(.orange))
                }
            }
            Section("What Is Deleted") {
                Text("""
                    Your account on this server with its passkeys, sign-ins, access tokens and chats with the \
                    assistant. This can’t be undone.
                    """)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(deletion.deleting) { family in
                    familyRow(family, "Deleted with everything in it, its documents too: you are its only member.",
                              systemImage: "trash", tint: .red)
                }
            }
            if !deletion.leaving.isEmpty {
                Section("What Stays") {
                    ForEach(deletion.leaving) { family in
                        familyRow(family, "Stays for its other members, with what you entered for the family.",
                                  systemImage: "person.2", tint: .secondary)
                    }
                }
            }
            if !blocked {
                if deletion.byPassword {
                    Section {
                        SecureField("Current password", text: $password)
                            .textContentType(.password)
                    } footer: {
                        Text("Confirm with your password. The app then shows the demo family again.")
                    }
                } else {
                    Section {
                        Button("Continue with a Passkey", systemImage: "person.badge.key", role: .destructive,
                               action: openServerPage)
                    } footer: {
                        Text("Your server’s page opens, where you confirm with your passkey.")
                    }
                }
            }
        }
    }

    private var blockedText: String {
        deletion.blocked == "last_admin"
            ? String(localized: "You are the server’s last administrator. Make someone else an administrator first.")
            : String(localized: "This account can’t be deleted right now.")
    }

    private func familyRow(_ family: AccountDeletion.Family, _ what: LocalizedStringKey, systemImage: String,
                           tint: Color) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: family.name)
                Text(what)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: systemImage).foregroundStyle(tint).accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Removing the password (sign in with passkeys only), confirmed with it.
struct AccountRemovePasswordSheet: View {
    let save: (String) async throws -> Void
    @State private var password = ""

    var body: some View {
        AccountSheetForm(title: "Remove password", confirmTitle: "Remove", confirmRole: .destructive,
                         canSave: !password.isEmpty, hasChanges: !password.isEmpty, save: { try await save(password) }) {
            Section {
                SecureField("Current password", text: $password)
                    .textContentType(.password)
            } footer: {
                Text("You then sign in with passkeys only. Your browsers are signed out; this device stays signed in.")
            }
        }
    }
}

/// Renaming a passkey.
struct AccountPasskeyRenameSheet: View {
    let passkey: AccountPasskey
    let save: (String) async throws -> Void
    @State private var name: String

    init(passkey: AccountPasskey, save: @escaping (String) async throws -> Void) {
        self.passkey = passkey
        self.save = save
        _name = State(initialValue: passkey.deviceName)
    }

    var body: some View {
        AccountSheetForm(title: "Rename passkey",
                         canSave: name.trimmingCharacters(in: .whitespaces) != passkey.deviceName && name.count <= 100,
                         hasChanges: name != passkey.deviceName,
                         save: { try await save(name) }) {
            Section {
                TextField("Name", text: $name, prompt: Text("e.g. iPhone"))
            } footer: {
                if name.count > 100 {
                    Text("The name is too long (max. 100).").foregroundStyle(.red)
                }
            }
        }
    }
}

/// A new API token: its name, then the token, shown once.
struct AccountCreateTokenSheet: View {
    let create: (String) async throws -> AccountNewToken
    @State private var name = ""
    @State private var created: AccountNewToken?

    var body: some View {
        if let created {
            AccountSecretSheet(title: "Token created", systemImage: "key.horizontal.fill",
                               subtitle: created.item.name, secret: created.token,
                               message: "Copy the token now: it won’t be shown again.")
        } else {
            AccountSheetForm(title: "New API token", confirmTitle: "Create token", dismissOnSave: false,
                             canSave: AccountRules.trimmed(name) != nil && name.count <= 100,
                             hasChanges: !name.isEmpty,
                             save: {
                                 created = try await create(AccountRules.trimmed(name) ?? "")
                             }) {
                Section {
                    TextField("What it’s for", text: $name, prompt: Text("e.g. Home Assistant"))
                } footer: {
                    if name.count > 100 {
                        Text("The name is too long (max. 100).").foregroundStyle(.red)
                    } else {
                        Text("A name you’ll recognize, like the program that uses it. A token can do everything you can.")
                    }
                }
            }
        }
    }
}

/// A secret shown once (an API token, a setup link): copy or share it now.
struct AccountSecretSheet: View {
    let title: LocalizedStringKey
    var systemImage = "key.fill"
    var subtitle: String?
    let secret: String
    let message: LocalizedStringKey
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    TintedIcon(systemImage: systemImage, tint: .ohana, size: 56)
                    VStack(spacing: 6) {
                        Text(title).font(.title2.bold())
                        if let subtitle {
                            Text(subtitle).foregroundStyle(.secondary)
                        }
                    }
                    Text(secret)
                        .font(.callout.monospaced())
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .contentCard(cornerRadius: 16, padding: 12)
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { secretButtons }
                        VStack(spacing: 12) { secretButtons }
                    }
                    .controlSize(.large)
                }
                .padding(24)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .errorBanner()
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 440, minHeight: 380)
        #endif
    }

    @ViewBuilder private var secretButtons: some View {
        Button {
            AccountPasteboard.copy(secret)
            copied = true
        } label: {
            Label(copied ? "Copied." : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.borderedProminent)
        if let url = URL(string: secret), url.scheme?.hasPrefix("http") == true {
            ShareLink(item: url) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.bordered)
        }
    }
}

/// A destructive action waiting for its confirmation.
struct AccountConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let button: String
    var message: String?
    let action: () -> Void
}

extension View {
    /// Asks before an `AccountConfirmation`'s action.
    func accountConfirmation(_ item: Binding<AccountConfirmation?>) -> some View {
        alert(
            Text(item.wrappedValue?.title ?? ""),
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            presenting: item.wrappedValue
        ) { confirmation in
            Button(confirmation.button, role: .destructive) { confirmation.action() }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            if let message = confirmation.message { Text(message) }
        }
    }
}
