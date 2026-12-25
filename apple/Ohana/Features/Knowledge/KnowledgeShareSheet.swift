import SwiftUI

/// The system's share sheet with originals loaded for it; their copies go when the sheet closes.
struct KnowledgeShareSheet: ViewModifier {
    @Binding var shared: KnowledgeSharedFiles?

    func body(content: Content) -> some View {
        #if os(iOS)
        content.sheet(item: $shared) { shown in
            ActivityView(urls: shown.files.map(\.url))
                .presentationDetents([.medium, .large])
                .onDisappear { shown.discard() }
        }
        #else
        content.background(alignment: .topTrailing) {
            SharingPicker(shared: $shared)
                .frame(width: 1, height: 1)
                .padding(.trailing, 60)
        }
        #endif
    }
}

#if os(iOS)
private struct ActivityView: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#else
/// Shows the Mac's sharing menu at this view (the page's top, under the toolbar).
private struct SharingPicker: NSViewRepresentable {
    @Binding var shared: KnowledgeSharedFiles?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard let shown = shared, context.coordinator.shown != shown.id else { return }
        context.coordinator.shown = shown.id
        DispatchQueue.main.async {
            let picker = NSSharingServicePicker(items: shown.files.map(\.url))
            picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            // The copies stay for the service that takes them (swept at the next launch).
            shared = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var shown: UUID?
    }
}
#endif

/// What loads, at the page's bottom, with *Cancel*.
struct KnowledgeLoadingNote: ViewModifier {
    /// Nil while nothing loads.
    let text: Text?
    let cancel: () -> Void

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) { note }
    }

    /// The animation is the note's own, not the page's.
    private var note: some View {
        ZStack {
            if let text {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    text.font(.callout)
                    Button("Cancel", action: cancel)
                        .font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 16)
                .liftsAssistantButton()
                .transition(.banner(edge: .bottom))
            }
        }
        .animation(Motion.banner, value: text != nil)
    }
}

private struct KnowledgeShareBatchPresentation: ViewModifier {
    @Bindable var batch: KnowledgeShareBatch

    func body(content: Content) -> some View {
        content
            .modifier(KnowledgeLoadingNote(
                text: batch.progress.map { Text("Loading \($0.number) of \($0.total)…") }, cancel: batch.cancel))
            .modifier(KnowledgeShareSheet(shared: $batch.shared))
            .alert("Too much to share at once", isPresented: $batch.tooMuch) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("""
                    Select at most \(KnowledgeShareLimit.files) files with \
                    \(KnowledgeShareLimit.bytes.formatted(.byteCount(style: .file))) together.
                    """)
            }
            .alert(Text(verbatim: batch.incomplete?.title ?? ""),
                   isPresented: Binding(get: { batch.incomplete != nil }, set: { if !$0 { batch.incomplete = nil } }),
                   presenting: batch.incomplete) { incomplete in
                if incomplete.files.isEmpty {
                    Button("OK", role: .cancel) {}
                } else {
                    Button("Share the Others") { batch.shareRest(of: incomplete) }
                    Button("Cancel", role: .cancel) { batch.giveUp(incomplete) }
                }
            } message: {
                Text(verbatim: $0.message)
            }
    }
}

extension View {
    /// Shows what `batch` does: how far it is, what is missing, and the share sheet.
    func knowledgeShareBatch(_ batch: KnowledgeShareBatch) -> some View {
        modifier(KnowledgeShareBatchPresentation(batch: batch))
    }
}

/// A row while several are picked: a tap picks it, or takes it back.
struct KnowledgeSelectableRow<Content: View>: View {
    let id: String
    @Binding var selection: Set<String>?
    @ViewBuilder let content: Content

    private var isSelected: Bool { selection?.contains(id) == true }

    var body: some View {
        Button {
            selection?.formSymmetricDifference([id])
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? AnyShapeStyle(ModuleTint.knowledge) : AnyShapeStyle(.tertiary))
                    .accessibilityHidden(true)
                content
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
