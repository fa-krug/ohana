import FileProvider
import Foundation
import Testing
@testable import Ohana

// MARK: - Lists

nonisolated final class FilesObserver: NSObject, @unchecked Sendable {
    struct End {
        var page: NSFileProviderPage?; var anchor: NSFileProviderSyncAnchor?; var more = false; var error: NSError?
    }
    private let (ends, ended) = AsyncStream<End>.makeStream()
    private(set) var items: [NSFileProviderItem] = []
    private(set) var deleted: [String] = []
    let suggestedPageSize: Int
    let suggestedBatchSize: Int

    init(size: Int = 200) {
        suggestedPageSize = size
        suggestedBatchSize = size
    }

    var names: [String] { items.map(\.filename).sorted() }
    func end() async -> End {
        for await end in ends { return end }
        return End()
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { ended.yield(End(page: nextPage)) }
    func finishEnumeratingWithError(_ error: any Error) { ended.yield(End(error: error as NSError)) }
    func didUpdate(_ updatedItems: [NSFileProviderItem]) { items += updatedItems }
    func didDeleteItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) {
        deleted += identifiers.map(\.rawValue)
    }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        ended.yield(End(anchor: anchor, more: moreComing))
    }
}

nonisolated extension FilesObserver: NSFileProviderEnumerationObserver, NSFileProviderChangeObserver {}

nonisolated struct FilesEnumeratorTests {
    private let first = NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)

    private func enumerator(_ container: NSFileProviderItemIdentifier, _ server: FakeFiles) -> FilesEnumerator {
        FilesEnumerator(container) { server.provider() }
    }

    /// Every page until the last.
    private func all(_ enumerator: FilesEnumerator, size: Int = 200) async throws -> (names: [String], pages: Int) {
        let observer = FilesObserver(size: size)
        var page = first, pages = 0
        while true {
            enumerator.enumerateItems(for: observer, startingAt: page)
            let end = await observer.end()
            if let error = end.error { throw error }
            pages += 1
            guard let next = end.page else { return (observer.names, pages) }
            #expect(next.rawValue.count <= 500)
            page = next
        }
    }

    @Test func aFolderPageByPage() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        for number in 0..<50 { server.add("\(number).txt", "x", in: folder) }
        let (names, pages) = try await all(enumerator(itemID(folder), server), size: 20)
        #expect(names.count == 50 && Set(names).count == 50 && pages == 3)
    }

    @Test func theTrashAndAnOpenFile() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        let node = server.add("a.txt", "x", in: folder)
        #expect(try await all(enumerator(itemID(node), server)).names == ["a.txt"])
        server.trash(folder)
        #expect(try await all(enumerator(.trashContainer, server)).names == ["Auto"])
        await #expect { _ = try await all(enumerator(itemID("nope"), server)) } throws: {
            isProviderError($0 as NSError, .noSuchItem)
        }
    }

    @Test func theWorkingSetIsEverything() async throws {
        let server = FakeFiles()
        for number in 0..<5 {
            let folder = server.add("F\(number)")
            for inside in 0..<10 { server.add("\(number)-\(inside).txt", "x", in: folder) }
            server.add("Tief", in: server.add("Unter\(number)", in: folder))
        }
        server.trash(server.add("weg.txt", "x"))
        let (names, pages) = try await all(enumerator(.workingSet, server), size: 20)
        #expect(names.count == 5 + 50 + 10 + 1 && names.contains("weg.txt") && pages > 1)
        // A page from another process.
        let observer = FilesObserver()
        enumerator(.workingSet, server).enumerateItems(
            for: observer, startingAt: NSFileProviderPage(FilesPageToken.encode("other")))
        #expect(isProviderError(await observer.end().error, .pageExpired))
    }

    @Test func changesFromAnAnchor() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        let gone = server.add("weg.txt", "x")
        let enumerator = enumerator(.workingSet, server)
        let anchor = try #require(
            await withCheckedContinuation { done in
                enumerator.currentSyncAnchor { anchor in
                    nonisolated(unsafe) let anchor = anchor
                    done.resume(returning: anchor)
                }
            })
        for number in 0..<25 { server.add("\(number).txt", "x", in: folder) }
        server.purge(gone)
        let observer = FilesObserver(size: 20)
        enumerator.enumerateChanges(for: observer, from: anchor)
        let end = await observer.end()
        #expect(end.more && observer.items.count == 20)
        enumerator.enumerateChanges(for: observer, from: try #require(end.anchor))
        let last = await observer.end()
        #expect(!last.more && observer.items.count == 25 && observer.deleted == [gone])
        #expect(observer.items.allSatisfy { $0.parentItemIdentifier.rawValue == folder })
    }

    @Test func anAnchorTheServerCantContinueFrom() async {
        let server = FakeFiles()
        for anchor in [FilesAnchor(server: "a999").data, FilesAnchor(server: "other").data, Data("junk".utf8)] {
            let observer = FilesObserver()
            enumerator(.workingSet, server).enumerateChanges(for: observer, from: NSFileProviderSyncAnchor(anchor))
            #expect(isProviderError(await observer.end().error, .syncAnchorExpired))
        }
        server.offline = true
        let observer = FilesObserver()
        enumerator(.workingSet, server).enumerateChanges(
            for: observer, from: NSFileProviderSyncAnchor(FilesAnchor(server: "a1").data))
        #expect(isProviderError(await observer.end().error, .serverUnreachable))
    }
}

nonisolated struct FilesSearchTests {
    @Test func findsFilesInTheServersOrder() async throws {
        let server = FakeFiles()
        let first = server.add("a.pdf", "x"), second = server.add("b.pdf", "y"), trashed = server.add("c.pdf", "z")
        server.trash(trashed)
        server.extra(
            "/search",
            """
            {"results": [{"kind": "recipe", "id": "x"}, {"kind": "knowledge", "id": "d2", "nodeId": "\(second)"},
                         {"kind": "knowledge", "id": "d1"}, {"kind": "knowledge", "id": "d3", "nodeId": "\(trashed)"},
                         {"kind": "knowledge", "id": "d4", "nodeId": "gone"}]}
            """)
        // One hit from a server that doesn't name the file.
        server.extra("/knowledge/documents/d1", #"{"document": {"nodeId": "\#(first)"}}"#)
        let found = try await FilesSearch(api: server.api()).files("  Versicherung ", limit: 10)
        #expect(found.map(\.id) == [second, first])
        #expect(server.requests.first?.query["q"] == "Versicherung" && server.requests.first?.query["limit"] == "10")
        #expect(try await FilesSearch(api: server.api()).files(" ", limit: 10).isEmpty)
    }
}
