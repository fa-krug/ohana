import CoreGraphics
import Foundation
import PDFKit
import UniformTypeIdentifiers

// Files shared to Ohana (or opened with it) and sent to a chat instead of the letter review
// (`ShellLetterScan` asks): photos as pictures, text files as text, a PDF as its text (its own
// text layer, else what Vision reads on its pages, as a scanned letter's), at most
// `AssistantAttachments.maxCount` of them.

/// Shared files as the chat's attachments.
nonisolated enum AssistantSharedFiles {
    /// The most a PDF's text keeps (as a scanned letter's: `LetterScan.maxText`).
    static let maxPDFText = 100_000
    /// The pages of a PDF without text that are read (as a letter's: `LetterScan.maxPages`).
    static let maxPDFPages = 20

    /// One file as an attachment, or the error to show.
    @concurrent
    static func attachment(_ url: URL) async throws -> AssistantPendingAttachment {
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true else {
            return try AssistantAttachments.read(url)
        }
        let name = url.lastPathComponent.isEmpty ? "PDF" : url.lastPathComponent
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var text = pdfText(url)
        if text.isEmpty {
            // A scanned PDF: its pages read on the device.
            let images = (try? await ReceiptReader.images(at: url, maxPages: maxPDFPages)) ?? []
            let pages = (try? await ScanReader.read(images, maxPages: maxPDFPages, languageCorrection: true)) ?? []
            text = await AssistantLetter.text(pages)
        }
        guard !text.isEmpty else { throw AssistantAttachmentError.unreadable(name) }
        let cut = AssistantAttachments.cut(text, max: maxPDFText)
        return AssistantPendingAttachment(kind: "file", name: name, text: cut)
    }

    /// A PDF's own text, pages separated by a blank line; "" without any.
    private static func pdfText(_ url: URL) -> String {
        guard let document = PDFDocument(url: url), !document.isLocked else { return "" }
        return (0..<document.pageCount)
            .compactMap { document.page(at: $0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}
