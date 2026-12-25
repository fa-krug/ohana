import AuthenticationServices
import SwiftUI

/// The account on this device: profile (name, email, language), password, passkeys, the signed-in
/// devices and browsers, signing out, and (under Advanced, a page of its own) API tokens for
/// scripts and, last, deleting the account. A page of the settings (`AccountPageView`); a sheet while the
/// account has no family yet, with the device's settings then. Adding a passkey (and changing the email of an account
/// without a password, or deleting it) happens on the server's account page in a browser sheet
/// (`ServerAccountPage`): a passkey belongs to the server's own domain. In the demo it offers to
/// connect a server instead.
struct AccountView: View {
    @AppStorage("appearance") private var appearance = Appearance.system

    var body: some View {
        NavigationStack { AccountContent(inSheet: true) }
            .errorBanner()
            .preferredColorScheme(appearance.colorScheme)
            #if os(macOS)
            .frame(minWidth: 520, idealWidth: 620, minHeight: 560, idealHeight: 720)
            #endif
    }
}

/// The account as a page of the family's settings.
struct AccountPageView: View {
    var body: some View {
        AccountContent(inSheet: false)
            .ohanaBackground(ModuleTint.settings)
    }
}

/// The account's form, or why there is none.
private struct AccountContent: View {
    let inSheet: Bool
    @Environment(AppModel.self) private var app

    var body: some View {
        if app.switching != nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if app.client == nil {
            ContentUnavailableView("Not signed in", systemImage: "person.crop.circle.badge.questionmark",
                                   description: Text("Connect Ohana to your server first."))
        } else {
            AccountForm(page: .all, inSheet: inSheet)
        }
    }
}

/// Which part of the account a form shows: everything but the API tokens, or the API tokens
/// (a page of their own).
enum AccountPage: Hashable {
    case all
    /// API tokens for scripts and programs.
    case developer
}

/// What a sheet of the account screen edits.
private enum AccountSheet: Identifiable {
    case email(String)
    case password(hasPassword: Bool)
    case removePassword
    case renamePasskey(AccountPasskey)
    case createToken
    case delete(AccountDeletion)

    var id: String {
        switch self {
        case .email: "email"
        case .password: "password"
        case .removePassword: "removePassword"
        case let .renamePasskey(passkey): "passkey|\(passkey.id)"
        case .createToken: "createToken"
        case .delete: "delete"
        }
    }
}

private struct AccountForm: View {
    let page: AccountPage
    /// In a sheet (no family yet, so no settings page): a Done button and the device's settings.
    var inSheet = false
    @Environment(AppModel.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.dismiss) private var dismiss

    @State private var state: LoadState<AccountOverview> = .idle
    @State private var name = ""
    @State private var sheet: AccountSheet?
    @State private var confirmation: AccountConfirmation?
    @State private var confirmSignOut = false
    @State private var connecting = false
    /// The server's account page is open (`openAccountPage`).
    @State private var accountPageOpen = false
    @FocusState private var nameFocused: Bool

    private var user: UserAccount? { state.value?.user ?? app.me }
    /// The demo has no account to show.
    private var needsOverview: Bool { !app.isDemo }

