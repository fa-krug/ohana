import Foundation
import Testing
@testable import Ohana

/// The inbox against a server in memory, with temporary folders and a Trash of the test's own: an
/// original goes only once the server has these very contents.
@MainActor
struct InboxImportTests {
    private static let uploadLine = "PUT /knowledge/files/upload"

    /// A device with its inbox chosen.
    private func device(_ server: ImportServer = ImportServer()) async throws -> (ImportDevice, KnowledgeServerFiles) {
        let device = try ImportDevice(server)
        let parts = try device.parts()
        try await parts.inbox.choose(device.root)
        return (device, parts)
    }

    @Test func importsThenPutsTheOriginalInTheTrash() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        device.server.always("/knowledge/tags", #"{"tags":[{"tag":"Rechnung","count":2},{"tag":"Haus","count":1}]}"#)
        let file = try device.write("Rechnung vom Klempner", "Haus/Ku\u{0308}che/brief.txt")
        try FinderTags.write(["Wichtig"], to: file)
        #expect(await parts.inbox.run() == .done)

        // No folders on the server: the file at the top, its folders' names among its tags.
        #expect(device.server.files.map(\.path) == ["brief.txt"])
        let stored = try #require(device.server.file("brief.txt"))
        #expect(stored.isNew && stored.source == "inbox")
        // Finder's tags, the family's own that its text suggests, then the folders'.
        #expect(stored.tags == ["Wichtig", "Rechnung", "Haus", "K\u{00FC}che"])
        // Read here, at once.
        #expect(stored.pages == ["Rechnung vom Klempner"])
        let sent = try #require(device.server.requests(Self.uploadLine).first)
        #expect(sent.query["ifNew"] == "1" && sent.query["rename"] == "1")
        #expect(sent.query["folder"] == "Haus/K\u{00FC}che")
        // Finder's tags may name its people.
        #expect(sent.query["finderTags"] == #"["Wichtig","Rechnung"]"#)
        #expect(sent.query["tags"] == sent.query["finderTags"])
        #expect(Int64(sent.query["mtime"] ?? "") ?? 0 > 1_000_000_000_000)
        // The file, then its emptied folders; the inbox stays.
        let gone = device.trashed.names.map(\.precomposedStringWithCanonicalMapping)
        #expect(gone == ["brief.txt", "K\u{00FC}che", "Haus"])
        #expect(FileManager.default.fileExists(atPath: device.root.path))
        #expect(parts.inbox.left.isEmpty && parts.inbox.phase == .idle && parts.inbox.lastRun != nil)
    }

    @Test func aPagesPackageGoesAsItsSingleFile() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        let package = device.root.appending(path: "Briefe/Antrag.pages", directoryHint: .isDirectory)
        try IWorkFixture.package(at: package, objects: [IWorkFixture.storage(["Antrag auf Teilzeit"])])
        #expect(await parts.inbox.run() == .done)

