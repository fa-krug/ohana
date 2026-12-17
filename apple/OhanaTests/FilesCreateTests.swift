import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Ohana

nonisolated struct FilesCreateTests {
    private let modified = Date(timeIntervalSince1970: 1_760_000_000)

    private func template(
        _ name: String, in parent: NSFileProviderItemIdentifier = .rootContainer, type: UTType = .plainText,
        tags: [String] = []
    ) -> FilesTemplate {
        FilesTemplate(
            identifier: itemID("system-1"), parent: parent, filename: name, type: type, modified: modified, tags: tags)
    }

    @Test func aFile() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        let outcome = try await server.provider().create(
            template("U\u{308}ber.txt", in: itemID(folder), tags: ["Auto"]),
            fields: [
                .contents, .filename, .parentItemIdentifier, .tagData, .contentModificationDate, .lastUsedDate,
                .extendedAttributes, .creationDate
            ],
            contents: filesTemp("Hallo"))
        let item = try #require(outcome.item)
        #expect(item.parentItemIdentifier.rawValue == folder && item.filename == "Über.txt" && !outcome.fetch)
        #expect(outcome.pending == [.lastUsedDate, .extendedAttributes])
        #expect(server.data(item.itemIdentifier.rawValue) == "Hallo")
        #expect(server.node(item.itemIdentifier.rawValue)?.tags == ["Auto"])
        #expect(server.node(item.itemIdentifier.rawValue)?.mtime == 1_760_000_000_000)
    }

    @Test func againAfterACrashMakesNoSecondOne() async throws {
        let server = FakeFiles()
        let first = try await server.provider().create(
            template("a.txt"), fields: .contents, contents: filesTemp("Hallo"))
        let again = try await server.provider().create(
            template("a.txt"), fields: .contents, contents: filesTemp("Hallo"))
        #expect(first.item?.itemIdentifier == again.item?.itemIdentifier && server.names() == ["a.txt"])
        let folder = try await server.provider().create(template("F", type: .folder), fields: .filename, contents: nil)
        let same = try await server.provider().create(template("f", type: .folder), fields: .filename, contents: nil)
        #expect(folder.item?.itemIdentifier == same.item?.itemIdentifier && server.names() == ["F", "a.txt"])
    }

    @Test func aTakenNameIsTheSystemsToSettle() async throws {
        let server = FakeFiles()
        let other = server.add("a.txt", "Anderes")
        let error = await filesProblem {
            _ = try await server.provider().create(template("A.txt"), fields: .contents, contents: filesTemp("Hallo"))
        }
        #expect(isProviderError(error, .filenameCollision))
        #expect((error?.userInfo[NSFileProviderErrorItemKey] as? NSFileProviderItem)?.itemIdentifier.rawValue == other)
        #expect(server.data(other) == "Anderes" && server.names() == ["a.txt"])
        // A server that doesn't name the other.
        server.answer("PUT /upload", 409, #"{"error": "taken"}"#)
        #expect(
            isProviderError(
                await filesProblem {
                    _ = try await server.provider().create(
                        template("a.txt"), fields: .contents, contents: filesTemp("Hallo"))
                },
                .filenameCollision))
    }

    @Test func foundOnDiskAgain() async throws {
        let server = FakeFiles()
        let known = server.add("a.txt", "Hallo")
        server.add("copy.txt", "Hallo")
        let matched = try await server.provider().create(
            template("a.txt"), fields: .contents, contents: filesTemp("Hallo"), options: .mayAlreadyExist)
        #expect(matched.item?.itemIdentifier.rawValue == known && server.count("PUT") == 0)
        // Only its name is on the device.
        let dataless = try await server.provider().create(
            template("copy.txt"), fields: .filename, contents: nil, options: .mayAlreadyExist)
        #expect(dataless.item?.filename == "copy.txt")
        let gone = try await server.provider().create(
            template("gone.txt"), fields: .filename, contents: nil, options: .mayAlreadyExist)
        #expect(gone.item == nil)
        // Other contents: both stay.
        #expect(
            isProviderError(
                await filesProblem {
                    _ = try await server.provider().create(
                        template("a.txt"), fields: .contents, contents: filesTemp("Neu"), options: .mayAlreadyExist)
                }, .filenameCollision))
    }

    @Test func whatStaysOnTheDevice() async throws {
        let server = FakeFiles()
        let provider = server.provider()
        func refused(_ template: FilesTemplate, _ contents: URL? = nil) async -> NSError? {
            await filesProblem { _ = try await provider.create(template, fields: .filename, contents: contents) }
        }
        #expect(isProviderError(await refused(template(".DS_Store"), try filesTemp("x")), .excludedFromSync))
        #expect(
            isProviderError(
                await refused(template("a.txt", in: .trashContainer), try filesTemp("x")), .excludedFromSync))
        #expect(isProviderError(await refused(template("Buch.rtfd", type: .rtfd)), .cannotSynchronize))
        #expect(isProviderError(await refused(template("link", type: .symbolicLink)), .cannotSynchronize))
        let large = try filesTemp("")
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(FilesAPI.maxFileSize) + 1)
        try handle.close()
        let error = await refused(template("Film.mov"), large)
        #expect(isProviderError(error, .cannotSynchronize) && error?.localizedDescription.contains("100 MB") == true)
        try FileManager.default.removeItem(at: large)
        #expect(server.requests.isEmpty)
    }

    @Test func aFolderThatIsGoneIsMadeAgain() async throws {
        let server = FakeFiles()
        func create(in parent: String) async -> NSError? {
            await filesProblem {
                _ = try await server.provider().create(
                    template("a.txt", in: itemID(parent)), fields: .contents, contents: filesTemp("x"))
            }
        }
        #expect(isProviderError(await create(in: "nope"), .noSuchItem))
        let folder = server.add("Auto")
        server.trash(folder)
        #expect(isProviderError(await create(in: folder), .noSuchItem))
    }

    @Test func aViewersFileStaysWithAnError() async throws {
        let server = FakeFiles()
        server.canEdit = false
        #expect(
            isProviderError(
                await filesProblem {
                    _ = try await server.provider().create(
                        template("a.txt"), fields: .contents, contents: filesTemp("x"))
                },
                .cannotSynchronize))
    }
}

