import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Ohana

nonisolated struct FilesModifyTests {
    private let modified = Date(timeIntervalSince1970: 1_760_000_000)

    private func template(
        _ node: String, _ name: String, in parent: NSFileProviderItemIdentifier = .rootContainer, tags: [String] = []
    ) -> FilesTemplate {
        FilesTemplate(
            identifier: itemID(node), parent: parent, filename: name, type: .plainText, modified: modified, tags: tags)
    }

    @Test func newContents() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins")
        let provider = server.provider()
        let outcome = try await provider.modify(
            template(node, "a.txt"), base: baseVersion("eins"), fields: [.contents, .contentModificationDate],
            contents: filesTemp("zwei"))
        #expect(server.data(node) == "zwei" && !outcome.fetch && outcome.pending.isEmpty)
        #expect(outcome.item.flatMap { FilesBase($0.itemVersion).hash } == FakeFiles.sha(Data("zwei".utf8)))
        // Replayed after a crash: it's there already, whatever the base.
        _ = try await provider.modify(
            template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("zwei"))
        #expect(server.count("PUT") == 1 && server.names() == ["a.txt"])
    }

    @Test(arguments: [true, false]) func aConflictKeepsBoth(_ known: Bool) async throws {
        let server = FakeFiles()
        let node = server.add("Haushalt.txt", "eins", tags: ["Geld"])
        if known {
            server.edit(node, "Server")
        } else {
            // Changed between looking and sending.
            server.answer("PUT /items/\(node)/content", 409, #"{"error": "changed"}"#)
            server.answer(
                "GET /items/\(node)", 200,
                """
                {"item": {"id": "\(node)", "parentId": "r0", "kind": "file", "name": "Haushalt.txt",
                 "hash": "\(FakeFiles.sha(Data("eins".utf8)))", "canEdit": true, "tags": ["Geld"]}}
                """)
            server.edit(node, "Server")
        }
        let signalled = FilesCounter()
        for _ in 0..<2 {
            // The second time as after a crash.
            let outcome = try await server.provider(changed: { signalled.add() }).modify(
                template(node, "Haushalt.txt"), base: baseVersion("eins"), fields: .contents,
                contents: filesTemp("Gerät"))
            #expect(outcome.fetch && outcome.item?.itemIdentifier.rawValue == node)
            #expect(outcome.item.flatMap { FilesBase($0.itemVersion).hash } == FakeFiles.sha(Data("Server".utf8)))
        }
        #expect(server.data(node) == "Server" && signalled.value == 2)
        let names = server.names()
        #expect(names.count == 2)
        let copy = try #require(server.named(names.first { $0.contains("(Conflict MacBook 2025-") } ?? ""))
        #expect(server.data(copy.id) == "Gerät" && copy.tags == ["Geld"] && copy.name.hasSuffix(").txt"))
    }

    @Test func aConflictCopyKeepsThePeople() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins", tags: ["Geld"])
        server.with {
            $0.state.members = ["u1": "Mia"]
            $0.state.nodes[node]?.people = ["u1"]
        }
        server.edit(node, "Server")
        _ = try await server.provider().modify(
            template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("Gerät"))
        let sent = try #require(server.requests.last(where: { $0.line == "PUT /upload" }))
        #expect(sent.query["finderTags"] == #"["Geld","Mia"]"#)
        let copy = try #require(server.named(server.names().first { $0.contains("(Conflict") } ?? ""))
        #expect(copy.tags == ["Geld"] && copy.people == ["u1"])
    }

    @Test func neverInSyncIsAConflictUnlessTheSame() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "Server")
        let same = try await server.provider().modify(
            template(node, "a.txt"), base: baseVersion(nil), fields: .contents, contents: filesTemp("Server"))
        #expect(!same.fetch && server.names().count == 1)
        let other = try await server.provider().modify(
            template(node, "a.txt"), base: baseVersion(nil), fields: .contents, contents: filesTemp("Gerät"))
        #expect(other.fetch && server.names().count == 2 && server.data(node) == "Server")
    }

    @Test func anAppMaySettleAConflictItself() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "Server")
        let error = await filesProblem {
            _ = try await server.provider().modify(
                template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("Gerät"),
                options: .failOnConflict)
        }
        #expect(isProviderError(error, .localVersionConflictingWithServer) && server.names() == ["a.txt"])
    }

    @Test func renamesAndTagsInOne() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        let outcome = try await server.provider().modify(
            template(node, "b.txt", tags: ["Neu"]), base: baseVersion("x"),
            fields: [.filename, .tagData, .lastUsedDate, .fileSystemFlags], contents: nil)
        #expect(outcome.pending == [.lastUsedDate, .fileSystemFlags])
        #expect(outcome.item?.filename == "b.txt" && outcome.item?.parentItemIdentifier == .rootContainer)
        #expect(server.node(node)?.tags == ["Neu"] && server.count("PATCH") == 1)
    }

    @Test func aMoveIntoAFolderComesBackToTheRoot() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        // Into a folder only this device has: nothing is sent, the answer has it in the root.
        let moved = try await server.provider().modify(
            template(node, "a.txt", in: itemID("folder-on-device")), base: baseVersion("x"),
            fields: .parentItemIdentifier, contents: nil)
        #expect(moved.item?.parentItemIdentifier == .rootContainer && moved.pending.isEmpty)
        #expect(server.count("PATCH") == 0 && server.node(node)?.parent == "r0")
        // With a new name and tags: those go, the place doesn't.
        let renamed = try await server.provider().modify(
            template(node, "b.txt", in: itemID("folder-on-device"), tags: ["Auto"]), base: baseVersion("x"),
            fields: [.parentItemIdentifier, .filename, .tagData], contents: nil)
        #expect(renamed.item?.parentItemIdentifier == .rootContainer && renamed.item?.filename == "b.txt")
        #expect(server.node(node)?.tags == ["Auto"] && server.node(node)?.name == "b.txt")
        let sent = try #require(server.requests.last(where: { $0.line == "PATCH /items/\(node)" }))
        #expect((try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])?["parentId"] == nil)
    }

    @Test func onlyLocalFieldsStayPending() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        let outcome = try await server.provider().modify(
            template(node, "a.txt"), base: baseVersion("x"), fields: [.lastUsedDate, .favoriteRank], contents: nil)
        // The very set that came: the system then stops sending them.
        #expect(outcome.pending == [.lastUsedDate, .favoriteRank] && outcome.item != nil && server.count("PATCH") == 0)
    }

    @Test func peopleNamedInFinderGoAsFinderTags() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x", tags: ["Auto"])
        server.with {
            $0.state.members = ["u1": "Mia", "p1": "Jörg"]
            $0.state.nodes[node]?.people = ["u1"]
        }
        let provider = server.provider()
        // Finder's list as it is: nothing to send.
        let same = try await provider.modify(
            template(node, "a.txt", tags: ["Auto", "Mia"]), base: baseVersion("x"), fields: .tagData, contents: nil)
        #expect(server.count("PATCH") == 0 && same.item.map { FilesTemplate($0).tags } == ["Auto", "Mia"])
        // Mia's name taken off, Jörg's put on, a tag added.
        let changed = try await provider.modify(
            template(node, "a.txt", tags: ["Auto", "Jörg", "Schule"]), base: baseVersion("x"), fields: .tagData,
            contents: nil)
        let sent = try #require(server.requests.last(where: { $0.line == "PATCH /items/\(node)" }))
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["finderTags"] as? [String] == ["Auto", "Jörg", "Schule"] && body["tags"] == nil)
        #expect(server.node(node)?.tags == ["Auto", "Schule"] && server.node(node)?.people == ["p1"])
        #expect(changed.item.map { FilesTemplate($0).tags } == ["Auto", "Schule", "Jörg"])
    }

    @Test func withoutPeopleTagsGoAsTags() async throws {
        // An older server doesn't say whose a file is: as before.
        let server = FakeFiles()
        let node = server.add("a.txt", "x", tags: ["Auto"])
        _ = try await server.provider().modify(
            template(node, "a.txt", tags: ["Auto"]), base: baseVersion("x"), fields: .tagData, contents: nil)
        #expect(server.count("PATCH") == 0)
        _ = try await server.provider().modify(
            template(node, "a.txt", tags: ["Auto", "Mia"]), base: baseVersion("x"), fields: .tagData, contents: nil)
        let sent = try #require(server.requests.last(where: { $0.line == "PATCH /items/\(node)" }))
        let body = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(body["tags"] as? [String] == ["Auto", "Mia"] && body["finderTags"] == nil)
    }

    @Test func tagsInAnUnknownFormAreLeftAlone() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x", tags: ["Auto"])
        var changed = template(node, "b.txt")
        changed.hasUnknownTags = true
        let outcome = try await server.provider().modify(
            changed, base: baseVersion("x"), fields: [.tagData, .filename], contents: nil)
        #expect(
            outcome.pending == .tagData && server.node(node)?.tags == ["Auto"] && server.node(node)?.name == "b.txt")
    }

    @Test func aTakenName() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        server.add("b.txt", "y")
        #expect(
            isProviderError(
                await filesProblem {
                    _ = try await server.provider().modify(
                        template(node, "B.txt"), base: baseVersion("x"), fields: .filename, contents: nil)
                }, .filenameCollision))
    }

    @Test func intoTheTrashAndBack() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        let trashed = try await server.provider().modify(
            template(node, "a 10.23.txt", in: .trashContainer), base: baseVersion("x"),
            fields: [.parentItemIdentifier, .filename], contents: nil)
        #expect(trashed.item?.parentItemIdentifier == .trashContainer && server.node(node)?.trashed == true)
        #expect(trashed.item?.filename == "a.txt")
        // Out of the trash into a folder: into the root.
        let back = try await server.provider().modify(
            template(node, "c.txt", in: itemID("folder-on-device")), base: baseVersion("x"),
            fields: [.parentItemIdentifier, .filename], contents: nil)
        #expect(
            back.item?.parentItemIdentifier == .rootContainer && server.node(node)?.trashed == false
                && server.node(node)?.name == "c.txt")
    }

    @Test func anEditBringsATrashedFileBack() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins")
        server.trash(node)
        // A rename alone doesn't: the device follows the trash.
        let renamed = try await server.provider().modify(
            template(node, "b.txt"), base: baseVersion("eins"), fields: .filename, contents: nil)
        #expect(renamed.item?.parentItemIdentifier == .trashContainer && server.node(node)?.name == "a.txt")
        _ = try await server.provider().modify(
            template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("zwei"))
        #expect(server.node(node)?.trashed == false && server.data(node) == "zwei")
    }

    @Test func anEditOfADeletedFileIsKept() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "eins")
        server.purge(node)
        for _ in 0..<2 {
            let error = await filesProblem {
                _ = try await server.provider().modify(
                    template(node, "a.txt"), base: baseVersion("eins"), fields: .contents, contents: filesTemp("zwei"))
            }
            #expect(isProviderError(error, .noSuchItem))
        }
        // A new file; once.
        #expect(server.names() == ["a.txt"] && server.data(server.named("a.txt")!.id) == "zwei")
    }

    @Test func viewers() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        server.canEdit = false
        // A name goes back, contents stay with an error.
        let renamed = try await server.provider().modify(
            template(node, "b.txt"), base: baseVersion("x"), fields: .filename, contents: nil)
        #expect(renamed.item?.filename == "a.txt")
        #expect(
            isProviderError(
                await filesProblem {
                    _ = try await server.provider().modify(
                        template(node, "a.txt"), base: baseVersion("x"), fields: .contents, contents: filesTemp("y"))
                }, .cannotSynchronize))
    }

    @Test func aHiddenNameStaysLocal() async throws {
        let server = FakeFiles()
        let node = server.add("a.txt", "x")
        #expect(
            isProviderError(
                await filesProblem {
                    _ = try await server.provider().modify(
                        template(node, ".a.txt"), base: baseVersion("x"), fields: .filename, contents: nil)
                }, .excludedFromSync))
    }
}
