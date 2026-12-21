import Foundation
import os

/// Takes one file over to the server and puts the original in the Trash, in that order and never the
/// other way round: hash it, ask whether the family has it, else upload it, check that the server
/// confirmed these very contents, check that the file is still the one that was hashed, then the
/// Trash. Anything else leaves the file where it is. Nothing here deletes. A Pages, Numbers or
/// Keynote package goes as its single file (`IWorkDocument.singleFile`, made in a temporary folder):
/// that file is what's hashed, sent and confirmed, the package's size and date what's checked.
nonisolated struct FileImporter: Sendable {
    /// Where the files come from.
    enum Source: Sendable {
        /// An inbox: what arrives is *New*.
        case inbox
        /// The linked knowledge folder, which moves to the server: its documents keep what they have.
        case folder
    }

    /// What a file says before it is sent: its text (an inbox's files are read while they are here) and
    /// the tags that suit it.
    struct Reading: Sendable {
        var tags: [String] = []
        var text: FilesReadText?
    }

    /// What came of a file.
    enum Outcome: Sendable {
        /// On the server (`duplicate`: it was already), the original in the Trash.
        case taken(FilesItem, duplicate: Bool, text: FilesReadText?)
        /// Changed meanwhile: looked at again later.
        case changed
        case stuck(ImportLedger.Stuck)
        /// The server can't be reached, or has no room: the rest waits too.
        case outage(String)
        /// Signed out, or no longer an editor: the import ends.
        case refused(String)
        case stopped
    }

    let api: FilesAPI
    let source: Source
    /// Puts a file or folder in the Trash (`ImportTrash.move`; the tests pass their own).
    let trash: @Sendable (URL) throws -> Void
    /// Reads a file that has to be uploaded; nil: the text is read later, from the server.
    var read: (@Sendable (KnowledgeLocalFile) async -> Reading)?
    /// False once the account signed out or the folder was given up: then nothing is touched.
    var isCurrent: @Sendable () -> Bool = { true }

    /// The file as it was hashed.
    private struct Print {
        var hash: String
        var size: Int64
        var mtime: Int64
        /// What is sent, when it isn't the file itself: a package's single file.
        var upload: URL?
    }

    /// The server's file with a local file's contents.
    private struct Stored {
        var item: FilesItem
        var duplicate: Bool
        var text: FilesReadText?
    }

    private enum Halt: Error {
        case changed
        case notConfirmed
        case trash(any Error)
    }

    @concurrent
    func take(_ file: KnowledgeLocalFile) async -> Outcome {
        var print: Print?
        defer {
            if let upload = print?.upload {
                try? FileManager.default.removeItem(at: upload.deletingLastPathComponent())
            }
        }
        do {
            let hashed = try file.package ? Self.packaged(file) : Self.hash(file)
            print = hashed
            let stored = try await store(file, hashed)
            let item = stored.item
            guard isCurrent(), !Task.isCancelled else { return .stopped }
            guard !item.trashed, item.hash?.lowercased() == hashed.hash else { throw Halt.notConfirmed }
            try removeOriginal(file, hashed)
            return .taken(item, duplicate: stored.duplicate, text: stored.text)
        } catch {
            return outcome(of: error, file: file, print: print)
        }
    }

    private static func hash(_ file: KnowledgeLocalFile) throws -> Print {
        let (hash, size, mtime) = try KnowledgeHasher.sha256(file.url)
        guard size == file.size, mtime == file.mtime else { throw Halt.changed }
        return Print(hash: hash, size: size, mtime: mtime)
    }

    /// A package's single file, made while nobody writes to the package, from the package as it was
    /// listed; its hash.
    private static func packaged(_ file: KnowledgeLocalFile) throws -> Print {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "OhanaImport/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let single = folder.appending(path: file.url.lastPathComponent, directoryHint: .notDirectory)
        do {
            let listed = IWorkDocument.Print(size: file.size, mtime: file.mtime)
            var failure: (any Error)?
            var coordination: NSError?
            NSFileCoordinator().coordinate(readingItemAt: file.url, options: [], error: &coordination) { url in
                do {
                    guard IWorkDocument.print(of: url) == listed else { throw Halt.changed }
                    try IWorkDocument.singleFile(from: url, to: single)
                    guard IWorkDocument.print(of: url) == listed else { throw Halt.changed }
                } catch {
                    failure = error
                }
            }
            if let error = coordination ?? failure { throw error }
            let (hash, _, _) = try KnowledgeHasher.sha256(single)
            return Print(hash: hash, size: file.size, mtime: file.mtime, upload: single)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// The server's file with these contents: there already, or uploaded. The server keeps no folders:
    /// the names of those the file is in (`folder`) become its tags.
    private func store(_ file: KnowledgeLocalFile, _ print: Print) async throws -> Stored {
        // A folder that moves sends a file the server has as another one once more: the server then
        // drops the folder's second document of it. Not this very file, taken before an interruption.
        if let known = try await api.lookup(hash: print.hash),
           source == .inbox || Self.isTaken(known, from: file.path) {
            return Stored(item: known, duplicate: true)
        }
        let reading = await read?(file) ?? Reading()
        let parts = KnowledgePath.parts(file.path)
        var upload = FilesUpload(name: parts.last ?? file.path, hash: print.hash, mtime: max(0, print.mtime))
        upload.folder = parts.count > 1 ? parts.dropLast().joined(separator: "/") : nil
        let tags = KnowledgeTags.cleaned(file.tags + reading.tags)
        // A new file's Finder tags may name its people; the folder's move keeps its documents' people.
        if source == .inbox { upload.setFinderTags(tags) } else { upload.tags = tags }
        upload.ifNew = true
        upload.rename = true
        upload.source = source == .inbox ? .inbox : .folder
        let result = try await api.upload(print.upload ?? file.url, as: upload)
        return Stored(item: result.item, duplicate: result.duplicate, text: reading.text)
    }

    /// Whether the server's file is the one at `path` in the folder, taken over already: it has the
    /// file's name and the names of the folders it was in among its tags (the server keeps no folders;
    /// one that still does has the very path). A name the server had to number isn't recognized: then
    /// the file is sent once more, which the server answers with the same file.
    static func isTaken(_ item: FilesItem, from path: String) -> Bool {
        if item.path == path { return true }
        let parts = KnowledgePath.parts(path)
        guard let name = parts.last, FilesAPI.nameKey(item.name) == FilesAPI.nameKey(name) else { return false }
        let tags = Set(item.tags.map(FilesAPI.nameKey))
        return parts.dropLast().allSatisfy { tags.contains(FilesAPI.nameKey($0)) }
    }

    /// Into the Trash, unless it isn't the file that was hashed any more. Coordinated: nobody else who
    /// plays by the rules writes to it meanwhile.
    private func removeOriginal(_ file: KnowledgeLocalFile, _ print: Print) throws {
        var failure: (any Error)?
        var coordination: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file.url, options: .forDeleting, error: &coordination) { url in
            do {
                guard isCurrent() else { throw CancellationError() }
                if file.package {
                    let package = URL(filePath: url.path(percentEncoded: false), directoryHint: .isDirectory)
                    let now = IWorkDocument.print(of: package)
                    guard now == IWorkDocument.Print(size: print.size, mtime: print.mtime) else { throw Halt.changed }
                } else {
                    // Asked anew: a URL remembers what it said before.
                    let now = try URL(filePath: url.path(percentEncoded: false))
                        .resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let mtime = KnowledgeWalker.milliseconds(now.contentModificationDate)
                    guard Int64(now.fileSize ?? -1) == print.size, mtime == print.mtime else { throw Halt.changed }
                }
                do { try trash(url) } catch { throw Halt.trash(error) }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        if let coordination { throw Halt.trash(coordination) }
    }

    private func outcome(of error: any Error, file: KnowledgeLocalFile, print: Print?) -> Outcome {
        func stuck(_ problem: ImportProblem, _ message: String? = nil) -> Outcome {
            .stuck(.init(problem: problem, message: message, hash: print?.hash, size: file.size, mtime: file.mtime))
        }
        KnowledgeFolder.log.error("Not imported: \(String(describing: error), privacy: .private)")
        switch error {
        case is CancellationError:
            return .stopped
        case Halt.changed, Halt.notConfirmed, FilesError.hashMismatch:
            return .changed
        case Halt.trash:
            return stuck(.trash)
        case let error as FilesError:
            if error == .unauthorized { return .refused(error.localizedDescription) }
            if case .forbidden = error { return .refused(error.localizedDescription) }
            return error.isTemporary ? .outage(error.localizedDescription) : stuck(.refused, error.localizedDescription)
        default:
            // Gone or locked: what's gone isn't listed next time.
            return stuck(.unreadable)
        }
    }
}

/// The Trash: Finder's, iCloud Drive's *Recently Deleted*. The only way out of a folder here.
nonisolated enum ImportTrash {
    static func move(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// Puts the subfolders an import emptied in the Trash, with the folders above them once those are
    /// empty too; never `root` itself, and never one with anything in it (a hidden file too), but
    /// Finder's .DS_Store.
    static func emptied(_ folders: Set<String>, in root: URL, trash: (URL) throws -> Void) {
        var paths = Set<String>()
        for folder in folders {
            var parts = KnowledgePath.parts(folder)
            while !parts.isEmpty {
                paths.insert(parts.joined(separator: "/"))
                parts.removeLast()
            }
        }
        // The deepest first.
        let ordered = paths.sorted { KnowledgePath.parts($0).count > KnowledgePath.parts($1).count }
        for path in ordered {
            guard let folder = locate(path, in: root), isEmpty(folder) else { continue }
            NSFileCoordinator().coordinate(writingItemAt: folder, options: .forDeleting, error: nil) { url in
                guard isEmpty(url) else { return }
                do {
                    try trash(url)
                } catch {
                    KnowledgeFolder.log.error("Emptied folder kept: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private static func isEmpty(_ folder: URL) -> Bool {
        names(in: folder)?.allSatisfy { $0 == ".DS_Store" } ?? false
    }

    private static func names(in folder: URL) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    }

    /// The folder at `path` as the disk spells it; nil for what isn't a folder of its own (a link).
    private static func locate(_ path: String, in root: URL) -> URL? {
        var current = root
        for part in KnowledgePath.parts(path) {
            let name = names(in: current)?.first { $0.precomposedStringWithCanonicalMapping == part }
            guard let name else { return nil }
            current = current.appending(path: name, directoryHint: .isDirectory)
        }
        let values = try? current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values?.isDirectory == true && values?.isSymbolicLink != true ? current : nil
    }
}
