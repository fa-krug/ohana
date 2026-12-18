import Observation
import SwiftUI

/// Something in a module's root that knows whether the root is on screen, or has a page pushed over it.
protocol PhonePageMarker: AnyObject {
    var isOnScreen: Bool { get }
}

/// iPhone: the identity of the shell's navigation stack (`PhoneShell`). The split view collapsed into
/// one stack keeps what was pushed on it when the page under it changes, so a link's target would stay
/// hidden under a recipe or a document: going somewhere else while something is pushed over the page
/// starts a fresh stack (`uncover`), on which the page takes the route. With nothing over the page the
/// stack stays, and with it what the page shows (its scroll position). One per family
/// (`FamilyContext.pageStack`); elsewhere (tabs, each with its own stack) no page sets its marker, so
/// nothing is ever covered.
@Observable
final class PhonePageStack {
    /// The stack's identity: another one is another stack, with nothing pushed.
    private(set) var id = 0
    /// In the root built last. Asked when it matters rather than followed with `onAppear` /
    /// `onDisappear`: a page built with another already pushed over it (a link at launch or into
    /// another family) appears, but never disappears.
    @ObservationIgnored weak var marker: (any PhonePageMarker)?
    /// The family page is on screen: the page isn't, with nothing pushed over it.
    @ObservationIgnored var showsFamilyPage = false

    /// Before the user is sent somewhere else: without what is pushed over the page. True when that
    /// took another stack.
    @discardableResult
    func uncover() -> Bool {
        guard !showsFamilyPage, let marker, !marker.isOnScreen else { return false }
        self.marker = nil
        id += 1
        return true
    }
}

#if os(iOS)
/// In the background of a module's root on iPhone: UIKit takes a page's view out of the window
/// while another one is pushed over it.
struct PhonePageMarkerView: UIViewRepresentable {
    let stack: PhonePageStack

    func makeUIView(context: Context) -> UIView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        stack.marker = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    private final class MarkerView: UIView, PhonePageMarker {
        var isOnScreen: Bool { window != nil }
    }
}
#endif
