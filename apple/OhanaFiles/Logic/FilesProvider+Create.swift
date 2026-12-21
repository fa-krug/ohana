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

    func isContents(of item: FilesItem) -> Bool { item.hash == hash }
}

/// What a new file is called, and how it's tagged (it goes into the root).
nonisolated struct FilesSpot: Sendable {
    var name: String
    /// As Finder shows them: tags and people's names (sent as `finderTags`).
    var tags: [String] = []
    /// The colors Finder gave them (sent as `tagColors`).
    var tagColors: [String: TagColor] = [:]
}

extension FilesSpot {
    nonisolated init(_ template: FilesTemplate) {
        self.init(name: template.name, tags: template.tags, tagColors: template.tagColors)
    }
}

nonisolated private enum Stored {
    case stored(FilesItem)
    /// Something else has the name.
    case taken(FilesItem)
}

// MARK: - Creating

nonisolated extension FilesProvider {
    /// A new file goes into the root, wherever the system made it (it then moves it there); a folder
    /// stays on the device.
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
        guard isFile else { throw FilesRefusal.folder(template.filename) }
        let mayExist = options.contains(.mayAlreadyExist)
        guard let item = try await createFile(template, contents: contents, mayExist: mayExist, progress: progress)
        else { return Outcome(item: nil) }
        return Outcome(item: try await wrap(item), pending: pending)
    }

    /// Nil: a file the system knows only the name of, and the server doesn't have.
    private func createFile(
        _ template: FilesTemplate, contents: URL?, mayExist: Bool,
        progress: Progress?
    ) async throws -> FilesItem? {
        guard let contents else {
            if mayExist {
                do {
                    return try await api.child(named: template.name)
                } catch FilesError.notFound {
                    throw await missing(.rootContainer)
                }
            }
            let empty = try temporaryFile()
            try Data().write(to: empty)
            defer { try? FileManager.default.removeItem(at: empty) }
            return try await createFile(template, contents: empty, mayExist: false, progress: progress)
        }
        let local = try FilesLocal(contents, template: template)
        if mayExist, let known = try await api.lookup(hash: local.hash), isSame(known, as: template) {
            return known
        }
        switch try await store(local, at: FilesSpot(template), progress: progress) {
        case let .stored(item): return item
        // The system gives one of the two another name and asks again.
        case let .taken(other): throw try await collision(with: other)
        }
    }

    private func isSame(_ item: FilesItem, as template: FilesTemplate) -> Bool {
        !item.trashed && FilesAPI.nameKey(item.name) == FilesAPI.nameKey(template.name)
    }

    /// Uploads a new file. One of the same name and contents there already is it: this very upload,
    /// before a crash.
    private func store(_ local: FilesLocal, at spot: FilesSpot, progress: Progress?) async throws -> Stored {
        var upload = FilesUpload(name: spot.name, hash: local.hash, mtime: local.mtime)
        upload.setFinderTags(spot.tags)
        upload.tagColors = spot.tagColors
        do {
            return .stored(try await api.upload(local.url, as: upload, progress: progress).item)
        } catch FilesError.notFound {
            throw await missing(.rootContainer)
        } catch let FilesError.conflict(message, item) {
            let other = try await taken(item, name: spot.name, message: message)
            return local.isContents(of: other) ? .stored(other) : .taken(other)
        }
    }

    /// What has the name a 409 was about.
    private func taken(_ item: FilesItem?, name: String, message: String?) async throws -> FilesItem {
        if let item, FilesAPI.nameKey(item.name) == FilesAPI.nameKey(name) { return item }
        do {
            if let found = try await api.child(named: name), !found.trashed { return found }
        } catch FilesError.notFound {
            throw await missing(.rootContainer)
        }
        throw FilesError.conflict(message, item: nil)
    }

    func collision(with item: FilesItem) async throws -> NSError {
        NSError.fileProviderErrorForCollision(with: try await wrap(item)) as NSError
    }

    // MARK: Keeping a second copy

    /// How many names are tried before the server numbers one itself.
    private static let maxNumber = 50

    /// Puts the device's contents beside what the server has. The same contents under that name (or
    /// with a number) are this copy from an earlier try: the system repeats a call until it ends well,
    /// and no try adds another.
    func keepCopy(_ local: FilesLocal, at spot: FilesSpot, progress: Progress?) async throws {
        for number in 1...Self.maxNumber {
            var candidate = spot
            candidate.name = FilesConflictName.numbered(spot.name, number)
            do {
                if let found = try await api.child(named: candidate.name) {
                    if local.isContents(of: found) { return changed() }
                    continue
                }
            } catch FilesError.notFound {
                throw await missing(.rootContainer)
            }
            if case .stored = try await store(local, at: candidate, progress: progress) { return changed() }
        }
        var upload = FilesUpload(name: spot.name, hash: local.hash, mtime: local.mtime, rename: true)
        upload.setFinderTags(spot.tags)
        upload.tagColors = spot.tagColors
        try await api.upload(local.url, as: upload, progress: progress)
        changed()
    }
}
