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
        if let local { current = try await save(local, over: current, edit, progress: progress) }
        current =
            edit.intoTrash
            ? try await putInTrash(current, edit, wasThere: found.trashed)
            : try await place(current, edit, local: local)
        // Whatever it took (someone saved again before the last step): the system loads what it doesn't have.
        let fetch = local.map { current.hash != $0.hash } ?? false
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
                if latest.hash == base, !latest.trashed { throw FilesError.conflict(message, item: nil) }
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
        // Its people too: the copy is theirs as well.
        let spot = FilesSpot(name: name, tags: item.finderTags, tagColors: item.tagColors)
        try await keepCopy(local, at: spot, progress: progress)
    }

    // MARK: Place and name

    private func putInTrash(_ item: FilesItem, _ edit: Edit, wasThere: Bool) async throws -> FilesItem {
        // `wasThere`: an edit of a file in the trash took it out for a moment.
        guard !item.trashed, wasThere || edit.fields.contains(.parentItemIdentifier) else { return item }
        return try await api.trash(item.id)
    }

    /// A new name, tags or date. Out of the trash (moved anywhere else) it comes back to the root. A
    /// move into a folder (one made on this device: the server has none) isn't sent: the answer has it
    /// in the root, and the system puts it back there.
    private func place(_ item: FilesItem, _ edit: Edit, local: FilesLocal?) async throws -> FilesItem {
        var current = item
        if current.trashed, edit.fields.contains(.parentItemIdentifier) { current = try await api.restore(current.id) }
        // In the trash on the server: the device follows.
        guard !current.trashed else { return current }
        var fields = edit.fields
        // The date is that of the contents the device has.
        if let local, local.hash != current.hash { fields.remove(.contentModificationDate) }
        let patch = patch(for: current, edit.template, fields: fields)
        guard !patch.isEmpty else { return current }
        do {
            return try await api.update(current.id, patch)
        } catch FilesError.forbidden {
            // A viewer's change from a Terminal: the device takes it back.
            return current
        } catch FilesError.notFound {
            throw await missing(edit.template.identifier)
        } catch let FilesError.conflict(message, other) {
            return try await settle(current, patch, message: message, other: other)
        }
    }

    private func patch(
        for current: FilesItem, _ template: FilesTemplate, fields: NSFileProviderItemFields
    ) -> FilesPatch {
        var patch = FilesPatch()
        if fields.contains(.filename), template.name != current.name { patch.name = template.name }
        if fields.contains(.tagData) {
            if current.people == nil {
                if template.tags != current.tags { patch.tags = template.tags }
            } else if template.tags != FinderTags.cleaned(current.finderTags) {
                // People's names among them: the server tells which are people.
                patch.finderTags = template.tags
            }
            // Colors Finder gave new tags: the server takes them where the family has none.
            let colors = template.tagColors.filter {
                current.tagColors[$0.key] == nil && !current.tags.contains($0.key)
            }
            let tagsChange = patch.tags != nil || patch.finderTags != nil
            if tagsChange, !colors.isEmpty { patch.tagColors = colors }
        }
        if fields.contains(.contentModificationDate), let modified = template.modified {
            let mtime = FilesDate.milliseconds(modified)
            if mtime != current.mtime { patch.mtime = mtime }
        }
        return patch
    }

    /// The server refused a new name.
    private func settle(
        _ current: FilesItem, _ patch: FilesPatch, message: String?, other: FilesItem?
    ) async throws -> FilesItem {
        let name = patch.name ?? current.name
        var taker = other
        if taker == nil || taker?.id == current.id { taker = try await api.child(named: name) }
        if let taker, taker.id != current.id, FilesAPI.nameKey(taker.name) == FilesAPI.nameKey(name) {
            throw try await collision(with: taker)
        }
        // In the trash by now: where the server has it is where it is.
        let latest = try await api.item(current.id)
        guard latest.trashed else { throw FilesError.conflict(message, item: nil) }
        return latest
    }

    // MARK: - Deleting

    /// Never for good: the trash is the family's. Outside it, deleting (a Terminal's `rm`, a file moved
    /// out of the family's files, one that became a hidden file) puts a file there; emptying the
    /// device's Trash only takes it out of sight here (`FilesDismissed`). Asked again because an answer
    /// got lost, nothing more happens.
    func delete(_ identifier: NSFileProviderItemIdentifier, base: FilesBase) async throws {
        let current: FilesItem
        do {
            current = try await find(identifier)
        } catch  where FilesProblem.isGone(error) {
            return
        }
        // Restored by someone since: they keep it.
        if base.trashed, !current.trashed { throw try await rejection(of: current) }
        if current.trashed {
            if base.trashed { dismissed.add(current) }
            return
        }
        // Changed by someone since.
        if let hash = base.hash, hash != current.hash { throw try await rejection(of: current) }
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
