import Foundation
import Testing
@testable import Ohana

/// The linked folder emptied onto the server by itself once the server keeps the family's files (its
/// subfolders' names and Finder tags as tags, what the server knows of its files kept), the folder then the
/// inbox, what stays,
/// interruptions, and what the other devices that share the folder do.
@MainActor
struct FolderMoveTests {
    private static let uploadLine = "PUT /knowledge/files/upload"
    private static let movedLine = "POST /knowledge/files/folder-moved"
    private static let manifestLine = "POST /knowledge/manifest"

    private struct Linked {
        let device: ImportDevice
        let indexer: KnowledgeIndexer
        let parts: KnowledgeServerFiles
    }

    private func linked() throws -> Linked {
        let device = try ImportDevice()
        let indexer = try device.indexer(linked: true)
        return Linked(device: device, indexer: indexer, parts: try device.parts(indexer))
    }

    private func move(_ parts: KnowledgeServerFiles) async throws {
        try await parts.move.start()
        _ = await parts.move.run()
    }

    private func isInbox(_ parts: KnowledgeServerFiles, _ folder: URL) -> Bool {
        func path(_ url: URL?) -> String? { url?.resolvingSymlinksInPath().standardizedFileURL.path }
        return path(parts.inbox.folder.state().url) == path(folder)
    }

