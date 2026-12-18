import Foundation
import Testing
@testable import Ohana

/// *Move to the Server*: the linked folder emptied onto the server, what stays, interruptions, and what
/// the other devices that share the folder do.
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

    @Test func everythingGoesAndTheFolderIsGivenUp() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        try device.write("one", "Vertr\u{00E4}ge/Auto/a.txt")
        try device.write("two", "b.txt")
        try device.write("", "empty.txt")
        try await move(parts)
        #expect(Set(device.server.files.map(\.path)) == ["Vertr\u{00E4}ge/Auto/a.txt", "b.txt", "empty.txt"])
        // Their documents keep what they have: not read here, not *New*.
        #expect(device.server.files.allSatisfy { $0.source == "folder" && !$0.isNew && $0.pages == nil })
        #expect(device.server.requests(Self.movedLine).first?.json["folderId"] as? String == "k1")
        #expect(device.trashed.names.contains(KnowledgeMarker.fileName))
        #expect(Set(device.trashed.names).isSuperset(of: ["a.txt", "b.txt", "empty.txt", "Auto", "Vertr\u{00E4}ge"]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: device.root.path).isEmpty)
        #expect(!indexer.folder.isLinked && parts.move.job == nil && parts.move.finished)
        parts.move.seen()
        #expect(!parts.move.finished)
        #expect(device.server.lines(Self.manifestLine).isEmpty)
    }

    @Test func whatStaysIsListedAndTriedAgain() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        try device.write("one", "a.txt")
        try device.write("two", "b.txt")
        device.server.answer(Self.uploadLine, 400, #"{"error":"The name is too long"}"#)
        try await move(parts)
        #expect(parts.move.job?.stage == .left && !parts.move.isActive)
        #expect(parts.move.left.map(\.path) == ["a.txt"])
        #expect(parts.move.left.first?.reason.hasPrefix("The server doesn’t take") == true)
        #expect(device.trashed.names == ["b.txt"] && device.exists("a.txt") && device.exists(KnowledgeMarker.fileName))
        // Still known here, but no longer read into the index.
        #expect(indexer.folder.isLinked && indexer.folder.isMoved)
        await indexer.run()
        #expect(device.server.lines(Self.manifestLine).isEmpty)
        // Shown after a relaunch too.
        let again = try device.parts(try device.indexer(linked: true))
        await again.move.look()
        #expect(again.move.left.map(\.path) == ["a.txt"])
        try await move(again)
        #expect(again.move.finished && device.server.files.count == 2)
    }

    @Test func packagesAndLinksKeepTheFolder() async throws {
        let linked = try linked()
        let device = linked.device, parts = linked.parts
        defer { device.clean() }
        try device.write("x", "Tool.app/Contents/x")
        try FileManager.default.createSymbolicLink(at: device.root.appending(path: "link"),
                                                   withDestinationURL: URL(filePath: "/tmp"))
        try await move(parts)
        #expect(parts.move.job?.stage == .left && parts.move.left.map(\.problem) == [.link, .package])
        #expect(device.trashed.names.isEmpty)
    }

    @Test func stoppedItGoesOnAfterARelaunch() async throws {
        let linked = try linked()
        let device = linked.device, indexer = linked.indexer, parts = linked.parts
        defer { device.clean() }
        for name in ["a", "b", "c"] { try device.write(name, "\(name).txt") }
        let once = Once()
        device.server.before(Self.uploadLine) {
            if once.first() { DispatchQueue.main.sync { _ = Task { await parts.move.pause() } } }
        }
        try await parts.move.start()
        _ = await parts.move.run()
        await parts.move.pause()
        #expect(parts.move.job?.stage == .paused && indexer.folder.isMoved)
        // Stopped, nothing goes on by itself.
        let again = try device.parts(try device.indexer(linked: true))
        await again.sync()
        #expect(again.move.job?.stage == .paused && again.move.job?.folderID == "k1")
        try await again.startMove()
        for _ in 0..<600 where !again.move.finished { try await Task.sleep(for: .milliseconds(10)) }
        #expect(device.server.files.count == 3 && again.move.finished)
        // Each original once in the Trash, each file once on the server.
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

    @Test func theWarningNamesTheBackup() {
        let none = KnowledgeMoveSection.warning(nil)
        #expect(none.contains("no backup") && none.contains("shared iCloud folder") && none.contains("Trash"))
        let backed = KnowledgeMoveSection.warning(.init(configured: true))
        #expect(!backed.contains("no backup") && backed.contains("Keep the Trash until"))
    }
}
