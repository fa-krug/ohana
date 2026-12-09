import CoreGraphics
import SwiftUI

// Scanning a letter (a school letter, a daycare's closure notice, an invitation): the pages are
// photographed with the document camera (or picked as a photo or PDF, then cropped to the paper:
// `ScanCrop`), their text is read on the device, and a review sheet (`LetterReviewSheet`) offers
// to save them as a searchable PDF in a folder of the user's (`ScanFiling`; the family's knowledge
// folder while it's linked on this device, the text queued for its index) and, from the shell,
// lists the events, tasks and deadlines the server found in the text (`LetterFind.swift`: only
// the text goes to the server), to edit and tick; Done adds the ticked ones. From the family
// menu, Spotlight / Siri / Shortcuts (`ScanLetterIntent`; both `FamilyContext.scanLetter()`,
// hosted by the shell: `ShellLetterScan`) and the assistant composer's attach menu (which attaches
// the text to the chat instead). Photos and PDFs shared to Ohana (the share sheet, Open With on the
// Mac: `LetterScanInbox`) skip the scanner and go to the shell's review as picked pages.

enum LetterScanError: LocalizedError {
    case noText
    case unreadable

    var errorDescription: String? {
        switch self {
        case .noText: String(localized: "No text found in the scan.")
        case .unreadable: String(localized: "The letter couldn’t be read.")
        }
    }
}

/// A letter of up to 20 pages; more aren't read.
enum LetterScan {
    static let maxPages = 20
    /// The most of its text sent on (to `POST /ai/letter` or as a chat attachment): 20 dense pages.
    static let maxText = 100_000
}

extension View {
    /// Scans paper when `isPresented` turns on: the document camera on an iPhone or iPad with
    /// one, else (the Mac, the Simulator) a file picker for a photo or PDF. `onScan` gets the
    /// pages' images (never none) and whether they still need cropping (picked, not from the
    /// camera).
    func paperScanner(isPresented: Binding<Bool>, maxPages: Int,
                      onScan: @escaping (_ images: [CGImage], _ needsCrop: Bool) -> Void) -> some View {
        modifier(PaperScanner(isPresented: isPresented, maxPages: maxPages, onScan: onScan))
    }

    /// The whole flow for a letter: the scanner when `isPresented` turns on, then the review sheet
    /// (saving the PDF, and with `findsItems` what the server finds in the letter to add). A
    /// `shared` letter goes to the review without the scanner (it's cleared). `onDone` gets the
    /// letter once the sheet has gone (the PDF saved and the ticked items added by then).
    func letterScanFlow(isPresented: Binding<Bool>, shared: Binding<SharedLetter?> = .constant(nil),
                        findsItems: Bool, onDone: @escaping (LetterScanOutcome) -> Void = { _ in }) -> some View {
        modifier(LetterScanFlow(isPresented: isPresented, shared: shared, findsItems: findsItems, onDone: onDone))
    }
}

/// What the review sheet hands back.
struct LetterScanOutcome {
    /// The letter's text; nil when none could be read.
    let text: String?
}

private struct PaperScanner: ViewModifier {
    @Binding var isPresented: Bool
    let maxPages: Int
    let onScan: ([CGImage], Bool) -> Void
    @State private var importing = false
    @State private var camera = false

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented) {
                guard isPresented else { return }
                isPresented = false
                #if os(iOS)
                if DocumentCamera.isSupported {
                    camera = true
                    return
                }
                #endif
                importing = true
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: ReceiptReader.fileTypes) { result in
                switch result {
                case let .success(url):
                    Task {
                        do {
                            let images = try await ReceiptReader.images(at: url, maxPages: maxPages)
                            guard !images.isEmpty else { throw LetterScanError.unreadable }
                            onScan(images, true)
                        } catch is ReceiptError {
                            ErrorBanner.shared.show(LetterScanError.unreadable)
                        } catch {
                            ErrorBanner.shared.show(error)
                        }
                    }
                case let .failure(error):
                    ErrorBanner.shared.show(error)
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $camera) {
                DocumentCamera(maxPages: maxPages) { pages in
                    camera = false
                    if !pages.isEmpty { onScan(pages, false) }
                }
                .ignoresSafeArea()
            }
            #endif
    }
}

private struct LetterScanFlow: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var shared: SharedLetter?
    let findsItems: Bool
    let onDone: (LetterScanOutcome) -> Void
    @Environment(FamilyContext.self) private var family
    @State private var review: LetterReview?
    /// What the sheet was done with, handed on once it has gone (the assistant may show next).
    @State private var finished: LetterScanOutcome?

    func body(content: Content) -> some View {
        content
            .paperScanner(isPresented: $isPresented, maxPages: LetterScan.maxPages) { images, needsCrop in
                Task {
                    // After the camera or the file picker has gone: one presentation at a time.
                    try? await Task.sleep(for: .milliseconds(350))
                    show(images, needsCrop: needsCrop)
                }
            }
            .onChange(of: shared?.id, initial: true) {
                guard let letter = shared else { return }
                shared = nil
                // Shared files are pages as picked: cropped to the paper first.
                show(letter.images, needsCrop: true)
            }
            .sheet(item: $review, onDismiss: {
                guard let outcome = finished else { return }
                finished = nil
                onDone(outcome)
            }) { review in
                LetterReviewSheet(review: review, events: FamilyEventCreator(api: family.api),
                                  eventsAdded: { family.didChange(.events) }) { finished = $0 }
                    .errorBanner()
            }
    }

    private func show(_ images: [CGImage], needsCrop: Bool) {
        let review = LetterReview(images: images, needsCrop: needsCrop,
                                  finder: findsItems ? FamilyLetterFinder(api: family.api) : nil,
                                  knowledge: family.scanKnowledge)
        review.start(names: LetterReview.familyNames(family.api))
        self.review = review
    }
}

