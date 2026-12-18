import FileProvider
import Foundation
import UniformTypeIdentifiers

/// A file on the device about to be sent.
nonisolated struct FilesLocal: Sendable {
    var url: URL
    var hash: String
    var modified: Date

    init(_ url: URL, template: FilesTemplate) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        // Before reading all of it.
        guard Int64(values.fileSize ?? 0) <= FilesAPI.maxFileSize else {
            throw FilesRefusal.tooLarge(template.filename)
        }
        self.url = url
        hash = try FilesHash.sha256(of: url).hash
        modified = template.modified ?? values.contentModificationDate ?? Date()
    }

    var mtime: Int64 { FilesDate.milliseconds(modified) }

    func isContents(of item: FilesItem) -> Bool { !item.isFolder && item.hash == hash }
}

/// Where a new file goes, and how it's tagged.
nonisolated struct FilesSpot: Sendable {
    var name: String
    var parent: NSFileProviderItemIdentifier
    var tags: [String] = []
}

extension FilesSpot {
    nonisolated init(_ template: FilesTemplate) {
        self.init(name: template.name, parent: template.parent, tags: template.tags)
    }
}

nonisolated private enum Stored {
    case stored(FilesItem)
    /// Something else has the name.
    case taken(FilesItem)
}

// MARK: - Creating

