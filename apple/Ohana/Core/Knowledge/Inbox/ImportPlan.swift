import Foundation

// What leaves a folder for the server (docs/plan.md, phase 14): an inbox's files and, once, those of
// the linked knowledge folder (*Move to the Server*). Which files are taken and when one counts as
// finished is decided here, without the network; `FileImporter` takes a file over, `FolderImport`
// goes through the folder.

/// One look at a folder whose files go to the server.
nonisolated struct ImportLook: Equatable, Sendable {
    /// What may be taken (`ImportSteadiness` says when).
    var files: [KnowledgeLocalFile] = []
    /// What stays, with its reason.
    var skipped: [KnowledgeSkipped] = []
    /// A folder in it couldn't be listed ("" the folder itself).
    var unlistable: [String] = []

    /// Nothing is in it that people put there.
    var isEmpty: Bool { files.isEmpty && skipped.isEmpty && unlistable.isEmpty }

    /// Every file in the folder and its subfolders but those left alone: hidden ones, packages,
    /// links, what apps leave beside files and unfinished downloads (`FilesIgnore`), files over the
    /// server's limit and, in an inbox, empty ones (a scanner app makes the file first, then fills it).
    static func at(_ root: URL, takesEmpty: Bool) -> ImportLook {
        let listing = KnowledgeWalker.walk(root, maxFileSize: FilesAPI.maxFileSize)
        let files = listing.files.filter { (takesEmpty || $0.size > 0 || !$0.downloaded) && !isLocal($0.path) }
        return ImportLook(files: files, skipped: listing.skipped.filter { !isLocal($0.path) },
                          unlistable: listing.unlistable)
    }

    /// What apps and systems leave beside files, or in a folder of theirs (an unfinished download).
    private static func isLocal(_ path: String) -> Bool {
        path.split(separator: "/").contains { FilesIgnore.isLocal(String($0)) }
    }
}

/// Tells finished files from ones still being written: a file is ready once it is on the device and
/// two looks at least `interval` apart found the same size and date (and that date isn't just now).
nonisolated struct ImportSteadiness: Equatable, Sendable {
    static let defaultInterval: TimeInterval = 5

    private struct Seen: Equatable, Sendable {
        var size: Int64
        var mtime: Int64
        var since: Date
    }

    var interval = defaultInterval
    private var seen: [String: Seen] = [:]

    init(interval: TimeInterval = defaultInterval) {
        self.interval = interval
    }

    /// Notes this look at `files` and returns those that are finished, in their order.
    mutating func settled(_ files: [KnowledgeLocalFile], now: Date) -> [KnowledgeLocalFile] {
        var next: [String: Seen] = [:]
        var ready: [KnowledgeLocalFile] = []
        for file in files where file.downloaded {
            var look = Seen(size: file.size, mtime: file.mtime, since: now)
            if let before = seen[file.path], before.size == file.size, before.mtime == file.mtime {
                look.since = before.since
            }
            next[file.path] = look
            // A date ahead of the clock says nothing.
            let age = now.timeIntervalSince1970 - Double(file.mtime) / 1000
            let written = age >= 0 && age < interval
            if now.timeIntervalSince(look.since) >= interval, !written { ready.append(file) }
        }
        seen = next
        return ready
    }

    /// The file changed while it was taken: it has to settle again.
    mutating func forget(_ path: String) {
        seen[path] = nil
    }
}

/// Which files iCloud is asked for now: those not on the device, at most `width` at a time and
/// within what the connection allows.
nonisolated enum ImportDownloads {
    static let width = 20

    static func wanted(_ files: [KnowledgeLocalFile], downloads: KnowledgeDownloads) -> [KnowledgeLocalFile] {
        guard downloads.allowed else { return [] }
        var left = downloads.budget
        var wanted: [KnowledgeLocalFile] = []
        for file in files where !file.downloaded && wanted.count < width {
            if let budget = left {
                guard file.size <= budget else { continue }
                left = budget - file.size
            }
            wanted.append(file)
        }
        return wanted
    }
}

