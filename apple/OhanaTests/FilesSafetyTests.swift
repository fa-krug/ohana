import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Ohana

// What must never happen to the family's files: a deletion for good nobody asked for, an edit that
// is lost between two devices, a list the system gives up on.

nonisolated struct FilesSafetyTests {
    private func template(
        _ node: String, _ name: String, in parent: NSFileProviderItemIdentifier = .rootContainer
    ) -> FilesTemplate {
        FilesTemplate(
            identifier: itemID(node), parent: parent, filename: name, type: .plainText,
            modified: Date(timeIntervalSince1970: 1_760_000_000))
    }

    // MARK: Deleting

    @Test func aRepeatedDeletionStaysInTheTrash() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        let provider = server.provider()
        let base = try await provider.item(for: itemID(node)).itemVersion
        // The answer to the first got lost: the system asks again with the version it had.
        for _ in 0..<3 { try await provider.delete(itemID(node), base: base) }
        #expect(server.node(node)?.trashed == true && server.count("DELETE") == 0)
    }

    @Test func emptyingTheTrashLeavesTheFamilysAlone() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        let other = server.add("b.txt", "y")
        server.trash(node)
        server.trash(other)
        let provider = server.provider()
        let anchor = try await provider.anchor()
        for each in [node, other] {
            let base = try await provider.item(for: itemID(each)).itemVersion
            for _ in 0..<2 { try await provider.delete(itemID(each), base: base) }
        }
        // Still there for everyone, and restorable.
        #expect(server.count("DELETE") == 0 && server.node(node)?.trashed == true && server.data(node) == "x")
        // Out of sight on this device.
        #expect(try await provider.trash(cursor: nil, limit: 50).items.isEmpty)
        #expect(isProviderError(await filesProblem { _ = try await provider.item(for: itemID(node)) }, .noSuchItem))
        #expect(try await server.provider().trash(cursor: nil, limit: 50).items.count == 2)
        // Restored in Ohana, it is back here too.
        server.restore(node)
        let changes = try await provider.changes(since: anchor.data, limit: 50)
        #expect(changes.items.map(\.itemIdentifier.rawValue) == [node] && changes.deleted.isEmpty)
        // Put in the trash another time, it shows there again.
        server.trash(node)
        #expect(try await provider.trash(cursor: nil, limit: 50).items.map(\.filename) == ["a.txt"])
    }

    @Test func aDismissedFileLeavesTheDevicesList() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        let provider = server.provider()
        let anchor = try await provider.anchor()
        server.trash(node)
        let base = try await provider.item(for: itemID(node)).itemVersion
        try await provider.delete(itemID(node), base: base)
        let changes = try await provider.changes(since: anchor.data, limit: 50)
        #expect(changes.items.isEmpty && changes.deleted.map(\.rawValue) == [node])
    }

    @Test func aRestoredFileIsNotDeletedWithTheTrash() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        server.trash(node)
        let provider = server.provider()
        let base = try await provider.item(for: itemID(node)).itemVersion
        server.restore(node)
        let error = await filesProblem { try await provider.delete(itemID(node), base: base) }
        #expect(isProviderError(error, .deletionRejected))
        #expect(server.node(node)?.trashed == false)
    }

    // MARK: Edits

    @Test func aSaveWithARenameNoticesNewerContents() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins")
        // Someone saves between the contents and the name of this call.
        server.meanwhile("PATCH /items/\(node)") { $0.edit(node, "drei") }
        let outcome = try await server.provider().modify(
            template(node, "b.txt"), base: baseVersion("eins"), fields: [.contents, .filename],
            contents: filesTemp("zwei"))
        #expect(outcome.item?.filename == "b.txt" && server.data(node) == "drei")
        // The device has "zwei", the item says "drei": the system has to load it.
        #expect(outcome.fetch)
    }

    @Test func anEditSurvivesTheTrashDuringItsUpload() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins")
        server.meanwhile("PUT /items/\(node)/content") { $0.trash(node) }
        let outcome = try await server.provider().modify(
            template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("zwei"))
        #expect(server.data(node) == "zwei" && server.node(node)?.trashed == false && !outcome.fetch)
    }

    @Test func anEditOfAFileInTheTrashSurvivesThere() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins")
        server.trash(node)
        let outcome = try await server.provider().modify(
            template(node, "a.txt", in: .trashContainer), base: baseVersion("eins"),
            fields: [.contents, .parentItemIdentifier],
            contents: filesTemp("zwei"))
        #expect(server.data(node) == "zwei" && outcome.item?.parentItemIdentifier == .trashContainer)
    }

    @Test func repeatedConflictsMakeNoPile() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "Server")
        let modified = Date(timeIntervalSince1970: 1_760_000_000)
        // Another device's copy of the same minute and name has other contents.
        server.add(FilesConflictName.make("a.txt", device: "MacBook", date: modified), "Anderes")
        for _ in 0..<4 {
            let outcome = try await server.provider().modify(
                template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("Gerät"))
            #expect(outcome.fetch)
        }
        #expect(server.names().count == 3)
        #expect(server.names().compactMap { server.named($0) }.filter { server.data($0.id) == "Gerät" }.count == 1)
    }

    // MARK: Long lists

    @Test func aLongListGoesPageByPage() async throws {
        let server = FakeFiles()
        for number in 0..<450 { server.add(String(format: "%03d.txt", number), "x") }
        for number in 0..<3 { server.trash(server.add("weg\(number).txt", "x")) }
        let enumerator = FilesEnumerator(.workingSet) { server.provider() }
        let observer = FilesObserver()
        var page = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data), pages = 0
        while true {
            let before = server.count("GET /items/root/children") + server.count("GET /trash")
            enumerator.enumerateItems(for: observer, startingAt: page)
            let end = await observer.end()
            #expect(end.error == nil)
            // One request a page, two where the root's list ends and the trash's begins.
            #expect(server.count("GET /items/root/children") + server.count("GET /trash") - before <= 2)
            pages += 1
            guard let next = end.page else { break }
            page = next
        }
        #expect(observer.items.count == 453 && Set(observer.names).count == 453 && pages >= 3)
    }
}
