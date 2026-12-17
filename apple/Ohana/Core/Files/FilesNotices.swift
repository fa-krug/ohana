import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// What `FilesDomains` has to tell or ask, over every window: changes that would be deleted, and
/// where the Mac keeps those that weren't uploaded.
struct FilesNotices: ViewModifier {
    @State private var domains = FilesDomains.shared

    func body(content: Content) -> some View {
        content
            .background { questionHost }
            .background { preservedHost }
    }

    // A host each: one view shows one alert.
    private var questionHost: some View {
        let question = domains.question
        return Color.clear.alert(
            "Some changes weren’t uploaded", isPresented: .constant(question != nil), presenting: question
        ) { item in
            Button(item.kind == .signOut ? "Sign Out and Delete" : "Delete", role: .destructive) {
                domains.answer(true)
            }
            Button("Cancel", role: .cancel) { domains.answer(false) }
        } message: { item in
            switch item.kind {
            case .signOut:
                Text("They are in the files of “\(item.names)” on this device. Signing out deletes them.")
            case .leftovers:
                Text(
                    """
                    The files of “\(item.names)” don’t belong to this account any more. Changes made to them on this \
                    device haven’t reached the server.
                    """)
            }
        }
    }

    private var preservedHost: some View {
        let item = domains.question == nil ? domains.preserved.first : nil
        return Color.clear.alert(
            "Some changes weren’t uploaded", isPresented: .constant(item != nil), presenting: item
        ) { item in
            #if os(macOS)
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([item.url])
                domains.dismissPreserved(item)
            }
            #endif
            Button("OK", role: .cancel) { domains.dismissPreserved(item) }
        } message: { item in
            Text(
                """
                Ohana no longer shows the files of “\(item.name)”. Changes that hadn’t reached the server yet are in \
                \(item.url.path(percentEncoded: false)).
                """)
        }
    }
}
