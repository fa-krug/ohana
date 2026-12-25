import SwiftUI

/// The sidebar's header: the family on screen; a click opens the family menu.
struct FamilySwitcher: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        FamilyPickerButton {
            // One row across the card: photo, family and account, the chevron at the end. A long
            // family name wraps onto a second line rather than pushing the chevron out (the Mac's
            // sidebar is narrow by default).
            HStack(spacing: 10) {
                FamilyBadge(name: app.selectedFamily?.name ?? "", id: app.selectedFamilyID ?? "",
                            photo: app.selectedFamily?.photo, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.selectedFamily?.name ?? "")
                        .font(.headline)
                        .lineLimit(2)
                    Text(app.me?.displayName ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 24)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .contentShape(.rect(cornerRadius: 16))
            // A quiet fill, not glass: the sidebar is glass already, and glass on glass is what
            // Apple's design asks to avoid.
            .background(.fill.quaternary, in: .rect(cornerRadius: 16))
        }
        // The label as it is, not a pop-up button (the Mac).
        .menuStyle(.button)
        .buttonStyle(.plain)
        .padding(.bottom, 4)
    }
}

/// Opens the family menu at the top of the sidebar (iPad, Mac; a narrow iPad's toolbar, iPhone has
/// its family page, `PhoneShell`): the families to switch to, creating or joining one (in the demo:
/// connecting a server) and scanning a letter (the Mac: its sidebar, beside the assistant). It
/// shows invite links the app was opened with (`InviteInbox`).
struct FamilyPickerButton<ButtonLabel: View>: View {
    @Environment(AppModel.self) private var app
    /// The family on screen (scanning a letter goes to its shell).
    @Environment(FamilyContext.self) private var family: FamilyContext?
    /// Offers the settings too (a narrow iPad's tab bar leaves them out).
    var showsSettings = false
    @ViewBuilder let label: ButtonLabel
    @State private var creating = false
    @State private var joining: InviteRequest?

    var body: some View {
        Menu {
            // The Mac's sidebar has its own row for scanning a letter, beside the assistant.
            FamilyMenu(scans: family != nil && !Self.sidebarScans, settings: showsSettings, choose: run)
        } label: {
            label
        }
        .menuIndicator(.hidden)
        .help("Switch family")
        .sheet(isPresented: $creating) { CreateFamilySheet().errorBanner() }
        // In the demo an invite waits for the server (the connect sheet shows it).
        .inviteJoinSheet($joining, claimsLinks: !app.isDemo)
    }

    /// The Mac scans from the sidebar instead.
    private static var sidebarScans: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    private func run(_ action: FamilyPickerAction) {
        switch action {
        case let .family(id): app.selectedFamilyID = id
        case .create: creating = true
        case .join: joining = InviteRequest()
        case .connect: app.showsConnect = true
        case .scanLetter: family?.scanLetter()
        case .settings: Module.settings.open()
        }
    }
}

private enum FamilyPickerAction {
    case family(String), create, join, connect, scanLetter, settings
}

/// The family menu's items, a plain list: the families (the current one checked), creating or
/// joining one, then scanning a letter (and the settings).
private struct FamilyMenu: View {
    @Environment(AppModel.self) private var app
    /// Offers scanning a letter (inside a family's shell).
    let scans: Bool
    /// Offers the settings.
    let settings: Bool
    let choose: (FamilyPickerAction) -> Void

    var body: some View {
        ForEach(app.families) { family in
            Toggle(family.name, isOn: Binding(
                get: { family.id == app.selectedFamilyID },
                set: { _ in choose(.family(family.id)) }
            ))
        }
        Divider()
        if app.isDemo {
            Button("Connect your Ohana", systemImage: "server.rack") { choose(.connect) }
        } else {
            Button("New family", systemImage: "plus") { choose(.create) }
            Button("Join a family", systemImage: "person.badge.plus") { choose(.join) }
        }
        if scans {
            Divider()
            Button("Scan letter", systemImage: "doc.text.viewfinder") { choose(.scanLetter) }
        }
        if settings {
            Divider()
            Button(Module.settings.title, systemImage: Module.settings.systemImage) { choose(.settings) }
        }
    }
}

/// A family's mark: its photo, else its initial on a color of its own (the same on every device:
/// from its id), so families tell apart at a glance. The initial shows while the photo loads and
/// when it can't.
struct FamilyBadge: View {
    let name: String
    let id: String
    /// The family's photo as the server sends it (`MemberPhoto.path`); nil: the initial.
    var photo: String?
    @ScaledMetric private var size: CGFloat

    init(name: String, id: String, photo: String? = nil, size: CGFloat = 32) {
        self.name = name
        self.id = id
        self.photo = photo
        _size = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    private static let palette: [Color] = [.ohana, .blue, .orange, .pink, .purple, .green, .indigo, .teal]

    private var tint: Color {
        // Not `hashValue`: Swift seeds it anew at every launch.
        Self.palette[id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % Self.palette.count]
    }

    var body: some View {
        Text(name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "")
            .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
            .foregroundStyle(BadgeInk(on: tint))
            .frame(width: size, height: size)
            .background(BadgeFill(tint), in: .circle)
            .overlay {
                // Only with a photo: `RemoteImage` needs the app's model in the environment.
                if let path = MemberPhoto.path(photo) {
                    RemoteImage(path: path, maxPixelSize: max(64, Int(size * 3))) { Color.clear }
                        .frame(width: size, height: size)
                        .clipShape(.circle)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Settings → Families, on iPhone (elsewhere the family menu): the
/// families to switch to, with Add Family (new or join) below them; in the demo connecting a server.
struct FamilyListSection: View {
    @Environment(AppModel.self) private var app
    @State private var creating = false
    @State private var joining: InviteRequest?

    var body: some View {
        Section("Families") {
            ForEach(app.families) { item in
                // The shell is built anew for that family, on the settings again.
                Button { app.selectedFamilyID = item.id } label: {
                    FamilyRow(family: item, selected: item.id == app.selectedFamilyID)
                }
                .tint(.primary)
            }
            if app.isDemo {
                Button("Connect your Ohana", systemImage: "server.rack") { app.showsConnect = true }
            } else {
                Menu {
                    Button("New", systemImage: "plus") { creating = true }
                    Button("Join", systemImage: "person.badge.plus") { joining = InviteRequest() }
                } label: {
                    Label("Add Family", systemImage: "plus")
                }
                .sheet(isPresented: $creating) { CreateFamilySheet().errorBanner() }
                // The family page claims the invite links the app is opened with.
                .inviteJoinSheet($joining, claimsLinks: false)
            }
        }
    }
}

/// A family in Settings → Families: its badge, name and members, checked when it is on screen.
struct FamilyRow: View {
    let family: FamilySummary
    let selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            FamilyBadge(name: family.name, id: family.id, photo: family.photo, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(family.name)
                Text(family.canEdit
                    ? "\(family.memberCount) members"
                    : "\(family.memberCount) members · View only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.ohana)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
