import Foundation
import Testing
@testable import Ohana

/// What the app decides by whether the server keeps the family's files, and the assistant's part in it.
@MainActor
struct KnowledgeFilesModeTests {
    private func context(_ role: FamilyRole, files: Bool) -> FamilyContext {
        let client = APIClient(baseURL: URL(string: "https://mode-\(UUID().uuidString).example") ?? URL(filePath: "/"),
                               token: nil)
        let context = FamilyContext(family: FamilySummary(id: "f1", name: "F", role: role, memberCount: 2),
                                    api: FamilyAPI(client: client, familyID: "f1"))
        context.serverInfo = ServerInfo(name: "Ohana", version: "1", apiVersion: 1, modules: ["calendar", "knowledge"],
                                        files: files)
        return context
    }

    private func document(_ extra: String = "") throws -> KnowledgeDocumentSummary {
        let json = #"{"id":"d1","path":"A/b.pdf","hash":"ab"\#(extra)}"#
        return try JSONDecoder().decode(KnowledgeDocumentSummary.self, from: Data(json.utf8))
    }

    @Test func whoDoesWhat() throws {
        let editor = context(.editor, files: true), viewer = context(.viewer, files: true)
        #expect(editor.knowledgeFiles != nil && editor.knowledgeFiles === editor.knowledgeFiles)
        #expect(viewer.knowledgeFiles == nil && viewer.files != nil && viewer.scanKnowledge == nil)
        #expect(editor.scanKnowledge?.folder == .server)
        // An older server: the linked folder, as before.
        let before = context(.editor, files: false)
        #expect(before.knowledgeFiles == nil && before.files == nil && before.scanKnowledge == nil)
        #expect(before.knowledge.files == nil && editor.knowledge.files != nil)
    }

