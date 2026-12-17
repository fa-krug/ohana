import Foundation

/// Originals loaded from the server, kept on the device by their contents (Caches,
/// `Ohana/Files/<server>/<hash>`), so opening one again needs no connection. The least recently opened
/// go when they get too many; all of them go on signing out.
nonisolated struct FilesCache: Sendable {
    static let maxBytes: Int64 = 500_000_000

    let directory: URL
    var maxBytes = Self.maxBytes

    init(directory: URL, maxBytes: Int64 = Self.maxBytes) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    init(server: URL) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(directory: base.appending(path: "Ohana/Files/\(ResponseCache.folder(for: server))",
                                            directoryHint: .isDirectory))
    }

    /// The file with these contents, if it's here (noted as just used).
    func file(_ hash: String) -> URL? {
        guard !hash.isEmpty, hash.allSatisfy(\.isHexDigit) else { return nil }
        let file = directory.appending(path: hash, directoryHint: .notDirectory)
        let path = file.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
        return file
    }

    /// A copy of the family's file `id` (`hash`: its contents as last known) named `name`, for a viewer
    /// or the share sheet: from here, else downloaded (not when `online` is false). `exactly`: these
    /// contents, also when the file has others by now (an earlier version). Throws `KnowledgeOriginalError`.
    @concurrent
    func copy(of id: String, hash: String, name: String, files: FilesAPI, exactly: Bool = false,
              online: Bool = true) async throws -> KnowledgeOriginalFile {
        if let file = file(hash) { return try Self.copy(file, name: name) }
        guard online else { throw KnowledgeOriginalError.notLoaded }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let temporary = directory.appending(path: ".\(UUID().uuidString)", directoryHint: .notDirectory)
            defer { try? FileManager.default.removeItem(at: temporary) }
            // Without a version: the file may have other contents by now, and those are wanted.
            try await files.download(id, version: exactly ? hash : nil, to: temporary)
            let contents = try FilesHash.sha256(of: temporary).hash
            let target = directory.appending(path: contents, directoryHint: .notDirectory)
            if !FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
                try FileManager.default.moveItem(at: temporary, to: target)
            }
            let copy = try Self.copy(target, name: name)
            trim()
            return copy
        } catch FilesError.notFound {
            throw KnowledgeOriginalError.gone
        } catch let error as FilesError {
            if case .unreachable = error { throw KnowledgeOriginalError.notLoaded }
            throw error
        }
    }

    /// Each viewer has a copy of its own, named as the file is (the system shows the name).
    private static func copy(_ file: URL, name: String) throws -> KnowledgeOriginalFile {
        let folder = KnowledgeOriginal.copies.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-")
        let target = folder.appending(path: safe.isEmpty ? file.lastPathComponent : safe, directoryHint: .notDirectory)
        try FileManager.default.copyItem(at: file, to: target)
        return KnowledgeOriginalFile(url: target)
    }

    private struct Entry {
        var file: URL
        var size: Int64
        var used: Date
    }

    /// Within `maxBytes` again, the ones used longest ago first (the last one used stays).
    func trim() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let found = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        var entries = (found ?? []).compactMap { file -> Entry? in
            guard let values = try? file.resourceValues(forKeys: keys) else { return nil }
            return Entry(file: file, size: Int64(values.fileSize ?? 0),
                         used: values.contentModificationDate ?? .distantPast)
        }
        entries.sort { $0.used > $1.used }
        var total: Int64 = 0
        for (index, entry) in entries.enumerated() {
            total += entry.size
            if index > 0, total > maxBytes { try? FileManager.default.removeItem(at: entry.file) }
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
    }
}
