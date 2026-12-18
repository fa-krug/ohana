import Foundation
import Testing
@testable import Ohana

/// What an inbox takes, when a file counts as finished, where it may be: without a server.
@MainActor
struct ImportPlanTests {
    private func file(_ path: String, size: Int64 = 10, mtime: Int64 = 1_000, here: Bool = true) -> KnowledgeLocalFile {
        KnowledgeLocalFile(path: path, url: URL(filePath: "/Inbox/\(path)"), size: size, mtime: mtime, tags: [],
                           downloaded: here)
    }

    @Test func takesEveryFileButThoseLeftAlone() throws {
        let device = try ImportDevice()
        defer { device.clean() }
        for path in ["Scan.pdf", "Steuer/2026/Beleg.xyz", "Bu\u{0308}cher.txt"] { try device.write("x", path) }
        for path in [".hidden", "film.mov.part", "a.crdownload", "b.pdf.download/b.pdf", "~$brief.docx", "App.app/x"] {
            try device.write("x", path)
        }
        try device.write("", "empty.pdf")
        let large = try device.write("x", "large.mov")
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(FilesAPI.maxFileSize) + 1)
        try handle.close()
        try FileManager.default.createSymbolicLink(at: device.root.appending(path: "link.pdf"),
                                                   withDestinationURL: device.root.appending(path: "Scan.pdf"))
        let look = ImportLook.at(device.root, takesEmpty: false)
        #expect(Set(look.files.map(\.path)) == ["Scan.pdf", "Steuer/2026/Beleg.xyz", "B\u{00FC}cher.txt"])
        #expect(Set(look.skipped) == [KnowledgeSkipped(path: "App.app", reason: .package),
                                      KnowledgeSkipped(path: "large.mov", reason: .tooLarge),
                                      KnowledgeSkipped(path: "link.pdf", reason: .link)])
        // The folder that moves has to become empty: an empty file goes too.
        #expect(ImportLook.at(device.root, takesEmpty: true).files.contains { $0.path == "empty.pdf" })
        // An inbox's settings don't list links, the move's do.
        #expect(!ImportLeft.list(look, ledger: ImportLedger(), links: false).contains { $0.path == "link.pdf" })
        #expect(ImportLeft.list(look, ledger: ImportLedger(), links: true).count == 3)
    }

    @Test func aFileIsReadyOnceItStoppedChanging() {
        var steady = ImportSteadiness(interval: 5)
        let start = Date(timeIntervalSince1970: 1_000_000)
        func look(_ file: KnowledgeLocalFile, _ seconds: Double) -> Bool {
            !steady.settled([file], now: start.addingTimeInterval(seconds)).isEmpty
        }
        #expect(!look(file("a", size: 10), 0))
        #expect(!look(file("a", size: 20), 5))
        #expect(!look(file("a", size: 20), 8))
        #expect(look(file("a", size: 20), 10))
        // Another date, the same size: written again.
        #expect(!look(file("a", size: 20, mtime: 2_000), 11))
        steady.forget("a")
        #expect(!look(file("a", size: 20, mtime: 2_000), 30))
        // Written just now: not yet, however long it looks the same.
        let fresh = file("b", mtime: 1_000_000_000 + 8_000)
        #expect(!look(fresh, 0))
        #expect(!look(fresh, 10))
        #expect(look(fresh, 14))
        // In iCloud only: never until it's here.
        #expect(!look(file("c", here: false), 0))
        #expect(!look(file("c", here: false), 100))
    }

    @Test func iCloudFilesAreAskedForWithinTheConnectionsLimits() {
        let files = [file("a", size: 60, here: false), file("b"), file("c", size: 60, here: false),
                     file("d", size: 30, here: false)]
        #expect(ImportDownloads.wanted(files, downloads: .none).isEmpty)
        #expect(ImportDownloads.wanted(files, downloads: .unlimited).map(\.path) == ["a", "c", "d"])
        let limited = KnowledgeDownloads(allowed: true, budget: 100)
        #expect(ImportDownloads.wanted(files, downloads: limited).map(\.path) == ["a", "d"])
    }

    @Test func whatCouldNotBeTakenIsLeftAloneUntilItChanges() {
        var ledger = ImportLedger()
        ledger.stuck["a"] = .init(problem: .trash, size: 10, mtime: 1_000)
        #expect(ledger.holds(file("a")))
        #expect(!ledger.holds(file("a", size: 11)))
        ledger.keep([file("a"), file("b")])
        #expect(ledger.stuck.count == 1)
        ledger.keep([file("a", mtime: 2_000)])
        #expect(ledger.stuck.isEmpty)
        ledger.took("X/Y/a")
        ledger.took("b")
        #expect(ledger.emptied == ["X/Y"] && ledger.taken == 2)
    }

    @Test func whereAnInboxMayBe() throws {
        var placement = InboxPlacement()
        placement.broad = [URL(filePath: "/Users/me"), URL(filePath: "/Users/me/iCloud")]
        placement.knowledge = [URL(filePath: "/Users/me/iCloud/Family")]
        placement.ohana = [URL(filePath: "/Users/me/CloudStorage/Ohana-Krug")]
        placement.inboxes = [URL(filePath: "/Users/me/iCloud/Scans/B\u{00FC}ro")]
        func problem(_ path: String) -> InboxFolderError? {
            do {
                try placement.check(URL(filePath: path))
                return nil
            } catch {
                return error
            }
        }
        #expect(problem("/Users/me/iCloud/Inbox") == nil)
        #expect(problem("/Users/me/iCloud/Family2") == nil)
        let refused: [(InboxFolderError, [String])] = [
            (.knowledgeFolder, ["/Users/me/iCloud/Family", "/Users/me/iCloud/family/Sub"]),
            (.ohana, ["/Users/me/CloudStorage/Ohana-Krug/x", "/Users/me/CloudStorage"]),
            (.otherInbox, ["/Users/me/iCloud/Scans", "/Users/me/iCloud/Scans/Bu\u{0308}ro"]),
            (.tooMuch, ["/", "/Users", "/Users/me", "/Users/me/iCloud"])
        ]
        for (error, paths) in refused {
            for path in paths { #expect(problem(path) == error, "\(path)") }
        }
    }

    @Test func choosingAndForgettingTheInbox() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let inbox = InboxFolder(location: device.location, defaults: device.defaults)
        #expect(inbox.state() == .none)
        try await inbox.choose(device.root)
        #expect(inbox.state().url?.lastPathComponent == "Folder")
        // Chosen again is fine; another family can't have the same one, nor one in it.
        try await inbox.choose(device.root)
        let other = InboxFolder(location: KnowledgeLocation(server: device.server.url, familyID: "f2"),
                                defaults: device.defaults)
        await #expect(throws: InboxFolderError.otherInbox) { try await other.choose(device.root) }
        // The linked knowledge folder of this device.
        let linked = device.base.appending(path: "Linked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
        try KnowledgeFolder(location: device.location, defaults: device.defaults).remember(linked, folderID: "k1")
        await #expect(throws: InboxFolderError.knowledgeFolder) { try await other.choose(linked) }
        InboxFolder.removeAll(server: device.server.url, defaults: device.defaults)
        #expect(!inbox.isChosen && FileManager.default.fileExists(atPath: device.root.path))
    }

    @Test func emptiedFoldersGoButNeverOnesWithSomethingInThem() throws {
        let device = try ImportDevice()
        defer { device.clean() }
        try device.write("", "A/B/C/.DS_Store")
        try device.write("x", "Kept/Sub/.important")
        try device.write("x", "Full/note.txt")
        let trashed = device.trashed
        ImportTrash.emptied(["A/B/C", "Kept/Sub", "Full", "gone"], in: device.root) { try trashed.take($0) }
        #expect(trashed.names == ["C", "B", "A"])
        #expect(device.exists("Kept/Sub/.important") && device.exists("Full/note.txt"))
        #expect(FileManager.default.fileExists(atPath: device.root.path))
    }

    @Test func aBetterNameFromTheText() {
        let text = "Grundschule Nord\nBerlin, 13. November 2026\nBetreff: Elternabend der 3b\nLiebe Eltern, Anna …"
        let suggestion = LetterHeuristic.suggest(text, names: ["Anna Krug"], known: ["Schule", "Anna"])
        let name = InboxSuggestion.fileName(suggestion, current: "Scan 12.pdf", known: ["Anna"], names: ["Anna Krug"])
        #expect(name == "2026-11-13_Anna_Elternabend_der_3b.pdf")
        #expect(InboxSuggestion.fileName(suggestion, current: name ?? "", known: ["Anna"], names: ["Anna Krug"]) == nil)
        #expect(InboxSuggestion.fileName(LetterSuggestion(), current: "a.pdf", known: [], names: []) == nil)
        let tags = InboxSuggestion.tags(name: "Rechnung_Auto.pdf", pages: [], known: ["Auto", "Haus"], names: [])
        #expect(tags == ["Auto"])
    }
}

extension KnowledgeSkipped: Hashable {
    public func hash(into hasher: inout Hasher) { hasher.combine(path) }
}
