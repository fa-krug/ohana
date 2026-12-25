import Foundation
#if os(macOS)
import AppKit
#endif
import Testing
@testable import Ohana

/// Reading the texts the server asks for, scans on their way, and originals kept on the device.
@MainActor
struct FilesReaderTests {
    private static let textLine = "PUT /knowledge/files/items/n1/text"

    private func reader(_ device: ImportDevice) throws -> FilesReader { try device.parts().reader }

    @Test func readsWhatNoDeviceHasRead() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        device.server.add("Brief.txt", "Hallo")
        device.server.add("Archiv.zip", "PK")
        device.server.add("Kaputt.pdf", "no PDF")
        let reader = try reader(device)
        #expect(await reader.run { false } == .done)
        #expect(device.server.file("Brief.txt")?.pages == ["Hallo"])
        let sent = try #require(device.server.requests(Self.textLine).first).json
        #expect(sent["reader"] as? Int == 1 && sent["hash"] as? String == ImportServer.sha(Data("Hallo".utf8)))
        #expect(sent["reread"] == nil && sent["scansChecked"] == nil)
        #expect(device.server.requests("GET /knowledge/files/unread").first?.query["reader"] == "2")
        // Not loaded at all, and loaded once; neither can be read, so their names stand for their text.
        #expect(reader.unreadable == ["Archiv.zip": .format, "Kaputt.pdf": .failed])
        #expect(device.server.lines("GET /knowledge/files/items/n2/content").isEmpty)
        #expect(device.server.file("Archiv.zip")?.pages == ["Archiv.zip\nArchiv"])
        #expect(device.server.file("Kaputt.pdf")?.pages == ["Kaputt.pdf\nKaputt"])
        #expect(device.server.file("Kaputt.pdf")?.checked == true)
        let again = try self.reader(device)
        _ = await again.run { false }
        #expect(device.server.lines("GET /knowledge/files/items/n3/content").count == 1)
        #expect(again.unreadable.isEmpty)
    }

    @Test func aFileNoDeviceReadsIsFoundByItsNameAndTags() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        device.server.add("Einkommen_Anna-final.numbers", "PK", tags: ["Steuer", "2026"])
        // A Word file: a Mac reads it, so an iPhone leaves it to one.
        device.server.add("Brief.docx", "PK")
        let reader = try reader(device)
        _ = await reader.run { false }
        #expect(device.server.file("Einkommen_Anna-final.numbers")?.pages
            == ["Einkommen_Anna-final.numbers\nEinkommen Anna final\nSteuer, 2026"])
        #if os(macOS)
        #expect(device.server.file("Brief.docx")?.pages != nil)
        #else
        #expect(device.server.file("Brief.docx")?.pages == nil)
        #endif
        #expect(KnowledgeNameText.pages(path: "Versicherung/Police.key", tags: ["Auto", "Allianz"])
            == ["Police.key\nPolice\nVersicherung\nAuto, Allianz"])
        #expect(KnowledgeNameText.stands(for: .failed, path: "Brief.docx"))
        #expect(!KnowledgeNameText.stands(for: .format, path: "Brief.docx"))
        #expect(KnowledgeNameText.stands(for: .format, path: "Plan.xlsx"))
    }

    @Test func aWordFileAnIPhoneNamedIsReadByAMac() async throws {
        // What an iPhone does with a file a Mac reads: its name for now, marked, where the server keeps them apart.
        #expect(KnowledgeNameText.use(for: .format, path: "Brief.docx", marks: true) == .untilRead)
        #expect(KnowledgeNameText.use(for: .format, path: "Brief.docx", marks: false) == nil)
        #expect(KnowledgeNameText.use(for: .format, path: "Plan.xlsx", marks: true) == .final)
        #expect(KnowledgeNameText.use(for: .failed, path: "Brief.docx", marks: true) == .final)
        #if os(macOS)
        #expect(KnowledgeNameText.readsBeyondOthers == ["doc", "docx", "odt", "rtf"])
        // The Mac is offered the file again and its text takes the name's place.
        let device = try ImportDevice()
        defer { device.clean() }
        let words = NSAttributedString(string: "Sehr geehrte Damen und Herren")
        let docx = try words.data(from: NSRange(location: 0, length: words.length),
                                  documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        device.server.addByName("Brief.docx", docx, pages: ["Brief.docx\nBrief\nBriefe"])
        let reader = try reader(device)
        _ = await reader.run { false }
        #expect(device.server.requests("GET /knowledge/files/unread").first?.query["reads"] == "doc,docx,odt,rtf")
        let file = try #require(device.server.file("Brief.docx"))
        #expect(file.pages?.first?.contains("Sehr geehrte Damen und Herren") == true && !file.byName)
        #endif
    }

    @Test func onAConnectionWithLimitsNothingIsLoaded() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        device.server.add("Brief.txt", "Hallo")
        device.server.add("Long.txt", String(repeating: "x", count: 100))
        let reader = try reader(device)
        reader.downloads = { .none }
        #expect(await reader.run { false } == .done)
        #expect(device.server.requests.isEmpty)
        reader.downloads = { KnowledgeDownloads(allowed: true, budget: 50) }
        _ = await reader.run { false }
        #expect(device.server.file("Brief.txt")?.pages != nil && device.server.file("Long.txt")?.pages == nil)
    }

    @Test func pausesForAnImportAndWaitsOffline() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        device.server.add("Brief.txt", "Hallo")
        let reader = try reader(device)
        #expect(await reader.run { true } == .later)
        #expect(device.server.file("Brief.txt")?.pages == nil)
        device.server.offline = true
        #expect(await reader.run { false }.isOutage)
    }

    @Test func anOlderServerAskingForPagesIsLeftAloneUntilTheFamilyAllowsThem() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let jpeg = try #require(KnowledgeOCR.jpeg(LetterFilingTests.image(), quality: 0.8))
        device.server.addByName("Bild.jpg", jpeg, pages: [])
        device.server.always("/knowledge/status", #"{"scans":true,"aiScans":true}"#)
        // As an older server does while the pages' pictures are missing.
        device.server.always("/knowledge/files/unread", """
        {"items":[{"id":"n1","parentId":"r0","kind":"file","name":"Bild.jpg","path":"Bild.jpg",
          "hash":"\(ImportServer.sha(jpeg))","size":\(jpeg.count),"mtime":1,"tags":[],"trashed":false,"isNew":false,
          "canEdit":true,"version":"1"}]}
        """)
        _ = await (try reader(device)).run { false }
        _ = await (try reader(device)).run { false }
        #expect(device.server.requests(Self.textLine).count == 1)
        #expect(device.server.lines("PUT /knowledge/documents").isEmpty && device.server.lines("PATCH").isEmpty)
        // The server knows of the consent, and it was given: read again, with the pictures.
        device.server.always("/knowledge/status",
                             #"{"scans":true,"aiConsent":{"needed":false,"allowed":true,"host":"ai.example"}}"#)
        _ = await (try reader(device)).run { false }
        #expect(device.server.requests(Self.textLine).count > 1)
    }

    @Test func pagePicturesFollowAndAreOnlyThenChecked() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let id = device.server.add("Scan.pdf", "pdf")
        let hash = ImportServer.sha(Data("pdf".utf8))
        let sender = FilesTextSender(api: device.server.familyAPI, files: device.server.filesAPI)
        let pictures = [KnowledgeText.PageScan(page: 1, jpeg: Data([1])), .init(page: 2, jpeg: Data([2]))]
        let text = FilesReadText(pages: ["a", "b"], scans: pictures, reader: 2, checkedScans: true)
        let second = "PUT /knowledge/documents/d-\(id)/pages/2/scan"
        device.server.answer(second, 503)
        await #expect(throws: APIError.self) { try await sender.send(text, for: id, hash: hash) }
        // An outage in between: the server still asks for the file.
        #expect(device.server.file("Scan.pdf")?.checked == false)
        #expect(try await sender.send(text, for: id, hash: hash))
        #expect(device.server.file("Scan.pdf")?.checked == true)
        #expect(device.server.requests(second).last?.query["hash"] == hash)
        // Refused: not asked for again and again, but not said to be checked either.
        device.server.answer(second, 409)
        #expect(try await !sender.send(text, for: id, hash: hash))
    }

    @Test func readAgainAndReadAll() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let id = device.server.add("Brief.txt", "Hallo")
        device.server.add("Zwei.txt", "Welt")
        let reader = try reader(device)
        #expect(try await reader.reread(id, assistant: false) == .sent)
        #expect(device.server.requests(Self.textLine).last?.json["reread"] as? Bool == true)
        // *Read All* survives an outage and a relaunch.
        try await reader.readAll()
        #expect(reader.againLeft == 2 && reader.againTotal == 2)
        device.server.offline = true
        _ = await reader.run { false }
        device.server.offline = false
        let again = try self.reader(device)
        #expect(await again.run { false } == .done)
        #expect(again.againLeft == 0)
        let texts = device.server.requests.filter { $0.line.hasSuffix("/text") && $0.json["reread"] as? Bool == true }
        #expect(texts.count == 3)
    }

    // MARK: Scans

    private func scan(_ name: String = "Brief.pdf", pages: [String] = ["Hallo"]) -> ScanToSend {
        ScanToSend(pdf: Data("pdf \(name)".utf8), name: name, tags: ["Schule"], pages: pages)
    }

    @Test func aScanGoesToTheServerWithItsText() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let scans = try device.parts().scans
        try await scans.add(scan())
        try await scans.add(scan("Leer.pdf", pages: ["", ""]))
        #expect(await scans.flush() == .done)
        let stored = try #require(device.server.file("Brief.pdf"))
        #expect(stored.tags == ["Schule"] && stored.pages == ["Hallo"] && !stored.isNew)
        // A member's name among them (whose letter it is) makes them its person on a newer server.
        let sent = try #require(device.server.requests("PUT /knowledge/files/upload").first)
        #expect(sent.query["finderTags"] == #"["Schule"]"# && sent.query["tags"] == #"["Schule"]"#)
        // Without any text a device reads it from the server.
        #expect(device.server.file("Leer.pdf") != nil && device.server.file("Leer.pdf")?.pages == nil)
        #expect(scans.waiting.isEmpty)
    }

    @Test func offlineAScanWaitsAndIsNeverLost() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let scans = try device.parts().scans
        device.server.offline = true
        try await scans.add(scan())
        #expect(await scans.flush().isOutage)
        #expect(scans.waiting.map(\.name) == ["Brief.pdf"] && scans.outage != nil)
        // The app quit, and later there is a connection; the text fails at first.
        device.server.offline = false
        device.server.answer("PUT /knowledge/files/items/n1/text", 503)
        let again = try device.parts().scans
        #expect(await again.flush().isOutage)
        #expect(again.waiting.count == 1 && device.server.files.count == 1)
        let last = try device.parts().scans
        #expect(await last.flush() == .done && last.outage == nil)
        #expect(device.server.files.count == 1 && device.server.file("Brief.pdf")?.pages == ["Hallo"])
        #expect(
            try await ScanOutbox(files: device.server.filesAPI, directory: device.base.appending(path: "scans"))
                .countAfterLoading() == 0)
    }

    @Test func aRefusedScanStaysUntilItsAskedFor() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let scans = try device.parts().scans
        device.server.answer("PUT /knowledge/files/upload", 400, #"{"error":"Bad name"}"#)
        try await scans.add(scan())
        try await scans.add(scan("Zweiter.pdf"))
        #expect(await scans.flush() == .done)
        let reason = FilesError.http(status: 400, message: nil).errorDescription
        #expect(scans.refused.map(\.error) == [reason] && device.server.files.map(\.path) == ["Zweiter.pdf"])
        _ = await scans.flush()
        #expect(scans.waiting.count == 1)
        _ = await scans.flush(retry: true)
        #expect(scans.waiting.isEmpty && device.server.file("Brief.pdf") != nil)
    }

    @Test func scansAreFiledWithoutAFolder() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let parts = try device.parts()
        var sent: [ScanToSend] = []
        let knowledge = ScanKnowledge(
            state: { .none }, enqueue: { _, _ in }, tags: { ["Schule"] },
            send: { sent.append($0) })
        let filing = ScanFiling(
            kind: .letter, settings: ScanFilingSettings(defaults: device.defaults),
            knowledge: knowledge)
        #expect(filing.folder == .server && !filing.needsFolder && filing.inKnowledge)
        #expect(await filing.existingTags() == ["Schule"])
        filing.editName("2026-11-13 Anna Brief.pdf")
        filing.addTag("Schule")
        let name = try await filing.save([
            ScanPage(
                image: LetterFilingTests.image(),
                lines: [
                    ScanLine(text: "Hallo", box: CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.05))
                ])
        ])
        #expect(name == "2026-11-13_Anna_Brief.pdf")
        let scan = try #require(sent.first)
        #expect(scan.name == name && scan.tags == ["Schule"] && scan.pages == ["Hallo"])
        #expect(scan.pdf.starts(with: Data("%PDF".utf8)))
        #expect(parts.scans.waiting.isEmpty)
    }

    /// A letter's review whose scans go into the family's files, with these members.
    private func review(_ device: ImportDevice, tags: [String], names: [String],
                        send: @escaping (ScanToSend) -> Void = { _ in }) async -> LetterReview {
        let settings = ScanFilingSettings(defaults: device.defaults)
        settings.remember(tags: tags)
        let members = names.enumerated().map { KnowledgeMember(id: "m\($0)", name: $1, color: nil, photo: nil) }
        let review = LetterReview(
            images: [LetterFilingTests.image()], settings: settings,
            knowledge: ScanKnowledge(state: { .none }, enqueue: { _, _ in }, send: { send($0) }, members: { members }))
        review.people = names
        await review.filing.loadMembers()
        return review
    }

    @Test func aScanSuggestsPeopleInsteadOfTheirTags() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        var sent: [ScanToSend] = []
        let review = await review(device, tags: ["Michi", "Arzt", "Mia"], names: ["Michael Krug", "Mia"]) {
            sent.append($0)
        }
        let filing = review.filing
        // The heuristic: everyone mentioned; the server's person wins alone.
        review.apply(LetterSuggestion(title: "Befund", tags: ["Arzt", "Michi", "Mia"]), from: .heuristic)
        #expect(filing.tags == ["Arzt"] && filing.people == ["m0", "m1"])
        review.apply(LetterSuggestion(person: "Michael Krug"), from: .server)
        #expect(filing.tags == ["Arzt"] && filing.people == ["m0"])
        #expect(filing.name.contains("Michi"))
        #expect(filing.recentTags.isEmpty)
        // Sent by name, which the server makes a person; only tags are remembered as tags.
        _ = try await filing.save([])
        #expect(sent.first?.tags == ["Michael Krug", "Arzt"] && sent.first?.peopleChosen == true)
        #expect(filing.settings.knownTags == ["Arzt", "Michi", "Mia"])
    }

    @Test func nobodyTickedIsAChoiceToo() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        var sent: [ScanToSend] = []
        let filing = await review(device, tags: [], names: ["Mia"]) { sent.append($0) }.filing
        filing.suggest(name: "Brief", tags: [], people: ["Mia"])
        filing.togglePerson("m0")
        _ = try await filing.save([])
        let scan = try #require(sent.first)
        #expect(scan.tags.isEmpty && scan.peopleChosen)
        // Also after waiting on the disk.
        try await device.parts().scans.add(scan)
        #expect(await (try device.parts().scans).flush() == .done)
        let upload = try #require(device.server.requests("PUT /knowledge/files/upload").first)
        #expect(upload.query["peopleEdited"] == "1" && upload.query["finderTags"] == nil)
        // Without the members to pick from nothing was chosen.
        try await device.parts().scans.add(self.scan("Zweiter.pdf"))
        #expect(await (try device.parts().scans).flush() == .done)
        #expect(device.server.requests("PUT /knowledge/files/upload").last?.query["peopleEdited"] == nil)
    }

    @Test func pickedPeopleStay() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let filing = await review(device, tags: ["Arzt"], names: ["Michael Krug", "Mia"]).filing
        // A member's very name typed as a tag picks them.
        filing.addTag("mia")
        #expect(filing.people == ["m1"] && filing.tags.isEmpty && !filing.tagsEdited)
        filing.suggest(tags: ["Arzt"], people: ["Michael Krug"])
        #expect(filing.people == ["m1"] && filing.tags == ["Arzt"])
        filing.togglePerson("m1")
        #expect(filing.people.isEmpty)
    }

    @Test func aSuggestionWaitsForTheMembers() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let mia = KnowledgeMember(id: "m1", name: "Mia", color: nil, photo: nil)
        let filing = ScanFiling(
            kind: .receipt, settings: ScanFilingSettings(defaults: device.defaults),
            knowledge: ScanKnowledge(state: { .none }, enqueue: { _, _ in }, send: { _ in }, members: { [mia] }))
        filing.suggest(tags: ["Mia", "Auto"])
        #expect(filing.tags == ["Mia", "Auto"] && filing.people.isEmpty)
        await filing.loadMembers()
        #expect(filing.tags == ["Auto"] && filing.people == ["m1"])
        // Without the family's files a scan has only tags.
        let folder = ScanFiling(kind: .receipt, settings: ScanFilingSettings(defaults: device.defaults))
        folder.suggest(tags: ["Mia"], people: ["Mia"])
        await folder.loadMembers()
        #expect(folder.tags == ["Mia"] && folder.members.isEmpty && folder.people.isEmpty)
    }

    // MARK: Originals

    @Test func originalsAreKeptByTheirContents() async throws {
        let device = try ImportDevice()
        defer { device.clean() }
        let id = device.server.add("Brief.txt", "Hallo"), hash = ImportServer.sha(Data("Hallo".utf8))
        let cache = FilesCache(directory: device.base.appending(path: "cache"), maxBytes: 12)
        let files = device.server.filesAPI
        let first = try await cache.copy(of: id, hash: hash, name: "Brief.txt", files: files)
        #expect(first.url.lastPathComponent == "Brief.txt")
        #expect(try String(contentsOf: first.url, encoding: .utf8) == "Hallo")
        first.discard()
        device.server.offline = true
        // Kept: no connection needed. Another one: said clearly.
        try await cache.copy(of: id, hash: hash, name: "Brief.txt", files: files).discard()
        await #expect(throws: KnowledgeOriginalError.notLoaded) {
            try await cache.copy(of: "n9", hash: "ab", name: "x", files: files)
        }
        device.server.offline = false
        await #expect(throws: KnowledgeOriginalError.gone) {
            try await cache.copy(of: "n9", hash: "ab", name: "x", files: files)
        }
        // Over the limit the one used longest ago goes.
        let other = device.server.add("Zwei.txt", "0123456789")
        try await Task.sleep(for: .milliseconds(20))
        try await cache.copy(of: other, hash: "", name: "Zwei.txt", files: files).discard()
        #expect(cache.file(hash) == nil && cache.file(ImportServer.sha(Data("0123456789".utf8))) != nil)
        cache.clear()
        #expect(!FileManager.default.fileExists(atPath: cache.directory.path))
    }
}

extension ScanOutbox {
    func countAfterLoading() async -> Int {
        await load()
        return waiting.count
    }
}
