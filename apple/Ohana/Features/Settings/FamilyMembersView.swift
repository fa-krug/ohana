import SwiftUI

/// Settings → Members (the web's members and invites cards): accounts with their role and
/// birthday, people without an account, and the open invite links. A member's row opens their
/// page (`FamilyMemberPage`) where editors change roles, edit and remove, and everyone sets
/// their own birthday; editors add people and create invite links with the toolbar's +.
struct FamilyMembersView: View {
    @Environment(FamilyContext.self) private var family
    @Environment(AppModel.self) private var app
    let model: FamilySettingsModel

    @State private var sheet: FamilyMembersSheet?
    @State private var confirmation: FamilyConfirmation?
    @State private var sharedLink: FamilySharedLink?

    var body: some View {
        Group {
            if let household = model.household {
                form(household)
            } else {
                PageLoadingView()
            }
        }
        .ohanaBackground(ModuleTint.settings)
        .navigationTitle("Members")
        .toolbar {
            if model.household?.canEdit == true {
                ToolbarItem(placement: .primaryAction) { addMenu }
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .addPerson:
                FamilyPersonSheet(person: nil) { input in
                    let added: FamilyAddedPerson = try await family.api.send(.post, "/household/people", body: input)
                    await reload()
                    if let invite = added.invite, let url = URL(string: invite.url) {
                        sharedLink = FamilySharedLink(url: url, name: added.person.name)
                    }
                }
            case .addByEmail:
                FamilyAddByEmailSheet { input in
                    try await model.update(family) { api in
                        try await api.perform(.post, "/household/members", body: input)
                    }
                    await app.refresh()
                }
            }
        }
        .sheet(item: $sharedLink) { link in
            FamilyInviteLinkSheet(link: link)
        }
        .familyConfirmation($confirmation)
    }

    private func form(_ household: FamilyHousehold) -> some View {
        Form {
            Section {
                ForEach(household.members) { member in
                    memberRow(member, household: household)
                }
                ForEach(household.people) { person in
                    personRow(person, household: household)
                }
            } header: {
                Text("Members")
            }

            if household.canEdit, !household.invites.isEmpty {
                Section {
                    ForEach(household.invites) { invite in
                        inviteRow(invite, household: household)
                    }
                } header: {
                    Text("Invite links")
                } footer: {
                    Text("Valid for 7 days, once.")
                }
            }
        }
        .formStyle(.grouped)
        .readableWidth()
        .scrollContentBackground(.hidden)
        .refreshable { await reload() }
    }

    /// The toolbar's +: adding someone without an account or with one, or an invite link.
    private var addMenu: some View {
        Menu {
            Button("Add a person", systemImage: "person.badge.plus") { sheet = .addPerson }
            Button("Add by email", systemImage: "at") { sheet = .addByEmail }
            Menu {
                ForEach([FamilyRole.editor, .viewer], id: \.self) { role in
                    Button {
                        createInvite(role: role)
                    } label: {
                        Text(role.title)
                    }
                }
            } label: {
                Label("Invite link", systemImage: "link.badge.plus")
            }
        } label: {
            Label("Add", systemImage: "plus")
        }
        .disabled(model.state.isSaved)
    }

    // MARK: Rows

    /// A member's row; opens their page when there's something to change (editors: anyone,
    /// everyone: their own birthday).
    @ViewBuilder
    private func memberRow(_ member: FamilyMember, household: FamilyHousehold) -> some View {
        let isSelf = member.userId == household.selfId
        if household.canEdit || isSelf {
            NavigationLink {
                FamilyMemberPage(model: model, subject: .member(member.userId)).shellPageItems()
            } label: {
                memberLabel(member, isSelf: isSelf)
            }
        } else {
            memberLabel(member, isSelf: isSelf)
        }
    }