// MARK: - Reading and deleting

nonisolated struct FilesReadDeleteTests {
    @Test func fetchesWhatTheItemSays() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "Inhalt")
        let (file, item) = try await server.provider().fetch(itemID(node))
        #expect(try String(contentsOf: file, encoding: .utf8) == "Inhalt")
        #expect(FilesBase(item.itemVersion).hash == FakeFiles.sha(Data("Inhalt".utf8)))
        // Something else arrived: not handed over.
        server.answer("GET /items/\(node)/content", 200, "half")
        let error = await filesProblem { _ = try await server.provider().fetch(itemID(node)) }
        #expect(error?.domain == NSCocoaErrorDomain && error?.code == NSXPCConnectionReplyInvalid)
    }

    @Test func missingIsOnlySaidWhenTheFilesAreThere() async throws {
        let server = FakeFiles()
        #expect(
            isProviderError(
                await filesProblem { _ = try await server.provider().item(for: itemID("nope")) }, .noSuchItem))
        // The module is off, or the account isn't in the family: everything is 404.
        server.answer("GET /items/root", 404)
        #expect(
            isProviderError(
                await filesProblem { _ = try await server.provider().item(for: itemID("nope")) }, .serverUnreachable))
        server.offline = true
        #expect(
            isProviderError(
                await filesProblem { _ = try await server.provider().item(for: itemID("nope")) }, .serverUnreachable))
    }

    @Test func refusedDeletions() async throws {
        let server = FakeFiles()
        let folder = server.add("Auto")
        let node = server.add("a.txt", "x", in: folder)
        #expect(
            isProviderError(
                await filesProblem {
                    try await server.provider().delete(itemID(folder), base: baseVersion(nil), recursive: false)
                }, .directoryNotEmpty))
        server.edit(node, "neu")
        #expect(
            isProviderError(
                await filesProblem {
                    try await server.provider().delete(itemID(node), base: baseVersion("x"), recursive: false)
                }, .deletionRejected))
        server.canEdit = false
        #expect(
            isProviderError(
                await filesProblem {
                    try await server.provider().delete(itemID(folder), base: baseVersion(nil), recursive: true)
                }, .deletionRejected))
        #expect(server.node(node)?.trashedWith == nil)
    }
}