nonisolated extension FilesProvider {
    func create(
        _ template: FilesTemplate, fields: NSFileProviderItemFields, contents: URL?,
        options: NSFileProviderCreateItemOptions = [], progress: Progress? = nil
    ) async throws -> Outcome {
        // Put in the trash before it was ever uploaded: it stays there, on this device.
        guard !FilesIgnore.isLocal(template.filename), template.parent != .trashContainer else {
            throw FilesProblem.excluded
        }
        if template.type?.conforms(to: .symbolicLink) == true { throw FilesRefusal.symbolicLink(template.filename) }
        var pending = fields.intersection(Self.localFields)
        if template.hasUnknownTags { pending.formUnion(fields.intersection(.tagData)) }
        let isFile = contents.map(FilesTypes.isRegularFile) ?? !FilesTypes.isFolder(template.type)
        if !isFile || contents == nil, FilesTypes.isPackage(template.type) {
            throw FilesRefusal.package(template.filename)
        }
        let mayExist = options.contains(.mayAlreadyExist)
        let item =
            isFile
            ? try await createFile(template, contents: contents, mayExist: mayExist, progress: progress)
            : try await createFolder(template, tagged: fields.contains(.tagData))
        guard let item else { return Outcome(item: nil) }
        return Outcome(item: try await wrap(item), pending: pending)
    }

    private func createFolder(_ template: FilesTemplate, tagged: Bool) async throws -> FilesItem {
        let parent = FilesIdentity.serverID(template.parent)
        var folder: FilesItem
        do {
            folder = try await api.createFolder(template.name, in: parent)
        } catch FilesError.notFound {
            throw await missing(template.parent)
        } catch let FilesError.conflict(message, item) {
            let taken = try await taken(item, name: template.name, parent: template.parent, message: message)
            // A folder of that name is this one: made by this call before a crash, or on another
            // device. The system merges the two.
            guard taken.isFolder else { throw try await collision(with: taken) }
            folder = taken
        }
        if tagged, !template.tags.isEmpty, template.tags != folder.tags {
            folder = try await api.update(folder.id, FilesPatch(tags: template.tags))
        }
        return folder
    }

    /// Nil: a file the system knows only the name of, and the server doesn't have.
    private func createFile(
        _ template: FilesTemplate, contents: URL?, mayExist: Bool,
        progress: Progress?
    ) async throws -> FilesItem? {
        guard let contents else {
            if mayExist {
                do {
                    let found = try await api.child(named: template.name, in: FilesIdentity.serverID(template.parent))
                    return found?.isFolder == false ? found : nil
                } catch FilesError.notFound {
                    throw await missing(template.parent)
                }
            }
            let empty = try temporaryFile()
            try Data().write(to: empty)
            defer { try? FileManager.default.removeItem(at: empty) }
            return try await createFile(template, contents: empty, mayExist: false, progress: progress)
        }
        let local = try FilesLocal(contents, template: template)
        if mayExist, let known = try await api.lookup(hash: local.hash), try await isSame(known, as: template) {
            return known
        }
        switch try await store(local, at: FilesSpot(template), progress: progress) {
        case let .stored(item): return item
        // The system gives one of the two another name and asks again.
        case let .taken(other): throw try await collision(with: other)
        }
    }

    private func isSame(_ item: FilesItem, as template: FilesTemplate) async throws -> Bool {
        guard !item.trashed, FilesAPI.nameKey(item.name) == FilesAPI.nameKey(template.name) else { return false }
        return try await identity().parent(of: item, parentTrashed: false) == template.parent
    }

    /// Uploads a new file. One of the same name and contents there already is it: this very upload,
    /// before a crash.
    private func store(_ local: FilesLocal, at spot: FilesSpot, progress: Progress?) async throws -> Stored {
        let upload = FilesUpload(
            parentID: FilesIdentity.serverID(spot.parent), name: spot.name, hash: local.hash,
            mtime: local.mtime, tags: spot.tags)
        do {
            return .stored(try await api.upload(local.url, as: upload, progress: progress).item)
        } catch FilesError.notFound {
            throw await missing(spot.parent)
        } catch let FilesError.conflict(message, item) {
            let other = try await taken(item, name: spot.name, parent: spot.parent, message: message)
            return local.isContents(of: other) ? .stored(other) : .taken(other)
        }
    }

    /// What has the name a 409 was about. Without one the folder itself is the problem (it is in the
    /// trash): the system makes it again for what is put in it.
    private func taken(
        _ item: FilesItem?, name: String, parent: NSFileProviderItemIdentifier,
        message: String?
    ) async throws -> FilesItem {
        let folder = FilesIdentity.serverID(parent)
        if let item, FilesAPI.nameKey(item.name) == FilesAPI.nameKey(name) { return item }
        do {
            if let found = try await api.child(named: name, in: folder), !found.trashed { return found }
            if try await api.item(folder).trashed {
                throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: parent) as NSError
            }
        } catch FilesError.notFound {
            throw await missing(parent)
        }
        throw FilesError.conflict(message, item: nil)
    }

    func collision(with item: FilesItem) async throws -> NSError {
        NSError.fileProviderErrorForCollision(with: try await wrap(item)) as NSError
    }

    // MARK: Keeping a second copy

    /// How many names are tried before the server numbers one itself.
    private static let maxNumber = 50

    /// Puts the device's contents beside what the server has, in the root when the folder is gone.
    /// The same contents under that name (or with a number) are this copy from an earlier try: the
    /// system repeats a call until it ends well, and no try adds another.
    func keepCopy(_ local: FilesLocal, at spot: FilesSpot, progress: Progress?) async throws {
        do {
            try await putCopy(local, at: spot, progress: progress)
        } catch  where FilesProblem.isGone(error) && spot.parent != .rootContainer {
            var root = spot
            root.parent = .rootContainer
            try await putCopy(local, at: root, progress: progress)
        }
        changed()
    }

    private func putCopy(_ local: FilesLocal, at spot: FilesSpot, progress: Progress?) async throws {
        let folder = FilesIdentity.serverID(spot.parent)
        for number in 1...Self.maxNumber {
            var candidate = spot
            candidate.name = FilesConflictName.numbered(spot.name, number)
            do {
                if let found = try await api.child(named: candidate.name, in: folder) {
                    if local.isContents(of: found) { return }
                    continue
                }
            } catch FilesError.notFound {
                throw await missing(spot.parent)
            }
            if case .stored = try await store(local, at: candidate, progress: progress) { return }
        }
        try await api.upload(
            local.url,
            as: FilesUpload(
                parentID: folder, name: spot.name, hash: local.hash, mtime: local.mtime,
                tags: spot.tags, rename: true), progress: progress)
    }
}
