import FileProvider
import Foundation
import Testing
@testable import Ohana

// The family's files (Shared/FilesAPI.swift), what the File Provider extension does with them
// (OhanaFiles/Logic) and which places the app adds (Core/Files), against a small server in memory.
// The extension itself, fileproviderd and Finder aren't part of it.

// MARK: - The client

nonisolated struct FilesAPITests {
    @Test func decodesAnItem() throws {
        let json = """
            {"id": "n1", "parentId": "r", "kind": "file", "name": "Police.pdf", "path": "Police.pdf",
             "hash": "ab", "size": 12, "mtime": 1700000000123, "createdAt": "2026-03-01T10:00:00.500Z",
             "tags": ["Auto"], "trashed": false, "isNew": true,
             "documentId": "d1", "excluded": false, "canEdit": true, "version": "7"}
            """
        let item = try JSONDecoder().decode(FilesItem.self, from: Data(json.utf8))
        #expect(item.kind == .file && item.parentId == "r" && item.hash == "ab" && item.size == 12)
        #expect(item.mtime == 1_700_000_000_123 && item.isNew && item.canEdit && item.version == "7" && !item.isRoot)
        #expect(item.createdAt == Date(timeIntervalSince1970: 1_772_359_200.5))
        // Only what it can't do without.
        let bare = try JSONDecoder().decode(
            FilesItem.self, from: Data(#"{"id": "r", "kind": "folder", "name": ""}"#.utf8))
        #expect(bare.isRoot && !bare.canEdit)
        // A kind it doesn't know, or none: the root is the only folder.
        let other = try JSONDecoder().decode(
            FilesItem.self, from: Data(#"{"id": "n", "parentId": "r", "kind": "link", "name": "a"}"#.utf8))
        #expect(other.kind == .file && !other.isRoot)
        let root = try JSONDecoder().decode(FilesItem.self, from: Data(#"{"id": "r", "name": ""}"#.utf8))
        #expect(root.kind == .folder && root.isRoot)
    }

    @Test func uploadsFromDiskWithWhatTheServerAsksFor() async throws {
        let server = FakeFiles()
        let file = try filesTemp("Hallo")
        let (hash, size) = try FilesHash.sha256(of: file)
        #expect(hash == FakeFiles.sha(Data("Hallo".utf8)) && size == 5)
        let progress = Progress(totalUnitCount: 100)
        let result = try await server.api().upload(
            file,
            as: FilesUpload(
                name: "C++ & Ü.txt", hash: hash, mtime: 42, tags: ["Schule", "A+B"], folder: "X",
                ifNew: true, source: .inbox),
            progress: progress)
        // Into the root: the folder's name is a tag.
        #expect(result.item.name == "C++ & Ü.txt" && !result.duplicate && result.item.tags == ["Schule", "A+B", "X"])
        let request = try #require(server.requests.first)
        #expect(request.line == "PUT /upload" && request.body == Data("Hallo".utf8))
        #expect(request.headers["Authorization"] == "Bearer t0")
        #expect(
            request.query["parentId"] == "root" && request.query["source"] == "inbox" && request.query["ifNew"] == "1")
        #expect(request.query["folder"] == "X" && request.query["rename"] == nil)
        #expect(progress.fractionCompleted == 1)
    }

    @Test func uploadsFinderTagsBesideTags() async throws {
        let server = FakeFiles()
        server.with { $0.state.members = ["u1": "Mia"] }
        let file = try filesTemp("Brief")
        var upload = FilesUpload(name: "Brief.pdf", hash: FakeFiles.sha(Data("Brief".utf8)), mtime: 1)
        upload.setFinderTags(["Schule", "Mia"])
        let result = try await server.api().upload(file, as: upload)
        let query = try #require(server.requests.first).query
        func list(_ key: String) -> [String]? {
            query[key].flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }
        }
        // An older server takes them all as tags; a newer one Mia as the file's person.
        #expect(list("tags") == ["Schule", "Mia"] && list("finderTags") == ["Schule", "Mia"])
        #expect(result.item.tags == ["Schule"] && result.item.people?.map(\.name) == ["Mia"])
        // Without: as before.
        _ = try await server.api().upload(
            file, as: FilesUpload(name: "Zwei.pdf", hash: FakeFiles.sha(Data("Brief".utf8)), mtime: 1, tags: ["A"]))
        #expect(server.requests.last?.query["finderTags"] == nil)
    }

    @Test func downloadsToAFile() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "Inhalt")
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try await server.api().download(node, to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "Inhalt")
        await #expect(throws: FilesError.notFound("Version not found")) {
            try await server.api().download(node, version: "other", to: file)
        }
    }

    @Test func errorsByStatus() {
        func error(_ status: Int, _ body: String = #"{"error": "X"}"#) -> FilesError {
            FilesError(status: status, body: Data(body.utf8))
        }
        #expect(error(401) == .unauthorized)
        #expect(error(403) == .forbidden("X"))
        #expect(error(404) == .notFound("X"))
        #expect(error(409) == .conflict("X", item: nil))
        #expect(
            error(409, #"{"error": "X", "item": {"id": "n", "kind": "file", "name": "a"}}"#)
                == .conflict("X", item: FilesItem(id: "n", parentId: nil, kind: .file, name: "a", canEdit: false)))
        #expect(
            error(410) == .expired && error(413) == .tooLarge("X") && error(422) == .hashMismatch("X")
                && error(507) == .noSpace("X"))
        #expect(error(502, "<html>") == .unreachable(FilesError.noAnswer))
        #expect(error(500) == .http(status: 500, message: "X") && error(500).isTemporary && !error(400).isTemporary)
    }

    @Test func offlineAndUnreadableAnswers() async throws {
        let server = FakeFiles()
        server.answer("GET /anchor", 200, "[]")
        await #expect { _ = try await server.api().anchor() } throws: {
            if case FilesError.unreadable = $0 { true } else { false }
        }
        server.offline = true
        await #expect { _ = try await server.api().anchor() } throws: {
            if case FilesError.unreachable = $0 { true } else { false }
        }
        let file = try filesTemp("x")
        await #expect {
            _ = try await server.api().upload(file, as: FilesUpload(name: "x", hash: "", mtime: 0))
        } throws: {
            if case FilesError.unreachable = $0 { true } else { false }
        }
    }

    @Test func aCancelledTransferIsACancellation() async throws {
        let server = FakeFiles()
        let file = try filesTemp("x")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await server.api().upload(file, as: FilesUpload(name: "x", hash: "", mtime: 0))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(server.requests.isEmpty)
    }

    @Test func looksThroughPagesForAName() async throws {
        let server = FakeFiles()
        for number in 0..<450 { server.add(String(format: "%03d.txt", number), "x") }
        server.add("ÜBER.txt", "y")
        #expect(try await server.api().child(named: "U\u{308}ber.TXT")?.name == "ÜBER.txt")
        #expect(try await server.api().child(named: "nope") == nil)
        #expect(try await server.api().lookup(hash: FakeFiles.sha(Data("y".utf8)))?.name == "ÜBER.txt")
        #expect(try await server.api().lookup(hash: "00") == nil)
    }
}