    var body: some View {
        Form {
            if page == .all {
                if app.isDemo { demoSection } else { header }
            }

            if needsOverview {
                if let overview = state.value {
                    // The copy on the device only shows: changes wait for the server.
                    Group {
                        if page == .all {
                            profileSection(overview.user)
                            passwordSection(overview)
                            passkeysSection(overview)
                            devicesSection(overview)
                        } else {
                            developerSections(overview)
                        }
                    }
                    .disabled(state.isSaved)
                } else if case let .failed(message) = state {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        Button("Try again") { Task { await load() } }
                    }
                } else {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
            }

            if page == .all {
                if inSheet { DeviceSettingsSection() }
                if !app.isDemo {
                    advancedSection
                    signOutSection
                    if let deletion = state.value?.deletion { deleteSection(deletion) }
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .reloadsWhenReconnected(stale: state.isStale, load)
        .navigationTitle(page == .developer ? "API tokens" : "Account")
        .toolbar {
            if inSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
        }
        .task(id: app.me?.id) { if needsOverview { await load() } }
        .refreshable { await load() }
        .sheet(item: $sheet) { sheet in
            sheetView(sheet)
        }
        .sheet(isPresented: $connecting) { ConnectServerView().errorBanner() }
        .accountConfirmation($confirmation)
        .alert("Sign out of Ohana on this device?", isPresented: $confirmSignOut) {
            Button("Sign out", role: .destructive) {
                Task {
                    await app.signOut()
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Account

    /// In the demo: what this is, and connecting a server.
    private var demoSection: some View {
        Section {
            HStack(spacing: 14) {
                TintedIcon(systemImage: "sparkles.rectangle.stack", tint: .ohana, size: 44)
                VStack(alignment: .leading) {
                    Text("Demo data").font(.headline)
                    Text("No server connected").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Button("Connect your Ohana", systemImage: "server.rack") { connecting = true }
        } footer: {
            Text("Until you connect your server, Ohana shows a demo family. It can’t be changed.")
        }
    }

    private var header: some View {
        Section {
            HStack(spacing: 14) {
                TintedIcon(systemImage: "person.fill", tint: .ohana, size: 44)
                VStack(alignment: .leading) {
                    Text(user?.displayName ?? "").font(.headline)
                    Text(user?.email ?? "").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if let server = app.serverURL {
                LabeledContent("Server", value: server.host() ?? server.absoluteString)
            }
            if let version = app.serverInfo?.version, !version.isEmpty {
                LabeledContent("Server version", value: version)
            }
        }
    }

    private func profileSection(_ user: UserAccount) -> some View {
        Section {
            HStack {
                TextField("Name", text: $name, prompt: Text("Your name"))
                    .focused($nameFocused)
                    .onSubmit(saveName)
                    .submitLabel(.done)
                if AccountRules.trimmed(name) ?? "" != user.name {
                    Button("Save", action: saveName)
                        .buttonStyle(.borderedProminent)
                        .disabled(name.count > 100)
                }
            }
            LabeledContent("Email", value: user.email)
            // Without a password, the change is confirmed with a passkey on the server's page.
            if AccountRules.canChangeEmailHere(user) {
                Button("Change email", systemImage: "envelope") { sheet = .email(user.email) }
            } else {
                Button("Change with a passkey", systemImage: "person.badge.key") { openAccountPage() }
                    .disabled(accountPageOpen)
            }
            Picker("Language", selection: Binding(get: { user.preferredLanguage }, set: { setLanguage($0) })) {
                ForEach(AccountLanguage.allCases) { Text($0.title).tag($0.rawValue) }
            }
        } header: {
            Text("Profile")
        } footer: {
            if name.count > 100 {
                Text("The name is too long (max. 100).").foregroundStyle(.red)
            } else {
                Text("The language of notifications and of what Ohana names for you, like a new family’s calendar types.")
            }
        }
    }

    /// The API tokens, a page of their own.
    private var advancedSection: some View {
        Section {
            NavigationLink {
                AccountForm(page: .developer)
            } label: {
                Label("API tokens", systemImage: "terminal")
            }
        } header: {
            Text("Advanced")
        } footer: {
            Text("For your own programs and scripts. You don’t need this to use Ohana.")
        }
    }

    private var signOutSection: some View {
        Section {
            Button("Sign out", role: .destructive) { confirmSignOut = true }
        }
    }

    /// Not with an older server, which has no route for it.
    private func deleteSection(_ deletion: AccountDeletion) -> some View {
        Section {
            Button("Delete Account", role: .destructive) { sheet = .delete(deletion) }
                .disabled(state.isSaved || accountPageOpen)
        } footer: {
            Text("Deletes your account on the server for good, on all your devices.")
        }
    }

    // MARK: Sign-in and security

    private func passwordSection(_ overview: AccountOverview) -> some View {
        Section {
            Button(overview.user.hasPassword ? "Change password" : "Set a password", systemImage: "key") {
                sheet = .password(hasPassword: overview.user.hasPassword)
            }
            if overview.user.hasPassword {
                Button("Remove password", systemImage: "key.slash", role: .destructive) { sheet = .removePassword }
                    .disabled(!AccountRules.canRemovePassword(overview))
            }
        } header: {
            Text("Password")
        } footer: {
            if overview.user.hasPassword && !AccountRules.canRemovePassword(overview) {
                Text("Add a passkey before you remove the password: an account always keeps a way to sign in.")
            }
        }
    }

    private func passkeysSection(_ overview: AccountOverview) -> some View {
        Section {
            if overview.passkeys.isEmpty {
                Text("No passkeys yet.").foregroundStyle(.secondary)
            }
            ForEach(overview.passkeys) { passkey in
                passkeyRow(passkey, canDelete: AccountRules.canDeletePasskey(overview))
            }
            Button("Add passkey", systemImage: "plus") { openAccountPage() }
                .disabled(accountPageOpen)
        } header: {
            Text("Passkeys")
        } footer: {
            Text("Sign in with your fingerprint, face or device PIN. Passkeys are added on your server’s page.")
        }
    }

    /// A passkey's row, opening its page (rename, delete); on the Mac also a context menu.
    private func passkeyRow(_ passkey: AccountPasskey, canDelete: Bool) -> some View {
        NavigationLink {
            AccountPasskeyPage(id: passkey.id, state: $state) { passkey, name in
                try await renamePasskey(passkey, to: name)
            } delete: { passkey in
                deletePasskey(passkey)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.key.fill").foregroundStyle(Color.ohana).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(passkey.title).lineLimit(2)
                    Text(AccountDates.line(created: passkey.createdDate, lastUsed: passkey.lastUsedDate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu { passkeyActions(passkey, canDelete: canDelete) }
        .swipeActions {
            if canDelete {
                SwipeDeleteButton {
                    confirmation = .deletePasskey(passkey) { deletePasskey(passkey) }
                }
            }
            Button("Rename", systemImage: "pencil") { sheet = .renamePasskey(passkey) }
        }
    }

    @ViewBuilder
    private func passkeyActions(_ passkey: AccountPasskey, canDelete: Bool) -> some View {
        Button("Rename", systemImage: "pencil") { sheet = .renamePasskey(passkey) }
        Button("Delete", systemImage: "trash", role: .destructive) {
            confirmation = .deletePasskey(passkey) { deletePasskey(passkey) }
        }
        .disabled(!canDelete)
    }

    /// The Ohana apps signed in to the account (their tokens), and the browsers signed in to the
    /// server's pages (sign-in, the account page).
    private func devicesSection(_ overview: AccountOverview) -> some View {
        Section {
            ForEach(AccountRules.deviceTokens(overview.tokens)) { token in
                deviceRow(token)
            }
            LabeledContent("Browsers signed in", value: overview.sessions.formatted())
            Button("Sign out all browsers", systemImage: "rectangle.portrait.and.arrow.right") {
                confirmation = AccountConfirmation(
                    title: String(localized: "Sign out all browsers?"),
                    button: String(localized: "Sign out"),
                    message: String(localized: "Every browser signed in to your account is signed out. The apps listed above stay signed in.")
                ) { signOutOthers() }
            }
            .disabled(overview.sessions == 0)
        } header: {
            Text("Signed-in devices")
        } footer: {
            Text("Where your account is signed in. Sign out a device you don’t use anymore or don’t recognize.")
        }
    }

    private func deviceRow(_ token: AccountToken) -> some View {
        let device = AccountRules.deviceName(token)
        return HStack(spacing: 12) {
            Image(systemName: token.current ? Self.thisDeviceIcon : "ipad.and.iphone")
                .foregroundStyle(token.current ? Color.ohana : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device).lineLimit(2)
                Group {
                    if token.current {
                        Text("This device")
                    } else {
                        Text(AccountDates.line(created: token.createdDate, lastUsed: token.lastUsedDate))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(role: .destructive) {
                confirmDelete(token)
            } label: {
                Text("Sign out").rowHitTarget()
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Sign out \(device)"))
        }
        .contextMenu {
            Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmDelete(token) }
        }
        .swipeActions {
            SwipeDeleteButton("Sign out", systemImage: "rectangle.portrait.and.arrow.right") { confirmDelete(token) }
        }
    }

    private static var thisDeviceIcon: String {
        #if os(macOS)
        "laptopcomputer"
        #else
        "iphone.gen3"
        #endif
    }

    // MARK: Advanced: API tokens

    @ViewBuilder
    private func developerSections(_ overview: AccountOverview) -> some View {
        let tokens = AccountRules.scriptTokens(overview.tokens)
        Section {
            if tokens.isEmpty {
                Text("No API tokens.").foregroundStyle(.secondary)
            }
            ForEach(tokens) { token in
                tokenRow(token)
            }
            Button("Create token", systemImage: "plus") { sheet = .createToken }
        } header: {
            Text("API tokens")
        } footer: {
            Text("A token lets one of your own programs, like a script or a home automation system, use Ohana as you. It can do everything you can: only create one for programs you trust, and delete it when you stop using them.")
        }
        Section {
            DisclosureGroup("How to use") {
                Text("Send the token with every request, in this header:")
                Text(verbatim: "Authorization: Bearer <token>")
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                if let server = app.serverURL {
                    Text("The requests go to \(server.appending(path: "api/v1").absoluteString).")
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func tokenRow(_ token: AccountToken) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "key.horizontal").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(token.name.isEmpty ? String(localized: "Token") : token.name).lineLimit(2)
                Text(AccountDates.line(created: token.createdDate, lastUsed: token.lastUsedDate))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(role: .destructive) {
                confirmDelete(token)
            } label: {
                Image(systemName: "trash")
                    .rowHitTarget()
                    .accessibilityLabel(Text("Delete \(token.name)"))
            }
            .buttonStyle(.borderless)
        }
        .contextMenu {
            Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete(token) }
        }
        .swipeActions {
            SwipeDeleteButton { confirmDelete(token) }
        }
    }

    /// Opens the server's account page in a browser sheet (adding a passkey, changing the email or
    /// deleting the account with one); back from it, however it ended, the account reloads, unless it is
    /// gone: then the app is signed out.
    private func openAccountPage() {
        guard let server = app.serverURL, !accountPageOpen else { return }
        accountPageOpen = true
        Task {
            // The account may go while the page is open: the app learns it from the page, not from the
            // first request the server refuses.
            let deleted = await app.whileAccountMayGo { await visitAccountPage(server) }
            accountPageOpen = false
            if deleted {
                dismiss()
                return
            }
            await load()
            await app.refresh()
        }
    }

    /// Whether the account was deleted there.
    private func visitAccountPage(_ server: URL) async -> Bool {
        let attempt = DevicePairing.Attempt()
        do {
            let callback = try await webAuthenticationSession.authenticate(
                using: ServerAccountPage.url(server: server, attempt: attempt),
                callback: .customScheme(DevicePairing.callbackScheme),
                preferredBrowserSession: .shared,
                additionalHeaderFields: [:]
            )
            switch ServerAccountPage.outcome(of: callback, attempt: attempt) {
            case let .finished(changed):
                return changed == .deleted
            case .stateMismatch, .malformed:
                ErrorBanner.shared.show(String(localized: "The account page didn’t finish. Please try again."))
            }
        } catch let authError as ASWebAuthenticationSessionError where authError.code == .canceledLogin {
        } catch is CancellationError {
        } catch {
            ErrorBanner.shared.show(error)
        }
        return false
    }

    // MARK: Sheets

    @ViewBuilder
    private func sheetView(_ sheet: AccountSheet) -> some View {
        switch sheet {
        case let .email(current):
            AccountEmailSheet(current: current) { input in
                try await change(.put, "/api/v1/me/email", body: input, as: UserAccount.self)
            }
        case let .password(hasPassword):
            AccountPasswordSheet(hasPassword: hasPassword) { input in
                try await change(.put, "/api/v1/me/password", body: input, as: UserAccount.self)
            }
        case .removePassword:
            AccountRemovePasswordSheet { password in
                try await change(.delete, "/api/v1/me/password", body: AccountRemovePasswordInput(currentPassword: password),
                                 as: UserAccount.self)
            }
        case let .renamePasskey(passkey):
            AccountPasskeyRenameSheet(passkey: passkey) { name in
                try await renamePasskey(passkey, to: name)
            }
        case .createToken:
            AccountCreateTokenSheet { name in
                guard let client = app.client else { throw CancellationError() }
                let created: AccountNewToken = try await client.send(.post, "/api/v1/me/tokens", body: AccountTokenInput(name: name))
                await load()
                return created
            }
        case let .delete(deletion):
            AccountDeleteSheet(deletion: deletion) { password in
                try await app.deleteAccount(password: password)
            } openServerPage: {
                self.sheet = nil
                Task {
                    // After the sheet has gone: one presentation at a time.
                    try? await Task.sleep(for: .milliseconds(500))
                    openAccountPage()
                }
            }
        }
    }

    // MARK: Changes

    private func load() async {
        guard let client = app.client else { return }
        let get = client.cached("/api/v1/me/account", as: AccountOverview.self)
        await LoadState.run($state, savedOffMain: {
            // The name field shows the copy's name while the server is asked. The copy is read
            // and decoded off the main thread.
            let copy = await get.savedOffMain()
            if let copy, !nameFocused { name = copy.value.user.name }
            return copy
        }, get.fetch)
        if let user = state.value?.user, !nameFocused { name = user.name }
    }

    /// A change from a sheet (errors stay in the sheet); the account reloads, the app's too.
    private func change<T: Decodable>(_ method: HTTPMethod, _ path: String, body: some Encodable, as: T.Type) async throws {
        guard let client = app.client else { return }
        let _: T = try await client.send(method, path, body: body)
        await load()
        await app.refresh()
    }

    private func saveName() {
        guard let user, let client = app.client else { return }
        let new = AccountRules.trimmed(name) ?? ""
        guard new != user.name, new.count <= 100 else { return }
        nameFocused = false
        perform {
            let _: UserAccount = try await client.send(.patch, "/api/v1/me/profile", body: AccountProfileInput(name: new))
            await load()
            await app.refresh()
        }
    }

    private func setLanguage(_ language: String) {
        guard let client = app.client, language != user?.preferredLanguage else { return }
        perform {
            let _: UserAccount = try await client.send(.patch, "/api/v1/me/profile", body: AccountProfileInput(preferredLanguage: language))
            await load()
            await app.refresh()
        }
    }

    private func renamePasskey(_ passkey: AccountPasskey, to name: String) async throws {
        try await change(.patch, "/api/v1/me/passkeys/\(passkey.id)", body: AccountPasskeyRenameInput(deviceName: name),
                         as: AccountPasskeyList.self)
    }

    private func deletePasskey(_ passkey: AccountPasskey) {
        guard let client = app.client else { return }
        perform {
            let _: AccountPasskeyList = try await client.send(.delete, "/api/v1/me/passkeys/\(passkey.id)")
            await load()
            await app.refresh()
        }
    }

    /// Signing a device out deletes its token; for this device that signs the app out, which is
    /// said before, not found after.
    private func confirmDelete(_ token: AccountToken) {
        let device = AccountRules.deviceName(token)
        if token.current {
            confirmation = AccountConfirmation(
                title: String(localized: "Sign out this device?"),
                button: String(localized: "Sign out"),
                message: String(localized: "You are signed out right away and connect the app again to come back.")
            ) { deleteToken(token) }
        } else if AccountRules.isDevice(token) {
            confirmation = AccountConfirmation(
                title: String(localized: "Sign out \(device)?"),
                button: String(localized: "Sign out"),
                message: String(localized: "Ohana on \(device) is signed out right away. It can be connected again.")
            ) { deleteToken(token) }
        } else {
            confirmation = AccountConfirmation(
                title: String(localized: "Delete the token \(token.name)?"),
                button: String(localized: "Delete"),
                message: String(localized: "Whatever uses it can’t sign in anymore.")
            ) { deleteToken(token) }
        }
    }

    private func deleteToken(_ token: AccountToken) {
        guard let client = app.client else { return }
        perform {
            let result: AccountTokenDeleted = try await client.send(.delete, "/api/v1/me/tokens/\(token.id)")
            if result.signedOut {
                await app.signOut()
                dismiss()
                return
            }
            await load()
        }
    }

    private func signOutOthers() {
        guard let client = app.client else { return }
        perform {
            let _: JSONValue = try await client.send(.delete, "/api/v1/me/sessions")
            await load()
        }
    }
}

/// One passkey's page, opened from its row: its name (renamed in a sheet), when it was created and
/// last used, and deleting it. It shows the form's `state`, so it follows the reloads, and closes
/// once the passkey is gone (deleted here or elsewhere).
private struct AccountPasskeyPage: View {
    let id: String
    @Binding var state: LoadState<AccountOverview>
    let rename: (AccountPasskey, String) async throws -> Void
    let delete: (AccountPasskey) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var renaming: AccountPasskey?
    @State private var confirmation: AccountConfirmation?

    private var passkey: AccountPasskey? { state.value?.passkeys.first { $0.id == id } }
    private var gone: Bool { state.value != nil && passkey == nil }

    var body: some View {
        Form {
            if let overview = state.value, let passkey {
                sections(passkey, canDelete: AccountRules.canDeletePasskey(overview))
                    .disabled(state.isSaved)
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .navigationTitle(passkey?.title ?? String(localized: "Passkey"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: gone, initial: true) { if gone { dismiss() } }
        .sheet(item: $renaming) { passkey in
            AccountPasskeyRenameSheet(passkey: passkey) { name in
                try await rename(passkey, name)
            }
        }
        .accountConfirmation($confirmation)
    }

    @ViewBuilder
    private func sections(_ passkey: AccountPasskey, canDelete: Bool) -> some View {
        Section {
            LabeledContent("Name", value: passkey.title)
            Button("Rename", systemImage: "pencil") { renaming = passkey }
        }
        Section {
            if let created = passkey.createdDate {
                LabeledContent("Created", value: created.formatted(date: .abbreviated, time: .omitted))
            }
            LabeledContent("Last used",
                           value: passkey.lastUsedDate?.formatted(.relative(presentation: .named)) ?? String(localized: "Never"))
        }
        Section {
            Button("Delete passkey", role: .destructive) {
                confirmation = .deletePasskey(passkey) { delete(passkey) }
            }
            .disabled(!canDelete)
        } footer: {
            if !canDelete {
                Text("This is your only way to sign in: set a password or add another passkey before you delete it.")
            }
        }
    }
}

private extension AccountPasskey {
    /// Its name, or "Passkey" when it has none.
    var title: String { deviceName.isEmpty ? String(localized: "Passkey") : deviceName }
}

private extension AccountConfirmation {
    /// Asks before deleting a passkey.
    static func deletePasskey(_ passkey: AccountPasskey, action: @escaping () -> Void) -> AccountConfirmation {
        AccountConfirmation(
            title: String(localized: "Delete the passkey \(passkey.title)?"),
            button: String(localized: "Delete"),
            message: String(localized: "You can’t sign in with it anymore."),
            action: action
        )
    }
}

/// Light / dark / system, per device (the web app's lib/theme.ts).
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// The settings of this device: the theme, the page the app opens on (`StartPage`) and (on the
/// Mac, when the server has the assistant) the menu bar assistant; then the app's privacy policy, in the
/// demo too.
struct DeviceSettingsSection: View {
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage(StartPage.defaultsName) private var startPage = StartPage.last
    @Environment(AppModel.self) private var app
    #if os(macOS)
    @AppStorage("menuBarAssistant") private var menuBarAssistant = true
    #endif

    var body: some View {
        Section {
            Picker("Theme", selection: $appearance) {
                ForEach(Appearance.allCases) { Text($0.title).tag($0) }
            }
            // A page the server has off (or none) reads as the last one, which is what opens then.
            Picker("Start page", selection: Binding {
                StartPage.module(startPage) { app.isEnabled($0) }?.rawValue ?? StartPage.last
            } set: {
                startPage = $0
            }) {
                Text("Last opened").tag(StartPage.last)
                ForEach(StartPage.choices.filter { app.isEnabled($0) }) { Text($0.title).tag($0.rawValue) }
            }
            #if os(macOS)
            if app.isEnabled(.assistant) {
                Toggle("Show the assistant in the menu bar", isOn: $menuBarAssistant)
            }
            #endif
        } header: {
            Text("This device")
        }
        Section { PrivacyPolicyLink() }
    }
}