    @Test func whereAnOriginalIs() throws {
        let viewer = context(.viewer, files: true)
        guard case let .server(_, id, hash) = viewer.original(of: try document(#","nodeId":"n1""#)) else {
            Issue.record("server")
            return
        }
        #expect(id == "n1" && hash == "ab")
        guard case let .folder(_, path) = viewer.original(of: try document()) else { Issue.record("folder"); return }
        #expect(path == "A/b.pdf")
        let before = context(.viewer, files: false)
        guard case .folder = before.original(of: try document(#","nodeId":"n1""#)) else {
            Issue.record("folder")
            return
        }
    }

    @Test func decodesWhatIsNewAndTheStatus() throws {
        let new = try document(#","isNew":true,"unread":true"#), plain = try document()
        #expect(new.isNew && new.unread && !plain.isNew && !plain.unread)
        #expect(KnowledgeDocumentQuery(new: true).items()["new"] == "1" && KnowledgeDocumentQuery(new: true).isFiltered)
        let json = """
        {"counts":{"pending":0,"ready":1,"failed":0,"missing":0,"excluded":0},"chunks":1,
         "files":{"count":3,"bytes":2048,"trashed":1,"unread":2,"new":1},
         "backup":{"configured":true,"lastAt":null,"databaseAt":"2026-12-17T03:00:00.000Z",
                   "pending":4,"error":"Denied"}}
        """
        let status = try JSONDecoder().decode(KnowledgeStatusInfo.self, from: Data(json.utf8))
        #expect(status.files == .init(count: 3, bytes: 2048, trashed: 1, unread: 2, new: 1))
        #expect(status.backup == .init(configured: true, lastAt: nil, databaseAt: "2026-12-17T03:00:00.000Z",
                                       pending: 4, error: "Denied"))
    }

    /// A file no device can read doesn't wait for one; one this device couldn't read has failed.
    @Test func whatWaitsToBeRead() throws {
        func file(_ name: String, _ status: String = "pending",
                  unread: Bool = true) throws -> KnowledgeDocumentSummary {
            let json = #"{"id":"d1","path":"A/\#(name)","hash":"ab","status":"\#(status)","unread":\#(unread)}"#
            return try JSONDecoder().decode(KnowledgeDocumentSummary.self, from: Data(json.utf8))
        }
        #expect(KnowledgeWording.status(try file("a.pdf"), unreadable: nil) == .pending)
        #expect(KnowledgeWording.status(try file("a.pdf"), unreadable: .failed) == .failed)
        #expect(KnowledgeWording.status(try file("plans.zip"), unreadable: .format) == .ready)
        #expect(KnowledgeWording.status(try file("plans.zip"), unreadable: nil) == .ready)
        // The server's own states stay.
        #expect(KnowledgeWording.status(try file("a.pdf", unread: false), unreadable: .failed) == .pending)
        #expect(KnowledgeWording.status(try file("plans.zip", "excluded"), unreadable: .format) == .excluded)
    }

    @Test func fileNames() {
        #expect(KnowledgeFileName.kept(" Police 2026 ", extensionOf: "scan.pdf") == "Police 2026.pdf")
        #expect(KnowledgeFileName.kept("Police.txt", extensionOf: "scan.pdf") == "Police.txt")
        #expect(KnowledgeFileName.kept("Notes", extensionOf: "README") == "Notes")
        #expect(KnowledgeFileName.kept("  ", extensionOf: "scan.pdf").isEmpty)
    }

    // MARK: The assistant

    @Test func requestsSayThatTheFilesCanBeLoaded() throws {
        let input = AssistantAnswerInput(id: "q1", selected: [], page: "knowledge", year: 2026, lang: "en",
                                         today: "2026-12-17", knowledgeFolder: "k1")
        func json(_ hasFiles: Bool) throws -> [String: Any]? {
            let data = try JSONEncoder().encode(AssistantFilesInput(body: input, hasFiles: hasFiles))
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let with = try #require(try json(true)), without = try #require(try json(false))
        #expect(with["knowledgeFiles"] as? Bool == true && with["knowledgeFolder"] as? String == "k1")
        #expect(without["knowledgeFiles"] == nil && without["id"] as? String == "q1")
    }

    @Test func changesOfTheFilesReloadTheKnowledgeBase() {
        let undo = AssistantUndoStep(method: "POST", path: "/knowledge/files/items/n1/restore", body: nil)
        #expect(AssistantChangeAreas.areas(change: "knowledge", undo: [undo]) == [.knowledge])
        #expect(AssistantChangeAreas.areas(path: undo.path) == [.knowledge])
        #expect(AssistantChangeAreas.areas(tool: "change_knowledge_files") == [.knowledge])
        #expect(AssistantChangeAreas.areas(tool: "list_knowledge_files").isEmpty)
    }

    @Test func undoingPutsAFileBack() async throws {
        let server = ImportServer()
        let id = server.add("a.txt", "x")
        _ = try await server.filesAPI.trash(id)
        let store = AssistantChatStore(api: server.familyAPI)
        var changed: [DataArea] = []
        store.onChange = { changed += $0 }
        let step = AssistantUndoStep(method: "POST", path: "/knowledge/files/items/\(id)/restore", body: nil)
        let change = AssistantChange(id: "c1", change: "knowledge", summary: "Moved to the trash", undo: [step],
                                     undone: false)
        store.show(AssistantChat(id: "chat", title: "C", status: "idle", items: [.change(change)], rev: 1, usage: nil,
                                 page: "knowledge", queued: []))
        await store.undo("c1")
        #expect(server.file("a.txt") != nil && changed == [.knowledge])
    }

    @Test func pagesComeFromTheServersFile() async throws {
        let server = ImportServer()
        let image = try #require(KnowledgeOCR.jpeg(LetterFilingTests.image(), quality: 0.8))
        let id = server.add("Foto.jpg", "x")
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).jpg")
        try image.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let upload = FilesUpload(name: "Bild.jpg", hash: ImportServer.sha(image), mtime: 1)
        let item = try await server.filesAPI.upload(url, as: upload).item
        let json = """
        {"id":"p1","summary":"Look","documentId":"d1","nodeId":"\(item.id)","name":"Bild.jpg","path":"A/Bild.jpg",
         "hash":"\(item.hash ?? "")","pages":[1],"total":1,"auto":false}
        """
        let request = try JSONDecoder().decode(AssistantPagesRequest.self, from: Data(json.utf8))
        #expect(request.nodeId == item.id && item.id != id)
        defer { FilesCache(server: server.url).clear() }
        let pages = try await AssistantPagesRender.render(request, node: item.id, files: server.filesAPI)
        #expect(pages.map(\.page) == [1] && pages[0].jpeg.starts(with: [0xFF, 0xD8]))
        // Without a linked folder this device can send them, as the server keeps the file.
        let store = AssistantChatStore(api: server.familyAPI)
        #expect(!store.canSend(request))
        store.serverFiles = { server.filesAPI }
        #expect(store.canSend(request))
    }
}