/// The shell's letter scan (`FamilyContext.scanLetter()`, the family menu, "Scan Letter" from
/// Spotlight, Siri or Shortcuts): the flow, with what the server finds in the letter to add. Files
/// shared to Ohana: with the assistant at hand it asks whether they go to a chat as attachments
/// or (photos and PDFs) to the review; text files only to a chat. On iPhone the assistant's sheet
/// closes first: one presentation at a time.
struct ShellLetterScan: ViewModifier {
    let context: FamilyContext
    @Binding var assistantSheet: Bool
    @State private var scanning = false
    @State private var shared: SharedLetter?
    /// Shared files waiting for the choice: a chat or the letter review.
    @State private var choosing: SharedLetter?

    /// The server can look for what to add: the assistant on, an editor, a server (not the demo).
    private var findsItems: Bool {
        context.isEnabled(.assistant) && context.canEdit && !context.api.client.isDemo
    }

    /// Shared files can go to a chat: the assistant on, a server (not the demo).
    private var chats: Bool {
        context.isEnabled(.assistant) && !context.api.client.isDemo
    }

    private var choosingShown: Binding<Bool> {
        Binding { choosing != nil } set: { shown in
            // Dismissed without a choice (Cancel): the files aren't wanted.
            if !shown, let letter = choosing {
                choosing = nil
                letter.discard()
            }
        }
    }

    func body(content: Content) -> some View {
        content
            .letterScanFlow(isPresented: $scanning, shared: $shared, findsItems: findsItems)
            .onChange(of: context.letterScanRequest) {
                guard context.takeLetterScanRequest() else { return }
                let covered = uncover()
                Task {
                    try? await Task.sleep(for: .milliseconds(covered ? 500 : 150))
                    scanning = true
                }
            }
            .onChange(of: LetterScanInbox.shared.pending, initial: true) {
                // "Scan Letter" from Spotlight, Siri or Shortcuts.
                if LetterScanInbox.shared.take() { context.scanLetter() }
            }
            .onChange(of: LetterScanInbox.shared.letter?.id, initial: true) {
                // Files shared to Ohana, once all of them are read: a chat or the review.
                guard LetterScanInbox.shared.letter != nil else { return }
                let covered = uncover()
                Task {
                    try? await Task.sleep(for: .milliseconds(covered ? 500 : 150))
                    await LetterScanInbox.shared.settled()
                    guard let letter = LetterScanInbox.shared.takeLetter() else { return }
                    if chats {
                        // Only text files: nothing to review.
                        if letter.images.isEmpty { attach(letter) } else { choosing = letter }
                    } else if letter.images.isEmpty {
                        letter.discard()
                        ErrorBanner.shared.show(letter.files.contains(where: LetterScanInbox.isPages)
                            ? LetterScanError.unreadable.localizedDescription
                            : String(localized: "Only photos and PDFs can be opened without the assistant."))
                    } else {
                        review(letter)
                    }
                }
            }
            .alert("Open in Ohana", isPresented: choosingShown, presenting: choosing) { letter in
                Button("Attach to Chat") {
                    choosing = nil
                    attach(letter)
                }
                Button("Review as Letter") {
                    choosing = nil
                    review(letter)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Attach it to a chat with the assistant, or review it as a letter: saved as a PDF, with the dates and tasks in it to add.")
            }
    }

    /// The pages to the letter review (which has them now: the files go).
    private func review(_ letter: SharedLetter) {
        letter.discard()
        Task {
            // After the alert has gone: one presentation at a time.
            try? await Task.sleep(for: .milliseconds(350))
            shared = letter
        }
    }

    /// The files as attachments of a new chat (read first; the copies go then).
    private func attach(_ letter: SharedLetter) {
        Task {
            if letter.files.count > AssistantAttachments.maxCount {
                ErrorBanner.shared.show(AssistantAttachments.limitMessage)
            }
            var attachments: [AssistantPendingAttachment] = []
            for url in letter.files.prefix(AssistantAttachments.maxCount) {
                do {
                    attachments.append(try await AssistantSharedFiles.attachment(url))
                } catch {
                    ErrorBanner.shared.show(error)
                }
            }
            letter.discard()
            guard !attachments.isEmpty else { return }
            context.ask(newChat: true, attachments: attachments)
        }
    }

    /// Closes what would cover the scanner on iPhone (the assistant's sheet); whether it did.
    private func uncover() -> Bool {
        guard Module.onPhone, assistantSheet else { return false }
        assistantSheet = false
        return true
    }
}
