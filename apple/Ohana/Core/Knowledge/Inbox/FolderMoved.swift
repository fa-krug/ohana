import Foundation

/// Whether the linked knowledge folder's files went to the server (*Move to the Server*, here or on
/// another device that shares the folder). Such a folder empties: a manifest of it would say that the
/// family's documents are missing, so none is sent any more. Asked before each manifest while the
/// server keeps files.
nonisolated enum FolderMoved {
    /// What the folder's marker says.
    enum Marker: Equatable, Sendable {
        case here(KnowledgeMarker)
        /// Neither the file nor iCloud's placeholder of it.
        case gone
        /// It's there, but can't be read now.
        case unreadable
    }

    static func marker(in folder: URL) -> Marker {
        if let marker = KnowledgeMarker.read(in: folder) { return .here(marker) }
        let file = folder.appending(path: KnowledgeMarker.fileName)
        let placeholder = folder.appending(path: ".\(KnowledgeMarker.fileName).icloud")
        let manager = FileManager.default
        let exists = [file, placeholder].contains { manager.fileExists(atPath: $0.path(percentEncoded: false)) }
        return exists ? .unreadable : .gone
    }

    /// How many of the files that are gone are asked for.
    static let sample = 5

    /// `known`: the hashes this device had by path at its last look, `present`: the paths now. A folder
    /// counts as moved when its marker says so; when the marker is gone and the server has the files
    /// asked for; or when most files went and the server has those asked for (the marker's change still
    /// on its way through iCloud). Not by the marker alone: iCloud takes files off the disk for minutes
    /// while it syncs. Throws when the server can't be asked: then nothing is sent either.
    @concurrent
    static func check(_ folder: URL, known: [String: String], present: Set<String>,
                      files: FilesAPI) async throws -> Bool {
        let marker = marker(in: folder)
        if case let .here(found) = marker, found.moving == true { return true }
        let gone = known.filter { !present.contains($0.key) }
        var asked = gone
        if marker == .gone {
            if gone.isEmpty { asked = known }
            if known.isEmpty { return try await !files.children(of: FilesAPI.root, limit: 1).items.isEmpty }
        } else {
            guard gone.count >= 3, gone.count * 2 >= known.count else { return false }
        }
        for hash in asked.sorted(by: { $0.key < $1.key }).prefix(sample).map(\.value) {
            guard try await files.lookup(hash: hash) != nil else { return false }
        }
        return true
    }
}