    private func memberLabel(_ member: FamilyMember, isSelf: Bool) -> some View {
        HStack(spacing: 12) {
            FamilyAvatar(name: member.label, tint: MemberColor.color(member.color), photo: member.photo)
            VStack(alignment: .leading, spacing: 2) {
                Text(isSelf ? String(localized: "\(member.label) (you)") : member.label)
                    .fontWeight(.medium)
                    .lineLimit(2)
                // The role in words beside the email: it wraps with the rest at large text sizes.
                let role = member.role == .editor ? String(localized: "Editor") : String(localized: "Viewer")
                let details = [role, member.name.isEmpty ? nil : member.email,
                               member.birthday.map { FamilyBirthdays.text($0) }].compactMap { $0 }
                Text(details.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    /// A member without an account; editors open their page.
    @ViewBuilder
    private func personRow(_ person: FamilyPerson, household: FamilyHousehold) -> some View {
        if household.canEdit {
            NavigationLink {
                FamilyMemberPage(model: model, subject: .person(person.id)).shellPageItems()
            } label: {
                personLabel(person, household: household)
            }
        } else {
            personLabel(person, household: household)
        }
    }

    private func personLabel(_ person: FamilyPerson, household: FamilyHousehold) -> some View {
        HStack(spacing: 12) {
            FamilyAvatar(name: person.name, tint: MemberColor.color(person.color), photo: person.photo)
            VStack(alignment: .leading, spacing: 2) {
                Text(person.name).fontWeight(.medium).lineLimit(2)
                let status = household.invite(for: person) == nil
                    ? String(localized: "No account") : String(localized: "Invite link open")
                Text(([status] + [person.birthday.map { FamilyBirthdays.text($0) }].compactMap { $0 }).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func inviteRow(_ invite: FamilyInvite, household: FamilyHousehold) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(invite.url)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(household.details(of: invite))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let link = invite.link {
                ShareLink(item: link) {
                    Image(systemName: "square.and.arrow.up")
                        .rowHitTarget()
                        .accessibilityLabel(Text("Share invite link"))
                }
                .buttonStyle(.borderless)
            }
            Button(role: .destructive) {
                confirmRevoke(invite, household: household)
            } label: {
                Text("Revoke").rowHitTarget()
            }
            .buttonStyle(.borderless)
        }
        .swipeActions {
            SwipeDeleteButton("Revoke", systemImage: "link.badge.minus") { confirmRevoke(invite, household: household) }
        }
    }

    private func confirmRevoke(_ invite: FamilyInvite, household: FamilyHousehold) {
        let person = household.person(invite.personId)
        confirmation = FamilyConfirmation(
            title: person.map { String(localized: "Revoke the invite link for \($0.name)?") }
                ?? String(localized: "Revoke this invite link?"),
            button: String(localized: "Revoke"),
            message: String(localized: "Whoever has it can’t join with it anymore.")
        ) {
            revoke(invite)
        }
    }

    // MARK: Changes

    private func reload() async { await model.load(family.api) }

    private func revoke(_ invite: FamilyInvite) {
        let api = family.api
        model.change(family) {
            try await api.perform(.delete, "/household/invites/\(invite.id)")
        }
    }

    private func createInvite(role: FamilyRole) {
        perform {
            if let url = try await model.createInvite(family, role: role, personId: nil) {
                sharedLink = FamilySharedLink(url: url)
            }
        }
    }
}

enum FamilyMembersSheet: Identifiable {
    case addPerson
    case addByEmail

    var id: Self { self }
}

@MainActor
extension FamilyHousehold {
    /// "for Hanna · Viewer · valid until 8 Nov 2026"
    func details(of invite: FamilyInvite) -> String {
        var parts: [String] = []
        if let person = person(invite.personId) { parts.append(String(localized: "for \(person.name)")) }
        parts.append(invite.role == .editor ? String(localized: "Editor") : String(localized: "Viewer"))
        if let date = invite.expiryDate {
            parts.append(String(localized: "valid until \(date.formatted(date: .abbreviated, time: .omitted))"))
        }
        return parts.joined(separator: " · ")
    }
}

/// A new invite link to hand on.
struct FamilySharedLink: Identifiable {
    let url: URL
    /// Whom it is for (a member without an account).
    var name: String?
    var id: String { url.absoluteString }
}

/// A destructive action waiting for its confirmation.
struct FamilyConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let button: String
    var message: String?
    let action: () -> Void

    init(title: String, button: String, message: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.button = button
        self.message = message
        self.action = action
    }
}

extension View {
    /// Asks before a `FamilyConfirmation`'s action.
    func familyConfirmation(_ item: Binding<FamilyConfirmation?>) -> some View {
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