        let stored = try #require(device.server.file("Antrag.pages"))
        #expect(stored.tags == ["Briefe"])
        let zip = try #require(ZipReader(stored.data))
        #expect(zip.entries.map(\.name) == ["Index/Document.iwa", "Metadata/Properties.plist", "preview.jpg"])
        // Read here, from the package.
        #expect(stored.pages == ["Antrag auf Teilzeit"])
        #expect(device.trashed.names == ["Antrag.pages", "Briefe"])
        #expect(parts.inbox.left.isEmpty)
    }

    @Test func aPackageThatChangesWhileItIsSentStaysUntilItsNewContentsAreThere() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        let package = device.root.appending(path: "Antrag.pages", directoryHint: .isDirectory)
        try IWorkFixture.package(at: package, objects: [IWorkFixture.storage(["first"])])
        let changed = Once()
        device.server.before(Self.uploadLine) {
            guard changed.first() else { return }
            try? Data("a new, larger preview".utf8).write(to: package.appending(path: "preview.jpg"))
        }
        _ = await parts.inbox.run()
        let previews = device.server.files.compactMap { ZipReader($0.data)?.contents(named: "preview.jpg") }
        #expect(previews == [Data("jpeg".utf8), Data("a new, larger preview".utf8)])
        #expect(device.trashed.names == ["Antrag.pages"])
    }

    @Test func whatTheFamilyHasAlreadyIsntSentAgain() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        device.server.add("old name.txt", "the same", tags: ["Elsewhere"])
        try device.write("the same", "copy.txt")
        _ = await parts.inbox.run()
        #expect(device.server.lines(Self.uploadLine).isEmpty)
        #expect(device.server.files.count == 1 && device.trashed.names == ["copy.txt"])
    }

    @Test(arguments: [500, 507, 413, 400, 409, 422, 403, 401, 503])
    func aFailedUploadNeverCostsTheOriginal(_ status: Int) async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        for _ in 0..<5 { device.server.answer(Self.uploadLine, status) }
        try device.write("precious", "a.txt")
        let end = await parts.inbox.run()
        #expect(device.trashed.names.isEmpty && device.exists("a.txt") && device.server.files.isEmpty)
        switch status {
        case 500, 503, 507: #expect(end.isOutage)
        case 401, 403: #expect(end.isRefusal)
        default:
            // Only this file: listed with the reason, and not sent again and again.
            #expect(end == .done && parts.inbox.left.map(\.path) == ["a.txt"])
            // In the app's words, not the server's.
            let left = try #require(parts.inbox.left.first)
            #expect(left.problem == .changing
                || left.reason == FilesError(status: status, body: Data()).errorDescription)
            let before = device.server.lines(Self.uploadLine).count
            _ = await parts.inbox.run()
            #expect(device.server.lines(Self.uploadLine).count == before)
        }
    }

    @Test func anAnswerAboutOtherContentsIsNoConfirmation() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        let wrong = #"{"duplicate":false,"item":{"id":"n9","kind":"file","name":"a.txt","hash":"00ff"}}"#
        for _ in 0..<5 { device.server.answer(Self.uploadLine, 201, wrong) }
        try device.write("precious", "a.txt")
        _ = await parts.inbox.run()
        #expect(device.trashed.names.isEmpty && device.exists("a.txt"))
        #expect(parts.inbox.left.map(\.problem) == [.changing])
    }

    @Test func aFileInTheServersTrashIsNoConfirmation() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        let hash = ImportServer.sha(Data("precious".utf8))
        let trashed = #"{"item":{"id":"n9","kind":"file","name":"a.txt","hash":"\#(hash)","trashed":true}}"#
        for _ in 0..<5 { device.server.answer("GET /knowledge/files/lookup", 200, trashed) }
        try device.write("precious", "a.txt")
        _ = await parts.inbox.run()
        #expect(device.trashed.names.isEmpty && device.exists("a.txt"))
    }

    @Test func aFileThatChangesWhileItIsSentStaysAndIsSentAnew() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        let file = try device.write("first", "a.txt")
        let changed = Once()
        // After the bytes went, before the server answered.
        device.server.before(Self.uploadLine) {
            if changed.first() { try? Data("second, longer".utf8).write(to: file) }
        }
        _ = await parts.inbox.run()
        // The first contents never took the new ones with them.
        #expect(device.server.files.map { String(bytes: $0.data, encoding: .utf8) } == ["first", "second, longer"])
        #expect(device.trashed.names == ["a.txt"])
        let folder = device.trashed.folder
        let trash = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(try trash.map { try String(contentsOf: $0, encoding: .utf8) } == ["second, longer"])
    }

    @Test func withoutATrashTheFileStaysAndIsSaidOnce() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        device.trashed.refusing = true
        try device.write("x", "a.txt")
        _ = await parts.inbox.run()
        #expect(device.exists("a.txt") && device.server.files.count == 1)
        #expect(parts.inbox.left.map(\.problem) == [.trash])
        let requests = device.server.requests.count
        // Not tried again by itself, after a relaunch neither.
        let again = try device.parts()
        _ = await again.inbox.run()
        #expect(device.server.lines(Self.uploadLine).count == 1 && device.server.requests.count == requests)
        #expect(again.inbox.left.map(\.problem) == [.trash])
        // Asked for, and the place has a Trash now: no second copy on the server.
        device.trashed.refusing = false
        _ = await again.inbox.run(asked: true)
        #expect(!device.exists("a.txt") && device.server.files.count == 1 && again.inbox.left.isEmpty)
    }

    @Test func interruptedBetweenUploadAndTrashItIsFinishedNextTime() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        try device.write("x", "a.txt")
        // It ends while the server stores the file: as if the app had gone.
        device.server.before(Self.uploadLine) { DispatchQueue.main.sync { parts.stop() } }
        await parts.sync()
        #expect(device.exists("a.txt") && device.trashed.names.isEmpty && device.server.files.count == 1)
        device.server.before(Self.uploadLine, nil)
        let again = try device.parts()
        _ = await again.inbox.run()
        #expect(device.server.lines(Self.uploadLine).count == 1 && device.server.files.count == 1)
        #expect(device.trashed.names == ["a.txt"])
    }

    @Test func cancelledItGoesOnLater() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        for name in ["a", "b", "c"] { try device.write(name, "\(name).txt") }
        let run = Task { await parts.inbox.run() }
        let once = Once()
        device.server.before(Self.uploadLine) { if once.first() { run.cancel() } }
        #expect(await run.value == .later)
        #expect(device.trashed.names.count <= 1)
        for name in ["a", "b", "c"] {
            let known = device.server.file("\(name).txt") != nil
            #expect(known || device.exists("\(name).txt"))
        }
        _ = await parts.inbox.run()
        #expect(device.server.files.count == 3 && Set(device.trashed.names) == ["a.txt", "b.txt", "c.txt"])
    }

    @Test func offlineItWaitsAndTriesAgain() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        device.server.offline = true
        try device.write("x", "a.txt")
        await parts.sync()
        #expect(device.exists("a.txt"))
        guard case .waiting = parts.inbox.phase else { Issue.record("\(parts.inbox.phase)"); return }
        device.server.offline = false
        for _ in 0..<600 where device.exists("a.txt") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(device.server.file("a.txt") != nil && device.trashed.names == ["a.txt"])
        parts.stop()
    }

    @Test func inTheBackgroundTheTextIsLeftForLater() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        try device.write("Rechnung", "a.txt")
        await parts.runInBackground()
        #expect(device.server.file("a.txt")?.pages == nil && device.trashed.names == ["a.txt"])
        // Open again: read from the server.
        await parts.sync()
        #expect(device.server.file("a.txt")?.pages == ["Rechnung"])
    }

    @Test func stoppedNothingIsTouched() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        try device.write("x", "a.txt")
        parts.stop()
        await parts.sync()
        await parts.runInBackground()
        #expect(device.exists("a.txt") && device.server.requests.isEmpty)
    }

    #if os(macOS)
    @Test func theMacNoticesNewFiles() async throws {
        let (device, parts) = try await device()
        defer { device.clean() }
        await parts.sync()
        try device.write("x", "later.txt")
        for _ in 0..<1_000 where device.exists("later.txt") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(device.server.file("later.txt") != nil)
        parts.stop()
    }
    #endif
}

/// True the first time it's asked.
nonisolated final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func first() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

extension FilesWorkEnd {
    nonisolated var isOutage: Bool { if case .outage = self { true } else { false } }
    nonisolated var isRefusal: Bool { if case .refused = self { true } else { false } }
}
