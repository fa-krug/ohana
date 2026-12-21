import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Ohana

// MARK: - Rules

nonisolated struct FilesRulesTests {
    @Test(arguments: [
        ".DS_Store", "._a.pdf", ".hidden", "~$Brief.docx", "~WRL0001.tmp", "Thumbs.db", "desktop.ini", "Icon\r",
        "Film.mov.crdownload", "Film.download", "x.part", "Brief.txt.sb-1a2b3c4d-Xy12Za"
    ])
    func staysLocal(_ name: String) { #expect(FilesIgnore.isLocal(name)) }

    @Test(arguments: ["Brief.docx", "~Entwurf.txt", "Part 1.pdf", "a.tmp", "download", "Icon", "x.sb-notes"])
    func isUploaded(_ name: String) { #expect(!FilesIgnore.isLocal(name)) }

    @Test func conflictNames() {
        let date = Date(timeIntervalSince1970: 1_797_500_000)
        let zone = TimeZone(identifier: "UTC")!
        func name(_ name: String, _ device: String = "MacBook") -> String {
            FilesConflictName.make(name, device: device, date: date, timeZone: zone)
        }
        #expect(name("Haushalt 2026.xlsx") == "Haushalt 2026 (Conflict MacBook 2026-12-17 09.33).xlsx")
        #expect(name("Notiz") == "Notiz (Conflict MacBook 2026-12-17 09.33)")
        #expect(name("a.txt", "Mia/s: Mac") == "a (Conflict Mia-s- Mac 2026-12-17 09.33).txt")
        #expect(name("a.txt", "") == "a (Conflict Ohana 2026-12-17 09.33).txt")
        // The same again: a retry finds its file.
        #expect(name("a.txt") == name("a.txt"))
        let long = name(String(repeating: "ü", count: 120) + ".pdf")
        #expect(long.utf8.count <= 255 && long.hasSuffix("(Conflict MacBook 2026-12-17 09.33).pdf"))
    }

    @Test func anchors() {
        let anchor = FilesAnchor(server: "a|b")
        #expect(FilesAnchor(anchor.data) == anchor)
        #expect(
            FilesAnchor(Data("0|a1".utf8)) == nil && FilesAnchor(Data("a1".utf8)) == nil && FilesAnchor(Data()) == nil)
    }

    @Test func tagsRoundTrip() throws {
        let data = try #require(FinderTags.tagData(["Schule", "Rot", "Blue"]))
        #expect(FinderTags.decode(data) == ["Schule", "Rot", "Blue"])
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String]
        #expect(raw == ["Schule", "Rot\n6", "Blue\n4"])
        #expect(FinderTags.tagData([]) == nil)
        // As Finder gives them, with their colors.
        let item = FilesProviderItem(
            FilesItem(id: "n", parentId: "r", kind: .file, name: "a.pdf", tags: ["Rot", "Auto"]),
            identity: FilesIdentity(rootID: "r"), rootName: "Krug")
        #expect(FilesTemplate(item).tags == ["Rot", "Auto"])
    }

    @Test func peopleShowAsTagsAfterTheTags() throws {
        let people = [
            FilesPerson(id: "u1", name: "Mia"), FilesPerson(id: "p1", name: " Jo\u{0308}rg "),
            FilesPerson(id: "p2", name: "auto"), FilesPerson(id: "p3", name: "Rot"), FilesPerson(id: "p4", name: "mia"),
            FilesPerson(id: "p5", name: " ")
        ]
        let file = FilesItem(id: "n", parentId: "r", kind: .file, name: "a.pdf", tags: ["Auto", "Rot"], people: people)
        // Trimmed and NFC; not again when a tag (or someone before) has the name, case ignored.
        #expect(file.peopleTags == ["Mia", "Jörg"] && file.finderTags == ["Auto", "Rot", "Mia", "Jörg"])
        let item = FilesProviderItem(file, identity: FilesIdentity(rootID: "r"), rootName: "Krug")
        let raw = try PropertyListSerialization.propertyList(from: try #require(item.tagData), format: nil) as? [String]
        // A tag keeps its color, a name gets none.
        #expect(raw == ["Auto", "Rot\n6", "Mia", "Jörg"])
        #expect(FinderTags.tagData([], plain: ["Rot"]).map(FinderTags.decode) == ["Rot"])
        let red = FilesItem(
            id: "n", parentId: "r", kind: .file, name: "a.pdf", people: [FilesPerson(id: "p", name: "Rot")])
        let redRaw = try PropertyListSerialization.propertyList(
            from: try #require(FilesProviderItem(red, identity: FilesIdentity(rootID: "r"), rootName: "").tagData),
            format: nil) as? [String]
        #expect(redRaw == ["Rot"])
        // An older server: only the tags.
        let older = FilesItem(id: "n", parentId: "r", kind: .file, name: "a.pdf", tags: ["Auto"])
        #expect(older.people == nil && older.finderTags == ["Auto"])
    }

    @Test func peopleDecodeWhenTheServerSendsThem() throws {
        func item(_ extra: String) throws -> FilesItem {
            try JSONDecoder().decode(
                FilesItem.self,
                from: Data(#"{"id": "n", "parentId": "r", "name": "a.pdf", "tags": ["Auto"]\#(extra)}"#.utf8))
        }
        #expect(try item("").people == nil)
        #expect(try item(#", "people": []"#).people == [])
        #expect(
            try item(#", "people": [{"id": "u1", "name": "Mia"}, {"id": "p1", "name": "Jörg"}]"#).people
                == [FilesPerson(id: "u1", name: "Mia"), FilesPerson(id: "p1", name: "Jörg")])
    }

    @Test func aPatchSendsOnlyWhatItHas() throws {
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FilesPatch(finderTags: ["Mia"])))
        #expect((sent as? [String: [String]]) == ["finderTags": ["Mia"]])
        #expect(FilesPatch().isEmpty && !FilesPatch(finderTags: []).isEmpty)
    }

    /// As fileproviderd (iOS 26.5) handed over "School" and "Red", a color tag.
    private static let systemTags = """
        YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEI\
        CVRyb290gAGvEA8LDBcYGRofJCUmLDEyMzdVJG51bGzTDQ4PEBMWV05TLmtleXNaTlMub2JqZWN0c1YkY2xhc3OiERKAAoADohQV\
        gASABYAOUXZRdBAB0g4PGx6iHB2ABoAKgA3SDg8gI6IhIoAHgAiACVZTY2hvb2wQAdInKCkqWiRjbGFzc25hbWVYJGNsYXNzZXNX\
        TlNBcnJheaIpK1hOU09iamVjdNIODy0joi4vgAuADIAJU1JlZBAG0icoNDVeTlNNdXRhYmxlQXJyYXmjNikrXk5TTXV0YWJsZUFy\
        cmF50icoODlcTlNEaWN0aW9uYXJ5ojorXE5TRGljdGlvbmFyeQAIABEAGgAkACkAMgA3AEkATABRAFMAZQBrAHIAegCFAIwAjwCR\
        AJMAlgCYAJoAnACeAKAAogCnAKoArACuALAAtQC4ALoAvAC+AMUAxwDMANcA4ADoAOsA9AD5APwA/gEAAQIBBgEIAQ0BHAEgAS8B\
        NAFBAUQAAAAAAAACAQAAAAAAAAA7AAAAAAAAAAAAAAAAAAABUQ==
        """

    @Test func tagsAsTheSystemHandsThemOver() throws {
        let data = try #require(Data(base64Encoded: Self.systemTags))
        #expect(FinderTags.names(inTagData: data) == ["School", "Red"])
        #expect(FinderTags.names(inTagData: try FinderTags.encode(["Rot\n6", "Auto"])) == ["Rot", "Auto"])
        // Not "no tags": they'd be taken off the file.
        #expect(FinderTags.names(inTagData: Data("junk".utf8)) == nil)
    }

    @Test func familyColorsGoToFinderAndFinderColorsComeBack() throws {
        // The family's color wins over a color tag's own; tags without one stay plain.
        let file = FilesItem(
            id: "n", parentId: "r", kind: .file, name: "a.pdf", tags: ["Steuer", "Rot", "Auto"],
            tagColors: ["Steuer": .orange, "Rot": .blue])
        let item = FilesProviderItem(file, identity: FilesIdentity(rootID: "r"), rootName: "Krug")
        let raw = try PropertyListSerialization.propertyList(from: try #require(item.tagData), format: nil) as? [String]
        #expect(raw == ["Steuer\n7", "Rot\n4", "Auto"])
        let template = FilesTemplate(item)
        #expect(template.tags == ["Steuer", "Rot", "Auto"])
        #expect(template.tagColors == ["Steuer": .orange, "Rot": .blue])
        // As the system hands them over: the archive's colors too.
        let data = try #require(Data(base64Encoded: Self.systemTags))
        let tags = try #require(FinderTags.tags(inTagData: data))
        #expect(tags.map(\.name) == ["School", "Red"] && tags.last?.color == .red)
        #expect(TagColor(finderNumber: 0) == nil && TagColor(finderNumber: 8) == nil)
        #expect(TagColor.orange.finderNumber == 7)
        // The server's names; an unknown one left out.
        let json = Data(
            #"{"id":"n","kind":"file","name":"a","tags":["A","B"],"tagColors":{"A":"green","B":"pink"}}"#.utf8)
        #expect(try JSONDecoder().decode(FilesItem.self, from: json).tagColors == ["A": .green])
    }

    @Test func typesOfFiles() {
        #expect(FilesTypes.type(ofFile: "a.pdf") == .pdf && FilesTypes.type(ofFile: "a") == .data)
        // One file here, whatever the name is for elsewhere.
        #expect(
            FilesTypes.type(ofFile: "a.rtfd").conforms(to: .data)
                && !FilesTypes.isFolder(FilesTypes.type(ofFile: "a.rtfd")))
        #expect(
            FilesTypes.isPackage(.rtfd) && FilesTypes.isPackage(.applicationBundle) && !FilesTypes.isPackage(.folder)
                && !FilesTypes.isPackage(.pdf))
    }

    @Test func errorsForTheSystem() {
        func code(_ error: FilesError, _ expected: NSFileProviderError.Code) -> Bool {
            isProviderError(FilesProblem.from(error), expected)
        }
        #expect(code(.unauthorized, .notAuthenticated))
        #expect(
            code(.unreachable("x"), .serverUnreachable) && code(.http(status: 500, message: nil), .serverUnreachable))
        #expect(code(.expired, .syncAnchorExpired))
        #expect(code(.noSpace(nil), .insufficientQuota))
        #expect(
            code(.tooLarge(nil), .cannotSynchronize) && code(.forbidden(nil), .cannotSynchronize)
                && code(.http(status: 400, message: "Bad"), .cannotSynchronize))
        // Never "no such item" by itself: that takes files off the device.
        #expect(code(.notFound(nil), .serverUnreachable))
        let refused = FilesError.http(status: 400, message: "Bad name")
        #expect(FilesProblem.from(refused).localizedDescription.hasPrefix("The server doesn’t take this name."))
        let refusal = FilesProblem.from(FilesRefusal.package("Buch.pages"))
        #expect(isProviderError(refusal, .cannotSynchronize) && refusal.localizedDescription.contains("Buch.pages"))
        let folder = FilesProblem.from(FilesRefusal.folder("Auto"))
        #expect(isProviderError(folder, .cannotSynchronize) && folder.localizedDescription.contains("“Auto”"))
        #expect(FilesProblem.from(CancellationError()).code == NSUserCancelledError)
        // Others come wrapped: the system takes two domains only.
        let other = FilesProblem.from(POSIXError(.EIO))
        #expect(
            other.domain == NSCocoaErrorDomain && other.code == NSXPCConnectionReplyInvalid
                && other.userInfo[NSUnderlyingErrorKey] != nil)
        #expect(FilesProblem.from(CocoaError(.fileNoSuchFile)).code == NSFileNoSuchFileError)
    }
}

