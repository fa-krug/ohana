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

    private func map(_ item: FilesItem, parentTrashed: Bool = false) -> FilesProviderItem {
        FilesProviderItem(item, identity: identity, parentTrashed: parentTrashed, rootName: "Krug")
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

    @Test func theRootAndFolders() {
        let root = map(FilesItem(id: "r", parentId: nil, kind: .folder, name: ""))
        #expect(
            root.itemIdentifier == .rootContainer && root.parentItemIdentifier == .rootContainer
                && root.filename == "Krug")
        #expect(!root.capabilities.contains(.allowsTrashing) && root.capabilities.contains(.allowsAddingSubItems))
        let folder = map(FilesItem(id: "f", parentId: "g", kind: .folder, name: "Auto.pdf"))
        #expect(
            folder.contentType == .folder && folder.parentItemIdentifier.rawValue == "g" && folder.documentSize == nil)
        #expect(folder.fileSystemFlags.contains(.userExecutable) && FilesBase(folder.itemVersion).hash == nil)
    }

    @Test func viewersOnlyRead() {
        for kind in [FilesItem.Kind.file, .folder] {
            let item = map(FilesItem(id: "n", parentId: "r", kind: kind, name: "a", canEdit: false))
            #expect(item.capabilities == [.allowsReading] && !item.fileSystemFlags.contains(.userWritable))
        }
    }

    @Test func whereTrashedItemsShow() {
        var item = FilesItem(id: "n", parentId: "f", kind: .file, name: "a", trashed: true, trashedWith: "n")
        #expect(map(item, parentTrashed: true).parentItemIdentifier == .trashContainer)
        // Files offers to restore only what can be changed.
        #expect(map(item).capabilities.contains([.allowsReparenting, .allowsWriting, .allowsDeleting]))
        item.trashedWith = "f"
        #expect(map(item).parentItemIdentifier.rawValue == "f")
        // A server that doesn't say.
        item.trashedWith = nil
        #expect(map(item).parentItemIdentifier == .trashContainer)
        #expect(map(item, parentTrashed: true).parentItemIdentifier.rawValue == "f")
    }

    @Test func asksForTheParentOfATrashedItem() async throws {
        let server = FakeFiles()
        server.saysWhere = false
        let folder = server.add("Auto")
        let inside = server.add("a.txt", "x", in: folder)
        server.trash(folder)
        let provider = server.provider()
        #expect(try await provider.item(for: itemID(inside)).parentItemIdentifier.rawValue == folder)
        #expect(try await provider.item(for: itemID(folder)).parentItemIdentifier == .trashContainer)
    }
}
