import CoreSpotlight
import Foundation
import Testing
@testable import Ohana

struct KnowledgeSpotlightTests {
    @Test func identifiersAndLinks() throws {
        let identifier = KnowledgeSpotlightID.make(familyID: "fam1", documentID: "doc9")
        let url = try #require(KnowledgeSpotlightID.url(for: identifier))
        #expect(url.absoluteString == "ohana://f/fam1/knowledge/doc9")
        let parsed = try #require(AppRoute.parse(webPath: "/" + (url.host() ?? "") + url.path(percentEncoded: false)))
        #expect(parsed.familyID == "fam1" && parsed.route == .knowledgeDocument(id: "doc9"))
        #expect(
            KnowledgeSpotlightID.parse("recipe/fam1/doc9") == nil
                && KnowledgeSpotlightID.parse("knowledge/fam1/") == nil)
        #expect(RecipeSpotlightID.url(for: identifier) == nil)
    }

    @Test func whatADocumentSays() throws {
        let json = """
            {"id": "doc9", "name": "2026_Stundenplan.pdf", "tags": ["Schule", "Mia"],
             "summary": " Der Stundenplan der 3b. ",
             "keywords": ["Unterricht", "Schule"], "person": {"id": "p", "name": "Mia"}, "nodeId": "n1"}
            """
        let document = try JSONDecoder().decode(KnowledgeDocumentSummary.self, from: Data(json.utf8))
        #expect(document.nodeId == "n1")
        let entry = KnowledgeSpotlightEntry(document: document, familyID: "fam1", familyName: "Krug")
        #expect(entry.title == "2026_Stundenplan" && entry.summary == "Der Stundenplan der 3b.")
        #expect(entry.keywords == ["Unterricht", "Schule", "Mia", "Krug"])
        #expect(entry.item.uniqueIdentifier == "knowledge/fam1/doc9" && entry.item.domainIdentifier == "knowledge/fam1")
        #expect(entry.item.attributeSet.contentDescription == "Der Stundenplan der 3b.")
    }

    @Test func whatIsLeftOutIsNotIndexed() throws {
        let json = ["ready", "excluded", "missing", "pending"].map {
            #"{"id": "\#($0)", "name": "a.pdf", "status": "\#($0)"}"#
        }
        let documents = try JSONDecoder().decode(
            [KnowledgeDocumentSummary].self, from: Data("[\(json.joined(separator: ","))]".utf8))
        let entries = KnowledgeSpotlightEntry.entries(documents, familyID: "f", familyName: "Krug")
        #expect(entries.map(\.documentID) == ["ready", "pending"])
    }

    @Test func indexesAgainWhenTheFilesChanged() {
        let now = Date()
        let mark = KnowledgeSpotlightMark(anchor: "a1", date: now)
        #expect(KnowledgeSpotlightMark.isDue(nil, anchor: "a1", now: now))
        #expect(!KnowledgeSpotlightMark.isDue(mark, anchor: "a1", now: now.addingTimeInterval(60)))
        // A document left out a minute ago.
        #expect(KnowledgeSpotlightMark.isDue(mark, anchor: "a2", now: now.addingTimeInterval(60)))
        // Offline, or a server without files: by the clock.
        #expect(!KnowledgeSpotlightMark.isDue(mark, anchor: nil, now: now.addingTimeInterval(60)))
        #expect(KnowledgeSpotlightMark.isDue(mark, anchor: "a1", now: now.addingTimeInterval(3601)))
    }
}
