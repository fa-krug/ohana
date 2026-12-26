import SwiftUI

#if os(iOS)
private typealias PlatformColor = UIColor
private typealias PlatformFont = UIFont
private typealias PlatformPath = UIBezierPath
#else
private typealias PlatformColor = NSColor
private typealias PlatformFont = NSFont
private typealias PlatformPath = NSBezierPath
#endif

/// The instruction's text view. TextKit 1, for the rounded highlight.
struct RecipeStepTextView {
    let text: String
    let names: [RecipeStepText.Name]
    let label: String
    /// Where the cursor is (UTF-16).
    @Binding var caret: Int?
    @Binding var isFocused: Bool
    /// The text after an edit, and the ingredients deleted with it.
    let edited: (String, Set<UUID>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor fileprivate static func container(for storage: NSTextStorage) -> NSTextContainer {
        let layout = RecipeStepLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        return container
    }

    /// What both platforms' delegates do.
    @MainActor final class Coordinator: NSObject {
        fileprivate var parent: RecipeStepTextView
        /// The text or the selection is being set by us, not by the user.
        fileprivate var isUpdating = false
        /// An ingredient was just picked: a word typed right behind it gets a space.
        fileprivate var picked = false
        fileprivate var selection = NSRange(location: 0, length: 0)
        /// Kept here: the layout manager and the container don't keep it, and the Mac's view neither.
        fileprivate let storage = NSTextStorage()
        private var touched: Set<UUID> = []

        init(_ parent: RecipeStepTextView) { self.parent = parent }

        fileprivate func mentions(in text: String) -> [RecipeStepText.Mention] {
            RecipeStepText.mentions(of: parent.names, in: text)
        }

        /// What to do for an edit: let it happen, or not, perhaps with another one in its place.
        fileprivate func decide(_ range: NSRange, _ replacement: String,
                                in text: String) -> (allow: Bool, instead: (NSRange, String)?) {
            if picked, range.length == 0, let first = replacement.first, RecipeStepText.isWordPart(first) {
                picked = false
                return (false, (range, " " + replacement))
            }
            picked = false
            let edit = RecipeStepText.edit(range, with: replacement, mentions: mentions(in: text))
            touched.formUnion(edit.touched)
            guard let whole = edit.range else { return (false, nil) }
            return whole == range ? (true, nil) : (false, (whole, replacement))
        }

        fileprivate func changed(_ text: String, selection new: NSRange) {
            let named = Set(mentions(in: text).flatMap(\.ids))
            let gone = touched.subtracting(named)
            touched = []
            selection = new
            if parent.caret != new.location { parent.caret = new.location }
            if text != parent.text || !gone.isEmpty { parent.edited(text, gone) }
        }

        fileprivate func selected(_ new: NSRange) {
            if new != selection { picked = false }
            selection = new
            if parent.caret != new.location { parent.caret = new.location }
        }

        fileprivate func setFocused(_ focused: Bool) {
            if parent.isFocused != focused { parent.isFocused = focused }
        }

        /// The plain style, with the ingredients highlighted.
        fileprivate func style(_ storage: NSTextStorage, text: String) {
            storage.beginEditing()
            storage.setAttributes(Self.plain, range: NSRange(location: 0, length: storage.length))
            for mention in mentions(in: text) where NSMaxRange(mention.range) <= storage.length {
                storage.addAttribute(.backgroundColor, value: Self.highlight, range: mention.range)
            }
            storage.endEditing()
        }

        fileprivate static let highlight = PlatformColor(ModuleTint.meals.opacity(0.3))

        fileprivate static var plain: [NSAttributedString.Key: Any] {
            #if os(iOS)
            [.font: PlatformFont.preferredFont(forTextStyle: .body), .foregroundColor: PlatformColor.label]
            #else
            [.font: PlatformFont.preferredFont(forTextStyle: .body), .foregroundColor: PlatformColor.labelColor]
            #endif
        }

        /// Two lines at least, as an empty field.
        fileprivate static func height(_ text: CGFloat, line: CGFloat) -> CGFloat { ceil(max(text, line * 2)) }
    }
}

/// Draws the ingredients' highlight as rounded boxes a little wider than their words.
private nonisolated final class RecipeStepLayoutManager: NSLayoutManager {
    override func fillBackgroundRectArray(_ rectArray: UnsafePointer<CGRect>, count rectCount: Int,
                                          forCharacterRange charRange: NSRange, color: PlatformColor) {
        // The Mac draws its selection through here too.
        guard let storage = textStorage, charRange.location < storage.length,
              let highlight = storage.attribute(.backgroundColor, at: charRange.location, effectiveRange: nil),
              highlight as? PlatformColor == color else {
            super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: color)
            return
        }
        for index in 0..<rectCount {
            let rect = rectArray[index].insetBy(dx: -2, dy: 0)
            #if os(iOS)
            PlatformPath(roundedRect: rect, cornerRadius: 5).fill()
            #else
            PlatformPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
            #endif
        }
    }
}

