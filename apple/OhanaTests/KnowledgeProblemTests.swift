import Foundation
import Testing
@testable import Ohana

/// What the server says went wrong, in the app's words: the backup, the documents, the files.
@MainActor
struct KnowledgeProblemTests {
    private static let english = Locale(identifier: "en_US")
    private static let german = Locale(identifier: "de_DE")

    private func decode<T: Decodable>(_ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func backup(_ problem: String?, error: String? = "Old words") throws -> KnowledgeStatusInfo.Backup {
        let error = error.map { "\"\($0)\"" } ?? "null"
        let more = problem.map { ", \"problem\": \($0)" } ?? ""
        return try decode(#"{"configured": true, "pending": 2, "error": \#(error)\#(more)}"#)
    }

    /// Both languages, for a problem as the server sends it.
    private func told(_ problem: String?, error: String? = "Old words") throws -> [String?] {
        let backup = try backup(problem, error: error)
        return [backup.trouble(in: Self.english), backup.trouble(in: Self.german)]
    }

    @Test func saysWhatIsWrongWithTheBackup() throws {
        #expect(try told(#"{"code": "not_set_up"}"#) == [
            "The backup isn’t set up correctly. The server’s log says why.",
            "Das Backup ist nicht richtig eingerichtet. Den Grund nennt das Protokoll des Servers."
        ])
        #expect(try told(#"{"code": "disk_full"}"#) == [
            "Your Ohana server has no space left.", "Auf deinem Ohana-Server ist kein Platz mehr."
        ])
        #expect(try told(#"{"code": "unreachable"}"#) == [
            "The backup storage can’t be reached.", "Der Backup-Speicher ist nicht erreichbar."
        ])
        #expect(try told(#"{"code": "refused", "status": 403}"#) == [
            "The backup storage refused it (403).", "Der Backup-Speicher hat es abgelehnt (403)."
        ])
        for code in ["bad_answer", "media_empty", "failed"] {
            let texts = try told(#"{"code": "\#(code)"}"#)
            #expect(texts[0] != "Old words" && texts[1] != "Old words" && texts[0] != texts[1])
        }
    }

    @Test func countsWhatIsMissing() throws {
        #expect(try told(#"{"code": "unreadable", "files": 1}"#) == [
            "1 file couldn’t be backed up.", "1 Datei konnte nicht gesichert werden."
        ])
        #expect(try told(#"{"code": "unreadable", "files": 3}"#) == [
            "3 files couldn’t be backed up.", "3 Dateien konnten nicht gesichert werden."
        ])
        func missing(_ documents: Int, _ photos: Int, _ unmounted: Bool = false) throws -> [String?] {
            try told("""
                {"code": "missing", "documents": \(documents), "photos": \(photos), "unmounted": \(unmounted)}
                """)
        }
        #expect(try missing(1, 0) == ["1 document is missing on the server.", "1 Dokument fehlt auf dem Server."])
        #expect(try missing(0, 2) == ["2 photos are missing on the server.", "2 Fotos fehlen auf dem Server."])
        #expect(try missing(1, 2) == [
            "1 document and 2 photos are missing on the server.", "1 Dokument und 2 Fotos fehlen auf dem Server."
        ])
        #expect(try missing(5, 0, true) == [
            "5 documents are missing on the server. The documents’ folder is empty. Is its disk connected?",
            "5 Dokumente fehlen auf dem Server. Der Ordner der Dokumente ist leer. Ist das Laufwerk verbunden?"
        ])
        // The backup itself went through.
        #expect(try backup(#"{"code": "missing", "documents": 1}"#).isIncomplete)
        #expect(try !backup(#"{"code": "failed"}"#).isIncomplete && !backup(nil).isIncomplete)
    }

    @Test func keepsTheServersWordsForWhatItDoesNotKnow() throws {
        let old = ["Old words", "Old words"]
        // An older server, a newer one, and one that leaves a number out.
        #expect(try told(nil) == old && told("null") == old)
        #expect(try told(#"{"code": "eaten_by_mice", "mice": 3}"#) == old)
        #expect(try told(#"{"code": "refused"}"#) == old && told(#"{"code": "missing"}"#) == old)
        #expect(try told(nil, error: nil) == [nil, nil])
    }

    @Test func saysWhyADocumentHasNoSummary() throws {
        let document: KnowledgeDocumentSummary = try decode("""
            {"id": "d", "status": "failed", "error": "Old", "problem": {"code": "timeout"}, "cardStatus": "failed",
             "cardError": "Old", "cardProblem": {"code": "ai_refused", "detail": "401 Incorrect API key"}}
            """)
        #expect(KnowledgeWording.failure(document) == "Its text couldn’t be indexed. It took too long.")
        func reason(_ problem: KnowledgeProblem?, _ error: String? = "Old") -> [String?] {
            [Self.english, Self.german].map { KnowledgeProblem.reason(problem, error, in: $0) }
        }
        #expect(reason(document.cardProblem) == [
            "The AI provider answered: 401 Incorrect API key", "Der KI-Anbieter antwortete: 401 Incorrect API key"
        ])
        #expect(reason(.init(code: "ai_bad_answer")) == [
            "The AI’s answer couldn’t be used.", "Die Antwort der KI war nicht brauchbar."
        ])
        let codes = [
            "failed", "timeout", "interrupted", "picture_gone", "document_gone", "text_too_long", "ai_timeout",
            "ai_unreachable", "ai_empty_answer", "ai_long_answer"
        ]
        for code in codes {
            let texts = reason(.init(code: code))
            #expect(texts[0] != "Old" && texts[1] != "Old" && texts[0] != texts[1])
        }
        #expect(reason(nil) == ["Old", "Old"] && reason(.init(code: "new")) == ["Old", "Old"])
        #expect(reason(nil, nil) == [nil, nil] && reason(nil, "") == [nil, nil])
    }

    @Test func readsDocumentsOfAnOlderServer() throws {
        let document: KnowledgeDocumentSummary = try decode(#"{"id": "d", "status": "failed", "error": "Old"}"#)
        #expect(document.problem == nil && document.cardProblem == nil)
        #expect(KnowledgeWording.failure(document) == "Old")
        let scans: [KnowledgePageScanState] = try decode("""
            [{"page": 1, "status": "failed", "error": "Old"},
             {"page": 2, "status": "failed", "error": "Old", "problem": {"code": "picture_gone"}}]
            """)
        #expect(scans.map(\.problem?.code) == [nil, "picture_gone"])
    }

    @Test func filesSayItInTheAppsLanguage() {
        func text(_ status: Int, item: Bool = false) -> String? {
            let item = item ? #", "item": {"id": "n", "kind": "file", "name": "a"}"# : ""
            let body = #"{"error": "Server’s words"\#(item)}"#
            return FilesError(status: status, body: Data(body.utf8)).errorDescription
        }
        #expect(text(403) == "You can only view this family’s files.")
        #expect(text(404) == "This isn’t on the server any more.")
        #expect(text(409) == "This was changed or deleted in the meantime.")
        #expect(text(409, item: true) == "There is already something with this name.")
        for status in [400, 401, 410, 413, 422, 500, 502, 507] { #expect(text(status) != "Server’s words") }
        // Nothing of its own to say.
        #expect(text(415) == "Server’s words")
    }

    @Test func namesTheServerWouldNotTake() {
        #expect(FilesNameProblem("Police 2026.pdf") == nil && FilesNameProblem("a.b.c") == nil)
        #expect(FilesNameProblem(".geheim") == .hidden)
        #expect(FilesNameProblem("a/b") == .characters && FilesNameProblem(#"a\b"#) == .characters)
        #expect(FilesNameProblem("a\nb") == .characters)
        // 255 bytes as the server stores them: "ü" is two.
        #expect(FilesNameProblem(String(repeating: "u\u{308}", count: 127)) == nil)
        #expect(FilesNameProblem(String(repeating: "ü", count: 128)) == .tooLong)
        #expect(FilesNameProblem.hidden.localizedDescription == "A name can’t begin with a dot.")
    }

    @Test func tellsWhenSomethingWasDeleted() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func item(_ trashedAt: String) throws -> FilesItem {
            try decode(#"{"id": "n", "kind": "file", "name": "a", "trashed": true\#(trashedAt)}"#)
        }
        func told(_ seconds: TimeInterval) throws -> [String?] {
            let text = now.addingTimeInterval(-seconds)
                .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let item = try item(#", "trashedAt": "\#(text)""#)
            return [Self.english, Self.german].map { item.deletedText(now: now, in: $0) }
        }
        let day: TimeInterval = 24 * 60 * 60
        #expect(try told(3 * day) == ["Deleted 3 days ago", "Vor 3 Tagen gelöscht"])
        #expect(try told(day) == ["Deleted yesterday", "Gestern gelöscht"])
        // The server's clock is ahead.
        #expect(try told(-60) == ["Deleted now", "Jetzt gelöscht"])
        #expect(try item("").trashedAt == nil && item(#", "trashedAt": null"#).deletedText() == nil)
    }
}
