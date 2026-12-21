import PhotosUI
import SwiftUI

/// A round photo, large, that is its own control: a member's (`FamilyMemberPage`) or the family's
/// (Settings → General). For those who may change it a button with a badge: it opens the photo's
/// editor (`MemberPhotoCropper`: move and scale, another picture, remove) on the stored original,
/// or without a photo the library first; its context menu has the same, plus a file. Otherwise
/// just the picture. Uploads go to `route` (`PUT` the JPEG with the crop in the query, `PATCH
/// {crop}` a new cut of the original, `DELETE`), whose answer `changed` gets.
struct EditablePhoto<Avatar: View>: View {
    @Environment(FamilyContext.self) private var family
    /// Whose photo it is (the removal's question).
    let name: String
    /// The photo, its original and crop as the server sends them.
    let photo: String?
    let original: String?
    let crop: MemberPhotoCrop?
    /// The family API path of the photo (`/household/members/<id>/photo`, `/household/photo`).
    let route: String
    let canChange: Bool
    /// The server's answer to a change (the new state of whoever's photo it is).
    let changed: (Data) async -> Void
    /// The picture itself, at its size (the photo or the initials).
    @ViewBuilder let avatar: () -> Avatar

    @State private var photoItem: PhotosPickerItem?
    @State private var importingPhoto = false
    /// The photo library, opened by tapping the avatar without a photo (or its context menu).
    @State private var pickingPhoto = false
    @State private var busy = false
    /// The crop editor, open for a picked picture or the stored original.
    @State private var cropping: MemberPhotoCropRequest?
    @State private var confirmation: FamilyConfirmation?

    private var hasPhoto: Bool { MemberPhoto.path(photo) != nil }

    var body: some View {
        Group {
            if canChange {
                control
            } else {
                avatar()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .disabled(busy)
    }

    private var control: some View {
        Button {
            editPhoto()
        } label: {
            shownAvatar
                .overlay(alignment: .bottomTrailing) {
                    MemberPhotoEditBadge(systemImage: hasPhoto ? "pencil" : "plus")
                }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.lift)
        #else
        .pointerStyle(.link)
        #endif
        .contextMenu {
            if hasPhoto {
                Button {
                    editPhoto()
                } label: {
                    Label("Adjust Photo", systemImage: "crop")
                }
            }
            Button {
                pickingPhoto = true
            } label: {
                Label("Choose Photo", systemImage: "photo.on.rectangle")
            }
            Button {
                importingPhoto = true
            } label: {
                Label("Choose File", systemImage: "folder")
            }
            if hasPhoto {
                Button(role: .destructive) {
                    confirmation = FamilyConfirmation(
                        title: String(localized: "Remove the photo of \(name)?"),
                        button: String(localized: "Remove")
                    ) { removePhoto() }
                } label: {
                    Label("Remove Photo", systemImage: "trash")
                }
            }
        }
        .accessibilityLabel(hasPhoto ? Text("Edit Photo") : Text("Choose Photo"))
        .familyConfirmation($confirmation)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            busy = true
            perform {
                defer { busy = false }
                guard let data = try await item.loadTransferable(type: Data.self) else { return }
                try await cropPicked(data)
            }
        }
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .fileImporter(isPresented: $importingPhoto, allowedContentTypes: [.image]) { result in
            guard case let .success(url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { return }
            busy = true
            perform {
                defer { busy = false }
                try await cropPicked(data)
            }
        }
        .sheet(item: $cropping) { request in
            MemberPhotoCropper(photo: request.photo, initial: request.initial, stored: request.stored,
                               name: request.name, canRemove: request.canRemove) { photo, crop in
                savePhoto(photo.jpeg, crop: crop)
            } remove: {
                removePhoto()
            }
            .errorBanner()
        }
    }

    /// The picture, with progress over it while a picture loads or a change is sent.
    private var shownAvatar: some View {
        avatar()
            .overlay {
                if busy {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.ultraThinMaterial, in: .circle)
                }
            }
    }

    /// Downscales a newly picked image to a JPEG (off the main thread) and opens the editor on
    /// it, centred; nothing is uploaded until it's saved.
    private func cropPicked(_ data: Data) async throws {
        guard let prepared = await Task.detached(operation: { MemberPhoto.prepare(from: data) }).value else {
            throw APIError.http(status: 400, message: String(localized: "That file isn’t a picture."))
        }
        cropping = MemberPhotoCropRequest(photo: prepared, initial: nil, stored: false,
                                          name: name, canRemove: hasPhoto)
    }

    /// Opens the photo's editor: on the stored original with its crop (saving changes the crop
    /// only), on the square itself for a photo from before originals (saving uploads it anew
    /// with the crop), or without a photo the library first. Progress on the avatar while the
    /// picture loads.
    private func editPhoto() {
        let originalPath = MemberPhoto.path(original)
        guard let path = originalPath ?? MemberPhoto.path(photo) else {
            pickingPhoto = true
            return
        }
        busy = true
        let crop = crop, name = name
        perform {
            defer { busy = false }
            let client = family.api.client
            let (data, _) = try await client.data(for: client.request(.get, path))
            let prepared = await Task.detached {
                originalPath != nil ? MemberPhoto.image(from: data) : MemberPhoto.prepare(from: data)
            }.value
            guard let prepared else {
                throw APIError.http(status: 400, message: String(localized: "That file isn’t a picture."))
            }
            cropping = MemberPhotoCropRequest(photo: prepared, initial: originalPath != nil ? crop : nil,
                                              stored: true, name: name, canRemove: true)
        }
    }

    /// The editor's Save: a new picture is uploaded with its crop (PUT, the JPEG as the body, the
    /// crop in the query), the stored original only cut anew (PATCH).
    private func savePhoto(_ jpeg: Data?, crop: MemberPhotoCrop) {
        busy = true
        perform {
            defer { busy = false }
            let client = family.api.client
            var req: URLRequest
            if let jpeg {
                req = client.request(.put, family.api.path(route), query: crop.query, body: jpeg,
                                     contentType: "image/jpeg")
                req.timeoutInterval = 120
            } else {
                req = client.request(.patch, family.api.path(route),
                                     body: try APIClient.encoder.encode(MemberPhotoCropInput(crop: crop)))
            }
            let (answer, _) = try await client.data(for: req)
            await changed(answer)
        }
    }

    private func removePhoto() {
        busy = true
        perform {
            defer { busy = false }
            let client = family.api.client
            let (answer, _) = try await client.data(for: client.request(.delete, family.api.path(route)))
            await changed(answer)
        }
    }
}

/// The small round badge on the big avatar that says it can be tapped: a pencil to edit the
/// photo, a plus to choose one.
private struct MemberPhotoEditBadge: View {
    let systemImage: String
    @ScaledMetric(relativeTo: .caption) private var size: CGFloat = 28

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color.accentColor, in: .circle)
            .padding(2.5)
            .background(.background, in: .circle)
            .accessibilityHidden(true)
    }
}

/// The photo editor's picture: a picked one or an old square photo (with the JPEG to upload), or
/// the stored original.
struct MemberPhotoCropRequest: Identifiable {
    let id = UUID()
    let photo: PreparedMemberPhoto
    /// The crop to start from; nil: the centre.
    let initial: MemberPhotoCrop?
    /// The current photo: Save waits for a change.
    let stored: Bool
    let name: String
    let canRemove: Bool
}