/// Why a file stayed where it is.
nonisolated enum ImportProblem: String, Codable, Sendable {
    case tooLarge, name, package, link
    /// The server has it, but this place has no Trash (or it can't be moved there).
    case trash
    /// The server doesn't take it (`message` says why).
    case refused
    /// It can't be read here.
    case unreadable
    /// It kept changing while it was sent.
    case changing

    init(_ reason: KnowledgeSkipped.Reason) {
        switch reason {
        case .tooLarge: self = .tooLarge
        case .name: self = .name
        case .package: self = .package
        case .link: self = .link
        }
    }
}

/// What an import knows about its folder from one run to the next, kept on the device.
nonisolated struct ImportLedger: Codable, Equatable, Sendable {
    /// A file that couldn't be taken, as it was then: left alone until it changes (or the user asks).
    struct Stuck: Codable, Equatable, Sendable {
        var problem: ImportProblem
        var message: String?
        /// Its contents, where they were read: with `.trash` the server has them.
        var hash: String?
        var size: Int64
        var mtime: Int64
    }

    /// By path.
    var stuck: [String: Stuck] = [:]
    /// Subfolders files were taken from: to the Trash once they are empty.
    var emptied: Set<String> = []
    /// Files taken since `startRun`'s reset (the move's progress counts over several runs).
    var taken = 0
    var lastRun: Date?

    /// Whether the file was tried as it is now and can't be taken.
    func holds(_ file: KnowledgeLocalFile) -> Bool {
        guard let stuck = stuck[file.path] else { return false }
        return stuck.size == file.size && stuck.mtime == file.mtime
    }

    /// Forgets files that are gone or changed since.
    mutating func keep(_ files: [KnowledgeLocalFile]) {
        guard !stuck.isEmpty else { return }
        let held = Set(files.filter(holds).map(\.path))
        stuck = stuck.filter { held.contains($0.key) }
    }

    /// A file was taken out of its folder.
    mutating func took(_ path: String) {
        stuck[path] = nil
        taken += 1
        let folder = (path as NSString).deletingLastPathComponent
        if !folder.isEmpty { emptied.insert(folder) }
    }

    static func load(_ file: URL) -> ImportLedger {
        guard let data = try? Data(contentsOf: file),
              let ledger = try? JSONDecoder().decode(ImportLedger.self, from: data) else { return ImportLedger() }
        return ledger
    }

    func save(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }
}

/// A file that stayed, as the settings list it.
nonisolated struct ImportLeft: Equatable, Identifiable, Sendable {
    var path: String
    var problem: ImportProblem
    var message: String?

    var id: String { path }

    /// What stays in the folder and why: what the import tried, then what it never takes (links only
    /// where the folder has to become empty).
    static func list(_ look: ImportLook, ledger: ImportLedger, links: Bool) -> [ImportLeft] {
        var left = look.files.compactMap { file -> ImportLeft? in
            guard ledger.holds(file), let stuck = ledger.stuck[file.path] else { return nil }
            return ImportLeft(path: file.path, problem: stuck.problem, message: stuck.message)
        }
        for item in look.skipped where links || item.reason != .link {
            left.append(ImportLeft(path: item.path, problem: ImportProblem(item.reason)))
        }
        left += look.unlistable.map { path in
            ImportLeft(path: path.isEmpty ? String(localized: "The folder itself") : path, problem: .unreadable)
        }
        return left.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    var reason: String {
        switch problem {
        case .tooLarge: String(localized: "Larger than 100 MB.")
        case .name: String(localized: "The server doesn’t take this name.")
        case .package: String(localized: "A package of several files. Compress it or save it as a single file.")
        case .link: String(localized: "It only points to another file.")
        case .trash: String(localized: "Imported, but it couldn’t be moved to the Trash.")
        case .refused: message ?? String(localized: "The server didn’t take it.")
        case .unreadable: String(localized: "It can’t be read.")
        case .changing: String(localized: "It keeps changing.")
        }
    }
}
