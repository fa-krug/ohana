import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Ohana

/// Files shared to Ohana: which it takes, how their pages and the files wait for the chat or the
/// letter review (`LetterScanInbox`), and what the chat attaches (`AssistantSharedFiles`).
@MainActor
struct LetterShareTests {
    /// A PNG of a plain page, `width` pixels wide, in a folder of its own.
    static func png(width: Int) throws -> URL {
        let url = try LetterFilingTests.temporaryFolder().appendingPathComponent("page.png")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, LetterFilingTests.image(width: width, height: 300), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    @Test func takesPhotosPDFsAndTextFiles() {
        #expect(LetterScanInbox.accepts(URL(filePath: "/tmp/letter.pdf")))
        #expect(LetterScanInbox.accepts(URL(filePath: "/tmp/IMG_0001.HEIC")))
        #expect(LetterScanInbox.accepts(URL(filePath: "/tmp/photo.jpg")))
        #expect(LetterScanInbox.accepts(URL(filePath: "/tmp/notes.txt")))
        #expect(LetterScanInbox.accepts(URL(filePath: "/tmp/export.csv")))
        #expect(!LetterScanInbox.accepts(URL(filePath: "/tmp/archive.zip")))
        #expect(!LetterScanInbox.accepts(URL(filePath: "/tmp/noextension")))
        #expect(!LetterScanInbox.accepts(URL(string: "https://example.com/letter.pdf")!))
        #expect(LetterScanInbox.isPages(URL(filePath: "/tmp/letter.pdf")))
        #expect(!LetterScanInbox.isPages(URL(filePath: "/tmp/notes.txt")))
    }

    @Test func filesSharedTogetherMakeOneLetterInOrder() async throws {
        let inbox = LetterScanInbox()
        inbox.receive(try Self.png(width: 200))
        inbox.receive(try Self.png(width: 300))
        await inbox.settled()
        let letter = try #require(inbox.takeLetter())
        #expect(letter.images.map(\.width) == [200, 300])
        #expect(letter.files.count == 2)
        #expect(inbox.takeLetter() == nil)
    }

    @Test func aTextFileWaitsForTheChatWithoutPages() async throws {
        let url = try Self.file("notes.txt", "Dentist on Friday")
        try await Self.expectNoPages(url)
    }

    @Test func theChatAttachesPhotosAsImagesAndTextFilesAsText() async throws {
        let photo = try await AssistantSharedFiles.attachment(try Self.png(width: 200))
        #expect(photo.kind == "image")
        #expect(photo.url?.hasPrefix("data:image/jpeg;base64,") == true)
        let url = try Self.file("notes.txt", "Dentist on Friday")
        let text = try await AssistantSharedFiles.attachment(url)
        #expect(text.kind == "file")
        #expect(text.name == "notes.txt")
        #expect(text.text == "Dentist on Friday")
    }

    @Test func addingKeepsTheLetterAndItsPageLimit() {
        let inbox = LetterScanInbox()
        let page = LetterFilingTests.image(width: 10, height: 10)
        inbox.add(Array(repeating: page, count: 15))
        let id = inbox.letter?.id
        inbox.add(Array(repeating: page, count: 15))
        #expect(inbox.letter?.id == id)
        #expect(inbox.letter?.images.count == LetterScan.maxPages)
    }

    @Test func anUnreadableFileAddsNoPages() async throws {
        let url = try Self.file("broken.jpg", "not an image")
        try await Self.expectNoPages(url)
        // Nor can the chat read it.
        await #expect(throws: AssistantAttachmentError.self) { try await AssistantSharedFiles.attachment(url) }
    }

    /// A file with this text in a new temporary folder.
    private static func file(_ name: String, _ text: String) throws -> URL {
        let url = try LetterFilingTests.temporaryFolder().appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// Shared on its own, the file makes a letter without pages that keeps it for the chat.
    private static func expectNoPages(_ url: URL) async throws {
        let inbox = LetterScanInbox()
        inbox.receive(url)
        await inbox.settled()
        let letter = try #require(inbox.takeLetter())
        #expect(letter.images.isEmpty)
        #expect(letter.files == [url])
    }
}
