import SwiftUI

/// The Cancel button of an editor sheet (`ToolbarItem(placement: .cancellationAction)`): with
/// unsaved changes it asks before throwing them away. Pair it with `.discardGuard(hasChanges:)`
/// on the sheet's content, so the sheet can't be swiped away with them either; the guard also
/// asks the question (a dialog hung on a toolbar item never shows on the Mac, where a sheet's
/// toolbar is its bottom bar) and closes the sheet: a toolbar item's own `dismiss` inside the
/// sheet's `NavigationStack` did nothing on the Mac when the stack had a
/// `navigationDestination(isPresented:)`.
struct CancelButton: View {
    var title: LocalizedStringKey = "Cancel"
    let hasChanges: Bool
    /// Runs before the sheet closes (e.g. a draft to reset).
    var onCancel: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @Environment(\.discardChanges) private var discardChanges
    @State private var asking = false

    var body: some View {
        Button(title, role: .cancel) {
            if let discardChanges {
                discardChanges.cancel(hasChanges, onCancel)
            } else if !hasChanges {
                onCancel()
                dismiss()
            } else {
                asking = true
            }
        }
        .keyboardShortcut(.cancelAction)
        // Without a guard around the sheet (not on the Mac, see above).
        .alert("Discard your changes?", isPresented: $asking) {
            Button("Discard Changes", role: .destructive) {
                onCancel()
                dismiss()
            }
            Button("Keep Editing", role: .cancel) {}
        }
    }
}

/// `CancelButton` handing Cancel to the sheet's `discardGuard`: with changes it asks first, then
/// runs `onCancel` and closes the sheet.
struct DiscardChangesAction {
    let cancel: (_ hasChanges: Bool, _ onCancel: @escaping () -> Void) -> Void
}

extension EnvironmentValues {
    @Entry var discardChanges: DiscardChangesAction?
}

extension View {
    /// An editor sheet with unsaved changes can't be swiped away; Cancel asks (`CancelButton`).
    func discardGuard(hasChanges: Bool) -> some View {
        modifier(DiscardGuard(hasChanges: hasChanges))
    }
}

private struct DiscardGuard: ViewModifier {
    let hasChanges: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var asking = false
    @State private var onDiscard: () -> Void = {}

    func body(content: Content) -> some View {
        content
            .environment(\.discardChanges, DiscardChangesAction { changes, onCancel in
                if changes {
                    onDiscard = onCancel
                    asking = true
                } else {
                    onCancel()
                    dismiss()
                }
            })
            .interactiveDismissDisabled(hasChanges)
            .alert("Discard your changes?", isPresented: $asking) {
                Button("Discard Changes", role: .destructive) {
                    onDiscard()
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) {}
            }
    }
}

/// The delete (or remove) button of an editor sheet or a page in one: a toolbar item like Cancel
/// and Save, red; on the Mac at the leading end of the sheet's bottom bar, on iOS in the bottom
/// bar. Never a section of its own at the form's end. It only starts: the question before
/// deleting hangs on the form, not here (a dialog on a toolbar item never shows on the Mac).
struct DeleteToolbarItem: ToolbarContent {
    let title: LocalizedStringKey
    let action: () -> Void

    init(_ title: LocalizedStringKey = "Delete", action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some ToolbarContent {
        #if os(macOS)
        ToolbarItem(placement: .destructiveAction) { button }
        #else
        ToolbarItem(placement: .bottomBar) { button }
        #endif
    }

    private var button: some View {
        Button(role: .destructive, action: action) {
            Label(title, systemImage: "trash")
        }
        #if os(macOS)
        .labelStyle(.titleOnly)
        #endif
        .tint(.red)
        .foregroundStyle(.red)
    }
}

/// A swipe action's delete (or remove, sign out, revoke) button, red as the system draws it: the
/// app's tint (`.tint(.ohana)` at its root) colors swipe buttons too, `role: .destructive` or not.
/// Use it for every destructive swipe action.
struct SwipeDeleteButton: View {
    let title: LocalizedStringKey
    var systemImage = "trash"
    let action: () -> Void

    init(_ title: LocalizedStringKey = "Delete", systemImage: String = "trash", action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    var body: some View {
        Button(title, systemImage: systemImage, role: .destructive, action: action)
            .tint(.red)
    }
}
