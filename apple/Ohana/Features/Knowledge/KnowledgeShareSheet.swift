import SwiftUI

/// The system's share sheet with an original loaded for it; its copy goes when the sheet closes.
struct KnowledgeShareSheet: ViewModifier {
    @Binding var file: KnowledgeOriginalFile?

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(item: $file) { shown in
            ActivityView(url: shown.url)
                .presentationDetents([.medium, .large])
                .onDisappear { shown.discard() }
        }
        #else
        content.background(alignment: .topTrailing) {
            SharingPicker(file: $file)
                .frame(width: 1, height: 1)
                .padding(.trailing, 60)
        }
        #endif
    }
}

#if os(iOS)
private struct ActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#else
/// Shows the Mac's sharing menu at this view (the page's top, under the toolbar).
private struct SharingPicker: NSViewRepresentable {
    @Binding var file: KnowledgeOriginalFile?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard let shown = file, context.coordinator.shown != shown.id else { return }
        context.coordinator.shown = shown.id
        DispatchQueue.main.async {
            let picker = NSSharingServicePicker(items: [shown.url])
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            // The copy stays for the service that takes it (swept at the next launch).
            file = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var shown: UUID?
    }
}
#endif
