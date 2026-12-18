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
        for _ in 0..<3 { try await provider.delete(itemID(node), base: base, recursive: false) }
        #expect(server.node(node)?.trashedWith == node && server.count("DELETE") == 0)
    }

    @Test func emptyingTheTrashLeavesTheFamilysAlone() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        let inside = server.add("a.txt", "x", in: folder)
        let other = server.add("b.txt", "y")
        server.trash(folder)
        server.trash(other)
        let provider = server.provider()
        let anchor = try await provider.anchor()
        for node in [folder, other] {
            let base = try await provider.item(for: itemID(node)).itemVersion
            for _ in 0..<2 { try await provider.delete(itemID(node), base: base, recursive: true) }
        }
        // Still there for everyone, and restorable.
        #expect(server.count("DELETE") == 0 && server.node(folder)?.trashedWith == folder && server.data(inside) == "x")
        // Out of sight on this device.
        #expect(try await provider.trash(cursor: nil, limit: 50).items.isEmpty)
        #expect(isProviderError(await filesProblem { _ = try await provider.item(for: itemID(folder)) }, .noSuchItem))
        #expect(try await server.provider().trash(cursor: nil, limit: 50).items.count == 2)
        // Restored in Ohana, it is back here too, with what is in it.
        server.restore(folder)
        let changes = try await provider.changes(since: anchor.data, limit: 50)
        #expect(Set(changes.items.map(\.itemIdentifier.rawValue)) == [folder, inside] && changes.deleted.isEmpty)
        // Put in the trash another time, it shows there again.
        server.trash(folder)
        #expect(try await provider.trash(cursor: nil, limit: 50).items.map(\.filename) == ["Auto"])
    }

    @Test func whatIsInADismissedFolderStaysAway() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        let inside = server.add("a.txt", "x", in: folder)
        let provider = server.provider()
        let anchor = try await provider.anchor()
        server.trash(folder)
        let base = try await provider.item(for: itemID(folder)).itemVersion
        try await provider.delete(itemID(folder), base: base, recursive: true)
        let changes = try await provider.changes(since: anchor.data, limit: 50)
        #expect(changes.items.isEmpty && Set(changes.deleted.map(\.rawValue)) == [folder, inside])
    }

    @Test func aRestoredFileIsNotDeletedWithTheTrash() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        server.trash(node)
        let provider = server.provider()
        let base = try await provider.item(for: itemID(node)).itemVersion
        server.restore(node)
        let error = await filesProblem { try await provider.delete(itemID(node), base: base, recursive: false) }
        #expect(isProviderError(error, .deletionRejected))
        #expect(server.node(node)?.trashedWith == nil && server.node(node) != nil)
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
        #expect(server.data(node) == "zwei" && server.node(node)?.trashedWith == nil && !outcome.fetch)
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

    @Test func aPageEndsBeforeTheSystemLosesPatience() async throws {
        let server = FakeFiles()
        for number in 0..<60 { server.add(String(format: "F%02d", number)) }
        let enumerator = FilesEnumerator(.workingSet) { server.provider() }
        let observer = FilesObserver()
        var page = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data), pages = 0
        while true {
            let before = server.count("GET /items/")
            enumerator.enumerateItems(for: observer, startingAt: page)
            let end = await observer.end()
            #expect(end.error == nil)
            #expect(server.count("GET /items/") - before <= 21)
            pages += 1
            guard let next = end.page else { break }
            page = next
        }
        #expect(observer.items.count == 60 && pages >= 3)
    }
}
