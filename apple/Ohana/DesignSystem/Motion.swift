import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// How things move in the app: a few shared timings instead of one per screen, all heeding Reduce
/// Motion. What moves or resizes then changes at once (`change`, `scroll`: nil), what slides or grows
/// in only fades (`banner`, the transitions below), and nothing repeats (`Motion.isReduced`).
///
/// Use `withAnimation(Motion.change) { … }` for what a tap does, `.animation(Motion.change, value:)`
/// for what arrives by itself. An `.animation(_:value:)` on what an `if` holds never animates it
/// coming or going (it goes with it), nor does one on a `Group` around it: put a `ZStack` around the
/// `if` and the animation on that.
enum Motion {
    /// Rows, cards and numbers taking their new place; nil with Reduce Motion.
    static var change: Animation? { change(reduced: isReduced) }
    /// Going to the next day or month (with `.step(forward:)`); a cross-fade with Reduce Motion.
    static var step: Animation { isReduced ? fade : .snappy }
    /// A highlight, an outline: small and right under the finger; nil with Reduce Motion.
    static var quick: Animation? { isReduced ? nil : .snappy(duration: 0.2) }
    /// Scrolling somewhere; nil (a jump) with Reduce Motion.
    static var scroll: Animation? { isReduced ? nil : .smooth(duration: 0.35) }
    /// Banners, toasts and undo bars (with `.banner(edge:)`); a fade with Reduce Motion.
    static var banner: Animation { banner(reduced: isReduced) }
    /// Coming and going without moving, the same with Reduce Motion.
    static let fade = Animation.easeOut(duration: 0.2)

    static func change(reduced: Bool) -> Animation? { reduced ? nil : .snappy }
    static func banner(reduced: Bool) -> Animation { reduced ? fade : .spring(duration: 0.35) }

    /// The system's Reduce Motion, for where a view's environment isn't at hand.
    static var isReduced: Bool {
        #if canImport(UIKit)
        UIAccessibility.isReduceMotionEnabled
        #else
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }
}

extension AnyTransition {
    /// A banner or bar sliding in from `edge`; with Reduce Motion it only fades.
    static func banner(edge: Edge) -> AnyTransition {
        Motion.isReduced ? .opacity : .move(edge: edge).combined(with: .opacity)
    }

    /// The next (or previous) day, month or step pushing the one before away; with Reduce Motion a
    /// cross-fade.
    static func step(forward: Bool) -> AnyTransition {
        Motion.isReduced ? .opacity : .push(from: forward ? .trailing : .leading)
    }

    /// A page's content taking its spinner's place: it fades in, the spinner is gone at once (the
    /// launch's loading screen waits for that, `PageLoadingView.onScreen`).
    static var pageContent: AnyTransition { .asymmetric(insertion: .opacity, removal: .identity) }
}

extension View {
    /// For a page that shows a spinner until it's `loaded`: the content (with
    /// `.transition(.pageContent)`) fades in then. Later changes don't animate by it.
    func fadesInContent(loaded: Bool) -> some View {
        ZStack { self }.animation(Motion.fade, value: loaded)
    }
}