#if os(iOS)
extension RecipeStepTextView: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(frame: .zero, textContainer: Self.container(for: context.coordinator.storage))
        view.delegate = context.coordinator
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.clipsToBounds = false
        view.textContainerInset = .zero
        // The ingredients are offered below; grey text ahead of the cursor would only be in the way.
        view.inlinePredictionType = .no
        view.accessibilityLabel = label
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.isUpdating = true
        defer { coordinator.isUpdating = false }
        if view.text != text {
            view.text = text
            let length = text.utf16.count
            let place = NSRange(location: min(caret ?? length, length), length: 0)
            view.selectedRange = place
            coordinator.selection = place
            coordinator.picked = coordinator.mentions(in: text).contains { NSMaxRange($0.range) == place.location }
        }
        coordinator.restyle(view)
        if isFocused != view.isFirstResponder {
            // Not within the update; and only if it's still wanted then.
            Task { [weak view] in
                guard let view, view.window != nil else { return }
                if coordinator.parent.isFocused, !view.isFirstResponder { view.becomeFirstResponder() }
                if !coordinator.parent.isFocused, view.isFirstResponder { view.resignFirstResponder() }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let line = PlatformFont.preferredFont(forTextStyle: .body).lineHeight
        return CGSize(width: width, height: Coordinator.height(height, line: line))
    }
}

extension RecipeStepTextView.Coordinator: UITextViewDelegate {
    func restyle(_ view: UITextView) {
        // Not while a character is being composed: that would end it.
        guard view.markedTextRange == nil else { return }
        style(view.textStorage, text: view.text)
        view.typingAttributes = Self.plain
    }

    func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        let decision = decide(range, text, in: view.text)
        if let (range, text) = decision.instead,
           let start = view.position(from: view.beginningOfDocument, offset: range.location),
           let end = view.position(from: start, offset: range.length),
           let place = view.textRange(from: start, to: end) {
            view.replace(place, withText: text)
            textViewDidChange(view)
        }
        return decision.allow
    }

    func textViewDidChange(_ view: UITextView) {
        restyle(view)
        changed(view.text, selection: view.selectedRange)
    }

    func textViewDidChangeSelection(_ view: UITextView) {
        guard !isUpdating, view.markedTextRange == nil else { return }
        let new = RecipeStepText.snapped(view.selectedRange, from: selection, mentions: mentions(in: view.text))
        if new != view.selectedRange {
            isUpdating = true
            view.selectedRange = new
            isUpdating = false
        }
        // Before an edit is told, the text here is ahead of the parent's: `changed` says both.
        if view.text == parent.text { selected(new) }
    }

    func textViewDidBeginEditing(_ view: UITextView) {
        setFocused(true)
        selected(view.selectedRange)
    }

    func textViewDidEndEditing(_ view: UITextView) { setFocused(false) }
}
#else
/// Says when it gets and loses the keyboard (the delegate only hears of the first edit).
final class RecipeStepNSTextView: NSTextView {
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged?(false) }
        return resigned
    }
}

extension RecipeStepTextView: NSViewRepresentable {
    func makeNSView(context: Context) -> RecipeStepNSTextView {
        let view = RecipeStepNSTextView(frame: .zero, textContainer: Self.container(for: context.coordinator.storage))
        let coordinator = context.coordinator
        view.delegate = coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.inlinePredictionType = .no
        view.setAccessibilityLabel(label)
        view.focusChanged = { [weak coordinator, weak view] focused in
            // Not within a view update.
            Task { [weak view] in
                coordinator?.setFocused(focused)
                if focused, let view { coordinator?.selected(view.selectedRange()) }
            }
        }
        return view
    }

    func updateNSView(_ view: RecipeStepNSTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.isUpdating = true
        defer { coordinator.isUpdating = false }
        if view.string != text {
            view.string = text
            let length = text.utf16.count
            let place = NSRange(location: min(caret ?? length, length), length: 0)
            view.setSelectedRange(place)
            coordinator.selection = place
            coordinator.picked = coordinator.mentions(in: text).contains { NSMaxRange($0.range) == place.location }
        }
        coordinator.restyle(view)
        if isFocused, view.window?.firstResponder !== view {
            Task { [weak view] in
                guard let view, coordinator.parent.isFocused else { return }
                view.window?.makeFirstResponder(view)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RecipeStepNSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite,
              let layout = nsView.layoutManager, let container = nsView.textContainer else { return nil }
        if nsView.frame.width != width { nsView.setFrameSize(CGSize(width: width, height: nsView.frame.height)) }
        layout.ensureLayout(for: container)
        let line = layout.defaultLineHeight(for: PlatformFont.preferredFont(forTextStyle: .body))
        let height = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return CGSize(width: width, height: Coordinator.height(height, line: line))
    }
}

extension RecipeStepTextView.Coordinator: NSTextViewDelegate {
    func restyle(_ view: NSTextView) {
        guard !view.hasMarkedText(), let storage = view.textStorage else { return }
        style(storage, text: view.string)
        view.typingAttributes = Self.plain
    }

    func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
        // nil: only attributes change.
        guard !isUpdating, let text else { return true }
        let decision = decide(range, text, in: view.string)
        if let (range, text) = decision.instead { view.insertText(text, replacementRange: range) }
        return decision.allow
    }

    func textDidChange(_ notification: Notification) {
        guard let view = notification.object as? NSTextView else { return }
        restyle(view)
        changed(view.string, selection: view.selectedRange())
    }

    func textView(_ view: NSTextView, willChangeSelectionFromCharacterRange old: NSRange,
                  toCharacterRange new: NSRange) -> NSRange {
        guard !isUpdating, !view.hasMarkedText() else { return new }
        return RecipeStepText.snapped(new, from: old, mentions: mentions(in: view.string))
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isUpdating, let view = notification.object as? NSTextView, view.string == parent.text else { return }
        selected(view.selectedRange())
    }

    func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
        // Tab goes to the next field, as in the form's other ones.
        switch selector {
        case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil)
        case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil)
        default: return false
        }
        return true
    }
}
#endif
