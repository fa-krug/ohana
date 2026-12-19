import Compression
import Foundation
import Testing
@testable import Ohana

/// Pages, Numbers and Keynote documents: their text, and a package as its single file.
struct IWorkTests {
    private let base = FileManager.default.temporaryDirectory
        .appending(path: "IWorkTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func clean() { try? FileManager.default.removeItem(at: base) }

    @Test func readsAPackagesText() throws {
        defer { clean() }
        let package = base.appending(path: "Brief.pages", directoryHint: .isDirectory)
        try IWorkFixture.package(at: package, objects: [
            IWorkFixture.storage(["\n\u{FFFC}\u{FFFC}\n\nAntrag auf ", "Teilzeit\u{2029}Mit freundlichen Grüßen"]),
            IWorkFixture.storage(["Ina Krug\nRöntgenstraße 37"])
        ])
        let expected = "Antrag auf Teilzeit\nMit freundlichen Grüßen\n\nIna Krug\nRöntgenstraße 37"
        #expect(IWorkDocument.text(of: package) == expected)
        let reading = IWorkDocument.text(of: package)
        #expect(KnowledgeText.canRead(package))
        #expect(reading?.contains("\u{FFFC}") == false)
    }

    @Test func aPackageBecomesItsSingleFileTheSameEveryTime() throws {
        defer { clean() }
        let package = base.appending(path: "Brief.pages", directoryHint: .isDirectory)
        try IWorkFixture.package(at: package, objects: [IWorkFixture.storage(["Hallo"])])
        let first = base.appending(path: "first.pages"), second = base.appending(path: "second.pages")
        try IWorkDocument.singleFile(from: package, to: first)
        try IWorkDocument.singleFile(from: package, to: second)
        let data = try Data(contentsOf: first)
        #expect(data == (try Data(contentsOf: second)))
        // Index.zip unpacked in its place, the rest as it is, by path.
        let zip = try #require(ZipReader(data))
        #expect(zip.entries.map(\.name) == ["Index/Document.iwa", "Metadata/Properties.plist", "preview.jpg"])
        #expect(zip.contents(named: "preview.jpg") == Data("jpeg".utf8))
        #expect(IWorkDocument.text(of: first) == "Hallo")
        #expect(KnowledgeText.canRead(first))
    }

    @Test func aPackageChangesItsPrint() throws {
        defer { clean() }
        let package = base.appending(path: "Zahlen.numbers", directoryHint: .isDirectory)
        try IWorkFixture.package(at: package, objects: [IWorkFixture.storage(["a"])])
        let before = try #require(IWorkDocument.print(of: package))
        try Data("a larger preview".utf8).write(to: package.appending(path: "preview.jpg"))
        #expect(IWorkDocument.print(of: package) != before)
    }

    @Test func readsTheStringsOfNumbersTables() throws {
        defer { clean() }
        let entry = { (text: String) in IWorkFixture.field(1, value: 1) + IWorkFixture.field(2, value: 1)
            + IWorkFixture.field(3, Array(text.utf8)) }
        let strings = IWorkFixture.field(1, value: 1) + IWorkFixture.field(2, value: 3)
            + IWorkFixture.field(3, entry("Miete")) + IWorkFixture.field(3, entry("Strom"))
        // A list of another kind (1 = strings) isn't text.
        let other = IWorkFixture.field(1, value: 2) + IWorkFixture.field(3, entry("not text"))
        let iwa = IWorkFixture.iwa([(6005, strings), (6005, other)])
        #expect(IWorkArchive.texts(iwa) == ["Miete\nStrom"])
    }

    @Test func snappyCopiesWhatCameBefore() {
        // "abc", then 6 bytes from 3 back.
        let block: [UInt8] = [9, 0x08, 0x61, 0x62, 0x63, 0x09, 0x03]
        #expect(IWorkArchive.snappy(block[...]) == Array("abcabcabc".utf8))
        // A copy from before the start is no block.
        #expect(IWorkArchive.snappy([9, 0x08, 0x61, 0x62, 0x63, 0x09, 0x09][...]) == nil)
    }

    @Test func whatIsntAnIWorkDocumentHasNoText() throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let zip = base.appending(path: "other.pages")
        var writer = try ZipWriter(creating: zip)
        try writer.add("readme.txt", Data("hi".utf8), modified: Date())
        try writer.finish()
        #expect(IWorkDocument.text(of: zip) == nil)
        let garbage = base.appending(path: "garbage.key")
        try Data("not a zip".utf8).write(to: garbage)
        #expect(IWorkDocument.text(of: garbage) == nil)
        #expect(IWorkArchive.texts(Data([1, 2, 3])) == nil)
    }

