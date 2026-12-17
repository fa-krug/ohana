import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Ohana

/// Documents handed to other apps: several at once, one dragged out, and earlier versions of one.
@MainActor
struct KnowledgeSharingTests {
    private func item(_ server: ImportServer, _ path: String, _ text: String, size: Int64 = 1) -> KnowledgeShareItem {
        let id = server.add(path, text)
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return KnowledgeShareItem(name: name, size: size,
                                  source: .server(server.filesAPI, id: id, hash: ImportServer.sha(Data(text.utf8))))
    }

    private func texts(_ files: [KnowledgeOriginalFile]) throws -> [String: String] {
        let pairs = try files.map { ($0.url.lastPathComponent, try String(contentsOf: $0.url, encoding: .utf8)) }
        return Dictionary(pairs) { first, _ in first }
    }

    private func exists(_ file: KnowledgeOriginalFile) -> Bool {
        FileManager.default.fileExists(atPath: file.url.path(percentEncoded: false))
    }

    // MARK: Several at once

    @Test func equalNamesGetANumber() {
        #expect(KnowledgeShareNames.unique(["Rechnung.pdf", "Brief.pdf", "Rechnung.pdf", "rechnung.PDF"])
            == ["Rechnung.pdf", "Brief.pdf", "Rechnung 2.pdf", "rechnung 3.PDF"])
        // One called like that itself keeps its name; with and without an extension.
        #expect(KnowledgeShareNames.unique(["A.txt", "A.txt", "A 2.txt"]) == ["A.txt", "A 3.txt", "A 2.txt"])
        #expect(KnowledgeShareNames.unique(["Plan", "Plan"]) == ["Plan", "Plan 2"])
        // Written another way (NFD), it's the same name.
        let umlaut = "Übersicht.pdf"
        #expect(KnowledgeShareNames.unique([umlaut, umlaut.decomposedStringWithCanonicalMapping])[1]
            .hasSuffix(" 2.pdf"))
        let long = String(repeating: "ä", count: 125) + ".pdf"
        let second = KnowledgeShareNames.unique([long, long])[1]
        #expect(second.hasSuffix("ä 2.pdf") && second.utf8.count <= 255)
    }

    @Test func limits() {
        func items(_ count: Int, _ size: Int64) -> [KnowledgeShareItem] {
            let files = ImportServer().filesAPI
            let source = KnowledgeOriginalSource.server(files, id: "n", hash: "")
            return (0..<count).map { KnowledgeShareItem(name: "\($0)", size: size, source: source) }
        }
        #expect(!KnowledgeShareLimit.isExceeded(by: items(50, 10_000_000)))
        #expect(KnowledgeShareLimit.isExceeded(by: items(51, 1)))
        #expect(KnowledgeShareLimit.isExceeded(by: items(2, 250_000_001)))
        let batch = KnowledgeShareBatch()
        batch.share(items(51, 1))
        #expect(batch.tooMuch && batch.progress == nil && batch.shared == nil)
        batch.share([])
        #expect(batch.progress == nil)
    }

    @Test func sharesSeveralWithTheirNames() async throws {
        let server = ImportServer()
        defer { FilesCache(server: server.url).clear() }
        let batch = KnowledgeShareBatch()
        batch.share([item(server, "Auto/Rechnung.pdf", "car"), item(server, "Haus/Rechnung.pdf", "house")])
        #expect(batch.progress?.total == 2)
        await batch.finish()
        let shared = try #require(batch.shared)
        #expect(try texts(shared.files) == ["Rechnung.pdf": "car", "Rechnung 2.pdf": "house"])
        #expect(batch.progress == nil && batch.incomplete == nil)
        shared.discard()
        #expect(!shared.files.contains(where: exists))
    }

    @Test func namesTheMissingAndSharesTheRest() async throws {
        let server = ImportServer()
        defer { FilesCache(server: server.url).clear() }
        let files = [item(server, "a.txt", "a"), item(server, "b.txt", "b"), item(server, "c.txt", "c")]
        server.answer("GET /knowledge/files/items/n2/content", 404)
        let batch = KnowledgeShareBatch()
        batch.share(files)
        await batch.finish()
        let loaded = try #require(batch.incomplete)
        #expect(batch.shared == nil && loaded.title == "1 of 3 files couldn’t be loaded")
        #expect(loaded.failures == [.init(name: "b.txt", reason: "This file isn’t on the server any more.")])
        #expect(loaded.message == "b.txt\nThis file isn’t on the server any more.")
        batch.shareRest(of: loaded)
        #expect(batch.incomplete == nil)
        #expect(try texts(batch.shared?.files ?? []) == ["a.txt": "a", "c.txt": "c"])
        // Or not at all: the copies go.
        batch.giveUp(loaded)
        #expect(!loaded.files.contains(where: exists))
    }

    @Test func withoutAnAnswerOnlyWhatIsHereComes() async throws {
        let server = ImportServer()
        defer { FilesCache(server: server.url).clear() }
        let here = item(server, "here.txt", "here")
        try await here.source.fetch(name: "here.txt", online: true).discard()
        let others = (1...7).map { item(server, "\($0).txt", "\($0)") }
        server.offline = true
        let asked = server.requests.count
        let batch = KnowledgeShareBatch()
        batch.share(others + [here])
        await batch.finish()
        let loaded = try #require(batch.incomplete)
        #expect(try texts(loaded.files) == ["here.txt": "here"])
        #expect(loaded.message == """
            1.txt\n2.txt\n3.txt\n4.txt\n5.txt\nand 2 more
            The file isn’t on this device, and the server can’t be reached.
            """)
        #expect(server.requests.count == asked)
        batch.giveUp(loaded)
        // Without a connection nothing is asked for at all.
        server.offline = false
        await #expect(throws: KnowledgeOriginalError.notLoaded) {
            try await others[0].source.fetch(name: "1.txt", online: false)
        }
        #expect(server.requests.count == asked)
    }

    @Test func cancelling() async throws {
        let server = ImportServer()
        defer { FilesCache(server: server.url).clear() }
        let batch = KnowledgeShareBatch()
        batch.share([item(server, "a.txt", "a"), item(server, "b.txt", "b")])
        batch.cancel()
        try await Task.sleep(for: .milliseconds(200))
        #expect(batch.progress == nil && batch.shared == nil && batch.incomplete == nil)
    }

    // MARK: Dragging one

    @Test func aDraggedDocumentIsTheFile() async throws {
        #expect(KnowledgeFileDrag.type(of: "a.PDF") == .pdf && KnowledgeFileDrag.type(of: "README") == .data)
        let server = ImportServer()
        defer { FilesCache(server: server.url).clear() }
        let provider = KnowledgeFileDrag.provider(for: item(server, "Post/Brief.txt", "Hallo"), online: true)
        #expect(provider.suggestedName == "Brief.txt")
        #expect(provider.registeredTypeIdentifiers == [UTType.plainText.identifier])
        // Only when it's dropped.
        #expect(server.requests.isEmpty)
        #expect(try await Self.load(provider, .plainText) == ["Brief.txt", "Hallo"])
        server.offline = true
        let gone = KnowledgeFileDrag.provider(for: item(server, "Neu.txt", "Neu"), online: true)
        await #expect(throws: (any Error).self) { try await Self.load(gone, .plainText) }
    }

    /// The name and text of the file another app gets.
    private static func load(_ provider: NSItemProvider, _ type: UTType) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type) { url, _, error in
                continuation.resume(with: Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    return [url.lastPathComponent, try String(contentsOf: url, encoding: .utf8)]
                })
            }
        }
    }

    // MARK: History

    private let zone = TimeZone(identifier: "Europe/Berlin") ?? .gmt

    @Test func decodesTheHistory() throws {
        let json = #"""
        {"current":{"hash":"c","size":2048,"mtime":1000,"writtenAt":"2026-12-17T13:10:00.000Z",
                    "author":{"id":"u1","name":"Anna"},"replacedAt":null},
         "versions":[{"hash":"b","size":1,"mtime":2000,"writtenAt":null,"author":null,
                      "replacedAt":"2026-12-17T13:10:00.000Z"}]}
        """#
        let history = try JSONDecoder().decode(FilesHistory.self, from: Data(json.utf8))
        let current = try #require(history.current), earlier = history.versions[0]
        #expect(current.author == .init(id: "u1", name: "Anna") && current.replacedAt == nil)
        #expect(current.date == FilesDate.parse("2026-12-17T13:10:00Z"))
        // Not known when: the file's own date.
        #expect(earlier.author == nil && earlier.date == Date(timeIntervalSince1970: 2))
        let english = Locale(identifier: "en_US")
        #expect(KnowledgeHistoryText.details(current, locale: english) == "Anna · 2 kB")
        #expect(KnowledgeHistoryText.details(earlier, locale: english) == "1 byte")
        // A server from before: only the earlier ones, without who and when.
        let old = #"{"versions":[{"hash":"b","size":1,"mtime":2000,"replacedAt":"2026-12-17T13:10:00.000Z"}]}"#
        let before = try JSONDecoder().decode(FilesHistory.self, from: Data(old.utf8))
        #expect(before.current == nil && before.versions == [earlier])
    }

    @Test func saysWhen() throws {
        let german = Locale(identifier: "de_DE")
        let now = try #require(Calendar.current.date(bySettingHour: 14, minute: 10, second: 0, of: .now))
        #expect(KnowledgeHistoryText.when(now, locale: german).hasPrefix("Heute"))
        #expect(KnowledgeHistoryText.when(now, locale: german).hasSuffix("14:10"))
        let date = try #require(FilesDate.parse("2026-01-05T08:07:00Z"))
        #expect(KnowledgeHistoryText.when(date, locale: german, timeZone: zone).contains("2026"))
        #expect(KnowledgeShareNames.earlier("Police.pdf", from: date, timeZone: zone)
            == "Police (version of 2026-01-05 09.07).pdf")
    }

    @Test func opensAndRestoresAVersion() async throws {
        let server = ImportServer()
        let cache = FilesCache(server: server.url)
        defer { cache.clear() }
        let id = server.add("Police.txt", "old")
        let old = ImportServer.sha(Data("old".utf8)), line = "GET /knowledge/files/items/\(id)/content"
        // Exactly these contents are asked for; of the file itself whatever it has by now.
        let version = KnowledgeOriginalSource.version(server.filesAPI, id: id, hash: old)
        try await version.fetch(name: "Police (old).txt", online: true).discard()
        #expect(server.requests(line).map { $0.query["version"] } == [old])
        cache.clear()
        try await KnowledgeOriginalSource.server(server.filesAPI, id: id, hash: old)
            .fetch(name: "Police.txt", online: true).discard()
        #expect(server.requests(line).last?.query["version"] == nil)
        // Loaded once, it opens without a connection.
        server.offline = true
        let copy = try await version.fetch(name: "Police (old).txt", online: false)
        #expect(try texts([copy]) == ["Police (old).txt": "old"])
        copy.discard()
        server.offline = false

        try await server.filesAPI.restoreVersion(old, of: id)
        #expect(server.lines("POST") == ["POST /knowledge/files/items/\(id)/versions/\(old)/restore"])
        server.answer("POST /knowledge/files/items/\(id)/versions/\(old)/restore", 403)
        await #expect(throws: FilesError.forbidden("No")) { try await server.filesAPI.restoreVersion(old, of: id) }
    }
}
