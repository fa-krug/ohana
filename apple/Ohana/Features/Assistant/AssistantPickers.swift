#if os(iOS)
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// What the composer's attach menu opens on iOS, as a plain `.sheet`: SwiftUI's `.photosPicker` and
/// `.fileImporter` on the chat never showed there (the letter scan's own file picker sits in the
/// composer below them, and the pickers' bridges don't share a hierarchy well); a sheet with the
/// UIKit pickers is the presentation the chat's settings use too.
enum AssistantPicker: String, Identifiable {
    case photos, files

    var id: String { rawValue }
}

/// The photo library (`PHPickerViewController`: no library access asked for). `done` gets the
/// picked photos' item providers, none when cancelled; it closes the sheet.
struct AssistantPhotoPicker: UIViewControllerRepresentable {
    let limit: Int
    let done: ([NSItemProvider]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = limit
        // As stored (HEIC too): the attachment is made a JPEG anyway, without waiting for a transcode.
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {
        context.coordinator.done = done
    }

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var done: ([NSItemProvider]) -> Void

        init(done: @escaping ([NSItemProvider]) -> Void) { self.done = done }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            done(results.map(\.itemProvider))
        }
    }
}

/// Files (`UIDocumentPickerViewController`, copies: no security scope to keep). `done` gets the
/// picked files' URLs, none when cancelled; it closes the sheet.
struct AssistantFilePicker: UIViewControllerRepresentable {
    let types: [UTType]
    let done: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        context.coordinator.done = done
    }

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var done: ([URL]) -> Void

        init(done: @escaping ([URL]) -> Void) { self.done = done }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            done(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done([]) }
    }
}
#endif