// MARK: - Items

nonisolated struct FilesItemMappingTests {
    private let identity = FilesIdentity(rootID: "r")

    private func map(_ item: FilesItem) -> FilesProviderItem {
        FilesProviderItem(item, identity: identity, rootName: "Krug")
    }

    @Test func aFile() {
        let item = map(
            FilesItem(
                id: "n", parentId: "r", kind: .file, name: "a.pdf", hash: "abc", size: 9, mtime: 1_700_000_000_000,
                createdAt: Date(timeIntervalSince1970: 1_800_000_000), version: "7"))
        #expect(
            item.itemIdentifier.rawValue == "n" && item.parentItemIdentifier == .rootContainer
                && item.filename == "a.pdf")
        #expect(item.contentType == .pdf && item.documentSize == 9)
        #expect(
            item.itemVersion.contentVersion == Data("abc".utf8) && item.itemVersion.metadataVersion == Data("l:7".utf8))
        #expect(FilesBase(item.itemVersion).hash == "abc")
        #expect(item.contentModificationDate == Date(timeIntervalSince1970: 1_700_000_000))
        // Never younger than its contents.
        #expect(item.creationDate == item.contentModificationDate)
        #expect(
            item.capabilities == [
                .allowsReading, .allowsWriting, .allowsReparenting, .allowsRenaming, .allowsTrashing, .allowsDeleting
            ])
        #expect(item.fileSystemFlags == [.userReadable, .userWritable])
    }

    @Test func theRootIsTheOnlyFolder() {
        let root = map(FilesItem(id: "r", parentId: nil, kind: .folder, name: ""))
        #expect(
            root.itemIdentifier == .rootContainer && root.parentItemIdentifier == .rootContainer
                && root.filename == "Krug")
        #expect(!root.capabilities.contains(.allowsTrashing) && root.capabilities.contains(.allowsAddingSubItems))
        #expect(
            root.contentType == .folder && root.documentSize == nil && root.fileSystemFlags.contains(.userExecutable))
        #expect(FilesBase(root.itemVersion).hash == nil)
        // Whatever parent an item names, it shows in the root.
        let file = map(FilesItem(id: "n", parentId: "g", kind: .file, name: "Auto.pdf", hash: "abc"))
        #expect(file.parentItemIdentifier == .rootContainer && file.contentType == .pdf)
        #expect(!file.fileSystemFlags.contains(.userExecutable))
    }

    @Test func viewersOnlyRead() {
        let item = map(FilesItem(id: "n", parentId: "r", kind: .file, name: "a", canEdit: false))
        #expect(item.capabilities == [.allowsReading] && !item.fileSystemFlags.contains(.userWritable))
        let root = map(FilesItem(id: "r", parentId: nil, kind: .folder, name: "", canEdit: false))
        #expect(root.capabilities == [.allowsReading])
    }

    @Test func whereTrashedItemsShow() {
        var item = FilesItem(id: "n", parentId: "r", kind: .file, name: "a", trashed: true)
        #expect(map(item).parentItemIdentifier == .trashContainer)
        // Files offers to restore only what can be changed.
        #expect(map(item).capabilities.contains([.allowsReparenting, .allowsWriting, .allowsDeleting]))
        item.trashed = false
        #expect(map(item).parentItemIdentifier == .rootContainer)
    }
}
