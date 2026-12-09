import AppIntents
import CoreGraphics
import Foundation
import Observation
import UniformTypeIdentifiers

/// "Scan Letter" for Spotlight (the Home Screen search), Siri, Shortcuts and the Action button:
/// opens the app with the letter scanner over whatever it shows, for the family on screen. Works
/// without a server too (the demo): the PDF is saved on the device.
struct ScanLetterIntent: AppIntent {
    static let title: LocalizedStringResource = "Scan Letter"
    static let description = IntentDescription("Scans a letter and saves it as a PDF, or has the assistant suggest the dates and tasks in it.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        LetterScanInbox.shared.post()
        return .result()
    }
}

/// Files handed to Ohana from outside: photos, PDFs and text files shared to it (the share sheet)
/// or opened with it (the Mac's Open With, the Dock icon). The shell asks whether they go to a
/// chat as attachments (`AssistantSharedFiles`) or, photos and PDFs, to the letter review as if
/// just scanned (`ShellLetterScan`).
struct SharedLetter: Identifiable {
    let id = UUID()
    /// The photos' and PDFs' pages, for the letter review (none: only text files).
    var images: [CGImage] = []
    /// The files as they came, for the chat; `discard()` once they're used.
    var files: [URL] = []

    /// Deletes the copies iOS handed over (in the app's own container, its Inbox). A file opened
    /// on the Mac is the user's own and stays.
    func discard() {
        #if os(iOS)
        let home = URL(filePath: NSHomeDirectory()).resolvingSymlinksInPath().path
        for url in files where url.resolvingSymlinksInPath().path.hasPrefix(home + "/") {
            try? FileManager.default.removeItem(at: url)
        }
        #endif
    }
}

/// What the shell (`ShellLetterScan`) picks up once it shows: the intent's request to scan, and
/// files shared to Ohana.
@Observable
final class LetterScanInbox {
    static let shared = LetterScanInbox()

    private(set) var pending: UUID?
    /// Files read and waiting for the shell; several arriving together go together.
    private(set) var letter: SharedLetter?

    func post() { pending = UUID() }

    /// Whether there was a request (it's cleared).
    func take() -> Bool {
        defer { pending = nil }
        return pending != nil
    }

    /// The files shared so far (cleared; the caller discards them once used).
    func takeLetter() -> SharedLetter? {
        defer { letter = nil }
        return letter
    }

    /// Whether Ohana takes the file: a photo or a PDF (also for the letter review), or a text file
    /// the chat attaches (`CFBundleDocumentTypes` in project.yml).
    static func accepts(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return isPages(url) || AssistantAttachments.kind(of: url) == "file"
    }

    /// A photo or a PDF: pages for the letter review.
    static func isPages(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .pdf)
    }

    /// The files being read, one after the other (their pages in the order they came).
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// Reads a shared photo's or PDF's pages and adds them with the file to the waiting letter (at
    /// most `LetterScan.maxPages` pages); a text file is only added.
    func receive(_ url: URL) {
        let previous = reading
        reading = Task {
            await previous?.value
            await read(url)
        }
    }

    /// Once every file shared so far is read.
    func settled() async {
        while let task = reading {
            await task.value
            if reading == task { reading = nil }
        }
    }

    private func read(_ url: URL) async {
        var images: [CGImage] = []
        if Self.isPages(url) {
            // Unreadable as pages, it may still go to the chat (which says so if it can't either).
            images = (try? await ReceiptReader.images(at: url, maxPages: LetterScan.maxPages)) ?? []
        }
        add(images, file: url)
    }

    func add(_ images: [CGImage], file: URL? = nil) {
        var letter = self.letter ?? SharedLetter()
        letter.images = Array((letter.images + images).prefix(LetterScan.maxPages))
        if let file { letter.files.append(file) }
        self.letter = letter
    }
}
