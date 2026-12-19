import Foundation
import Testing
@testable import Ohana

private func document(_ json: String) throws -> KnowledgeDocumentSummary {
    try JSONDecoder().decode(KnowledgeDocumentSummary.self, from: Data(json.utf8))
}

/// Editing a document (its name, people and tags) and the family's tags in the settings.
@MainActor
struct KnowledgeEditTests {
    // MARK: Whose it is

    @Test func peopleAsANewerServerSendsThem() throws {
        let doc = try document("""
        {"id": "d1", "person": {"id": "u1", "name": "Anna", "account": true},
         "people": [{"id": "u1", "name": "Anna", "account": true}, {"id": "p2", "name": "Ben", "account": false}],
         "peopleEdited": true}
        """)
        #expect(doc.people.map(\.id) == ["u1", "p2"])
        #expect(doc.person == KnowledgePerson(id: "u1", name: "Anna", account: true))
        #expect(doc.peopleEdited)
    }

    @Test func peopleFromAnOlderServer() throws {
        let one = try document(#"{"id": "d1", "person": {"id": "u1", "name": "Anna"}}"#)
        #expect(one.people == [KnowledgePerson(id: "u1", name: "Anna")])
        #expect(!one.peopleEdited)
        let none = try document(#"{"id": "d2", "person": null}"#)
        #expect(none.people.isEmpty && none.person == nil)
        // No one's, said by a newer server.
        let cleared = try document(#"{"id": "d3", "person": null, "people": [], "peopleEdited": true}"#)
        #expect(cleared.people.isEmpty && cleared.person == nil && cleared.peopleEdited)
    }

    @Test func peopleArePickedInOrder() {
        #expect(KnowledgePeoplePick.toggled("a", in: []) == ["a"])
        #expect(KnowledgePeoplePick.toggled("b", in: ["c", "a"]) == ["c", "a", "b"])
        #expect(KnowledgePeoplePick.toggled("a", in: ["c", "a", "b"]) == ["c", "b"])
    }

    @Test func rowsNameEveryone() throws {
        let doc = try document("""
        {"id": "d1", "path": "Zeugnis.pdf", "tags": ["Anna", "Schule", "Ben", "Zeugnis"],
         "people": [{"id": "u1", "name": "Anna"}, {"id": "p2", "name": "Ben"}]}
        """)
        let members = [KnowledgeMember(id: "u1", name: "Anna Krug", color: nil, photo: nil),
                       KnowledgeMember(id: "p2", name: "Ben", color: nil, photo: nil)]
        // Neither one's tag in the line: the row shows them.
        #expect(KnowledgeWording.context(doc, members: members) == "Schule · Zeugnis")
        let names = KnowledgeWording.peopleNames(doc.people, members: members)
        #expect(names.hasPrefix("Anna Krug") && names.hasSuffix("Ben"))
    }

    // MARK: What the editor sends

    private static let onServer = """
    {"id": "d1", "name": "Police.pdf", "path": "Auto/Police.pdf", "tags": ["Auto", "Versicherung"],
     "nodeId": "n1", "people": [{"id": "u1", "name": "Anna"}]}
    """

    @Test func unchangedSendsNothing() throws {
        let doc = try document(Self.onServer)
        let same = KnowledgeDocumentChanges(doc, name: "Police.pdf", people: ["u1"], tags: ["Auto", "Versicherung", ""],
                                            file: true)
        #expect(same.isEmpty)
        // The extension left out is kept; a blank name is no rename.
        #expect(KnowledgeDocumentChanges(doc, name: " Police ", people: ["u1"], tags: doc.tags, file: true).isEmpty)
        #expect(KnowledgeDocumentChanges(doc, name: "  ", people: ["u1"], tags: doc.tags, file: true).isEmpty)
    }

    @Test func onlyWhatChanged() throws {
        let doc = try document(Self.onServer)
        let people = KnowledgeDocumentChanges(doc, name: "Police.pdf", people: ["p2", "u1"], tags: doc.tags, file: true)
        #expect(people == KnowledgeDocumentChanges(people: ["p2", "u1"]))
        let none = KnowledgeDocumentChanges(doc, name: "Police.pdf", people: [], tags: doc.tags, file: true)
        #expect(none == KnowledgeDocumentChanges(people: []))
        let renamed = KnowledgeDocumentChanges(doc, name: "Kfz 2026", people: ["u1"], tags: doc.tags, file: true)
        #expect(renamed == KnowledgeDocumentChanges(file: FilesPatch(name: "Kfz 2026.pdf")))
        // What is still in the tag field counts.
        let tagged = KnowledgeDocumentChanges(
            doc, name: "Police.pdf", people: ["u1"], tags: ["Auto", " Golf "], file: true)
        #expect(tagged == KnowledgeDocumentChanges(file: FilesPatch(tags: ["Auto", "Golf"])))
        let all = KnowledgeDocumentChanges(doc, name: "Kfz.pdf", people: ["u1", "p2"], tags: [], file: true)
        #expect(all == KnowledgeDocumentChanges(people: ["u1", "p2"], file: FilesPatch(name: "Kfz.pdf", tags: [])))
    }

    @Test func aLinkedFoldersDocumentOnlyGetsItsPeople() throws {
        let doc = try document(#"{"id": "d2", "name": "Brief.pdf", "tags": ["Post"]}"#)
        let changes = KnowledgeDocumentChanges(doc, name: "Anders.pdf", people: ["u1"], tags: [], file: false)
        #expect(changes == KnowledgeDocumentChanges(people: ["u1"]))
    }

    // MARK: The family's tags

    @Test func aTagChangesAnswer() throws {
        let answer = try JSONDecoder().decode(KnowledgeTagsChange.self, from: Data("""
        {"tags": [{"tag": "Kfz", "count": 3}, {"tag": "Schule", "count": 1}], "changed": 2, "kept": 1}
        """.utf8))
        #expect(answer == KnowledgeTagsChange(tags: [.init(tag: "Kfz", count: 3), .init(tag: "Schule", count: 1)],
                                              changed: 2, kept: 1))
        let lean = try JSONDecoder().decode(KnowledgeTagsChange.self, from: Data(#"{"tags": []}"#.utf8))
        #expect(lean.changed == 0 && lean.kept == 0 && lean.tags.isEmpty)
    }

    @Test func renamingATag() {
        #expect(KnowledgeTagRename.target(" Kfz ", from: "Auto") == "Kfz")
        #expect(KnowledgeTagRename.target("auto", from: "Auto") == "auto")
        #expect(KnowledgeTagRename.target("Auto", from: "Auto") == nil)
        #expect(KnowledgeTagRename.target("   ", from: "Auto") == nil)
        let long = String(repeating: "x", count: KnowledgeLimits.maxTagLength + 1)
        #expect(KnowledgeTagRename.target(long, from: "Auto") == nil)
    }

    @Test func aTagAddedAnswer() throws {
        // POST /knowledge/tags: the list with the new tag, which no file has yet.
        let answer = try JSONDecoder().decode(KnowledgeTagsChange.self, from: Data("""
        {"tags": [{"tag": "Auto", "count": 2}, {"tag": "Kfz", "count": 0}]}
        """.utf8))
        #expect(answer == KnowledgeTagsChange(tags: [.init(tag: "Auto", count: 2), .init(tag: "Kfz", count: 0)]))
        #expect(answer.changed == 0 && answer.kept == 0)
        let listed = try JSONDecoder().decode(KnowledgeTagsResponse.self,
                                              from: Data(#"{"tags": [{"tag": "Kfz", "count": 0}]}"#.utf8))
        #expect(listed.tags == [.init(tag: "Kfz", count: 0)])
    }

    @Test func addingATag() {
        #expect(KnowledgeTagAdd.target(" Kfz ", existing: ["Auto"]) == "Kfz")
        #expect(KnowledgeTagAdd.target("kfz", existing: ["Kfz"]) == "kfz")
        #expect(KnowledgeTagAdd.target("Kfz", existing: ["Auto", "Kfz"]) == nil)
        #expect(KnowledgeTagAdd.target("  ", existing: []) == nil)
        let long = String(repeating: "x", count: KnowledgeLimits.maxTagLength + 1)
        #expect(KnowledgeTagAdd.target(long, existing: []) == nil)
        let longest = String(repeating: "x", count: KnowledgeLimits.maxTagLength)
        #expect(KnowledgeTagAdd.target(longest, existing: []) == longest)
    }

    @Test func removingATagNoFileHas() {
        #expect(KnowledgeTagRemoval(count: 0) == .unused)
        #expect(KnowledgeTagRemoval(count: 1) == .fromFiles(1))
        #expect(KnowledgeTagRemoval(count: 12) == .fromFiles(12))
    }

    @Test func theAssistantChangingTags() {
        func call(_ ops: [[String: JSONValue]]) -> AssistantToolCall {
            AssistantToolCall(id: "t", name: "change_knowledge_files", args: ["ops": .array(ops.map { .object($0) })],
                              status: "ok", summary: nil, result: nil, interrupted: false)
        }
        let tags = call([
            ["op": .string("add_tag"), "tag": .string("Kfz")],
            ["op": .string("rename_tag"), "from": .string("Auto"), "to": .string("Kfz")],
            ["op": .string("remove_tag"), "tag": .string("Alt")]
        ])
        #expect(AssistantToolLabels.label(tags) == "Changing the family’s tags")
        #expect(AssistantToolLabels.detail(tags).hasSuffix("Add “Kfz”, “Auto” → “Kfz” …"))
        #expect(AssistantToolLabels.detail(call([["op": .string("remove_tag"), "tag": .string("Alt")]]))
            .hasSuffix("Remove “Alt”"))
        // With a file's op too, it's filing; only the tags are named.
        let mixed = call([["op": .string("trash"), "item": .string("n1")],
                          ["op": .string("rename_tag"), "tag": .string("Auto"), "name": .string("Kfz")]])
        #expect(AssistantToolLabels.label(mixed) == "Filing the family’s files")
        #expect(AssistantToolLabels.detail(mixed).hasSuffix("“Auto” → “Kfz”"))
        #expect(AssistantToolLabels.label(call([])) == "Filing the family’s files")
        // Undoing such a change reloads the knowledge screens.
        #expect(AssistantChangeAreas.areas(path: "/knowledge/tags/remove") == [.knowledge])
    }

    @Test func theTagsPage() {
        #expect(FamilySettingsPageView.page(for: .settings(.knowledgeTags)) == .knowledgeTags)
        #expect(AppRoute.settings(.knowledgeTags).module == .settings)
        #expect(AppRoute.settings(.knowledgeTags).requiredModule == .knowledge)
    }
}
