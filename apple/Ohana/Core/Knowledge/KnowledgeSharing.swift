import Foundation
import UniformTypeIdentifiers

// Handing documents' originals to other apps: several at once (`KnowledgeShareBatch`, the share sheet),
// or one dragged out of the list (`KnowledgeFileDrag`). What they get are copies
// (`KnowledgeOriginalFile`) with the files' own names.

/// A document to share: its name, size and where its original is.
nonisolated struct KnowledgeShareItem: Sendable {
    var name: String
    var size: Int64
    var source: KnowledgeOriginalSource
}

/// Copies the share sheet has; they go when it closes.
nonisolated struct KnowledgeSharedFiles: Identifiable, Sendable {
    let id = UUID()
    let files: [KnowledgeOriginalFile]

    func discard() { files.forEach { $0.discard() } }
}

/// How much is shared at once.
nonisolated enum KnowledgeShareLimit {
    static let files = 50
    static let bytes: Int64 = 500_000_000

    static func isExceeded(by items: [KnowledgeShareItem]) -> Bool {
        items.count > files || items.reduce(0) { $0 + $1.size } > bytes
    }
}

nonisolated enum KnowledgeShareNames {
    /// The names with a number where one is there already ("Scan.pdf", "Scan 2.pdf"): the app that gets
    /// the files may put them into one folder. Compared as the server compares them.
    static func unique(_ names: [String]) -> [String] {
        // A file called "Scan 2.pdf" itself keeps its name.
        let own = Set(names.map(FilesAPI.nameKey))
        var taken = Set<String>()
        return names.map { name in
            if taken.insert(FilesAPI.nameKey(name)).inserted { return name }
            var number = 2
            while true {
                let next = FilesConflictName.numbered(name, number)
                let key = FilesAPI.nameKey(next)
                if !own.contains(key), taken.insert(key).inserted { return next }
                number += 1
            }
        }
    }

    /// An earlier version's, so nobody takes it for the file as it is now.
    static func earlier(_ name: String, from date: Date, timeZone: TimeZone = .current) -> String {
        let stamp = FilesConflictName.stamp(date, timeZone: timeZone)
        return FilesConflictName.adding(String(localized: "(version of \(stamp))"), to: name)
    }
}

/// Loads the originals of several documents, one after the other, for the share sheet.
@Observable
final class KnowledgeShareBatch {
    /// One that couldn't be loaded, and why.
    nonisolated struct Failure: Equatable, Sendable {
        var name: String
        var reason: String
    }

    /// Not all of them came: the ones that did can still be shared.
    struct Incomplete {
        var files: [KnowledgeOriginalFile]
        var failures: [Failure]

        var title: String {
            String(localized: "\(failures.count) of \(files.count + failures.count) files couldn’t be loaded")
        }

        /// Which, by why; a few names of each.
        var message: String {
            let reasons = failures.map(\.reason).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            return reasons.map { reason in
                let names = failures.filter { $0.reason == reason }.map(\.name)
                let more = names.count - 5
                let list = names.prefix(5).joined(separator: "\n")
                return "\(list)\(more > 0 ? "\n" + String(localized: "and \(more) more") : "")\n\(reason)"
            }
            .joined(separator: "\n\n")
        }
    }

    /// The one being loaded, from 1, and of how many; nil when nothing is.
    private(set) var progress: (number: Int, total: Int)?
    /// They were too many, or too large.
    var tooMuch = false
    var incomplete: Incomplete?
    /// In the system's share sheet.
    var shared: KnowledgeSharedFiles?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Loads them, then shows the share sheet, or first which are missing.
    func share(_ items: [KnowledgeShareItem]) {
        cancel()
        guard !items.isEmpty else { return }
        guard !KnowledgeShareLimit.isExceeded(by: items) else { return tooMuch = true }
        progress = (1, items.count)
        let online = Connectivity.shared.isOnline
        task = Task {
            let loaded = await load(items, online: online)
            guard let loaded else { return }
            progress = nil
            if loaded.failures.isEmpty {
                shared = KnowledgeSharedFiles(files: loaded.files)
            } else {
                incomplete = loaded
            }
        }
    }

    /// Stops loading; what was loaded goes.
    func cancel() {
        task?.cancel()
        task = nil
        progress = nil
    }

    /// Waits for the loading (the tests).
    func finish() async { await task?.value }

    /// *Share the Others*.
    func shareRest(of loaded: Incomplete) {
        incomplete = nil
        shared = KnowledgeSharedFiles(files: loaded.files)
    }

    /// Not without the missing ones.
    func giveUp(_ loaded: Incomplete) {
        incomplete = nil
        loaded.files.forEach { $0.discard() }
    }

    /// Nil when cancelled.
    private func load(_ items: [KnowledgeShareItem], online: Bool) async -> Incomplete? {
        var result = Incomplete(files: [], failures: [])
        var online = online
        for (index, name) in KnowledgeShareNames.unique(items.map(\.name)).enumerated() {
            guard !Task.isCancelled else { break }
            progress = (index + 1, items.count)
            do {
                result.files.append(try await items[index].source.fetch(name: name, online: online))
            } catch {
                // The server doesn't answer: it isn't waited for again and again, only what is here comes.
                if (error as? KnowledgeOriginalError) == .notLoaded { online = false }
                result.failures.append(Failure(name: items[index].name, reason: error.localizedDescription))
            }
        }
        guard Task.isCancelled else { return result }
        result.files.forEach { $0.discard() }
        return nil
    }
}

/// A document dragged out of the list into another app: the file itself, loaded when it's dropped.
nonisolated enum KnowledgeFileDrag {
    /// How long a copy stays after the other app was told of it.
    static let keep = Duration.seconds(120)

    static func provider(for item: KnowledgeShareItem, online: Bool) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = item.name
        provider.registerFileRepresentation(for: type(of: item.name), visibility: .all, openInPlace: false) { done in
            // Called once, from one task; the framework only doesn't say that it may be.
            nonisolated(unsafe) let done = done
            let progress = Progress(totalUnitCount: 1)
            let task = Task {
                do {
                    let file = try await item.source.fetch(name: item.name, online: online)
                    progress.completedUnitCount = 1
                    done(file.url, false, nil)
                    try? await Task.sleep(for: keep)
                    file.discard()
                } catch {
                    done(nil, false, error)
                }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
        }
        return provider
    }

    static func type(of name: String) -> UTType {
        UTType(filenameExtension: (name as NSString).pathExtension) ?? .data
    }
}