    @Test func theServerTakesTheFolderByItselfWithSubfoldersTagsAndWhatIsKnown() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        try FinderTags.write(["Steuer", "2026"], to: try device.write("deep", "Finanzen/Steuer/2026/Belege/beleg.txt"))
        try FinderTags.write(["Schule"], to: try device.write("note", "Schule/Anna/Zeugnis.txt"))
        try device.write("top", "Liste.txt")
        // Read into the knowledge base before.
        for text in ["deep", "note", "top"] { device.server.knows(text) }
        // No one asks: the next round of work moves it.
        await parts.sync()
        // No folders on the server: their names are tags (each once).
        #expect(Set(device.server.files.map(\.path)) == ["beleg.txt", "Zeugnis.txt", "Liste.txt"])
        #expect(device.server.file("beleg.txt")?.tags == ["Steuer", "2026", "Finanzen", "Belege"])
        #expect(device.server.file("Zeugnis.txt")?.tags == ["Schule", "Anna"])
        #expect(device.server.file("Liste.txt")?.tags == [])
        // Their documents keep their people: tags only.
        #expect(device.server.requests(Self.uploadLine).allSatisfy { $0.query["finderTags"] == nil })
        // What the server knows of them stays: they come from the folder (their documents keep text and
        // summary), aren't *New* and aren't read again.
        #expect(device.server.files.allSatisfy { $0.source == "folder" && !$0.isNew && $0.adopted })
        #expect(!device.server.lines().contains { $0.hasSuffix("/text") || $0.hasSuffix("/content") })
        // Emptied, given up as the knowledge folder, and the inbox from now on.
        #expect(!indexer.folder.isLinked && parts.move.job == nil && parts.move.finished)
        #expect(isInbox(parts, device.root))
        #expect(try FileManager.default.contentsOfDirectory(atPath: device.root.path).isEmpty)
        // What lands in it later is imported as the inbox's.
        try device.write("later", "Neu/Brief.txt")
        await parts.sync()
        #expect(device.server.file("Brief.txt")?.isNew == true && !device.exists("Neu/Brief.txt"))
        #expect(device.server.file("Brief.txt")?.tags == ["Neu"])
    }

    @Test func aFileTakenBeforeAnInterruptionIsntSentAgain() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        // The server took it with its folders as tags, but the original stayed (an answer was lost).
        device.server.add("a.txt", "one", tags: ["Vertr\u{00E4}ge", "Auto"])
        // The same contents as another file: sent, so that the server gives it the folder's document.
        device.server.add("b.txt", "two")
        try device.write("one", "Vertr\u{00E4}ge/Auto/a.txt")
        try device.write("two", "Andere/b.txt")
        try await move(parts)
        #expect(device.server.requests(Self.uploadLine).map { $0.query["name"] } == ["b.txt"])
        #expect(device.server.files.count == 2)
        #expect(!device.exists("Vertr\u{00E4}ge/Auto/a.txt") && !device.exists("Andere/b.txt"))
    }

    @Test func whichOfTheServersFilesIsThisOne() {
        func item(_ name: String, path: String? = nil, tags: [String]) -> FilesItem {
            FilesItem(id: "n", parentId: "r", kind: .file, name: name, path: path ?? name, tags: tags)
        }
        let nested = "Vertr\u{00E4}ge/Auto/a.txt"
        #expect(FileImporter.isTaken(item("a.txt", tags: ["vertr\u{00E4}ge", "AUTO", "Wichtig"]), from: nested))
        #expect(FileImporter.isTaken(item("A.TXT", tags: []), from: "a.txt"))
        #expect(!FileImporter.isTaken(item("a.txt", tags: ["Auto"]), from: "Vertr\u{00E4}ge/Auto/a.txt"))
        #expect(!FileImporter.isTaken(item("a 2.txt", tags: ["Vertr\u{00E4}ge", "Auto"]), from: nested))
        // A server that still keeps folders says the very path.
        #expect(FileImporter.isTaken(item("a.txt", path: nested, tags: []), from: nested))
    }

    @Test func aChosenInboxStays() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        let other = device.base.appending(path: "Eingang", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try await parts.inbox.choose(other)
        try device.write("a", "a.txt")
        await parts.sync()
        #expect(device.server.files.count == 1 && parts.move.finished && isInbox(parts, other))
    }

    @Test func aFolderAnotherDeviceMovesIsLeftToIt() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        try device.write("a", "a.txt")
        let marker = KnowledgeMarker(server: indexer.folder.location.server, familyId: "f1", folderId: "k1",
                                     moving: true)
        try marker.write(in: device.root)
        await parts.sync()
        #expect(parts.move.job == nil && indexer.folder.isMoved && device.exists("a.txt"))
        #expect(device.server.files.isEmpty && !isInbox(parts, device.root))
    }

    @Test func everythingGoesAndTheFolderIsGivenUp() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        try device.write("one", "Vertr\u{00E4}ge/Auto/a.txt")
        try device.write("two", "b.txt")
        try device.write("", "empty.txt")
        try await move(parts)
        #expect(Set(device.server.files.map(\.path)) == ["a.txt", "b.txt", "empty.txt"])
        #expect(device.server.file("a.txt")?.tags == ["Vertr\u{00E4}ge", "Auto"])
        // With the linked folder's path, by which the server finds its document.
        #expect(device.server.requests(Self.uploadLine).contains { $0.query["folder"] == "Vertr\u{00E4}ge/Auto" })
        // Their documents keep what they have: not read here, not *New*.
        #expect(device.server.files.allSatisfy { $0.source == "folder" && !$0.isNew && $0.pages == nil })
        #expect(device.server.requests(Self.movedLine).first?.json["folderId"] as? String == "k1")
        #expect(device.trashed.names.contains(KnowledgeMarker.fileName))
        #expect(Set(device.trashed.names).isSuperset(of: ["a.txt", "b.txt", "empty.txt", "Auto", "Vertr\u{00E4}ge"]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: device.root.path).isEmpty)
        #expect(!indexer.folder.isLinked && parts.move.job == nil && parts.move.finished)
        #expect(isInbox(parts, device.root))
        #expect(device.server.lines(Self.manifestLine).isEmpty)
    }

    @Test func whatStaysIsTheInboxsToImport() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        try device.write("one", "a.txt")
        try device.write("two", "b.txt")
        device.server.answer(Self.uploadLine, 400, #"{"error":"The name is too long"}"#)
        try await move(parts)
        #expect(device.trashed.names.contains("b.txt") && device.exists("a.txt"))
        // Given up all the same: the folder is the inbox, and it imports what stayed.
        #expect(!indexer.folder.isLinked && parts.move.job == nil && isInbox(parts, device.root))
        await indexer.run()
        #expect(device.server.lines(Self.manifestLine).isEmpty)
        await parts.sync()
        #expect(device.server.files.count == 2 && !device.exists("a.txt"))
    }

    @Test func packagesAndLinksStayInTheInbox() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        try device.write("x", "Tool.app/Contents/x")
        try FileManager.default.createSymbolicLink(at: device.root.appending(path: "link"),
                                                   withDestinationURL: URL(filePath: "/tmp"))
        try await move(parts)
        #expect(parts.move.job == nil && isInbox(parts, device.root))
        #expect(device.trashed.names == [KnowledgeMarker.fileName] && device.exists("Tool.app/Contents/x"))
    }

    @Test func aMoveAnOlderVersionStoppedGoesOn() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer
        defer { device.clean() }
        for name in ["a", "b", "c"] { try device.write(name, "\(name).txt") }
        // *Stop* of an older version: the job kept as stopped, the folder no longer read.
        indexer.folder.markMoved()
        let job = #"{"folderID":"k1","stage":"paused","total":3}"#
        let data = device.base.appending(path: "data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data(job.utf8).write(to: data.appending(path: "move.json"))
        let parts = try device.parts(indexer)
        await parts.sync()
        #expect(device.server.files.count == 3 && parts.move.finished && isInbox(parts, device.root))
        #expect(device.trashed.names.filter { $0.hasSuffix(".txt") }.sorted() == ["a.txt", "b.txt", "c.txt"])
    }

    @Test func interruptedItGoesOnByItself() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        try device.write("a", "a.txt")
        device.server.before(Self.uploadLine) { DispatchQueue.main.sync { parts.stop() } }
        try await parts.move.start()
        await parts.sync()
        #expect(device.exists("a.txt"))
        device.server.before(Self.uploadLine, nil)
        let again = try device.parts(try device.indexer(linked: true))
        await again.sync()
        #expect(again.move.finished && device.server.files.count == 1 && !device.exists("a.txt"))
    }

    @Test func aConnectionWithLimitsWaits() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        try device.write("a", "a.txt")
        parts.move.downloads = { .none }
        try await move(parts)
        #expect(parts.move.waiting != nil && parts.move.isActive && device.exists("a.txt"))
    }

    // MARK: Other devices

    /// The same folder, linked on another device that has read it before.
    private func other(_ device: ImportDevice) async throws -> (ImportDevice, KnowledgeIndexer) {
        let other = try ImportDevice(device.server, root: device.root)
        let indexer = try other.indexer(linked: true)
        await indexer.run()
        return (other, indexer)
    }

    @Test func anotherDeviceStopsReadingTheEmptiedFolder() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        for name in ["a", "b", "c"] { try device.write(name, "\(name).txt") }
        let (second, indexer) = try await other(device)
        defer { second.clean() }
        let before = device.server.lines(Self.manifestLine).count
        #expect(before == 1)
        try await move(parts)
        await indexer.run()
        #expect(device.server.lines(Self.manifestLine).count == before)
        // Nothing is left in it: given up here as well.
        #expect(!indexer.folder.isLinked)
    }

    @Test func anotherDeviceStopsWhileTheMoveIsUnderWay() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        for name in ["a", "b", "c", "d"] { try device.write(name, "\(name).txt") }
        let (second, indexer) = try await other(device)
        defer { second.clean() }
        device.server.answer(Self.uploadLine, 400)
        try await move(parts)
        await indexer.run()
        #expect(device.server.lines(Self.manifestLine).count == 1)
        #expect(indexer.folder.isMoved && indexer.folder.isLinked && indexer.phase == .idle)
    }

    @Test func theMarkersChangeStillOnItsWay() async throws {
        let linked = try linked()
        let device = linked.device
        defer { device.clean() }
        let known = Dictionary(uniqueKeysWithValues: ["a", "b", "c", "d"].map {
            ("\($0).txt", ImportServer.sha(Data($0.utf8)))
        })
        func moved(_ present: Set<String>, known: [String: String]) async throws -> Bool {
            try await FolderMoved.check(device.root, known: known, present: present, files: device.server.filesAPI)
        }
        // Files people deleted are just gone.
        #expect(try await !moved(["a.txt"], known: known))
        for name in ["b", "c", "d"] { device.server.add("\(name).txt", name) }
        #expect(try await moved(["a.txt"], known: known))
        // One of four went (into the inbox, say): the folder is still the knowledge folder.
        #expect(try await !moved(["a.txt", "c.txt", "d.txt"], known: known))
        // The server can't be asked: nothing is decided.
        device.server.offline = true
        await #expect(throws: FilesError.self) { try await moved(["a.txt"], known: known) }
    }

    @Test func aFolderThatHasntMovedIsReadAsBefore() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let indexer = try device.indexer(linked: true)
        try device.write("a", "a.txt")
        // The family's inbox brought something else meanwhile.
        device.server.add("new.txt", "new")
        await indexer.run()
        try device.write("b", "b.txt")
        await indexer.run()
        #expect(device.server.lines(Self.manifestLine).count == 2 && !indexer.folder.isMoved)
    }

    @Test func theMarkerStaysReadableForOlderApps() throws {
        let marker = KnowledgeMarker(server: "https://ohana.example", familyId: "f1", folderId: "k1")
        let text = String(bytes: try JSONEncoder().encode(marker), encoding: .utf8)
        #expect(text?.contains("moving") == false)
        let moving = #"{"server":"https://ohana.example","familyId":"f1","folderId":"k1","moving":true}"#
        #expect(try JSONDecoder().decode(KnowledgeMarker.self, from: Data(moving.utf8)).moving == true)
    }
}