    @Test func zipReadsDeflatedEntries() throws {
        let text = Data(String(repeating: "Ohana ", count: 200).utf8)
        var packed = Data(count: text.count + 64)
        let size = packed.withUnsafeMutableBytes { target in
            text.withUnsafeBytes { source in
                compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, text.count + 64,
                                          source.bindMemory(to: UInt8.self).baseAddress!, text.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        #expect(ZipReader.inflate(packed.prefix(size), size: text.count) == text)
        #expect(ZipReader.inflate(packed.prefix(size), size: text.count + 1) == nil)
    }

    @Test func onlyAnImportListsIWorkPackages() throws {
        defer { clean() }
        try IWorkFixture.package(at: base.appending(path: "Brief.pages", directoryHint: .isDirectory),
                                 objects: [IWorkFixture.storage(["x"])])
        let rtfd = base.appending(path: "Notiz.rtfd", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: rtfd, withIntermediateDirectories: true)
        try Data("{\\rtf1}".utf8).write(to: rtfd.appending(path: "TXT.rtf"))

        let linked = KnowledgeWalker.walk(base)
        #expect(linked.files.isEmpty)
        #expect(Set(linked.skipped.map(\.path)) == ["Brief.pages", "Notiz.rtfd"])

        let imported = KnowledgeWalker.walk(base, iWorkPackages: true)
        let file = try #require(imported.files.first)
        #expect(imported.files.count == 1 && file.path == "Brief.pages" && file.package)
        #expect(file.size == IWorkDocument.print(of: file.url)?.size && file.size > 0)
        #expect(imported.skipped.map(\.path) == ["Notiz.rtfd"])
    }
}

/// iWork documents made in the test: `.iwa` files from protobuf fields, Snappy literals only.
nonisolated enum IWorkFixture {
    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var bytes: [UInt8] = []
        while value >= 0x80 {
            bytes.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        return bytes + [UInt8(value)]
    }

    static func field(_ number: UInt64, _ bytes: [UInt8]) -> [UInt8] {
        varint(number << 3 | 2) + varint(UInt64(bytes.count)) + bytes
    }

    static func field(_ number: UInt64, value: UInt64) -> [UInt8] {
        varint(number << 3) + varint(value)
    }

    /// A `TSWP.StorageArchive` with these pieces of text.
    static func storage(_ pieces: [String]) -> (UInt64, [UInt8]) {
        (2001, field(1, value: 0) + pieces.flatMap { field(3, Array($0.utf8)) })
    }

    /// One block of Snappy literals.
    static func snappy(_ bytes: [UInt8]) -> [UInt8] {
        var block = varint(UInt64(bytes.count))
        var index = 0
        while index < bytes.count {
            let piece = bytes[index ..< min(index + 60, bytes.count)]
            block.append(UInt8(piece.count - 1) << 2)
            block += piece
            index += piece.count
        }
        return block
    }

    static func iwa(_ objects: [(type: UInt64, payload: [UInt8])]) -> Data {
        var stream: [UInt8] = []
        for (number, object) in objects.enumerated() {
            let info = field(1, value: UInt64(number + 1))
                + field(2, field(1, value: object.type) + field(3, value: UInt64(object.payload.count)))
            stream += varint(UInt64(info.count)) + info + object.payload
        }
        let block = snappy(stream)
        let length = block.count
        return Data([0, UInt8(length & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length >> 16 & 0xFF)] + block)
    }

    /// A package as Pages writes it: Index.zip with the document, Metadata, a preview.
    static func package(at url: URL, objects: [(UInt64, [UInt8])]) throws {
        try FileManager.default.createDirectory(at: url.appending(path: "Metadata"), withIntermediateDirectories: true)
        var index = try ZipWriter(creating: url.appending(path: "Index.zip"))
        try index.add("Index/Document.iwa", iwa(objects.map { (type: $0.0, payload: $0.1) }),
                      modified: Date(timeIntervalSince1970: 1_800_000_000))
        try index.finish()
        try Data("<plist/>".utf8).write(to: url.appending(path: "Metadata/Properties.plist"))
        try Data("jpeg".utf8).write(to: url.appending(path: "preview.jpg"))
    }
}
