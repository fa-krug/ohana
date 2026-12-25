import Foundation
import Testing
@testable import Ohana

/// The demo's knowledge base: the list with its filters, the documents and the tags answer what the
/// app decodes; the files, the settings and anything that changes something aren't there.
@MainActor
struct DemoKnowledgeTests {
    private static let today = Day(year: 2026, month: 10, day: 30)

    private var api: FamilyAPI {
        FamilyAPI(client: APIClient(demo: DemoServer(today: { Self.today },
                                                     now: { Date(timeIntervalSince1970: 1_793_354_400) })),
                  familyID: DemoServer.familyID)
    }

    private func list(
        _ query: KnowledgeDocumentQuery = KnowledgeDocumentQuery()
    ) async throws -> KnowledgeDocumentsPage {
        try await api.get("/knowledge/documents", query: query.items())
    }

    @Test func listsTheDocumentsNewestFirst() async throws {
        let page = try await list()
        #expect(page.documents.count == 8 && page.nextCursor == nil)
        let dates = page.documents.map(KnowledgeWording.date)
        #expect(dates == dates.sorted(by: >))
        #expect(page.documents.allSatisfy {
            $0.status == .ready && $0.cardStatus == .ready && $0.summary?.isEmpty == false
        })
        #expect(page.documents.allSatisfy { $0.pages > 0 && $0.size > 0 && $0.nodeId == nil && !$0.isNew })
        #expect(Set(page.documents.map(\.id)).count == 8)
    }

    @Test func filtersByTagAndMemberAndPages() async throws {
        let school = try await list(KnowledgeDocumentQuery(tag: "School"))
        #expect(Set(school.documents.map(\.id)) == ["doc-timetable", "doc-report"])
        let ben = try await list(KnowledgeDocumentQuery(person: "demo-user"))
        #expect(Set(ben.documents.map(\.id)) == ["doc-insurance", "doc-car"])
        #expect(try await list(KnowledgeDocumentQuery(tag: "School", person: "demo-user")).documents.isEmpty)
        #expect(try await list(KnowledgeDocumentQuery(new: true)).documents.isEmpty)
        await #expect(throws: APIError.self) { _ = try await list(KnowledgeDocumentQuery(excluded: true)) }

        let first: KnowledgeDocumentsPage = try await api.get("/knowledge/documents", query: ["limit": "5"])
        let rest: KnowledgeDocumentsPage = try await api.get("/knowledge/documents",
                                                             query: ["limit": "5", "cursor": first.nextCursor])
        #expect(first.documents.count == 5 && rest.documents.count == 3 && rest.nextCursor == nil)
        #expect(Set((first.documents + rest.documents).map(\.id)).count == 8)
    }

    @Test func everyFactAndValueIsInTheText() async throws {
        let household: FamilyHousehold = try await api.get("/household")
        let members = Set(KnowledgeMember.all(household).map(\.id))
        for summary in try await list().documents {
            let detail = try await api.get("/knowledge/documents/\(summary.id)",
                                           as: KnowledgeDocumentResponse.self).document
            #expect(detail.document == summary)
            #expect(summary.people.allSatisfy { members.contains($0.id) })
            #expect(!detail.chunks.isEmpty && detail.facts?.isEmpty == false)
            for fact in detail.facts ?? [] {
                let chunk = try #require(detail.chunks.first { $0.id == fact.chunkId })
                #expect(chunk.text.contains(fact.quote) && chunk.page == fact.page, "\(summary.id): \(fact.quote)")
            }
            for value in detail.values {
                let page = try #require(detail.textByPage.first { $0.page == value.page })
                #expect(page.text.contains(value.value) && page.text.contains(value.name),
                        "\(summary.id): \(value.name)")
            }
            #expect(!detail.chunks.contains { $0.text.contains("{{") })
        }
        await #expect(throws: APIError.self) {
            _ = try await api.get("/knowledge/documents/nope", as: KnowledgeDocumentResponse.self)
        }
    }

    @Test func countsTagsAndSaysTheStatus() async throws {
        let tags = (try await api.get("/knowledge/tags", as: KnowledgeTagsResponse.self)).tags
        #expect(tags.map(\.count) == tags.map(\.count).sorted(by: >))
        #expect(tags.first { $0.tag == "Home" }?.count == 2)
        let status: KnowledgeStatusInfo = try await api.get("/knowledge/status")
        #expect(status.folder?.id == "demo-folder" && status.counts.ready == 8 && status.makesCards)
        #expect(!status.readsScans && status.aiConsent == nil && status.files == nil && status.working == 0)
    }

    @Test func theSearchFindsDocuments() async throws {
        let result: FamilySearchResult = try await api.get("/search", query: ["q": "vitamin"])
        let hit = try #require(result.results.first { $0.kind == .knowledge })
        #expect(hit.route == .knowledgeDocument(id: "doc-blood-test"))
    }

    @Test func theDemoOnlyReads() async throws {
        let app = AppModel(signedOutPreview: ())
        await app.refresh()
        #expect(app.isEnabled(.knowledge))
        let context = FamilyContext(family: try #require(app.selectedFamily), api: api)
        context.serverInfo = app.serverInfo
        #expect(context.isEnabled(.knowledge) && context.knowledgeAvailable)
        // Nothing of it on this device: no folder, no index, no files, no notes, no Finder.
        #expect(!context.knowledgeOnDevice && !context.knowledgeEditable)
        #expect(context.files == nil && context.knowledgeFiles == nil)
        #expect(context.scanKnowledge == nil && context.assistantNotes == nil)

        let document = try #require(try await list().documents.first)
        await #expect(throws: KnowledgeOriginalError.demo) {
            _ = try await context.original(of: document).fetch(name: document.name, online: true)
        }
        #expect(!KnowledgeOriginalError.demo.offersSettings)
        do {
            _ = try await context.api.setKnowledgeDocumentExcluded(document.id, true)
            Issue.record("a change must fail")
        } catch let APIError.http(status, message) {
            #expect(status == 403 && message == DemoServer.readOnlyMessage)
        }
    }
}
