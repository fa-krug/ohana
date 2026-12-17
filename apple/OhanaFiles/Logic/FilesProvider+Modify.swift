import FileProvider
import Foundation

// MARK: - Changing

nonisolated extension FilesProvider {
    /// How often an edit is sent again when the file changes under it.
    private static let maxTries = 3

    func modify(_ edit: Edit, progress: Progress? = nil) async throws -> Outcome {
        let identifier = edit.template.identifier
        // Answered as still to do, and nothing else: the system then keeps them to itself.
        var pending = edit.fields.intersection(Self.localChanges)
        if edit.template.hasUnknownTags { pending.formUnion(edit.fields.intersection(.tagData)) }
        var edit = edit
        edit.fields.subtract(pending)
        if identifier == .rootContainer || identifier == .trashContainer {
            return Outcome(item: try await item(for: identifier), pending: pending)
        }
        if edit.fields.contains(.filename), !edit.intoTrash, FilesIgnore.isLocal(edit.template.filename) {
            throw FilesProblem.excluded
        }
        let local =
            edit.fields.contains(.contents)
            ? try edit.contents.map { try FilesLocal($0, template: edit.template) } : nil
        let found = try await findEdited(edit, local: local, progress: progress)
        var current = found
        if let local, !current.isFolder { current = try await save(local, over: current, edit, progress: progress) }
        current =
            edit.intoTrash
            ? try await putInTrash(current, edit, wasThere: found.trashed)
            : try await place(current, edit, local: local)
        // Whatever it took (someone saved again before the last step): the system loads what it doesn't have.
        let fetch = local.map { !current.isFolder && current.hash != $0.hash } ?? false
        return Outcome(item: try await wrap(current), pending: pending, fetch: fetch)
    }

    /// The server's item. Deleted there for good, but edited here: the system drops its file now, with
    /// the contents of this call, so they go back to the server as a new one first.
    private func findEdited(_ edit: Edit, local: FilesLocal?, progress: Progress?) async throws -> FilesItem {
        do {
            return try await find(edit.template.identifier)
        } catch  where FilesProblem.isGone(error) {
            if let local, !edit.intoTrash {
                try await keepCopy(local, at: FilesSpot(edit.template), progress: progress)
            }
            throw error
        }
    }

    // MARK: Contents

    /// Gives the file the device's contents, or keeps them as a second file when the server has others
    /// than the device started from. An edit wins over the trash: a file that is in it (also since a
    /// moment ago) comes back.
    private func save(
        _ local: FilesLocal, over item: FilesItem, _ edit: Edit, progress: Progress?
    ) async throws -> FilesItem {
        var current = item
        for _ in 0..<Self.maxTries {
            // Also this very edit, before a crash.
            if current.hash == local.hash { return current }
            if current.trashed { current = try await api.restore(current.id) }
            guard let base = edit.base.hash, base == current.hash else {
                try await keepConflict(local, beside: current, edit, progress: progress)
                return current
            }
            do {
                return try await api.replaceContent(
                    of: current.id, with: local.url,
                    as: FilesReplacement(base: base, hash: local.hash, mtime: local.mtime), progress: progress)
            } catch let FilesError.conflict(message, item) {
                // Not `find`: if it is gone this very moment, the next call rescues the contents.
                let latest = if let item, item.id == current.id { item } else { try await api.item(current.id) }
                // Nothing changed: refused for another reason.
                if latest.hash == base, !latest.trashed { throw FilesError.conflict(message, item: item) }
                current = latest
            }
        }
        throw FilesProblem.make(.serverUnreachable)
    }

    private func keepConflict(
        _ local: FilesLocal, beside item: FilesItem, _ edit: Edit, progress: Progress?
    ) async throws {
        if edit.options.contains(.failOnConflict) { throw FilesProblem.make(.localVersionConflictingWithServer) }
        let name = FilesConflictName.make(item.name, device: device, date: local.modified)
        let parent = try await identity().parent(of: item, parentTrashed: false)
        let spot = FilesSpot(name: name, parent: parent == .trashContainer ? .rootContainer : parent, tags: item.tags)
        try await keepCopy(local, at: spot, progress: progress)
    }

    // MARK: Place and name

    private func putInTrash(_ item: FilesItem, _ edit: Edit, wasThere: Bool) async throws -> FilesItem {
        // `wasThere`: an edit of a file in the trash took it out for a moment.
        guard !item.trashed, wasThere || edit.fields.contains(.parentItemIdentifier) else { return item }
        return try await api.trash(item.id)
    }

    private func place(_ item: FilesItem, _ edit: Edit, local: FilesLocal?) async throws -> FilesItem {
        var current = item
        if current.trashed, edit.fields.contains(.parentItemIdentifier) { current = try await api.restore(current.id) }
        // In the trash on the server: the device follows.
        guard !current.trashed else { return current }
        var fields = edit.fields
        // The date is that of the contents the device has.
        if let local, local.hash != current.hash { fields.remove(.contentModificationDate) }
        let patch = try await patch(for: current, edit.template, fields: fields)
        guard !patch.isEmpty else { return current }
        do {
            return try await api.update(current.id, patch)
        } catch FilesError.forbidden {
            // A viewer's change from a Terminal: the device takes it back.
            return current
        } catch FilesError.notFound {
            if patch.parentId != nil { _ = try await find(edit.template.parent) }
            throw await missing(edit.template.identifier)
        } catch let FilesError.conflict(message, other) {
            return try await settle(current, patch, message: message, other: other)
        }
    }

    private func patch(
        for current: FilesItem, _ template: FilesTemplate, fields: NSFileProviderItemFields
    ) async throws -> FilesPatch {
        var patch = FilesPatch()
        if fields.contains(.filename), template.name != current.name { patch.name = template.name }
        if fields.contains(.parentItemIdentifier) {
            let parent = template.parent == .rootContainer ? try await identity().rootID : template.parent.rawValue
            if parent != current.parentId { patch.parentId = parent }
        }
        if fields.contains(.tagData), template.tags != current.tags { patch.tags = template.tags }
        if fields.contains(.contentModificationDate), !current.isFolder, let modified = template.modified {
            let mtime = FilesDate.milliseconds(modified)
            if mtime != current.mtime { patch.mtime = mtime }
        }
        return patch
    }

    /// The server refused a new name or place.
    private func settle(
        _ current: FilesItem, _ patch: FilesPatch, message: String?, other: FilesItem?
    ) async throws -> FilesItem {
        let parent = patch.parentId ?? current.parentId ?? FilesAPI.root
        let name = patch.name ?? current.name
        var taker = other
        if taker == nil || taker?.id == current.id { taker = try await api.child(named: name, in: parent) }
        if let taker, taker.id != current.id, FilesAPI.nameKey(taker.name) == FilesAPI.nameKey(name) {
            throw try await collision(with: taker)
        }
        // Into itself (moved elsewhere at the same time), into a folder in the trash, or in the trash
        // itself by now: where the server has it is where it is.
        let latest = try await api.item(current.id)
        guard patch.parentId != nil || latest.trashed else { throw FilesError.conflict(message, item: nil) }
        return latest
    }

    // MARK: - Deleting

    /// Never for good: the trash is the family's. Outside it, deleting (a Terminal's `rm`, a file moved
    /// out of the family's files, one that became a hidden file) puts a file there; emptying the
    /// device's Trash only takes it out of sight here (`FilesDismissed`). Asked again because an answer
    /// got lost, nothing more happens.
    func delete(_ identifier: NSFileProviderItemIdentifier, base: FilesBase, recursive: Bool) async throws {
        let current: FilesItem
        do {
            current = try await find(identifier)
        } catch  where FilesProblem.isGone(error) {
            return
        }
        // Restored by someone since: they keep it.
        if base.trashed, !current.trashed { throw try await rejection(of: current) }
        if current.isFolder, !recursive, try await !api.children(of: current.id, limit: 1).items.isEmpty {
            throw FilesProblem.make(.directoryNotEmpty)
        }
        if current.trashed {
            if base.trashed { dismissed.add(current) }
            return
        }
        // Changed by someone since.
        if !current.isFolder, let hash = base.hash, hash != current.hash { throw try await rejection(of: current) }
        do {
            try await api.trash(current.id)
            changed()
        } catch FilesError.notFound {
            return
        } catch FilesError.forbidden, FilesError.conflict {
            throw try await rejection(of: try await find(identifier))
        }
    }

    private func rejection(of item: FilesItem) async throws -> NSError {
        NSError.fileProviderErrorForRejectedDeletion(of: try await wrap(item)) as NSError
    }
}
